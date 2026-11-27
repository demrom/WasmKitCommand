//
//  WasmKitCommand.swift
//  WasmKitCommand
//
//  Created by Nicolas Holzschuch on 02/07/2026.
//
internal import WasmKit
internal import WasmKitWASI
internal import WASI
internal import WAT
import Foundation
internal import SystemPackage
import ios_system

func convertCArguments(argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?) -> [String]? {
    
    var args = [String]()
    
    for i in 0..<Int(argc) {
        
        guard let argC = argv?[i] else {
            return nil
        }
        
        let arg = String(cString: argC)
        
        args.append(arg)
        
    }
    
    return args
}

// Host side of the ashell_v1 tty imports (include/ashell.h). Errors are negative WASI errno values.
final class TTYBridge {
    private var raw = false

    func link(to imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "tty_size",
                       Function(store: store, parameters: [.i32], results: [.i32]) { caller, args in
            [.i32(UInt32(bitPattern: self.size(caller: caller, pointer: args[0].i32)))]
        })
        imports.define(module: "ashell_v1", name: "tty_raw",
                       Function(store: store, parameters: [.i32], results: [.i32]) { _, args in
            [.i32(UInt32(bitPattern: self.setRaw(args[0].i32 != 0)))]
        })
    }

    private func size(caller: borrowing Caller, pointer: UInt32) -> Int32 {
        guard ios_isatty(fileno(thread_stdin)) != 0 else { return -59 }  // ENOTTY
        guard let memory = caller.instance?.exports[memory: "memory"],
              Int(pointer) + 8 <= memory.byteCount else { return -21 }   // EFAULT
        // a-Shell publishes the window size in the session environment.
        let columns = getenv("COLUMNS").flatMap { UInt32(String(cString: $0)) } ?? 80
        let rows = getenv("LINES").flatMap { UInt32(String(cString: $0)) } ?? 24
        memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 8) {
            $0.storeBytes(of: columns.littleEndian, as: UInt32.self)
            $0.storeBytes(of: rows.littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        return 0
    }

    private func setRaw(_ enabled: Bool) -> Int32 {
        guard ios_isatty(fileno(thread_stdin)) != 0 else { return -59 }  // ENOTTY
        if enabled && !raw {
            ios_startInteractive()
        } else if !enabled && raw {
            ios_stopInteractive()
        }
        raw = enabled
        return 0
    }

    // Called when the program ends, whether by exit, Ctrl-C or a trap.
    func restore() {
        if raw { ios_stopInteractive() }
        raw = false
    }
}

// Host side of ashell_v1 process_spawn and process_wait. The native runtime
// reserves worker PIDs until reap; this bridge limits waits to this guest.
private final class ProcessBridge {
    private enum ABIError: Int32, Error {
        case tooBig = 1, unavailable = 6, fault = 21, encoding = 25, invalid = 28, unsupported = 58
    }

    private final class ThreadCleanup {
        // Ctrl-C can cancel the native command thread without running Swift defers.
        static let key: pthread_key_t? = {
            var key = pthread_key_t()
            let error = pthread_key_create(&key) { pointer in
                let cleanup = Unmanaged<ThreadCleanup>.fromOpaque(pointer).takeRetainedValue()
                for bridge in cleanup.active { bridge.retireRemainingChildren() }
            }
            return error == 0 ? key : nil
        }()

        var active: [ProcessBridge] = []

        static func current() throws -> ThreadCleanup {
            guard let key else { throw ABIError.unavailable }
            if let pointer = pthread_getspecific(key) {
                return Unmanaged<ThreadCleanup>.fromOpaque(pointer).takeUnretainedValue()
            }
            let cleanup = ThreadCleanup()
            let retained = Unmanaged.passRetained(cleanup)
            guard pthread_setspecific(key, retained.toOpaque()) == 0 else {
                retained.release()
                throw ABIError.unavailable
            }
            return cleanup
        }
    }

    private let directory: String
    private let environment: [String: String]
    private var children: Set<pid_t> = []
    private weak var threadCleanup: ThreadCleanup?
    private let maxBytes = 256 * 1024

    init(directory: String, environment: [String: String]) {
        self.directory = directory
        self.environment = environment
    }

    func link(to imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "process_spawn",
                       Function(store: store, parameters: Array(repeating: .i32, count: 10), results: [.i32]) { caller, args in
            self.call(caller: caller) { try self.spawn(memory: $0, arguments: args.map(\.i32)) }
        })
        imports.define(module: "ashell_v1", name: "process_wait",
                       Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) {
                try self.wait(memory: $0, child: Int32(bitPattern: args[0].i32), flags: args[1].i32, output: args[2].i32)
            }
        })
    }

    private func call(caller: borrowing Caller, _ body: (Memory) throws -> Int32) -> [Value] {
        guard let memory = caller.instance?.exports[memory: "memory"] else { return [.i32(UInt32(bitPattern: -21))] }
        do { return [.i32(UInt32(bitPattern: try body(memory)))] }
        catch let error as ABIError { return [.i32(UInt32(bitPattern: -error.rawValue))] }
        catch { return [.i32(UInt32(bitPattern: -29))] }
    }

    private func check(_ memory: Memory, offset: UInt32, length: Int) throws {
        guard Int(offset) + length <= memory.byteCount else { throw ABIError.fault }
    }

    private func string(_ memory: Memory, offset: UInt32, length: Int) throws -> String {
        try check(memory, offset: offset, length: length)
        guard length <= maxBytes else { throw ABIError.tooBig }
        if length == 0 { return "" }
        return try memory.withUnsafeBufferPointer(offset: UInt(offset), count: length) { bytes in
            guard !bytes.contains(0) else { throw ABIError.invalid }
            guard let value = String(bytes: bytes, encoding: .utf8) else { throw ABIError.encoding }
            return value
        }
    }

    private func vector(_ memory: Memory, offset: UInt32, count: Int) throws -> [String] {
        guard count <= 4096 else { throw ABIError.tooBig }
        try check(memory, offset: offset, length: count * 8)
        if count == 0 { return [] }
        let slices = memory.withUnsafeBufferPointer(offset: UInt(offset), count: count * 8) { bytes in
            (0..<count).map { index in
                (UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt32.self)),
                 Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 8 + 4, as: UInt32.self))))
            }
        }
        var total = 0
        return try slices.map { offset, length in
            total += length
            guard total <= maxBytes else { throw ABIError.tooBig }
            return try string(memory, offset: offset, length: length)
        }
    }

    private func write(_ value: Int32, to memory: Memory, at output: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { bytes in
            memory.withUnsafeMutableBufferPointer(offset: UInt(output), count: 4) { $0.copyMemory(from: bytes) }
        }
    }

    private func spawn(memory: Memory, arguments: [UInt32]) throws -> Int32 {
        let flags = arguments[8]
        guard flags & ~3 == 0, arguments[3] != 0, flags & 2 == 0 || arguments[5] == 0 else { throw ABIError.invalid }
        guard arguments[7] == 0 else { throw ABIError.unsupported }
        let output = arguments[9]
        try check(memory, offset: output, length: 4)
        let path = try string(memory, offset: arguments[0], length: Int(arguments[1]))
        let argv = try vector(memory, offset: arguments[2], count: Int(arguments[3]))
        let env = flags & 2 == 0 ? try vector(memory, offset: arguments[4], count: Int(arguments[5]))
            : environment.map { "\($0.key)=\($0.value)" }
        guard env.count <= 4096, env.reduce(0, { $0 + $1.utf8.count }) <= maxBytes else { throw ABIError.tooBig }
        guard !path.isEmpty, env.allSatisfy({ !$0.hasPrefix("=") && $0.contains("=") && !$0.utf8.contains(0) }) else {
            throw ABIError.invalid
        }
        guard argv[0].utf8.elementsEqual(path.utf8), flags & 1 != 0 || path.contains("/") else { throw ABIError.unsupported }

        var actions = ios_posix_spawn_file_actions_t()
        let initError = ios_posix_spawn_file_actions_init(&actions)
        guard initError == 0 else { return wasiError(initError) }
        defer { ios_posix_spawn_file_actions_destroy(&actions) }
        let cwdError = ios_posix_spawn_file_actions_addchdir_np(&actions, directory)
        guard cwdError == 0 else { return wasiError(cwdError) }
        let args = argv.map { strdup($0) }
        let variables = env.map { strdup($0) }
        defer { args.forEach { free($0) }; variables.forEach { free($0) } }
        guard !args.contains(nil), !variables.contains(nil) else { return wasiError(ENOMEM) }
        return try withoutCancellation {
            if threadCleanup == nil {
                let cleanup = try ThreadCleanup.current()
                cleanup.active.append(self)
                threadCleanup = cleanup
            }
            var child: pid_t = 0
            let error = (args + [nil]).withUnsafeBufferPointer { args in
                (variables + [nil]).withUnsafeBufferPointer { variables in
                    ios_posix_spawn(&child, path, &actions, nil, args.baseAddress, variables.baseAddress)
                }
            }
            if error != 0 { return wasiError(error) }
            children.insert(child)
            write(child, to: memory, at: output)
            return 0
        }
    }

    private func wait(memory: Memory, child: pid_t, flags: UInt32, output: UInt32) throws -> Int32 {
        guard flags & ~1 == 0 else { throw ABIError.invalid }
        try check(memory, offset: output, length: 4)
        repeat {
            let candidates = child == -1 ? children : (children.contains(child) ? [child] : [])
            if candidates.isEmpty { return wasiError(ECHILD) }
            for candidate in candidates {
                let (result, status, error) = withoutCancellation {
                    var status: Int32 = 0
                    let result = ios_wait4(candidate, &status, WNOHANG, nil, nil)
                    let error = result < 0 ? errno : 0
                    if result > 0 || error == ECHILD || error == ESRCH { children.remove(candidate) }
                    return (result, status, error)
                }
                if result < 0 {
                    if child == -1 && (error == ECHILD || error == ESRCH) { continue }
                    return wasiError(error)
                }
                if result == 0 { continue }
                write(status, to: memory, at: output)
                return result
            }
            if children.isEmpty { return wasiError(ECHILD) }
            if flags & 1 != 0 { return 0 }
            usleep(20_000)
        } while true
    }

    private func withoutCancellation<T>(_ body: () throws -> T) rethrows -> T {
        var previous: Int32 = 0
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &previous)
        defer { pthread_setcancelstate(previous, nil) }
        return try body()
    }

    func finish() {
        withoutCancellation {
            retireRemainingChildren()
            threadCleanup?.active.removeAll { $0 === self }
            threadCleanup = nil
        }
    }

    private func retireRemainingChildren() {
        let remaining = children
        children.removeAll()
        // ios_posix_spawn duplicates the native stdio fds. A background reap
        // per PID keeps guest exit and sibling reaps independent of teardown.
        for child in remaining {
            DispatchQueue.global().async {
                var status: Int32 = 0
                guard ios_wait4(child, &status, WNOHANG, nil, nil) == 0 else { return }
                let error = ios_killpid(child, SIGKILL)
                if error != 0 && error != ESRCH {
                    NSLog("wasmkit: could not cancel worker PID %d (error %d); waiting for exit", child, error)
                }
                _ = ios_wait4(child, &status, 0, nil, nil)
            }
        }
    }

    private func wasiError(_ error: Int32) -> Int32 {
        switch error {
        case E2BIG: return -1
        case EACCES: return -2
        case EAGAIN: return -6
        case EBADF: return -8
        case ECHILD: return -12
        case EEXIST: return -20
        case EINTR: return -27
        case EINVAL: return -28
        case EISDIR: return -31
        case ELOOP: return -32
        case EMFILE: return -33
        case ENAMETOOLONG: return -37
        case ENFILE: return -41
        case ENOENT: return -44
        case ENOEXEC: return -45
        case ENOMEM: return -48
        case ENOSPC: return -51
        case ENOSYS: return -52
        case ENOTDIR: return -54
        case ENOTSUP: return -58
        case EPERM: return -63
        case EPIPE: return -64
        case ESRCH: return -71
        case ETIMEDOUT: return -73
        default: return -29
        }
    }
}

@_cdecl("wasmkit")
public func wasmkit(argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?) -> Int32 {
    guard let args = convertCArguments(argc: argc, argv: argv) else {
        fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
        return 0
    }
    guard args.count > 1  else {
        fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
        return -1
    }
    
    do {
        // Parse a WASI-compliant WebAssembly module from a file.
        let module = try parseWasm(filePath: String(args[1]))
        
        do {
            // Create a WASI instance forwarding to the host environment.
            var arguments = args
            arguments.removeFirst()
            if (arguments[0].hasSuffix(".wasm3")) {
                arguments[0].removeLast(".wasm3".count)
            }
            var environment : [String : String] = [:]
            if let localEnvironment = environmentAsArray() {
                for variable in localEnvironment {
                    if let envVar = variable as? String {
                        guard let delimiter = envVar.firstIndex(of: "="), delimiter > envVar.startIndex else { continue }
                        let name = String(envVar[..<delimiter])
                        environment[name] = String(envVar[envVar.index(after: delimiter)...])
                    }
                }
            }
            let currentDirectory = FileManager().currentDirectoryPath
            let tty = TTYBridge()
            defer { tty.restore() }
            let processes = ProcessBridge(directory: currentDirectory, environment: environment)
            let wasi = try WASIBridgeToHost(args: arguments,
                                            environment: environment,
                                            fileSystem: .host().withStdio(stdin:  fileno(thread_stdin),
                                                                          stdout:  fileno(thread_stdout),
                                                                          stderr:  fileno(thread_stderr))
                                                // Stdio is already mapped above. The extension sandbox denies
                                                // opening /dev itself; requiring it would abort even hello.
                                                .withPreopens([.init(guestPath: "/", hostPath: "/")])
            )
            // Start the WASI command-line application and close the bridge.
            let exitCode = try wasi.runAndClose { wasi in
                defer { processes.finish() }
                // Create engine and store
                let engine = Engine()
                let store = Store(engine: engine)
                // Instantiate a parsed module importing WASI
                var imports = Imports()
                wasi.link(to: &imports, store: store)
                tty.link(to: &imports, store: store)
                processes.link(to: &imports, store: store)
                let instance = try module.instantiate(store: store, imports: imports)
                return try wasi.start(instance)
            }
            if (exitCode != 0) {
                // fputs("wasmkit: \(String(cString: strerror(Int32(exitCode))), default: "unknown error \(exitCode)")\n", thread_stdout)
            }
            // Exit the Swift program with the WASI exit code.
            return Int32(exitCode)
        }
        catch {
            fputs("wasmkit: unable to create the bridge to host: \(error), \(error.localizedDescription).\n", thread_stderr)
            return -1
        }
    }
    catch {
        fputs("wasmkit: unable to load and parse file \(args[1]): \(error)\n", thread_stderr)
        return -1
    }
}



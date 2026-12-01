//
//  WasmKitCommand.swift
//  WasmKitCommand
//
//  Created by Nicolas Holzschuch on 02/07/2026.
//
@_spi(WASIPlatform) internal import WasmKit
internal import WasmKitWASI
@_spi(WASIPlatform) internal import WASI
internal import WAT
import CryptoKit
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

    func link(to imports: inout Imports, store: Store, allowHostTTY: Bool) {
        imports.define(module: "ashell_v1", name: "tty_size",
                       Function(store: store, parameters: [.i32], results: [.i32]) { caller, args in
            [.i32(UInt32(bitPattern: allowHostTTY ? self.size(caller: caller, pointer: args[0].i32) : -59))]
        })
        imports.define(module: "ashell_v1", name: "tty_raw",
                       Function(store: store, parameters: [.i32], results: [.i32]) { _, args in
            [.i32(UInt32(bitPattern: allowHostTTY ? self.setRaw(args[0].i32 != 0) : -59))]
        })
    }

    // This import resolves the guest's current file slot, including in an exact
    // grant. Unlike tty_size/tty_raw it never consults ambient thread streams.
    func linkProcessTTY(to imports: inout Imports, store: Store, wasi: WASIBridgeToHost) {
        imports.define(module: "ashell_v1", name: "process_tty",
            Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { caller, args in
                [.i32(UInt32(bitPattern: self.processTTY(caller: caller, wasi: wasi, arguments: args)))]
            })
    }

    private func processTTY(caller: borrowing Caller, wasi: WASIBridgeToHost, arguments: [Value]) -> Int32 {
        let operation = arguments[0].i32
        let slot = arguments[1].i32
        let value = Int32(bitPattern: arguments[2].i32)
        let pointer = arguments[3].i32
        guard operation <= 3 else { return -28 } // EINVAL
        typealias Terminal = @convention(c) (CInt, CInt, CInt, UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt64>?) -> CInt
        typealias ForegroundGroup = @convention(c) (CInt, UInt64, CInt) -> CInt
        let image = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        do {
            return try WorkerDescriptors.withProcessFileDescriptor(wasi, slot: slot) { fd in
                guard let symbol = dlsym(image, "ashell_terminal_attributes") else { return -58 } // ENOTSUP
                let terminal = unsafeBitCast(symbol, to: Terminal.self)
                if operation < 2 {
                    guard pointer != 0, let memory = caller.instance?.exports[memory: "memory"] else { return -21 } // EFAULT
                    do {
                        let result = try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 44) {
                            terminal(fd, CInt(operation), value, $0.baseAddress, nil)
                        }
                        return result == 0 ? 0 : Self.terminalError(-result)
                    } catch { return -21 }
                }
                var device: UInt64 = 0
                let result = terminal(fd, CInt(operation), value, nil, &device)
                guard result == 0 else { return Self.terminalError(-result) }
                guard let group = dlsym(image, "ashell_worker_foreground_group") else { return -58 }
                let status = unsafeBitCast(group, to: ForegroundGroup.self)(CInt(operation), device, value)
                return status < 0 ? Self.terminalError(-status) : status
            }
        } catch WASIAbi.Errno.ENOTSUP { return -59 } // ENOTTY: the slot has no native terminal
        catch let error as WASIAbi.Errno { return -Int32(error.rawValue) }
        catch let error as POSIXError { return Self.terminalError(error.code.rawValue) }
        catch { return -29 } // EIO
    }

    private static func terminalError(_ error: CInt) -> Int32 {
        switch error {
        case EACCES: return -2
        case EAGAIN: return -6
        case EBADF: return -8
        case EFAULT: return -21
        case EINTR: return -27
        case EINVAL: return -28
        case EMFILE: return -33
        case ENFILE: return -41
        case ENOTSUP: return -58
        case ENOTTY: return -59
        case EPERM: return -63
        case EPIPE: return -64
        case ESRCH: return -71
        default: return -29 // EIO
        }
    }

    private func size(caller: borrowing Caller, pointer: UInt32) -> Int32 {
        guard ios_isatty(fileno(thread_stdin)) != 0 else { return -59 }  // ENOTTY
        guard let memory = caller.instance?.exports[memory: "memory"] else { return -21 }  // EFAULT
        // a-Shell publishes the window size in the session environment.
        let columns = getenv("COLUMNS").flatMap { UInt32(String(cString: $0)) } ?? 80
        let rows = getenv("LINES").flatMap { UInt32(String(cString: $0)) } ?? 24
        do {
            try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 8) {
                $0.storeBytes(of: columns.littleEndian, as: UInt32.self)
                $0.storeBytes(of: rows.littleEndian, toByteOffset: 4, as: UInt32.self)
            }
            return 0
        } catch {
            return -21  // EFAULT
        }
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

private final class WorkerDescriptors {
    // Native thread cancellation does not run Swift defers. Keep the bridge
    // reachable until its guest-owned descriptors have been closed.
    private static let cleanupKey: pthread_key_t? = {
        var key = pthread_key_t()
        let error = pthread_key_create(&key) { pointer in
            let cleanup = Unmanaged<WorkerDescriptors>.fromOpaque(pointer).takeRetainedValue()
            for descriptor in cleanup.processFiles.reversed() { _ = close(descriptor) }
            for bridge in cleanup.bridges.reversed() { try? bridge.close() }
        }
        return error == 0 ? key : nil
    }()

    private var bridges: [WASIBridgeToHost] = []
    private var processFiles: [CInt] = []

    static func withProcessFileDescriptor<Result>(
        _ wasi: WASIBridgeToHost, slot: UInt32, _ body: (CInt) -> Result
    ) throws -> Result {
        let (cleanup, fd) = try withoutCancellation {
            let cleanup = try cleanupForCurrentThread()
            let fd = try wasi.duplicateProcessFileDescriptor(at: slot)
            cleanup.processFiles.append(fd)
            return (cleanup, fd)
        }
        defer {
            withoutCancellation {
                _ = cleanup.processFiles.popLast()
                _ = close(fd)
            }
        }
        return body(fd)
    }

    private static func cleanupForCurrentThread() throws -> WorkerDescriptors {
        guard let key = cleanupKey else { throw POSIXError(.EAGAIN) }
        if let pointer = pthread_getspecific(key) {
            return Unmanaged<WorkerDescriptors>.fromOpaque(pointer).takeUnretainedValue()
        }
        let cleanup = WorkerDescriptors()
        let retained = Unmanaged.passRetained(cleanup)
        let error = pthread_setspecific(key, retained.toOpaque())
        guard error == 0 else {
            retained.release()
            throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO)
        }
        return cleanup
    }

    private static func withoutCancellation<Result>(_ body: () throws -> Result) rethrows -> Result {
        var previous: CInt = PTHREAD_CANCEL_ENABLE
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &previous)
        defer { pthread_setcancelstate(previous, nil) }
        return try body()
    }

    private enum Defaults {
        case legacy, streams, exact
    }

    typealias ExactGrant = (entries: [WASIBridgeToHost.InheritedDescriptor], cwd: CInt)

    static func run<Result>(
        arguments: [String], environment: [String: String], exact: ExactGrant? = nil,
        _ body: (WASIBridgeToHost, Bool) throws -> Result
    ) throws -> Result {
        func make(_ defaults: Defaults) throws -> WASIBridgeToHost {
            let host = WASIBridgeToHost.FileSystemOptions.host()
            if defaults == .exact {
                return try WASIBridgeToHost(args: arguments, environment: environment, fileSystem: host)
            }
            let streams = host.withStdio(stdin: fileno(thread_stdin), stdout: fileno(thread_stdout),
                                         stderr: fileno(thread_stderr))
            // The extension sandbox denies opening /dev itself.
            let fileSystem = defaults == .legacy ? streams.withPreopens([.init(guestPath: "/", hostPath: "/")]) : streams
            return try WASIBridgeToHost(args: arguments, environment: environment, fileSystem: fileSystem)
        }

        let image = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        let capabilities = exact == nil ? dlsym(image, "herdr_worker_take_process_capabilities") : nil
        if exact == nil && capabilities == nil {
            return try make(.legacy).runAndClose { try body($0, true) }
        }
        let (bridge, cleanup, defaults) = try withoutCancellation {
            let cleanup = try cleanupForCurrentThread()
            func install(_ entries: [WASIBridgeToHost.InheritedDescriptor], _ defaults: Defaults) throws
                -> (WASIBridgeToHost, WorkerDescriptors, Defaults)
            {
                let bridge = try make(defaults)
                do {
                    if let exact {
                        if exact.cwd == -1 {
                            try bridge.installExactProcessDescriptors(entries)
                        } else {
                            try bridge.installExactProcessDescriptors(entries, workingDirectory: exact.cwd)
                        }
                    } else if defaults == .exact {
                        try installExact(entries, in: bridge, image: image)
                    } else {
                        try bridge.installInheritedProcessDescriptors(entries, confinePaths: defaults == .streams)
                    }
                } catch {
                    try? bridge.close()
                    throw error
                }
                cleanup.bridges.append(bridge)
                return (bridge, cleanup, defaults)
            }
            if let exact { return try install(exact.entries, .exact) }
            guard let capabilities else { throw POSIXError(.EINVAL) }
            return try take(capabilities, install)
        }
        defer { _ = cleanup.bridges.popLast() }
        return try bridge.runAndClose { try body($0, defaults != .exact) }
    }

    private static func take<Result>(
        _ capabilities: UnsafeMutableRawPointer,
        _ body: ([WASIBridgeToHost.InheritedDescriptor], Defaults) throws -> Result
    ) throws -> Result {
        typealias TakeCapabilities = @convention(c) (
            UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<Int>,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<Int>
        ) -> CInt
        let capacity = 256
        // The worker transfers three C ints per entry: descriptor, slot, flags.
        var entries = [CInt](repeating: -1, count: capacity * 3)
        var count = 0
        var trailer: UnsafeMutableRawPointer?
        var size = 0
        let error = entries.withUnsafeMutableBytes { buffer -> CInt in
            unsafeBitCast(capabilities, to: TakeCapabilities.self)(buffer.baseAddress, capacity, &count, &trailer, &size)
        }
        defer { free(trailer) }
        if error == ESRCH { return try body([], .legacy) }
        guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        guard (0...capacity).contains(count) else { throw POSIXError(.EINVAL) }
        defer {
            let transferred = Set(stride(from: 0, to: count * 3, by: 3).map { entries[$0] })
            for fd in transferred where fd >= 0 { _ = close(fd) }
        }
        guard (trailer == nil) == (size == 0), (0...256 * 1024).contains(size) else { throw POSIXError(.EINVAL) }
        var (directories, defaults) = try parseTrailer(UnsafeRawBufferPointer(start: trailer, count: size))
        let snapshot = try (0..<count).map { index -> WASIBridgeToHost.InheritedDescriptor in
            let base = index * 3
            let flags = entries[base + 2]
            let read: CInt = 0x100, write: CInt = 0x200
            guard let slot = UInt32(exactly: entries[base + 1]), flags & ~(FD_CLOEXEC | read | write) == 0 else {
                throw POSIXError(.EINVAL)
            }
            let kind = directories.removeValue(forKey: slot) ?? .file
            var access: FileAccessMode = []
            if flags & read != 0 { access.insert(.read) }
            if flags & write != 0 { access.insert(.write) }
            return .init(descriptor: entries[base], slot: slot, closeOnExec: flags & FD_CLOEXEC != 0,
                         kind: kind, guestAccess: access.isEmpty ? nil : access)
        }
        guard directories.isEmpty else { throw POSIXError(.EINVAL) }
        return try body(snapshot, defaults)
    }

    private static func parseTrailer(_ bytes: UnsafeRawBufferPointer)
        throws -> ([UInt32: WASIBridgeToHost.InheritedDescriptor.Kind], Defaults)
    {
        var directories: [UInt32: WASIBridgeToHost.InheritedDescriptor.Kind] = [:]
        var defaults: Defaults = bytes.isEmpty ? .legacy : .streams
        var previous: Int32 = -1
        var offset = 0
        while offset < bytes.count {
            // Two little-endian 32-bit fields followed by an optional NUL-terminated guest label.
            guard bytes.count - offset >= 8 else { throw POSIXError(.EINVAL) }
            let slot = Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self))
            let size = Int(Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)))
            offset += 8
            if offset == 8, slot == -1, size == -1 || size == -2 {
                if size == -2 { defaults = .exact }
                continue
            }
            guard slot > previous, defaults == .exact || slot >= 3 else { throw POSIXError(.EINVAL) }
            previous = slot
            if size == -1 {
                directories[UInt32(slot)] = .directory(preopen: nil)
                continue
            }
            guard size > 1, size <= bytes.count - offset, bytes[offset + size - 1] == 0 else {
                throw POSIXError(.EINVAL)
            }
            let utf8 = bytes[offset..<(offset + size - 1)]
            guard !utf8.contains(0), let label = String(bytes: utf8, encoding: .utf8) else { throw POSIXError(.EILSEQ) }
            directories[UInt32(slot)] = .directory(preopen: label)
            offset += size
        }
        return (directories, defaults)
    }

    private static func installExact(
        _ entries: [WASIBridgeToHost.InheritedDescriptor], in bridge: WASIBridgeToHost, image: UnsafeMutableRawPointer?
    ) throws {
        typealias Duplicate = @convention(c) (UnsafeMutablePointer<CInt>) -> CInt
        if let symbol = dlsym(image, "herdr_worker_duplicate_process_cwd") {
            var cwd: CInt = -1
            let error = unsafeBitCast(symbol, to: Duplicate.self)(&cwd)
            if error == 0 {
                defer { _ = close(cwd) }
                try bridge.installExactProcessDescriptors(entries, workingDirectory: cwd)
                return
            }
            guard error == ESRCH else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        }
        try bridge.installExactProcessDescriptors(entries)
    }
}

private func readHeldProcessFile(_ descriptor: CInt, limit: Int = 64 * 1024 * 1024) throws -> [UInt8] {
    var attributes = stat()
    guard fstat(descriptor, &attributes) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size > 0 else { throw POSIXError(.ENOEXEC) }
    guard attributes.st_size <= limit else { throw POSIXError(.EFBIG) }
    var bytes = [UInt8](repeating: 0, count: Int(attributes.st_size))
    try bytes.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let count = pread(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, off_t(offset))
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard count > 0 else { throw POSIXError(.ENOEXEC) }
            offset += count
        }
    }
    return bytes
}

// Keep the decoded state rather than the borrowed descriptors. Changing the
// backing files after admission must not change what the worker resumes.
private final class IndexedWasmKitFork {
    let module: Module
    let digest: [UInt8]
    let snapshot: ForkStoreSnapshot
    let data: UInt32
    let length: UInt32
    let stack: UInt32

    init(image: CInt, continuation: CInt) throws {
        let bytes = try readHeldProcessFile(image)
        digest = Array(SHA256.hash(data: bytes))
        module = try parseWasm(bytes: bytes)
        let envelope = try readHeldProcessFile(continuation, limit: 16 + ForkStoreSnapshot.maximumWireSize)
        guard envelope.count >= 16, envelope.prefix(4).elementsEqual("ASW1".utf8) else { throw POSIXError(.ENOEXEC) }
        func frame(_ offset: Int) -> UInt32 {
            envelope.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        data = frame(4)
        length = frame(8)
        stack = frame(12)
        snapshot = try ForkStoreSnapshot.decode(Array(envelope.dropFirst(16)), imageSHA256: digest)
        try snapshot.validateAsyncifyRewind(data: data, length: length, stackPointer: stack)
    }

    func restore(store: Store, imports: Imports) throws -> Instance {
        let instance = try module.restoreIndexedForkStore(snapshot, imageSHA256: digest, store: store, imports: imports)
        for (name, parameters, results): (String, [ValueType], [ValueType]) in [
            ("_start", [], []), ("asyncify_get_state", [], [.i32]), ("asyncify_start_rewind", [.i32], []),
            ("asyncify_stop_rewind", [], []),
        ] {
            guard let type = instance.exports[function: name]?.type,
                  type.parameters == parameters, type.results == results else { throw POSIXError(.ENOEXEC) }
        }
        guard let stackPointer = instance.exports[global: "__stack_pointer"] else { throw POSIXError(.ENOEXEC) }
        try stackPointer.assign(.i32(stack))
        return instance
    }
}

private final class ProcessBridge {
    private let fork: IndexedWasmKitFork
    private var delivered = false

    init(fork: IndexedWasmKitFork) {
        self.fork = fork
    }

    func link(to imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "process_fork",
            Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
                guard !self.delivered, args == [.i32(self.fork.data), .i32(self.fork.length)],
                      let exports = caller.instance?.exports,
                      let state = exports[function: "asyncify_get_state"], try state.invoke() == [.i32(2)],
                      let stop = exports[function: "asyncify_stop_rewind"] else { throw POSIXError(.ENOEXEC) }
                try stop.invoke()
                self.delivered = true
                return [.i32(0)]
            })
    }

    func resume(store: Store, imports: Imports, wasi: WASIBridgeToHost) throws -> UInt32 {
        let instance = try fork.restore(store: store, imports: imports)
        guard let rewind = instance.exports[function: "asyncify_start_rewind"] else { throw POSIXError(.ENOEXEC) }
        try rewind.invoke([.i32(fork.data)])
        let status = try wasi.start(instance)
        guard delivered else { throw POSIXError(.ENOEXEC) }
        return status
    }
}

@_cdecl("ashell_wasmkit_prepare_indexed_fork")
public func ashell_wasmkit_prepare_indexed_fork(_ image: CInt, _ continuation: CInt,
                                               _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CInt {
    guard let output else { return EINVAL }
    output.pointee = nil
    do {
        let fork = try IndexedWasmKitFork(image: image, continuation: continuation)
        let wasi = try WASIBridgeToHost(args: [], environment: [:], fileSystem: .host())
        try wasi.runAndClose { bridge in
            let store = Store(engine: Engine())
            var imports = Imports()
            bridge.link(to: &imports, store: store)
            linkExactProcessRestrictions(to: &imports, store: store)
            let tty = TTYBridge()
            tty.link(to: &imports, store: store, allowHostTTY: false)
            tty.linkProcessTTY(to: &imports, store: store, wasi: bridge)
            ProcessBridge(fork: fork).link(to: &imports, store: store)
            _ = try fork.restore(store: store, imports: imports)
        }
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasmkit_release_indexed_fork")
public func ashell_wasmkit_release_indexed_fork(_ state: UnsafeMutableRawPointer?) {
    guard let state else { return }
    Unmanaged<IndexedWasmKitFork>.fromOpaque(state).release()
}

@_cdecl("wasmkit")
public func wasmkit(argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?) -> Int32 {
    runWasmKit(argc: argc, argv: argv, image: nil)
}

// Borrow the registered worker's image until this call returns. argv[1] names
// the command for the guest, but is never opened by this entry point.
@_cdecl("wasmkit_with_process_image")
public func wasmkitWithProcessImage(argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, image: CInt) -> Int32 {
    runWasmKit(argc: argc, argv: argv, image: image)
}

// Borrow the held image, descriptor records, UTF-8 labels and cwd until return.
// This entry installs only the supplied grant, with no ambient worker capability lookup.
@_cdecl("wasmkit_with_exact_process_grant")
public func wasmkitWithExactProcessGrant(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, image: CInt,
    records: UnsafePointer<CInt>?, labels: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, cwd: CInt
) -> Int32 {
    return runWithExactProcessGrant(argc: argc, argv: argv, image: image, fork: nil,
                                    records: records, labels: labels, count: count, cwd: cwd)
}

@_cdecl("wasmkit_with_indexed_process_grant")
public func wasmkitWithIndexedProcessGrant(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, state: UnsafeMutableRawPointer?,
    records: UnsafePointer<CInt>?, labels: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, cwd: CInt
) -> Int32 {
    let fork = state.map { Unmanaged<IndexedWasmKitFork>.fromOpaque($0).takeUnretainedValue() }
    return runWithExactProcessGrant(argc: argc, argv: argv, image: nil, fork: fork,
                                    records: records, labels: labels, count: count, cwd: cwd)
}

private func runWithExactProcessGrant(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, image: CInt?, fork: IndexedWasmKitFork?,
    records: UnsafePointer<CInt>?, labels: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, cwd: CInt
) -> Int32 {
    do {
        guard (image.map { $0 >= 0 } ?? (fork != nil)), cwd >= -1, (0...256).contains(count),
              count == 0 || (records != nil && labels != nil) else {
            throw POSIXError(.EINVAL)
        }
        var remaining = 128 * 1024
        let entries = try (0..<count).map { index -> WASIBridgeToHost.InheritedDescriptor in
            let base = index * 3
            let flags = records![base + 2]
            let directory = flags & 0x100 != 0
            let explicitAccess = flags & 0x200 != 0
            let accessBits = flags & 0xC00
            guard let slot = UInt32(exactly: records![base + 1]), flags & ~(FD_CLOEXEC | 0xF00) == 0,
                  explicitAccess || accessBits == 0, !directory || !explicitAccess else { throw POSIXError(.EINVAL) }
            var label: String?
            if let pointer = labels![index] {
                guard directory else { throw POSIXError(.EINVAL) }
                let length = strnlen(pointer, remaining)
                guard length < remaining else { throw POSIXError(.E2BIG) }
                guard length > 0, let name = String(validatingUTF8: pointer) else { throw POSIXError(.EILSEQ) }
                remaining -= length + 1
                label = name
            }
            let kind: WASIBridgeToHost.InheritedDescriptor.Kind = directory ? .directory(preopen: label) : .file
            return .init(descriptor: records![base], slot: slot, closeOnExec: flags & FD_CLOEXEC != 0,
                         kind: kind, guestAccess: explicitAccess ? FileAccessMode(rawValue: UInt32(accessBits >> 10)) : nil)
        }
        return runWasmKit(argc: argc, argv: argv, image: image, exact: (entries, cwd), fork: fork)
    } catch {
        fputs("wasmkit: invalid exact process grant: \(error)\n", thread_stderr)
        return 126
    }
}

private func linkExactProcessRestrictions(to imports: inout Imports, store: Store) {
    // The descriptor table confines WASI paths, not a-Shell's legacy host imports.
    for (name, arity) in [("ashell_getcwd", 3), ("ashell_chdir", 2), ("ashell_system", 2)] {
        imports.define(module: "wasi_snapshot_preview1", name: name,
            Function(store: store, parameters: .init(repeating: .i32, count: arity), results: [.i32]) { _, _ in
                [.i32(UInt32(WASIAbi.Errno.ENOTSUP.rawValue))]
            })
    }
}

private func runWasmKit(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, image: CInt?,
    exact: WorkerDescriptors.ExactGrant? = nil, fork: IndexedWasmKitFork? = nil
) -> Int32 {
    guard let args = convertCArguments(argc: argc, argv: argv) else {
        fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
        return 0
    }
    guard args.count > 1  else {
        fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
        return -1
    }
    
    do {
        let module: Module
        if let fork {
            module = fork.module
        } else if let image {
            module = try parseWasm(bytes: readHeldProcessFile(image))
        } else {
            module = try parseWasm(filePath: String(args[1]))
        }
        
        do {
            // Create a WASI instance forwarding to the host environment.
            var arguments = args
            arguments.removeFirst()
            if exact == nil && arguments[0].hasSuffix(".wasm3") {
                arguments[0].removeLast(".wasm3".count)
            }
            var environment : [String : String] = [:]
            if let localEnvironment = environmentAsArray() {
                for variable in localEnvironment {
                    if let envVar = variable as? String {
                        let components = envVar.components(separatedBy:"=")
                        if (components.count <= 1) {
                            continue
                        }
                        let name = components[0]
                        var value = envVar
                        if (value.count > name.count + 1) {
                            value.removeFirst(name.count + 1)
                        } else {
                            continue
                        }
                        environment[name] = value
                    }
                }
            }
            let tty = TTYBridge()
            defer { tty.restore() }
            let exitCode = try WorkerDescriptors.run(arguments: arguments, environment: environment, exact: exact) { wasi, allowTTY in
                // Create engine and store
                let engine = Engine()
                let store = Store(engine: engine)
                // Instantiate a parsed module importing WASI
                var imports = Imports()
                wasi.link(to: &imports, store: store)
                if exact != nil { linkExactProcessRestrictions(to: &imports, store: store) }
                tty.link(to: &imports, store: store, allowHostTTY: allowTTY)
                tty.linkProcessTTY(to: &imports, store: store, wasi: wasi)
                if let fork {
                    let process = ProcessBridge(fork: fork)
                    process.link(to: &imports, store: store)
                    return try process.resume(store: store, imports: imports, wasi: wasi)
                }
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
        if image != nil {
            fputs("wasmkit: unable to load and parse held image for \(args[1]): \(error)\n", thread_stderr)
        } else {
            fputs("wasmkit: unable to load and parse file \(args[1]): \(error)\n", thread_stderr)
        }
        return -1
    }
}



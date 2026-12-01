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
import JavaScriptCore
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

    func link(to imports: inout Imports, store: Store, available: Bool = true) {
        imports.define(module: "ashell_v1", name: "tty_size",
                       Function(store: store, parameters: [.i32], results: [.i32]) { caller, args in
            [.i32(UInt32(bitPattern: available ? self.size(caller: caller, pointer: args[0].i32) : -58))]
        })
        imports.define(module: "ashell_v1", name: "tty_raw",
                       Function(store: store, parameters: [.i32], results: [.i32]) { _, args in
            [.i32(UInt32(bitPattern: available ? self.setRaw(args[0].i32 != 0) : -58))]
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

// Host side of ashell_v1 process and descriptor imports. The native runtime
// reserves worker PIDs until reap; this bridge limits waits to this guest.
private enum WorkerDescriptorDefaults {
    case legacy, stdioOnly, exact
}

private final class ForkPrelude {
    let wasi: WASIBridgeToHost
    var aliases: [UInt32: UInt32] = [:]
    var closed: Set<UInt32> = []
    var flagChanges: [UInt32: Int32] = [:]
    var admitted: pid_t?
    var execError: Int32 = -58

    init(wasi: WASIBridgeToHost) { self.wasi = wasi }

    func descriptor(_ guest: UInt32) -> UInt32? {
        let original = aliases[guest] ?? guest
        return !closed.contains(guest) && wasi.containsProcessDescriptor(original) ? original : nil
    }

    func duplicate(_ source: UInt32, to target: UInt32) throws {
        guard let original = descriptor(source) else { throw WASIAbi.Errno.EBADF }
        guard source != target else { return }
        aliases[target] = original
        closed.remove(target)
        flagChanges[target] = 0
    }

    func descriptorFlags(_ fd: UInt32, value: Int32) throws -> Int32 {
        guard let original = descriptor(fd) else { throw WASIAbi.Errno.EBADF }
        switch value {
        case -1:
            if let changed = flagChanges[fd] { return changed }
            return try wasi.processDescriptorFlags(original, value: -1)
        case 0, 1:
            flagChanges[fd] = value
            return 0
        default:
            throw WASIAbi.Errno.EINVAL
        }
    }

    func close(_ fd: UInt32) -> UInt32 {
        guard descriptor(fd) != nil else { return UInt32(WASIAbi.Errno.EBADF.rawValue) }
        aliases.removeValue(forKey: fd)
        flagChanges.removeValue(forKey: fd)
        closed.insert(fd)
        return 0
    }
}

private struct ForkAdmission: Error {}
private struct ExecReady: Error {}
private struct NativeExecReady: Error { let status: UInt32 }

private protocol ProcessGuestMemory: GuestMemory {
    var byteCount: Int { get }
}

extension Memory: ProcessGuestMemory {}

private final class RegisteredWASIChild {
    typealias Vector = UnsafePointer<UnsafePointer<CChar>?>?
    typealias Prepare = @convention(c) (UnsafePointer<CChar>, Vector, CInt, CInt, Vector,
        UnsafeRawPointer?, Int, UnsafeRawPointer?, Int, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt
    typealias PrepareWASI = @convention(c) (UnsafePointer<CChar>, Vector, CInt, CInt, Vector,
        UnsafeRawPointer?, Int, UnsafeRawPointer?, Int, UnsafeRawPointer,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt
    typealias PrepareFork = @convention(c) (UnsafeMutableRawPointer, Vector, CInt, CInt, CInt, Vector,
        UnsafeRawPointer?, Int, UnsafeRawPointer?, Int, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt
    typealias Wait = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<CInt>) -> CInt
    typealias Peek = @convention(c) (UnsafeMutableRawPointer) -> CInt
    typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Void
    let handle: UnsafeMutableRawPointer
    let commit: Wait
    let reap: Wait
    let peek: Peek
    private let release: Release

    private init(handle: UnsafeMutableRawPointer, symbols: [UnsafeMutableRawPointer]) {
        self.handle = handle
        commit = unsafeBitCast(symbols[0], to: Wait.self)
        reap = unsafeBitCast(symbols[1], to: Wait.self)
        peek = unsafeBitCast(symbols[2], to: Peek.self)
        release = unsafeBitCast(symbols[3], to: Release.self)
    }

    deinit { release(handle) }

    static func prepare(image: String = "wasmkit", executable: CInt, cwd: CInt, argv: [String], env: [String],
                        descriptors: [WASIBridgeToHost.InheritedDescriptor],
                        setup: [UInt32]? = nil,
                        fork: (scope: UnsafeMutableRawPointer, snapshot: CInt)? = nil) throws -> Self {
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        let owner = fork == nil ? "worker" : "host"
        let symbols = ["commit", "reap", "peek", "release"].compactMap {
            dlsym(global, "herdr_\(owner)_\($0)_registered_child")
        }
        let name = setup != nil ? "herdr_worker_prepare_wasi_child"
            : fork == nil ? "herdr_worker_prepare_registered_child"
            : image == "wasm-aot" ? "herdr_host_prepare_indexed_aot_fork" : "herdr_host_prepare_indexed_fork"
        guard symbols.count == 4, let prepare = dlsym(global, name) else { throw POSIXError(.ENOTSUP) }
        var handle: UnsafeMutableRawPointer?
        let error = try withEncoded(argv: argv, env: env, descriptors: descriptors) { args, environment, records, metadata in
            if let fork {
                return unsafeBitCast(prepare, to: PrepareFork.self)(fork.scope, args,
                    cwd, executable, fork.snapshot, environment,
                    records.baseAddress, descriptors.count, metadata.baseAddress, metadata.count, &handle)
            }
            if let setup {
                return setup.withUnsafeBytes { attributes in
                    unsafeBitCast(prepare, to: PrepareWASI.self)(image, args, cwd, executable, environment,
                        records.baseAddress, descriptors.count, metadata.baseAddress, metadata.count,
                        attributes.baseAddress!, &handle)
                }
            }
            return unsafeBitCast(prepare, to: Prepare.self)(image, args,
                cwd, executable, environment,
                records.baseAddress, descriptors.count, metadata.baseAddress, metadata.count, &handle)
        }
        guard error == 0, let handle else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        return Self(handle: handle, symbols: symbols)
    }

    static func prepareNativeExec(scope: UnsafeMutableRawPointer, image: String, cwd: CInt, argv: [String], env: [String],
                                  descriptors: [WASIBridgeToHost.InheritedDescriptor]) throws -> Self {
        typealias PrepareNative = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, Vector, CInt, Vector,
            UnsafePointer<CInt>, UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        let symbols = ["commit", "reap", "peek", "release"].compactMap { dlsym(global, "herdr_host_\($0)_registered_child") }
        guard symbols.count == 4, let prepare = dlsym(global, "herdr_host_prepare_native_exec") else { throw POSIXError(.ENOTSUP) }
        let streams = try nativeExecStreams(descriptors)
        var handle: UnsafeMutableRawPointer?
        let error = try withEncoded(argv: argv, env: env, descriptors: []) { args, environment, _, _ in
            unsafeBitCast(prepare, to: PrepareNative.self)(scope, image, args, cwd, environment, streams, &handle)
        }
        guard error == 0, let handle else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        return Self(handle: handle, symbols: symbols)
    }

    static func nativeExecStreams(_ descriptors: [WASIBridgeToHost.InheritedDescriptor]) throws -> [CInt] {
        let stdio = descriptors.filter { $0.slot < 3 && !$0.closeOnExec }.sorted { $0.slot < $1.slot }
        guard stdio.count == 3 else { throw POSIXError(.ENOTSUP) }
        for (slot, entry) in stdio.enumerated() {
            guard entry.slot == slot, let access = entry.guestAccess else { throw POSIXError(.EBADF) }
            let flags = fcntl(entry.descriptor, F_GETFL)
            guard flags >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let mode = flags & O_ACCMODE
            guard (mode == O_WRONLY || access.contains(.read)), (mode == O_RDONLY || access.contains(.write)),
                  slot == 0 || mode != O_RDONLY else { throw POSIXError(.EACCES) }
        }
        return stdio.map(\.descriptor)
    }

    static func withEncoded<Result>(argv: [String], env: [String], descriptors: [WASIBridgeToHost.InheritedDescriptor],
                                    _ use: (Vector, Vector, UnsafeRawBufferPointer, UnsafeRawBufferPointer) -> Result) throws -> Result {
        var records: [CInt] = []
        var metadata = Data()
        func append(_ record: CInt) {
            var bits = record.littleEndian
            withUnsafeBytes(of: &bits) { metadata.append(contentsOf: $0) }
        }
        append(-1)
        append(-2) // Complete table, including closed and absent stdio.
        for entry in descriptors {
            guard let slot = CInt(exactly: entry.slot) else { throw POSIXError(.EBADF) }
            var flags = entry.closeOnExec ? FD_CLOEXEC : 0
            if let access = entry.guestAccess {
                if access.contains(.read) { flags |= 0x100 }
                if access.contains(.write) { flags |= 0x200 }
            }
            records += [entry.descriptor, slot, flags]
            if case .directory(let label) = entry.kind {
                append(slot)
                if let label {
                    guard label.utf8.count < 256 * 1024 else { throw POSIXError(.E2BIG) }
                    append(CInt(label.utf8.count + 1))
                    metadata.append(contentsOf: label.utf8)
                    metadata.append(0)
                } else { append(-1) }
            }
        }
        let args = argv.map { strdup($0) }
        let environment = env.map { strdup($0) }
        defer { args.forEach { free($0) }; environment.forEach { free($0) } }
        guard !args.contains(nil), !environment.contains(nil) else { throw POSIXError(.ENOMEM) }
        let argv = args.map { UnsafePointer($0!) } as [UnsafePointer<CChar>?]
        let envp = environment.map { UnsafePointer($0!) } as [UnsafePointer<CChar>?]
        return (argv + [nil]).withUnsafeBufferPointer { args in
            (envp + [nil]).withUnsafeBufferPointer { environment in
                records.withUnsafeBytes { records in
                    metadata.withUnsafeBytes { metadata in use(args.baseAddress, environment.baseAddress, records, metadata) }
                }
            }
        }
    }
}

private enum ProcessControl: Int32 {
    case getPID, getParentPID, getGroup, setGroup, getSession, setSession, signal
    case umask, getPriority, setPriority, ignoreHup, spawnSignalState, signalPoll
    case getForegroundGroup = 13, setForegroundGroup, waitJobEvent
}

private final class ProcessBridge {
    private(set) var nativeExecStatus: UInt32 = 0
    static let processArity = [
        "process_has_cwd": 0, "process_fork": 2, "process_pipe": 1, "process_wait": 3,
        "process_control": 3, "process_kill": 2, "process_dup": 2, "process_dup2": 2, "process_fd_flags": 2, "process_identity": 1,
        "process_tty": 4,
        "process_chdir_at": 3, "process_spawn": 10, "process_spawn_at": 10, "process_exec_at": 7,
    ]
    private enum ABIError: Int32, Error {
        case tooBig = 1, unavailable = 6, fault = 21, encoding = 25, invalid = 28, unsupported = 58
    }

    private final class ThreadCleanup {
        // Ctrl-C can cancel the native command thread without running Swift defers.
        static let key: pthread_key_t? = {
            var key = pthread_key_t()
            let error = pthread_key_create(&key) { pointer in
                let cleanup = Unmanaged<ThreadCleanup>.fromOpaque(pointer).takeRetainedValue()
                for bridge in cleanup.active {
                    bridge.retireRemainingChildren()
                    bridge.closeImages()
                }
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

    private(set) var wasi: WASIBridgeToHost
    private var preparedImage: (wasi: WASIBridgeToHost, environment: [String])?
    private let directory: String
    private var environment: [String]
    private var children: Set<pid_t> = []
    private var registered: [pid_t: RegisteredWASIChild] = [:]
    private var pendingRegistered: RegisteredWASIChild?
    private var hostForkScope: UnsafeMutableRawPointer?
    private weak var threadCleanup: ThreadCleanup?
    private let maxBytes = 256 * 1024

    fileprivate init(wasi: WASIBridgeToHost, directory: String, environment: [String]) {
        self.wasi = wasi
        self.directory = directory
        self.environment = environment
    }

    static func make(directory: String, environment: [String], needsSpawnDirectory: Bool,
                     wasi: (WorkerDescriptorDefaults) throws -> WASIBridgeToHost) throws -> ProcessBridge {
        try withoutCancellation {
            let cleanup = try ThreadCleanup.current()
            return try withWorkerDescriptors { snapshot, defaults in
                let guest = try wasi(defaults)
                do {
                    try guest.installInheritedProcessDescriptors(snapshot)
                    try installWorkerWorkingDirectory(in: guest)
                    if needsSpawnDirectory && !guest.hasProcessWorkingDirectory {
                        let fd = open(directory, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                        defer { _ = close(fd) }
                        try guest.installProcessWorkingDirectory(fd)
                    }
                } catch {
                    try? guest.close()
                    throw error
                }
                let bridge = ProcessBridge(wasi: guest, directory: directory, environment: environment)
                cleanup.active.append(bridge)
                bridge.threadCleanup = cleanup
                return bridge
            }
        }
    }

    private static func installWorkerWorkingDirectory(in guest: WASIBridgeToHost) throws {
        typealias DuplicateDirectory = @convention(c) (UnsafeMutablePointer<CInt>) -> CInt
        let image = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        guard let symbol = dlsym(image, "herdr_worker_duplicate_process_cwd") else { return }
        let duplicate = unsafeBitCast(symbol, to: DuplicateDirectory.self)
        var directory: CInt = -1
        let error = duplicate(&directory)
        if error == ESRCH { return }  // Not an active typed worker root.
        guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        defer { _ = close(directory) }
        try guest.installProcessWorkingDirectory(directory)
    }

    private static func withWorkerDescriptors<Result>(
        _ body: ([WASIBridgeToHost.InheritedDescriptor], WorkerDescriptorDefaults) throws -> Result
    ) throws -> Result {
        typealias Take = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<Int>) -> CInt
        typealias TakeCapabilities = @convention(c) (UnsafeMutableRawPointer?, Int, UnsafeMutablePointer<Int>,
            UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<Int>) -> CInt
        let image = UnsafeMutableRawPointer(bitPattern: -2)  // RTLD_DEFAULT
        let capacity = 256
        // herdr_process_descriptor contains three Darwin C ints, in order: fd, slot, flags.
        var entries = [CInt](repeating: -1, count: capacity * 3)
        var count = 0
        var metadata: UnsafeMutableRawPointer?
        var size = 0
        let result = entries.withUnsafeMutableBytes { buffer -> CInt in
            if let symbol = dlsym(image, "herdr_worker_take_process_capabilities") {
                let take = unsafeBitCast(symbol, to: TakeCapabilities.self)
                return take(buffer.baseAddress, capacity, &count, &metadata, &size)
            }
            guard let symbol = dlsym(image, "herdr_worker_take_process_descriptors") else { return ESRCH }
            let take = unsafeBitCast(symbol, to: Take.self)
            return take(buffer.baseAddress, capacity, &count)
        }
        if result == ESRCH { return try body([], .legacy) } // Existing top-level invocations have no typed lane.
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO) }
        precondition(count <= capacity && count >= 0)
        defer {
            free(metadata)
            for index in 0..<count { _ = close(entries[index * 3]) }
        }
        guard (metadata == nil) == (size == 0), (0...256 * 1024).contains(size) else { throw POSIXError(.EINVAL) }
        var (directories, defaults) = try directoryMetadata(UnsafeRawBufferPointer(start: metadata, count: size))
        let snapshot = try (0..<count).map { index -> WASIBridgeToHost.InheritedDescriptor in
            let base = index * 3
            let flags = entries[base + 2]
            // The transfer bits are independent of the Darwin description and FD_CLOEXEC.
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

    private static func directoryMetadata(_ bytes: UnsafeRawBufferPointer) throws
        -> ([UInt32: WASIBridgeToHost.InheritedDescriptor.Kind], WorkerDescriptorDefaults) {
        var result: [UInt32: WASIBridgeToHost.InheritedDescriptor.Kind] = [:]
        var defaults: WorkerDescriptorDefaults = bytes.isEmpty ? .legacy : .stdioOnly
        var previous: Int32 = 2 // stdio cannot name a preopen
        var offset = 0
        while offset < bytes.count {
            // Wire: two C int32s, then optional NUL-terminated UTF-8. Records
            // after a label can be unaligned. Never reopen the guest name.
            guard bytes.count - offset >= 8 else { throw POSIXError(.EINVAL) }
            let slot = Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: Int32.self))
            let size = Int(Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 4, as: Int32.self)))
            if offset == 0, slot == -1, size == -1 || size == -2 {
                if size == -2 { defaults = .exact }
                offset += 8
                continue
            }
            guard slot > previous else { throw POSIXError(.EINVAL) }
            previous = slot
            offset += 8
            if size == -1 {
                result[UInt32(slot)] = .directory(preopen: nil)
                continue
            }
            guard size > 0, size <= bytes.count - offset, bytes[offset + size - 1] == 0 else { throw POSIXError(.EINVAL) }
            let utf8 = bytes[offset..<(offset + size - 1)]
            guard !utf8.contains(0), let label = String(bytes: utf8, encoding: .utf8) else { throw POSIXError(.EILSEQ) }
            result[UInt32(slot)] = .directory(preopen: label)
            offset += size
        }
        return (result, defaults)
    }

    func link(to imports: inout Imports, store: Store, prelude: ForkPrelude? = nil) {
        imports.define(module: "ashell_v1", name: "process_spawn_at",
                       Function(store: store, parameters: Array(repeating: .i32, count: 10), results: [.i32]) { caller, args in
            self.call(caller: caller) { memory in
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.spawnAt(memory: memory, values: args.map(\.i32))
            }
        })
        imports.define(module: "ashell_v1", name: "process_spawn",
                       Function(store: store, parameters: Array(repeating: .i32, count: 10), results: [.i32]) { caller, args in
            if prelude == nil && args[8].i32 & 4 != 0 {
                let values = self.call(caller: caller) { try self.prepareNativeExec(memory: $0, arguments: args.map(\.i32)) }
                if values[0].i32 == 0 { throw NativeExecReady(status: self.nativeExecStatus) }
                return values
            }
            let values = self.call(caller: caller) { try self.spawn(memory: $0, arguments: args.map(\.i32), prelude: prelude) }
            if let prelude {
                if prelude.admitted != nil { throw ForkAdmission() }
                if args[8].i32 & 4 != 0 { prelude.execError = Int32(bitPattern: values[0].i32) }
            }
            return values
        })
        imports.define(module: "ashell_v1", name: "process_wait",
                       Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) {
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.wait(memory: $0, child: Int32(bitPattern: args[0].i32), flags: args[1].i32, output: args[2].i32)
            }
        })
        imports.define(module: "ashell_v1", name: "process_kill",
                       Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { _ in
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.kill(child: Int32(bitPattern: args[0].i32), signal: Int32(bitPattern: args[1].i32))
            }
        })
        imports.define(module: "ashell_v1", name: "process_identity",
                       Function(store: store, parameters: [.i32], results: [.i32]) { caller, args in
            self.call(caller: caller) {
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.identity(memory: $0, output: args[0].i32)
            }
        })
        imports.define(module: "ashell_v1", name: "process_tty",
                       Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { memory in
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.terminal(memory: memory, args: args.map(\.i32))
            }
        })
        imports.define(module: "ashell_v1", name: "process_control",
                       Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { _, args in
            let value = prelude == nil ? self.control(arguments: args.map(\.i32)) : self.wasiError(ENOTSUP)
            return [.i32(UInt32(bitPattern: value))]
        })
        imports.define(module: "ashell_v1", name: "process_pipe",
                       Function(store: store, parameters: [.i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { memory in
                guard prelude == nil else { throw ABIError.unsupported }
                let output = args[0].i32
                guard output != 0 else { throw ABIError.fault }
                try self.check(memory, offset: output, length: 8)
                return try Self.withoutCancellation {
                    let pair = try self.wasi.createProcessPipe()
                    self.write(pair.read, to: memory, at: output)
                    self.write(pair.write, to: memory, at: output + 4)
                    return 0
                }
            }
        })
        imports.define(module: "ashell_v1", name: "process_fd_flags",
                       Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { _ in
                let slot = args[0].i32, value = Int32(bitPattern: args[1].i32)
                guard slot <= UInt32(Int32.max) else { throw WASIAbi.Errno.EBADF }
                if let prelude { return try prelude.descriptorFlags(slot, value: value) }
                return try Self.withoutCancellation {
                    try self.wasi.processDescriptorFlags(slot, value: value)
                }
            }
        })
        imports.define(module: "ashell_v1", name: "process_dup",
                       Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { _ in
                guard prelude == nil else { throw ABIError.unsupported }
                return try self.duplicate(args[0].i32, minimum: args[1].i32)
            }
        })
        imports.define(module: "ashell_v1", name: "process_dup2",
                       Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
            self.call(caller: caller) { _ in
                let source = args[0].i32, target = args[1].i32
                guard source <= UInt32(Int32.max), target <= UInt32(Int32.max) else { throw WASIAbi.Errno.EBADF }
                if let prelude {
                    try prelude.duplicate(source, to: target)
                    return 0
                }
                return try Self.withoutCancellation {
                    try self.wasi.duplicateProcessDescriptor(source, to: target)
                    return 0
                }
            }
        })
    }

    func changeDirectory(caller: borrowing Caller, slot: UInt32, data: UInt32, length: UInt32) -> [Value] {
        self.call(caller: caller) { try self.changeDirectory(memory: $0, slot: slot, data: data, length: length) }
    }

    func changeDirectory(memory: any ProcessGuestMemory, slot: UInt32, data: UInt32, length: UInt32) throws -> Int32 {
        let path = try string(memory, offset: data, length: Int(length))
        return try Self.withoutCancellation {
            try wasi.changeProcessDirectory(directory: slot, path: path)
            return 0
        }
    }

    func prepareExec(memory: any ProcessGuestMemory, arguments: [UInt32],
                     admit: ([UInt8], WASIBridgeToHost) throws -> Void) throws -> Int32 {
            guard self.preparedImage == nil, arguments[4] != 0 else { throw ABIError.invalid }
            let path = try self.string(memory, offset: arguments[1], length: Int(arguments[2]))
            let argv = try self.vector(memory, offset: arguments[3], count: Int(arguments[4]))
            let envp = try self.vector(memory, offset: arguments[5], count: Int(arguments[6]))
            try Self.withoutCancellation {
                let bytes = try self.wasi.withProcessExecutable(directory: arguments[0], path: path) { fd in
                    do { return try HeldWASIImage.readBytes(fd) }
                    catch { throw WASIAbi.Errno.ENOEXEC }
                }
                let next = try self.wasi.makeProcessExecBridge(args: argv, environmentEntries: envp)
                do { try admit(bytes, next) }
                catch {
                    try? next.close()
                    throw WASIAbi.Errno.ENOEXEC
                }
                self.preparedImage = (next, envp)
            }
            return 0 // The engine unwinds; success cannot return to the guest.
    }

    func commitExec() {
        Self.withoutCancellation {
            guard let preparedImage else { preconditionFailure("exec commit requires a prepared image") }
            _ = brokerControl(.signalPoll, target: 0, value: 0)
            let old = wasi
            wasi = preparedImage.wasi
            environment = preparedImage.environment
            self.preparedImage = nil
            try? old.close()
        }
    }

    func call(caller: borrowing Caller, _ body: (Memory) throws -> Int32) -> [Value] {
        guard let memory = caller.instance?.exports[memory: "memory"] else { return [.i32(UInt32(bitPattern: -21))] }
        return [.i32(UInt32(bitPattern: abiResult { try body(memory) }))]
    }

    func abiResult(_ body: () throws -> Int32) -> Int32 {
        do { return try body() }
        catch let error as ABIError { return -error.rawValue }
        catch let error as WASIAbi.Errno { return -Int32(error.rawValue) }
        catch let error as POSIXError { return wasiError(error.code.rawValue) }
        catch { return -29 }
    }

    private func check(_ memory: any ProcessGuestMemory, offset: UInt32, length: Int) throws {
        guard Int(offset) + length <= memory.byteCount else { throw ABIError.fault }
    }

    private func string(_ memory: any ProcessGuestMemory, offset: UInt32, length: Int) throws -> String {
        try check(memory, offset: offset, length: length)
        guard length <= maxBytes else { throw ABIError.tooBig }
        if length == 0 { return "" }
        return try memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: length) { bytes in
            guard !bytes.contains(0) else { throw ABIError.invalid }
            guard let value = String(bytes: bytes, encoding: .utf8) else { throw ABIError.encoding }
            return value
        }
    }

    private func vector(_ memory: any ProcessGuestMemory, offset: UInt32, count: Int) throws -> [String] {
        guard count <= 4096 else { throw ABIError.tooBig }
        try check(memory, offset: offset, length: count * 8)
        if count == 0 { return [] }
        let slices = memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: count * 8) { bytes in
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

    private func write(_ value: Int32, to memory: any ProcessGuestMemory, at output: UInt32) {
        withUnsafeBytes(of: value.littleEndian) { bytes in
            memory.withUnsafeMutableBufferPointer(offset: UInt(output), count: 4) { $0.copyMemory(from: bytes) }
        }
    }

    private func childDescriptors(memory: any ProcessGuestMemory, offset: UInt32, count: Int, prelude: ForkPrelude?) throws -> [UInt32] {
        guard count <= 4096 else { throw ABIError.tooBig }
        try check(memory, offset: offset, length: count * 12)
        var aliases = prelude?.aliases ?? [:]
        var closed = prelude?.closed ?? []
        if count > 0 {
            try memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: count * 12) { bytes in
                for index in 0..<count {
                    let action = index * 12
                    let operation = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: action, as: UInt32.self))
                    let source = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: action + 4, as: UInt32.self))
                    let target = UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: action + 8, as: UInt32.self))
                    guard source <= UInt32(Int32.max) else { throw WASIAbi.Errno.EBADF }
                    switch operation {
                    case 1: // dup2
                        guard target <= UInt32(Int32.max) else { throw WASIAbi.Errno.EBADF }
                        guard target < 3 else { throw ABIError.unsupported }
                        let original = aliases[source] ?? source
                        guard !closed.contains(source), wasi.containsProcessDescriptor(original) else {
                            throw WASIAbi.Errno.EBADF
                        }
                        aliases[target] = original
                        closed.remove(target)
                    case 2: // close
                        aliases.removeValue(forKey: source)
                        closed.insert(source)
                    default: throw ABIError.invalid
                    }
                }
            }
        }
        return try (0..<3).map { (target: UInt32) in
            guard !closed.contains(target) else { throw ABIError.unsupported }
            return aliases[target] ?? target
        }
    }

    func prepareNativeExec(memory: any ProcessGuestMemory, arguments: [UInt32]) throws -> Int32 {
        let flags = arguments[8]
        guard flags == 5, arguments[7] == 0 else { throw ABIError.unsupported }
        let image = try string(memory, offset: arguments[0], length: Int(arguments[1]))
        let argv = try vector(memory, offset: arguments[2], count: Int(arguments[3]))
        let env = try vector(memory, offset: arguments[4], count: Int(arguments[5]))
        guard !image.isEmpty, !image.contains("/"), !argv.isEmpty else { throw ABIError.invalid }
        typealias Prepare = @convention(c) (UnsafePointer<CChar>, RegisteredWASIChild.Vector, RegisteredWASIChild.Vector,
            UnsafeRawPointer?, Int, UnsafeRawPointer?, Int, CInt) -> CInt
        return try Self.withoutCancellation {
            try wasi.withProcessDescriptorSnapshot { descriptors, cwd in
                if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "herdr_worker_prepare_native_exec") {
                    let status = try RegisteredWASIChild.withEncoded(argv: argv, env: env, descriptors: descriptors) { args, env, records, metadata in
                        unsafeBitCast(symbol, to: Prepare.self)(image, args, env, records.baseAddress, descriptors.count,
                                                               metadata.baseAddress, metadata.count, cwd)
                    }
                    if status != ESRCH { return status == 0 ? 0 : wasiError(status) }
                    // An ordinary socket-pane command has no typed-image
                    // owner. The native runtime checks that this is a live
                    // nested worker command before starting a replacement.
                    typealias RunNested = @convention(c) (UnsafePointer<CChar>, RegisteredWASIChild.Vector,
                        RegisteredWASIChild.Vector, UnsafePointer<CInt>, CInt, UnsafeMutablePointer<CInt>) -> CInt
                    guard let run = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ios_run_nested_worker_exec_from_wasi")
                    else { return wasiError(status) }
                    let streams = try RegisteredWASIChild.nativeExecStreams(descriptors)
                    var exitStatus: CInt = 0
                    let error = try RegisteredWASIChild.withEncoded(argv: argv, env: env, descriptors: []) { args, env, _, _ in
                        unsafeBitCast(run, to: RunNested.self)(image, args, env, streams, cwd, &exitStatus)
                    }
                    if error != 0 { return wasiError(error) }
                    nativeExecStatus = UInt32(exitStatus)
                    return 0
                }
                guard let scope = openHostScope() else { throw ABIError.unsupported }
                let job = try RegisteredWASIChild.prepareNativeExec(scope: scope, image: image, cwd: cwd,
                    argv: argv, env: env, descriptors: descriptors)
                var pid: CInt = 0
                var error: CInt
                repeat {
                    error = job.commit(job.handle, &pid)
                    if error == EINPROGRESS { usleep(20_000) }
                } while error == EINPROGRESS
                if error != 0 { return wasiError(error) }
                var status: CInt = 0
                var result: CInt
                repeat {
                    result = job.reap(job.handle, &status)
                    if result == 0 { usleep(10_000) }
                } while result == 0
                nativeExecStatus = result == 1 ? UInt32(status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)) : 125
                return 0
            }
        }
    }

    func spawn(memory: any ProcessGuestMemory, arguments: [UInt32], prelude: ForkPrelude? = nil) throws -> Int32 {
        let flags = arguments[8]
        guard (prelude != nil) == (flags & 4 != 0) else { throw ABIError.unsupported }
        guard flags & ~7 == 0, arguments[3] != 0, flags & 2 == 0 || arguments[5] == 0 else { throw ABIError.invalid }
        let output = arguments[9]
        guard output != 0 else { throw ABIError.fault }
        try check(memory, offset: output, length: 4)
        let path = try string(memory, offset: arguments[0], length: Int(arguments[1]))
        let argv = try vector(memory, offset: arguments[2], count: Int(arguments[3]))
        let env = flags & 2 == 0 ? try vector(memory, offset: arguments[4], count: Int(arguments[5]))
            : environment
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
        return try Self.withoutCancellation {
            let guestFDs = try childDescriptors(memory: memory, offset: arguments[6], count: Int(arguments[7]), prelude: prelude)
            var hostFDs: [CInt] = []
            defer { hostFDs.forEach { _ = close($0) } }
            for (target, descriptor) in guestFDs.enumerated() {
                let fd = try wasi.duplicateProcessHostDescriptor(descriptor, writing: target != 0)
                hostFDs.append(fd)
                let error = ios_posix_spawn_file_actions_adddup2(&actions, fd, CInt(target))
                guard error == 0 else { return wasiError(error) }
            }
            var child: pid_t = 0
            let error = (args + [nil]).withUnsafeBufferPointer { args in
                (variables + [nil]).withUnsafeBufferPointer { variables in
                    ios_posix_spawn(&child, path, &actions, nil, args.baseAddress, variables.baseAddress)
                }
            }
            if error != 0 { return wasiError(error) }
            children.insert(child)
            if let prelude { prelude.admitted = child }
            else { write(child, to: memory, at: output) }
            return 0
        }
    }

    func spawnAt(memory: any ProcessGuestMemory, values: [UInt32], imageName: String = "wasmkit") throws -> Int32 {
        let output = values[9]
        guard output != 0 else { throw ABIError.fault }
        try check(memory, offset: output, length: 4)
        let path = try string(memory, offset: values[1], length: Int(values[2]))
        let argv = try vector(memory, offset: values[3], count: Int(values[4]))
        let env = try vector(memory, offset: values[5], count: Int(values[6]))
        guard !argv.isEmpty, env.allSatisfy({ !$0.hasPrefix("=") && $0.contains("=") }) else { throw ABIError.invalid }
        let count = Int(values[8])
        guard count <= 259 else { throw ABIError.tooBig }
        try check(memory, offset: values[7], length: count * 12)
        var actions: [(UInt32, UInt32, UInt32)] = count == 0 ? [] :
            memory.withUnsafeMutableBufferPointer(offset: UInt(values[7]), count: count * 12) { bytes in
                (0..<count).map { index in
                    let base = index * 12
                    return (0..<3).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: base + $0 * 4, as: UInt32.self)) }
                }.map { ($0[0], $0[1], $0[2]) }
            }
        var setup: [UInt32]?
        if actions.last?.0 == 5 {
            guard actions.count >= 3 else { throw ABIError.invalid }
            let trailer = Array(actions.suffix(3))
            guard trailer.map(\.0) == [3, 4, 5] else { throw ABIError.invalid }
            // herdr_wasi_spawn_setup uses two i32 words followed by two u64s.
            setup = trailer.flatMap { [$0.1, $0.2] }
            actions.removeLast(3)
        }
        guard actions.count <= 256 else { throw ABIError.tooBig }
        try Self.withoutCancellation {
            pendingRegistered = try wasi.withProcessExecutable(directory: values[0], path: path) { image in
                if imageName == "wasmkit" {
                    do { try ForkRun.checkHeldImage(HeldWASIImage.readModule(image), processes: self) }
                    catch { throw WASIAbi.Errno.ENOEXEC }
                }
                // The destination JSC validates its image. Do not use JavaScriptCore
                // while the calling JSC's typed-array pointer is borrowed.
                return try wasi.withProcessDescriptorSnapshot { receipts, cwd in
                    var live = Dictionary(uniqueKeysWithValues: receipts.map { ($0.slot, $0) })
                    for (operation, source, target) in actions {
                        switch operation {
                        case 1:
                            guard target < UInt32(Int32.max), let entry = live[source] else { throw WASIAbi.Errno.EBADF }
                            var kind = entry.kind
                            if target != source, case .directory = kind { kind = .directory(preopen: nil) }
                            live[target] = .init(descriptor: entry.descriptor, slot: target, closeOnExec: false,
                                                 kind: kind, guestAccess: entry.guestAccess)
                        case 2:
                            guard live.removeValue(forKey: source) != nil else { throw WASIAbi.Errno.EBADF }
                        default: throw ABIError.invalid
                        }
                    }
                    let entries = live.values.filter { !$0.closeOnExec }.sorted { $0.slot < $1.slot }
                    return try RegisteredWASIChild.prepare(image: imageName, executable: image, cwd: cwd,
                                                           argv: argv, env: env, descriptors: entries, setup: setup)
                }
            }
        }
        // A transport failure is not a failed launch. Hold the original job
        // across receipt retries, including through cancellation cleanup.
        while true {
            let result = Self.withoutCancellation {
                guard let job = pendingRegistered else { return wasiError(ECHILD) }
                var pid: pid_t = 0
                let error = job.commit(job.handle, &pid)
                if error == EINPROGRESS { return error }
                pendingRegistered = nil
                guard error == 0, pid > 0 else { return wasiError(error == 0 ? EIO : error) }
                registered[pid] = job
                children.insert(pid)
                write(pid, to: memory, at: output)
                return 0
            }
            if result != EINPROGRESS { return result }
            usleep(20_000)
        }
    }

    func wait(memory: any ProcessGuestMemory, child: pid_t, flags: UInt32, output: UInt32) throws -> Int32 {
        let peek = flags == 2
        guard peek || flags & ~13 == 0 else { throw ABIError.invalid }
        if !peek {
            guard output != 0 else { throw ABIError.fault }
            try check(memory, offset: output, length: 4)
        }
        repeat {
            let candidates: Set<pid_t>
            if child > 0 {
                candidates = children.contains(child) ? [child] : []
            } else if child == -1 {
                candidates = children
            } else {
                guard child != .min else { throw ABIError.invalid }
                let group = child == 0 ? brokerControl(.getGroup, target: 0, value: 0) : -child
                if group < 0 { return wasiError(-group) }
                candidates = Set(registered.keys.filter { brokerControl(.getGroup, target: $0, value: 0) == group })
            }
            if candidates.isEmpty { return wasiError(ECHILD) }
            for candidate in candidates {
                let (result, status, error) = Self.withoutCancellation { () -> (Int32, Int32, Int32) in
                    var status: Int32 = 0
                    if let job = registered[candidate] {
                        let jobFlags = flags & 12
                        if jobFlags != 0 {
                            let event = brokerControl(.waitJobEvent, target: candidate, value: Int32(jobFlags))
                            if event > 0 { return (candidate, event, 0) }
                            if event < 0 { return (event, 0, -event) }
                        }
                        let receipt = peek ? job.peek(job.handle) : job.reap(job.handle, &status)
                        let error = receipt < 0 ? -receipt : 0
                        if (!peek && receipt > 0) || error == ECHILD || error == ESRCH {
                            registered.removeValue(forKey: candidate)
                            children.remove(candidate)
                        }
                        return (receipt > 0 ? candidate : receipt, status, error)
                    }
                    if flags & 12 != 0 { return (-ENOTSUP, 0, ENOTSUP) }
                    let result = peek ? ios_peek_worker(candidate) : ios_wait4(candidate, &status, WNOHANG, nil, nil)
                    let error = result < 0 ? errno : 0
                    if (!peek && result > 0) || error == ECHILD || error == ESRCH { children.remove(candidate) }
                    return (result, status, error)
                }
                if result < 0 {
                    if child <= 0 && (error == ECHILD || error == ESRCH) { continue }
                    return wasiError(error)
                }
                if result == 0 { continue }
                if !peek { write(status, to: memory, at: output) }
                return result
            }
            if children.isEmpty { return wasiError(ECHILD) }
            if peek || flags & 1 != 0 { return 0 }
            usleep(20_000)
        } while true
    }

    func kill(child: pid_t, signal: Int32) throws -> Int32 {
        guard (0..<65).contains(signal) else { throw ABIError.invalid }
        if child <= 0 || !children.contains(child) || registered[child] != nil {
            let hostSignal: Int32
            switch signal {
            case 0, 1, 2, 3, 9, 15: hostSignal = signal
            case 18: hostSignal = SIGCONT
            case 19: hostSignal = SIGSTOP
            case 20: hostSignal = SIGTSTP
            default: throw ABIError.unsupported
            }
            let result = brokerControl(.signal, target: child, value: hostSignal)
            return result < 0 ? wasiError(-result) : result
        }
        // The allowed wasi-libc signals use the same numbers on Darwin.
        switch signal {
        case 0, 1, 2, 3, 9, 15:
            let error = ios_kill_worker(child, signal)
            if error == ESRCH { children.remove(child) }
            return error == 0 ? 0 : wasiError(error)
        default:
            throw ABIError.unsupported
        }
    }


    private static func withoutCancellation<T>(_ body: () throws -> T) rethrows -> T {
        var previous: Int32 = 0
        pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &previous)
        defer { pthread_setcancelstate(previous, nil) }
        return try body()
    }

    func finish() {
        Self.withoutCancellation {
            retireRemainingChildren()
            closeImages()
            threadCleanup?.active.removeAll { $0 === self }
            threadCleanup = nil
        }
    }

    private func closeImages() {
        try? preparedImage?.wasi.close()
        preparedImage = nil
        try? wasi.close()
    }

    private func retireRemainingChildren() {
        let remaining = children.subtracting(registered.keys)
        children.removeAll()
        registered.removeAll()
        pendingRegistered = nil
        if let scope = hostForkScope {
            hostForkScope = nil
            typealias ScopeAction = @convention(c) (UnsafeMutableRawPointer) -> Void
            for name in ["herdr_host_retire_registered_scope", "herdr_host_release_registered_scope"] {
                if let action = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) {
                    unsafeBitCast(action, to: ScopeAction.self)(scope)
                }
            }
        }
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

    private func openHostScope() -> UnsafeMutableRawPointer? {
        if hostForkScope == nil {
            typealias Scope = @convention(c) () -> UnsafeMutableRawPointer?
            let global = UnsafeMutableRawPointer(bitPattern: -2)
            if let create = dlsym(global, "herdr_host_registered_scope") {
                hostForkScope = unsafeBitCast(create, to: Scope.self)()
                if let scope = hostForkScope, let input = thread_stdin,
                   fileno(input) == ios_getstdin(), ios_isatty(STDIN_FILENO) != 0,
                   let attach = dlsym(global, "herdr_host_attach_terminal") {
                    typealias Attach = @convention(c) (UnsafeMutableRawPointer, Int32, Int32, Int32, Int32) -> Int32
                    let output = ios_isatty(STDOUT_FILENO) != 0 ? (thread_stdout.map { fileno($0) } ?? -1) : -1
                    let error = ios_isatty(STDERR_FILENO) != 0 ? (thread_stderr.map { fileno($0) } ?? -1) : -1
                    _ = unsafeBitCast(attach, to: Attach.self)(scope, fileno(input), output, error, ios_gettty())
                }
            }
        }
        return hostForkScope
    }

    private func brokerControl(_ operation: ProcessControl, target: pid_t, value: Int32) -> Int32 {
        Self.withoutCancellation {
            let global = UnsafeMutableRawPointer(bitPattern: -2)
            if let call = dlsym(global, "herdr_worker_process_control") {
                typealias Worker = @convention(c) (Int32, pid_t, Int32) -> Int32
                let result = unsafeBitCast(call, to: Worker.self)(operation.rawValue, target, value)
                // A socket pane has the first-hop broker but not the typed
                // endpoint. Use the same read-only identity as its native image.
                if operation == .getPID, result == -ENOTSUP,
                   let legacy = dlsym(global, "ashell_worker_native_process_control") {
                    return unsafeBitCast(legacy, to: Worker.self)(operation.rawValue, target, value)
                }
                return result
            }
            guard operation != .signalPoll, let call = dlsym(global, "herdr_host_process_control"),
                  let scope = openHostScope() else { return -ENOTSUP }
            typealias Host = @convention(c) (UnsafeMutableRawPointer, Int32, pid_t, Int32) -> Int32
            return unsafeBitCast(call, to: Host.self)(scope, operation.rawValue, target, value)
        }
    }

    // Direct-buffer engines share descriptor and broker operations. Fork and
    // image replacement are handled by each engine's continuation loop.
    func invokeDirect(_ name: String, memory: any ProcessGuestMemory, args: [UInt32],
                      spawnEngine: String) throws -> Int32 {
        guard Self.processArity[name] == args.count else { throw ABIError.unsupported }
        switch name {
        case "process_has_cwd": return wasi.hasProcessWorkingDirectory ? 1 : 0
        case "process_identity": return try identity(memory: memory, output: args[0])
        case "process_control": return control(arguments: args)
        case "process_tty": return try terminal(memory: memory, args: args)
        case "process_kill": return try kill(child: Int32(bitPattern: args[0]), signal: Int32(bitPattern: args[1]))
        case "process_wait": return try wait(memory: memory, child: Int32(bitPattern: args[0]), flags: args[1], output: args[2])
        case "process_dup": return try duplicate(args[0], minimum: args[1])
        case "process_dup2":
            guard args[0] <= UInt32(Int32.max), args[1] <= UInt32(Int32.max) else { throw WASIAbi.Errno.EBADF }
            try wasi.duplicateProcessDescriptor(args[0], to: args[1])
            return 0
        case "process_fd_flags": return try wasi.processDescriptorFlags(args[0], value: Int32(bitPattern: args[1]))
        case "process_chdir_at": return try changeDirectory(memory: memory, slot: args[0], data: args[1], length: args[2])
        case "process_pipe":
            let output = args[0]
            guard output != 0 else { throw ABIError.fault }
            try check(memory, offset: output, length: 8)
            let pair = try wasi.createProcessPipe()
            write(pair.read, to: memory, at: output)
            write(pair.write, to: memory, at: output + 4)
            return 0
        case "process_spawn_at": return try spawnAt(memory: memory, values: args, imageName: spawnEngine)
        case "process_spawn" where args[8] & 4 == 0:
            return try spawn(memory: memory, arguments: args)
        default: throw ABIError.unsupported
        }
    }

    func duplicate(_ source: UInt32, minimum: UInt32) throws -> Int32 {
        guard source <= UInt32(Int32.max), wasi.containsProcessDescriptor(source) else { throw WASIAbi.Errno.EBADF }
        let limit = WASIBridgeToHost.processWorkingDirectorySlot
        guard minimum < limit else { throw WASIAbi.Errno.EINVAL }
        return try Self.withoutCancellation {
            // This guest runs synchronously; no guest operation can claim the
            // selected slot before duplicateProcessDescriptor installs it.
            for target in minimum..<limit where !wasi.containsProcessDescriptor(target) {
                try wasi.duplicateProcessDescriptor(source, to: target)
                return Int32(target)
            }
            throw WASIAbi.Errno.EMFILE
        }
    }

    func identity(memory: any ProcessGuestMemory, output: UInt32) throws -> Int32 {
        guard output != 0 else { throw ABIError.fault }
        try check(memory, offset: output, length: 16)
        for (i, value) in [getuid(), geteuid(), getgid(), getegid()].enumerated() {
            write(Int32(bitPattern: value), to: memory, at: output + UInt32(i * 4))
        }
        return 0
    }

    private func terminal(memory: any ProcessGuestMemory, args: [UInt32]) throws -> Int32 {
        let operation = args[0], slot = args[1], value = Int32(bitPattern: args[2]), pointer = args[3]
        guard operation <= 3 else { throw ABIError.invalid }
        guard slot <= UInt32(Int32.max), wasi.containsProcessDescriptor(slot) else { throw WASIAbi.Errno.EBADF }
        if operation < 2 {
            guard pointer != 0 else { throw ABIError.fault }
            try check(memory, offset: pointer, length: 44)
        }
        typealias TTY = @convention(c) (CInt, CInt, Int32, UnsafeMutableRawPointer?, UnsafeMutablePointer<UInt32>?) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "herdr_terminal_attributes") else {
            throw ABIError.unsupported
        }
        let tty = unsafeBitCast(symbol, to: TTY.self)
        return try Self.withoutCancellation {
            let fd: CInt
            do {
                do { fd = try wasi.duplicateProcessHostDescriptor(slot, writing: false) }
                catch WASIAbi.Errno.EBADF { fd = try wasi.duplicateProcessHostDescriptor(slot, writing: true) }
            } catch WASIAbi.Errno.ENOTSUP { return wasiError(ENOTTY) }
            defer { close(fd) }
            let global = UnsafeMutableRawPointer(bitPattern: -2)
            let stream: (UnsafeMutableRawPointer?) -> Int32
            if let symbol = dlsym(global, "herdr_worker_stream_terminal") {
                typealias WorkerTTY = @convention(c) (CInt, CInt, Int32, UnsafeMutableRawPointer?) -> Int32
                let worker = unsafeBitCast(symbol, to: WorkerTTY.self)
                stream = { worker(fd, CInt(operation), value, $0) }
            } else if let scope = openHostScope(), let symbol = dlsym(global, "herdr_host_stream_terminal") {
                typealias HostTTY = @convention(c) (UnsafeMutableRawPointer, CInt, CInt, Int32, UnsafeMutableRawPointer?) -> Int32
                let host = unsafeBitCast(symbol, to: HostTTY.self)
                stream = { host(scope, fd, CInt(operation), value, $0) }
            } else {
                stream = { _ in -ENOTTY }
            }
            let streamResult = try operation < 2
                ? memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 44) { stream($0.baseAddress) }
                : stream(nil)
            if streamResult != -ENOTTY { return streamResult < 0 ? wasiError(-streamResult) : streamResult }
            if operation < 2 {
                let result = try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 44) {
                    tty(fd, CInt(operation), value, $0.baseAddress, nil)
                }
                return result == 0 ? 0 : wasiError(-result)
            }
            var device: UInt32 = 0
            let validation = tty(fd, CInt(operation), value, nil, &device)
            guard validation == 0 else { return wasiError(-validation) }
            let result = brokerControl(operation == 2 ? .getForegroundGroup : .setForegroundGroup,
                                       target: Int32(bitPattern: device), value: value)
            return result < 0 ? wasiError(-result) : result
        }
    }

    func control(arguments: [UInt32]) -> Int32 {
        guard let operation = ProcessControl(rawValue: Int32(bitPattern: arguments[0])), operation != .signal,
              operation != .getForegroundGroup, operation != .setForegroundGroup else { return wasiError(EINVAL) }
        let result = brokerControl(operation, target: Int32(bitPattern: arguments[1]), value: Int32(bitPattern: arguments[2]))
        return result < 0 ? wasiError(-result) : result
    }

    func forkFromHost(image: [UInt8], checkpoint: [UInt8], argv: [String], engine: String = "wasmkit") -> Int32 {
        do {
            return try Self.withoutCancellation {
                guard let scope = openHostScope() else { throw POSIXError(.ENOTSUP) }
                return try Self.withTemporaryBytes(image) { executable in
                    try Self.withTemporaryBytes(checkpoint) { snapshot in
                        try wasi.withProcessDescriptorSnapshot { entries, cwd in
                            let child = try RegisteredWASIChild.prepare(image: engine, executable: executable, cwd: cwd,
                                argv: argv, env: environment, descriptors: entries, fork: (scope, snapshot))
                            var pid: pid_t = 0
                            let error = child.commit(child.handle, &pid)
                            guard error == 0, pid > 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
                            registered[pid] = child
                            children.insert(pid)
                            return pid
                        }
                    }
                }
            }
        } catch let error as POSIXError { return wasiError(error.code.rawValue) }
        catch let error as WASIAbi.Errno { return -Int32(error.rawValue) }
        catch { return wasiError(EIO) }
    }

    private static func withTemporaryBytes<Result>(_ bytes: [UInt8], _ body: (CInt) throws -> Result) throws -> Result {
        var path = Array((NSTemporaryDirectory() + "/ashell-fork.XXXXXXXX").utf8CString)
        let fd = mkstemp(&path)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = close(fd) }
        guard unlink(&path) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = pwrite(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                offset += count
            }
        }
        return try body(fd)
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
        case ENOTTY: return -59
        case EFAULT: return -21
        case EPERM: return -63
        case EPIPE: return -64
        case ESRCH: return -71
        case ETIMEDOUT: return -73
        default: return -29
        }
    }
}

private final class ForkRun {
    private enum InvalidContinuation: Error { case rewind, unwind, bounds }
    private static let unsupported: Int32 = -58
    private static let maxMemory = 32 * 1024 * 1024
    private struct Capture {
        let data: UInt32
        let length: UInt32
        let stack: Value
    }

    struct IndexedSource {
        let bytes: [UInt8]
        let arguments: [String]
    }

    private struct PreparedImage {
        let module: Module
        let store: Store
        let instance: Instance
        let run: ForkRun
    }

    private var capture: Capture?
    private var result: Int32?
    private var prepared: PreparedImage?
    private var entered = false
    private let prelude: ForkPrelude?
    private let indexedSource: IndexedSource?

    init(prelude: ForkPrelude? = nil, indexedSource: IndexedSource? = nil) {
        self.prelude = prelude
        self.indexedSource = indexedSource
    }

    private func fork(_ caller: borrowing Caller, data: UInt32, length: UInt32) throws -> Int32 {
        guard let instance = caller.instance else { return Self.unsupported }
        let exports = instance.exports
        if let result, let capture {
            guard capture.data == data, capture.length == length,
                  try exports[function: "asyncify_get_state"]?().first == .i32(2),
                  let stop = exports[function: "asyncify_stop_rewind"] else { throw InvalidContinuation.rewind }
            try stop()
            self.result = nil
            self.capture = nil
            return result
        }
        guard prelude == nil, capture == nil, let memory = exports[memory: "memory"], !memory.type.shared,
              let stack = exports[global: "__stack_pointer"],
              let start = exports[function: "asyncify_start_unwind"],
              let state = exports[function: "asyncify_get_state"],
              exports[function: "asyncify_stop_unwind"] != nil,
              exports[function: "asyncify_start_rewind"] != nil,
              exports[function: "asyncify_stop_rewind"] != nil else { return Self.unsupported }
        guard memory.byteCount <= Self.maxMemory else { return -48 }
        guard data != 0, data % 4 == 0, length >= 8, Int(data) + Int(length) <= memory.byteCount,
              try state().first == .i32(0) else { return -28 }
        memory.withUnsafeMutableBufferPointer(offset: UInt(data), count: 8) { bytes in
            bytes.storeBytes(of: (data + 8).littleEndian, as: UInt32.self)
            bytes.storeBytes(of: (data + length).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        capture = Capture(data: data, length: length, stack: stack.value)
        try start([.i32(data)])
        return 0 // Not observed by instrumented code while unwinding.
    }

    private func instantiate(_ module: Module, store: Store, processes: ProcessBridge, tty: TTYBridge,
                             replacementWASI: WASIBridgeToHost? = nil, heldImage: Bool = false,
                             continuation: IndexedWASIFork? = nil) throws -> Instance {
        var imports = Imports()
        if let prelude {
            // Only read-only WASI helpers and private fd_close are exposed in
            // the child prologue. Owned descriptors remain on the parent bridge.
            processes.wasi.link(to: &imports, store: store, capabilities: [.environment, .clocks, .process], stubUnlinked: true)
            imports.define(module: "wasi_snapshot_preview1", name: "fd_close",
                           Function(store: store, parameters: [.i32], results: [.i32]) { _, values in
                [.i32(prelude.close(values[0].i32))]
            })
        } else {
            (replacementWASI ?? processes.wasi).link(to: &imports, store: store)
        }
        tty.link(to: &imports, store: store, available: prelude == nil)
        processes.link(to: &imports, store: store, prelude: prelude)
        imports.define(module: "ashell_v1", name: "process_fork",
                       Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
            [.i32(UInt32(bitPattern: try self.fork(caller, data: args[0].i32, length: args[1].i32)))]
        })
        imports.define(module: "ashell_v1", name: "process_has_cwd",
                       Function(store: store, parameters: [], results: [.i32]) { _, _ in
            guard self.entered, self.prelude == nil else { return [.i32(UInt32(bitPattern: -58))] }
            return [.i32(processes.wasi.hasProcessWorkingDirectory ? 1 : 0)]
        })
        imports.define(module: "ashell_v1", name: "process_chdir_at",
                       Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { caller, args in
            guard self.entered, self.prelude == nil else { return [.i32(UInt32(bitPattern: -58))] }
            return processes.changeDirectory(caller: caller, slot: args[0].i32, data: args[1].i32, length: args[2].i32)
        })
        let engine = store.engine
        imports.define(module: "ashell_v1", name: "process_exec_at",
                       Function(store: store, parameters: Array(repeating: .i32, count: 7), results: [.i32]) { caller, args in
            guard self.entered, self.prelude == nil else { return [.i32(UInt32(bitPattern: -58))] }
            let outcome = processes.call(caller: caller) { memory in
                try processes.prepareExec(memory: memory, arguments: args.map(\.i32)) { bytes, wasi in
                    let module = try parseWasm(bytes: bytes)
                    let next = ForkRun()
                    let nextStore = Store(engine: engine)
                    let instance = try next.instantiate(module, store: nextStore, processes: processes, tty: tty, replacementWASI: wasi)
                    self.prepared = PreparedImage(module: module, store: nextStore, instance: instance, run: next)
                }
            }
            if self.prepared != nil { throw ExecReady() }
            return outcome
        })
        if let continuation {
            return try module.restoreIndexedForkStore(continuation.snapshot, imageSHA256: continuation.digest,
                                                      store: store, imports: imports)
        }
        if replacementWASI != nil || heldImage {
            return try module.prepareWASICommand(store: store, imports: imports)
        }
        return try module.instantiate(store: store, imports: imports)
    }

    private func rewind(_ instance: Instance, saved: Capture, result: Int32, wasi: WASIBridgeToHost) throws -> UInt32 {
        guard let stack = instance.exports[global: "__stack_pointer"],
              let start = instance.exports[function: "asyncify_start_rewind"] else { throw InvalidContinuation.rewind }
        capture = saved
        self.result = result
        try stack.assign(saved.stack)
        try start([.i32(saved.data)])
        return try wasi.start(instance)
    }

    static func checkHeldImage(_ module: Module, processes: ProcessBridge) throws {
        let guest = try WASIBridgeToHost(args: [], environmentEntries: [], fileSystemOptions: .hostForCommandThread())
        defer { try? guest.close() }
        let run = ForkRun()
        _ = try run.instantiate(module, store: Store(engine: Engine()), processes: processes, tty: TTYBridge(),
                                replacementWASI: guest)
    }

    private static func initialImage(_ module: Module, processes: ProcessBridge, tty: TTYBridge,
                                     heldImage: Bool, indexedSource: IndexedSource?) throws -> PreparedImage {
        let run = ForkRun(indexedSource: indexedSource)
        let store = Store(engine: Engine())
        return PreparedImage(module: module, store: store,
                             instance: try run.instantiate(module, store: store, processes: processes, tty: tty,
                                                           heldImage: heldImage), run: run)
    }

    static func validateIndexed(_ indexed: IndexedWASIFork) throws {
        let wasi = try WASIBridgeToHost(args: [], environmentEntries: [], fileSystemOptions: .hostForCommandThread())
        try wasi.runAndClose { wasi in
            let processes = ProcessBridge(wasi: wasi, directory: "", environment: [])
            let instance = try ForkRun().instantiate(indexed.module, store: Store(engine: Engine()), processes: processes,
                                                     tty: TTYBridge(), continuation: indexed)
            for (name, parameters, results): (String, [ValueType], [ValueType]) in [
                ("_start", [], []), ("asyncify_get_state", [], [.i32]),
                ("asyncify_start_unwind", [.i32], []), ("asyncify_stop_unwind", [], []),
                ("asyncify_start_rewind", [.i32], []), ("asyncify_stop_rewind", [], []),
            ] {
                guard let type = instance.exports[function: name]?.type,
                      type.parameters == parameters, type.results == results else { throw InvalidContinuation.rewind }
            }
            guard let stack = instance.exports[global: "__stack_pointer"] else { throw InvalidContinuation.rewind }
            try stack.assign(.i32(indexed.stack))
        }
    }

    static func execute(_ module: Module, processes: ProcessBridge, tty: TTYBridge, heldImage: Bool = false,
                        continuation: IndexedWASIFork? = nil, indexedSource: IndexedSource? = nil) throws -> UInt32 {
        var image: PreparedImage
        if let continuation {
            let run = ForkRun()
            let store = Store(engine: Engine())
            image = PreparedImage(module: module, store: store,
                instance: try run.instantiate(module, store: store, processes: processes, tty: tty, continuation: continuation), run: run)
        } else {
            image = try initialImage(module, processes: processes, tty: tty, heldImage: heldImage, indexedSource: indexedSource)
        }
        var pending = continuation
        while true {
            let restore = pending
            pending = nil
            do { return try image.run.enter(image, processes: processes, tty: tty, continuation: restore) }
            catch let exec as NativeExecReady { return exec.status }
            catch is ExecReady {
                guard let next = image.run.prepared else { throw ExecReady() }
                image.run.prepared = nil
                // One executor and ProcessBridge continue owning this worker's
                // logical process and children. Only the guest image is swapped.
                processes.commitExec()
                image = next
            }
        }
    }

    private func enter(_ image: PreparedImage, processes: ProcessBridge, tty: TTYBridge,
                       continuation: IndexedWASIFork?) throws -> UInt32 {
        let parent = image.instance
        entered = true
        defer { entered = false }
        var status: UInt32
        if let continuation {
            let saved = Capture(data: continuation.data, length: continuation.length, stack: .i32(continuation.stack))
            status = try rewind(parent, saved: saved, result: 0, wasi: processes.wasi)
            guard result == nil else { throw InvalidContinuation.rewind }
        } else {
            status = try processes.wasi.start(parent)
        }
        while let saved = capture {
            let exports = parent.exports
            guard let memory = exports[memory: "memory"],
                  try exports[function: "asyncify_get_state"]?().first == .i32(1),
                  let stop = exports[function: "asyncify_stop_unwind"] else { throw InvalidContinuation.unwind }
            try stop()
            let valid = memory.withUnsafeBufferPointer(offset: UInt(saved.data), count: 8) { data in
                let cursor = UInt32(littleEndian: data.loadUnaligned(as: UInt32.self))
                let limit = UInt32(littleEndian: data.loadUnaligned(fromByteOffset: 4, as: UInt32.self))
                return cursor >= saved.data + 8 && cursor <= limit && limit == saved.data + saved.length
            }
            guard valid else { throw InvalidContinuation.bounds }
            // Validate the allocation bound again after executing the guest's unwind exports.
            let result: Int32
            if memory.byteCount > Self.maxMemory {
                result = -48
            } else if let indexedSource {
                result = cloneIndexed(parent, saved: saved, source: indexedSource, processes: processes)
            } else {
                result = executeChild(image.module, store: image.store, processes: processes, tty: tty, saved: saved, memory: memory)
            }
            status = try rewind(parent, saved: saved, result: result, wasi: processes.wasi)
        }
        return status
    }

    private func cloneIndexed(_ instance: Instance, saved: Capture, source: IndexedSource, processes: ProcessBridge) -> Int32 {
        let digest = Array(SHA256.hash(data: Data(source.bytes)))
        do {
            let snapshot = try instance.captureIndexedForkStore(imageSHA256: digest)
            try snapshot.validateAsyncifyRewind(data: saved.data, length: saved.length, stackPointer: saved.stack.i32)
            var checkpoint = Array("ASW1".utf8)
            for word in [saved.data, saved.length, saved.stack.i32] {
                var bits = word.littleEndian
                withUnsafeBytes(of: &bits) { checkpoint.append(contentsOf: $0) }
            }
            checkpoint += snapshot.encode()
            return processes.forkFromHost(image: source.bytes, checkpoint: checkpoint, argv: source.arguments)
        } catch { return Self.unsupported }
    }

    private func executeChild(_ module: Module, store: Store, processes: ProcessBridge, tty: TTYBridge,
                              saved: Capture, memory: Memory) -> Int32 {
        let prelude = ForkPrelude(wasi: processes.wasi)
        let run = ForkRun(prelude: prelude)
        do {
            let child = try run.instantiate(module, store: Store(engine: store.engine), processes: processes, tty: tty)
            guard let target = child.exports[memory: "memory"] else { return Self.unsupported }
            if target.byteCount < memory.byteCount {
                let pages = UInt32((memory.byteCount - target.byteCount) / 65536)
                try child.exports[function: "ashell_fork_grow"]?([.i32(pages)])
            }
            guard target.byteCount == memory.byteCount else { return -48 }
            target.withUnsafeMutableBufferPointer(offset: 0, count: target.byteCount) { destination in
                memory.withUnsafeBufferPointer(offset: 0, count: memory.byteCount) { source in
                    destination.copyMemory(from: source)
                }
            }
            _ = try run.rewind(child, saved: saved, result: 0, wasi: processes.wasi)
        } catch {
            // The throw stops the prelude; worker ownership does not depend on the engine's error type.
        }
        return prelude.admitted ?? prelude.execError
    }
}

// The executor pins decoded state at prepare time. Neither file is read at
// commit or rewind, so post-prepare file changes cannot substitute an image.
private final class IndexedWASIFork {
    enum Engine: String { case wasmKit = "ASW1", javaScriptCore = "ASJ1", aot = "ASA1" }

    let engine: Engine
    let bytes: [UInt8]
    let module: Module
    let digest: [UInt8]
    let snapshot: ForkStoreSnapshot
    let data: UInt32
    let length: UInt32
    let stack: UInt32

    init(image: CInt, continuation: CInt, engine: Engine) throws {
        self.engine = engine
        bytes = try HeldWASIImage.readBytes(image)
        digest = Array(SHA256.hash(data: Data(bytes)))
        module = try parseWasm(bytes: bytes)
        // An engine tag and three rewind words precede the shared ASFK store.
        let envelope = try HeldWASIImage.readBytes(continuation, limit: 16 + ForkStoreSnapshot.maximumWireSize)
        guard envelope.count >= 16, envelope.prefix(4).elementsEqual(engine.rawValue.utf8) else { throw POSIXError(.ENOEXEC) }
        func frame(_ offset: Int) -> UInt32 {
            envelope.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        data = frame(4)
        length = frame(8)
        stack = frame(12)
        snapshot = try ForkStoreSnapshot.decode(Array(envelope.dropFirst(16)), imageSHA256: digest)
        try snapshot.validateAsyncifyRewind(data: data, length: length, stackPointer: stack)
    }

    static func take(engine: Engine) throws -> (IndexedWASIFork, [String])? {
        typealias Env = UnsafePointer<UnsafePointer<CChar>?>
        typealias Take = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<Env?>) -> CInt
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "herdr_worker_take_indexed_fork") else { return nil }
        var state: UnsafeMutableRawPointer?
        var env: Env?
        let error = unsafeBitCast(symbol, to: Take.self)(&state, &env)
        if error == ESRCH || error == ENOENT { return nil }
        guard error == 0, let state else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        let continuation = Unmanaged<Self>.fromOpaque(state).takeRetainedValue()
        guard continuation.engine == engine, let env else { throw POSIXError(.EINVAL) }
        var entries: [String] = []
        while let entry = env[entries.count] { entries.append(String(cString: entry)) }
        return (continuation, entries)
    }
}

@_cdecl("ashell_wasmkit_prepare_indexed_fork")
public func ashell_wasmkit_prepare_indexed_fork(_ image: CInt, _ continuation: CInt,
                                               _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt {
    output.pointee = nil
    do {
        let fork = try IndexedWASIFork(image: image, continuation: continuation, engine: .wasmKit)
        try ForkRun.validateIndexed(fork)
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasmkit_release_indexed_fork")
public func ashell_wasmkit_release_indexed_fork(_ state: UnsafeMutableRawPointer) {
    Unmanaged<IndexedWASIFork>.fromOpaque(state).release()
}

private struct HeldWASIImage {
    let bytes: [UInt8]
    let environment: [String]

    static func take() throws -> Self? {
        typealias Env = UnsafePointer<UnsafePointer<CChar>?>
        typealias Take = @convention(c) (UnsafeMutablePointer<CInt>, UnsafeMutablePointer<Env?>) -> CInt
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "herdr_worker_take_process_executable") else { return nil }
        var fd: CInt = -1
        var env: Env?
        let error = unsafeBitCast(symbol, to: Take.self)(&fd, &env)
        if error == ESRCH || error == ENOENT { return nil }
        guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
        defer { _ = close(fd) }
        guard let env else { throw POSIXError(.EINVAL) }
        var entries: [String] = []
        while let entry = env[entries.count] {
            entries.append(String(cString: entry))
        }
        return try Self(bytes: readBytes(fd), environment: entries)
    }

    fileprivate static func readModule(_ fd: CInt) throws -> Module {
        try parseWasm(bytes: readBytes(fd))
    }

    fileprivate static func readBytes(_ fd: CInt, limit: Int = 64 * 1024 * 1024) throws -> [UInt8] {
        var image = stat()
        guard fstat(fd, &image) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard (image.st_mode & S_IFMT) == S_IFREG, image.st_size > 0 else { throw POSIXError(.ENOEXEC) }
        guard image.st_size <= limit else { throw POSIXError(.EFBIG) }
        var bytes = [UInt8](repeating: 0, count: Int(image.st_size))
        try bytes.withUnsafeMutableBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = pread(fd, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, off_t(offset))
                if count < 0 && errno == EINTR { continue }
                guard count >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                guard count > 0 else { throw POSIXError(.ENOEXEC) }
                offset += count
            }
        }
        return bytes
    }
}

private struct BufferGuestMemory: ProcessGuestMemory {
    let bytes: UnsafeMutableRawBufferPointer
    var byteCount: Int { bytes.count }

    func withUnsafeMutableBufferPointer<T>(offset: UInt, count: Int,
        _ body: (UnsafeMutableRawBufferPointer) throws -> T) rethrows -> T {
        // Same bounds contract as WasmKit.Memory. Never expose bytes outside
        // the current guest's linear memory, including on a bad iovec.
        precondition(count >= 0 && count <= bytes.count && offset <= UInt(bytes.count - count))
        let start = Int(offset)
        return try body(UnsafeMutableRawBufferPointer(rebasing: bytes[start..<start + count]))
    }
}

private final class AOTHost {
    let processes: ProcessBridge
    let continuation: IndexedWASIFork?
    let arguments: [String]
    let preview1: [String: WASIHostFunction<BufferGuestMemory>]

    init(_ processes: ProcessBridge, continuation: IndexedWASIFork?, arguments: [String]) {
        self.processes = processes
        self.continuation = continuation
        self.arguments = arguments
        self.preview1 = processes.wasi.wasiHostModules(BufferGuestMemory.self)["wasi_snapshot_preview1"]!.functions
    }
}

// The C engine owns the image and the instance. Import calls borrow only the
// instance's current memory buffer and never keep a pointer across calls.
@_cdecl("ashell_aot_host_open")
public func ashell_aot_host_open(_ argc: CInt, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
                                 _ envp: UnsafePointer<UnsafePointer<CChar>?>?,
                                 _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CInt {
    guard let output else { return EINVAL }
    output.pointee = nil
    guard (1...4096).contains(argc), let arguments = convertCArguments(argc: argc, argv: argv) else { return EINVAL }
    do {
        let indexed = try IndexedWASIFork.take(engine: .aot)
        var environment = indexed?.1 ?? []
        if indexed == nil, let envp {
            while let entry = envp[environment.count] {
                guard environment.count < 4096 else { throw POSIXError(.E2BIG) }
                environment.append(String(cString: entry))
            }
        }
        let processes = try ProcessBridge.make(directory: FileManager.default.currentDirectoryPath,
                                               environment: environment, needsSpawnDirectory: true) { defaults in
            guard indexed == nil || defaults == .exact else { throw POSIXError(.EINVAL) }
            var fs = WASIBridgeToHost.FileSystemOptions.hostForCommandThread()
            if defaults != .exact {
                guard let input = thread_stdin, let output = thread_stdout, let errors = thread_stderr else { throw POSIXError(.EBADF) }
                fs = fs.withStdio(stdin: fileno(input), stdout: fileno(output), stderr: fileno(errors))
            }
            if defaults == .legacy { fs = fs.withPreopens([.init(guestPath: "/", hostPath: "/")]) }
            return try WASIBridgeToHost(args: arguments, environmentEntries: environment, fileSystemOptions: fs)
        }
        output.pointee = Unmanaged.passRetained(AOTHost(processes, continuation: indexed?.0, arguments: arguments)).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return EIO }
}

@_cdecl("ashell_aot_host_close")
public func ashell_aot_host_close(_ context: UnsafeMutableRawPointer?) {
    guard let context else { return }
    Unmanaged<AOTHost>.fromOpaque(context).takeRetainedValue().processes.finish()
}

@_cdecl("ashell_aot_host_call")
public func ashell_aot_host_call(_ context: UnsafeMutableRawPointer?, _ base: UnsafeMutableRawPointer?, _ count: Int,
                                 _ module: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>,
                                 _ arguments: UnsafePointer<UInt64>?, _ arity: UInt32) -> UInt32 {
    let process = String(cString: module) == "ashell_v1"
    func wasiError(_ code: UInt32) -> UInt32 { process ? 0 &- code : code }
    guard let context, (0...32 * 1024 * 1024).contains(count), count == 0 || base != nil,
          arity <= 10, arity == 0 || arguments != nil else { return wasiError(28) }
    let memory = BufferGuestMemory(bytes: UnsafeMutableRawBufferPointer(start: base, count: count))
    let args = UnsafeBufferPointer(start: arguments, count: Int(arity))
    let host = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue()
    let operation = String(cString: name)
    if process {
        guard ProcessBridge.processArity[operation] == args.count else { return wasiError(58) }
        guard args.allSatisfy({ $0 <= UInt32.max }) else { return wasiError(28) }
        return UInt32(bitPattern: host.processes.abiResult {
            try host.processes.invokeDirect(operation, memory: memory, args: args.map(UInt32.init), spawnEngine: "wasmkit")
        })
    }
    guard String(cString: module) == "wasi_snapshot_preview1", operation != "proc_exit",
          let function = host.preview1[operation], function.type.parameters.count == args.count else { return 58 }
    let values: [Value] = zip(function.type.parameters, args).compactMap { type, bits in
        switch type {
        case .i32: return UInt32(exactly: bits).map(Value.i32)
        case .i64: return .i64(bits)
        default: return nil
        }
    }
    guard values.count == args.count else { return 28 }
    do {
        let returned = try function.implementation(memory, values)
        if returned.count == 1, case .i32(let code) = returned[0] { return code }
        return 29
    } catch { return 29 }
}

// The expected digest comes from the fixed, compiled-in AOT command, not
// the executable descriptor or the checkpoint. No image is loaded as code.
@_cdecl("ashell_aot_host_prepare")
public func ashell_aot_host_prepare(_ image: CInt, _ checkpoint: CInt, _ expected: UnsafePointer<UInt8>,
                                    _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt {
    output.pointee = nil
    do {
        let fork = try IndexedWASIFork(image: image, continuation: checkpoint, engine: .aot)
        guard fork.digest.elementsEqual(UnsafeBufferPointer(start: expected, count: 32)) else { return ENOEXEC }
        try fork.module.validateIndexedForkProjection()
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_aot_host_submit")
public func ashell_aot_host_submit(_ context: UnsafeMutableRawPointer, _ image: UnsafePointer<UInt8>, _ imageSize: Int,
                                   _ checkpoint: UnsafePointer<UInt8>, _ checkpointSize: Int) -> Int32 {
    guard (8...64 * 1024 * 1024).contains(imageSize), (16...16 + ForkStoreSnapshot.maximumWireSize).contains(checkpointSize) else {
        return -28
    }
    let host = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue()
    return host.processes.forkFromHost(image: Array(UnsafeBufferPointer(start: image, count: imageSize)),
        checkpoint: Array(UnsafeBufferPointer(start: checkpoint, count: checkpointSize)), argv: host.arguments, engine: "wasm-aot")
}

public typealias AOTRestore = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int,
    UnsafePointer<UInt64>?, UnsafePointer<UInt8>?, Int, UnsafePointer<UInt32>?, Int,
    UnsafePointer<UInt32>?, Int, UInt32, UInt32) -> CInt

@_cdecl("ashell_aot_host_restore")
public func ashell_aot_host_restore(_ context: UnsafeMutableRawPointer, _ instance: UnsafeMutableRawPointer?,
                                    _ restore: AOTRestore) -> CInt {
    let host = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue()
    guard let continuation = host.continuation else { return ENOENT }
    return continuation.snapshot.withProjection { memory, globals, tables in
        var values: [UInt64] = [], types: [UInt8] = []
        for global in globals {
            switch global {
            case .i32(let bits): values.append(UInt64(bits)); types.append(1)
            case .i64(let bits): values.append(bits); types.append(2)
            default: return ENOEXEC
            }
        }
        var ends: [UInt32] = [0], functions: [UInt32] = []
        for table in tables {
            functions.append(contentsOf: table.map { $0.map(UInt32.init) ?? UInt32.max })
            ends.append(UInt32(functions.count))
        }
        return values.withUnsafeBufferPointer { values in
            types.withUnsafeBufferPointer { types in
                ends.withUnsafeBufferPointer { ends in
                    functions.withUnsafeBufferPointer { functions in
                        restore(instance, memory.baseAddress, memory.count, values.baseAddress, types.baseAddress, values.count,
                                ends.baseAddress, ends.count, functions.baseAddress, functions.count, continuation.data, continuation.length)
                    }
                }
            }
        }
    }
}

private final class JSCWASICommand {
    private struct JavaScriptError: Error, CustomStringConvertible {
        let description: String
    }

    private final class Result {
        var exception: String?
        var exitCode: UInt32?
        var replacement: JSCWASICommand?
    }

    private let context: JSContext
    private let result: Result

    init(bytes: [UInt8], wasi: WASIBridgeToHost, continuation: IndexedWASIFork? = nil, processes: ProcessBridge? = nil) throws {
        let module: Module
        if let continuation {
            module = continuation.module
            try module.validateIndexedForkProjection()
        } else {
            module = try parseWasm(bytes: bytes)
            try module.validateWASICommandShape()
        }
        let api = wasi.wasiHostModules(BufferGuestMemory.self)["wasi_snapshot_preview1"]!.functions
        for item in module.imports {
            guard case .function(let index) = item.descriptor, Int(index) < module.types.count else {
                throw POSIXError(.ENOEXEC)
            }
            let actual = module.types[Int(index)]
            let expected: FunctionType?
            switch (item.module, item.name) {
            case ("wasi_snapshot_preview1", _): expected = api[item.name]?.type
            case ("ashell_v1", "process_fork") where continuation == nil: expected = nil
            case ("ashell_v1", _):
                expected = ProcessBridge.processArity[item.name].map { FunctionType(parameters: Array(repeating: .i32, count: $0), results: [.i32]) }
            default: expected = nil
            }
            guard actual == expected else { throw POSIXError(.ENOEXEC) }
        }
        guard let context = JSContext() else { throw POSIXError(.ENOTSUP) }
        let result = Result()
        self.context = context
        self.result = result
        context.exceptionHandler = { _, error in result.exception = error?.toString() }
        let call: @convention(block) (String, JSValue, [String]) -> Int32 = { name, view, arguments in
            let function = api[name]
            let parameters: [ValueType]
            if let function { parameters = function.type.parameters }
            else if name.hasPrefix("ashell_v1."), let count = ProcessBridge.processArity[String(name.dropFirst(10))] {
                parameters = Array(repeating: .i32, count: count)
            } else { return -58 }
            guard parameters.count == arguments.count else { return -1 }
            let values: [Value] = zip(parameters, arguments).compactMap { type, argument in
                switch type {
                case .i32: return UInt32(argument).map(Value.i32)
                case .i64: return UInt64(argument).map(Value.i64)
                default: return nil
                }
            }
            guard values.count == arguments.count else { return -1 }
            let js = view.context.jsGlobalContextRef
            var exception: JSValueRef?
            guard let buffer = JSValueToObject(js, view.jsValueRef, &exception), exception == nil else { return -1 }
            let count = JSObjectGetTypedArrayByteLength(js, buffer, &exception)
            guard exception == nil, let base = JSObjectGetTypedArrayBytesPtr(js, buffer, &exception), exception == nil else { return -1 }
            // A Uint8Array view is supported even when retrieving the direct
            // ArrayBuffer backing for WebAssembly.Memory is refused. Do not
            // call any JavaScriptCore API while that temporary pointer is live.
            do {
                let memory = BufferGuestMemory(bytes: UnsafeMutableRawBufferPointer(start: base, count: count))
                guard let function else {
                    guard let processes else { return -58 }
                    let args = values.map(\.i32)
                    return processes.abiResult {
                        switch name {
                        case "ashell_v1.process_spawn" where args[8] & 4 != 0:
                            let error = try processes.prepareNativeExec(memory: memory, arguments: args)
                            if error == 0 { result.exitCode = processes.nativeExecStatus }
                            return error == 0 ? Int32.min : error
                        case "ashell_v1.process_exec_at":
                            _ = try processes.prepareExec(memory: memory, arguments: args) { bytes, next in
                                result.replacement = try JSCWASICommand(bytes: bytes, wasi: next, processes: processes)
                            }
                            return Int32.min
                        default:
                            return try processes.invokeDirect(String(name.dropFirst(10)), memory: memory, args: args, spawnEngine: "wasm-jsc")
                        }
                    }
                }
                let returned = try function.implementation(memory, values)
                if returned.count == 1, case .i32(let code) = returned[0] { return Int32(bitPattern: code) }
                return returned.isEmpty ? 0 : -1
            } catch let exit as WASIExitCode {
                result.exitCode = exit.code
                return -1
            } catch { return -1 }
        }
        context.setObject(call, forKeyedSubscript: "nativeWasi" as NSString)
        context.setObject(wasi.hasProcessWorkingDirectory, forKeyedSubscript: "hasCwd" as NSString)
        try bytes.withUnsafeBytes { try Self.setBytes($0, named: "imageBytes", in: context) }
        context.evaluateScript("""
            const image = new WebAssembly.Module(imageBytes);
            imageBytes = undefined;
            let instance;
            let rewindFrame;
            let rewound = false;
            const ashell = {
                process_has_cwd: () => hasCwd ? 1 : 0,
                process_fork(data, length) {
                    if (!rewindFrame || rewound) return -58;
                    const exp = instance.exports;
                    if ((data >>> 0) !== rewindFrame[0] || (length >>> 0) !== rewindFrame[1] || exp.asyncify_get_state() !== 2)
                        throw new Error("Indexed fork rewind call does not match");
                    exp.asyncify_stop_rewind();
                    rewound = true;
                    return 0;
                },
            };
            const names = WebAssembly.Module.imports(image);
            for (const {module, name} of names) {
                if (module !== 'ashell_v1' || name in ashell) continue;
                ashell[name] = (...args) => {
                    const view = new Uint8Array(instance.exports.memory.buffer);
                    const code = nativeWasi('ashell_v1.' + name, view, args.map(value => String(value >>> 0)));
                    if (code === -2147483648) throw new Error('Process image relinquished');
                    return code;
                };
            }
            const imports = Object.fromEntries(names.filter(item => item.module === 'wasi_snapshot_preview1').map(({name}) => [name, (...args) => {
                const values = args.map(v => String(typeof v === 'bigint' ? BigInt.asUintN(64, v) : v >>> 0));
                const view = new Uint8Array(instance.exports.memory.buffer);
                const code = nativeWasi(name, view, values);
                if (code === -1) throw new Error('WASI import ended: ' + name);
                return code;
            }]));
            instance = new WebAssembly.Instance(image, {
                wasi_snapshot_preview1: imports, ashell_v1: ashell,
            });
            """)
        if let error = result.exception { throw JavaScriptError(description: error) }
        if let continuation { try restore(continuation) }
    }

    private static func setBytes(_ bytes: UnsafeRawBufferPointer, named name: String, in context: JSContext) throws {
        let js = context.jsGlobalContextRef
        var exception: JSValueRef?
        guard let array = JSObjectMakeTypedArray(js, kJSTypedArrayTypeUint8Array, bytes.count, &exception), exception == nil else {
            throw POSIXError(.ENOMEM)
        }
        if let base = bytes.baseAddress, !bytes.isEmpty {
            guard let target = JSObjectGetTypedArrayBytesPtr(js, array, &exception), exception == nil else { throw POSIXError(.ENOMEM) }
            target.copyMemory(from: base, byteCount: bytes.count)
        }
        context.setObject(JSValue(jsValueRef: array, in: context), forKeyedSubscript: name as NSString)
    }

    private func restore(_ continuation: IndexedWASIFork) throws {
        try continuation.snapshot.withProjection { memory, globals, tables in
            try Self.setBytes(memory, named: "forkMemory", in: context)
            let values = try globals.map { value -> String in
                switch value {
                case .i32(let bits): String(bits)
                case .i64(let bits): String(bits)
                default: throw POSIXError(.ENOEXEC)
                }
            }
            context.setObject(values, forKeyedSubscript: "forkGlobals" as NSString)
            context.setObject(tables.map { $0.map { $0 ?? -1 } }, forKeyedSubscript: "forkTables" as NSString)
        }
        context.setObject([continuation.data, continuation.length, continuation.stack], forKeyedSubscript: "forkFrame" as NSString)
        context.evaluateScript("""
            {
                const exp = instance.exports;
                const prefix = "__ashell_fork_v1_";
                const mem = exp[prefix + "memory"];
                if (!(mem instanceof WebAssembly.Memory) || mem !== exp.memory || mem.buffer.byteLength > forkMemory.length)
                    throw new Error("Indexed fork memory shape differs");
                mem.grow((forkMemory.length - mem.buffer.byteLength) / 65536);
                new Uint8Array(mem.buffer).set(forkMemory);
                const at = name => Number(name.slice(prefix.length + 1));
                const names = tag => Object.keys(exp).filter(n => n.startsWith(prefix + tag) && /^\\d+$/.test(n.slice(prefix.length + 1)))
                    .sort((a, b) => at(a) - at(b));
                const globalNames = names("g"), tableNames = names("t");
                if (globalNames.length !== forkGlobals.length || tableNames.length !== forkTables.length)
                    throw new Error("Indexed fork resource shape differs");
                globalNames.forEach((name, i) => {
                    const target = exp[name];
                    target.value = typeof target.value === "bigint" ? BigInt.asIntN(64, BigInt(forkGlobals[i])) : Number(forkGlobals[i]) | 0;
                });
                tableNames.forEach((name, i) => {
                    const target = exp[name], entries = forkTables[i];
                    if (target.length > entries.length) throw new Error("Indexed fork table would shrink");
                    target.grow(entries.length - target.length);
                    entries.forEach((index, slot) => target.set(slot, index < 0 ? null : exp[prefix + "f" + index]));
                });
                exp.__stack_pointer.value = forkFrame[2] | 0;
                rewindFrame = forkFrame;
                forkMemory = forkGlobals = forkTables = forkFrame = undefined;
            }
            """)
        if let error = result.exception { throw JavaScriptError(description: error) }
    }

    func takeReplacement() -> JSCWASICommand? {
        let next = result.replacement
        result.replacement = nil
        return next
    }

    func run() throws -> Int32 {
        context.evaluateScript("""
            if (rewindFrame) instance.exports.asyncify_start_rewind(rewindFrame[0]);
            instance.exports._start();
            """)
        // proc_exit raises the sentinel JS exception to stop _start. Confirm
        // that it was reached on the resumed branch before accepting status.
        if context.evaluateScript("rewindFrame && !rewound")?.toBool() == true {
            throw JavaScriptError(description: "Indexed fork rewind was not consumed")
        }
        if let code = result.exitCode { return Int32(bitPattern: code) }
        if result.replacement != nil { return 0 }
        if let error = result.exception { throw JavaScriptError(description: error) }
        return 0
    }
}

// Both entries are loaded by name from the fixed framework, never from the
// guest executable path. Preflight cannot enter guest or imported code.
@_cdecl("ashell_wasm_jsc_validate")
public func ashell_wasm_jsc_validate(_ fd: CInt) -> CInt {
    do {
        let bytes = try HeldWASIImage.readBytes(fd)
        let wasi = try WASIBridgeToHost(args: [], environmentEntries: [], fileSystemOptions: .hostForCommandThread())
        return try wasi.runAndClose { wasi in
            _ = try JSCWASICommand(bytes: bytes, wasi: wasi)
            return 0
        }
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasm_jsc_prepare_indexed_fork")
public func ashell_wasm_jsc_prepare_indexed_fork(_ image: CInt, _ continuation: CInt,
                                                _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> CInt {
    output.pointee = nil
    do {
        let fork = try IndexedWASIFork(image: image, continuation: continuation, engine: .javaScriptCore)
        try ForkRun.validateIndexed(fork)
        let wasi = try WASIBridgeToHost(args: [], environmentEntries: [], fileSystemOptions: .hostForCommandThread())
        try wasi.runAndClose { wasi in
            _ = try JSCWASICommand(bytes: fork.bytes, wasi: wasi, continuation: fork)
        }
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasm_jsc")
public func ashell_wasm_jsc(argc: CInt, argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> CInt {
    do {
        guard let arguments = convertCArguments(argc: argc, argv: argv), !arguments.isEmpty else { throw POSIXError(.EINVAL) }
        let indexed = try IndexedWASIFork.take(engine: .javaScriptCore)
        let held = indexed == nil ? try HeldWASIImage.take() : nil
        guard let bytes = indexed?.0.bytes ?? held?.bytes, let environment = indexed?.1 ?? held?.environment else {
            throw POSIXError(.EINVAL)
        }
        let processes = try ProcessBridge.make(directory: FileManager().currentDirectoryPath, environment: environment,
                                               needsSpawnDirectory: false) { defaults in
            guard defaults == .exact else { throw POSIXError(.EINVAL) }
            return try WASIBridgeToHost(args: arguments, environmentEntries: environment,
                                        fileSystemOptions: .hostForCommandThread())
        }
        defer { processes.finish() }
        var command = try JSCWASICommand(bytes: bytes, wasi: processes.wasi, continuation: indexed?.0, processes: processes)
        while true {
            let status = try command.run()
            guard let next = command.takeReplacement() else { return status }
            processes.commitExec()
            command = next
        }
    } catch {
        if let stderr = thread_stderr { fputs("wasm-jsc: \(error)\n", stderr) }
        return 126
    }
}

@_cdecl("wasmkit")
public func wasmkit(argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?) -> Int32 {
    guard let args = convertCArguments(argc: argc, argv: argv) else {
        fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
        return 0
    }
    do {
        let indexed = try IndexedWASIFork.take(engine: .wasmKit)
        let held = indexed == nil ? try HeldWASIImage.take() : nil
        let module: Module
        var arguments: [String]
        let environment: [String]
        var indexedSource: ForkRun.IndexedSource?
        if let (continuation, entries) = indexed {
            guard !args.isEmpty else { throw POSIXError(.EINVAL) }
            module = continuation.module
            arguments = args
            environment = entries
        } else if let held {
            guard !args.isEmpty else { throw POSIXError(.EINVAL) }
            module = try parseWasm(bytes: held.bytes)
            arguments = args
            environment = held.environment
        } else {
            guard args.count > 1 else {
                fputs("Usage: wasmkit file.wasm\nExecutes webAssembly file.\n", thread_stdout)
                return -1
            }
            let input = try parseWasm(filePath: args[1])
            arguments = Array(args.dropFirst())
            if arguments[0].hasSuffix(".wasm3") {
                arguments[0].removeLast(".wasm3".count)
            }
            if input.exports.contains(where: { $0.name == "__ashell_fork_v1_memory" }) {
                // Keep the same bytes the parent will execute, not a reopened path at fork time.
                let fd = open(args[1], O_RDONLY | O_CLOEXEC)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { _ = close(fd) }
                let bytes = try HeldWASIImage.readBytes(fd)
                module = try parseWasm(bytes: bytes)
                try module.validateIndexedForkProjection()
                indexedSource = ForkRun.IndexedSource(bytes: bytes, arguments: arguments)
            } else {
                module = input
            }
            var legacyEnvironment: [String: String] = [:]
            for case let entry as String in environmentAsArray() ?? [] {
                guard let delimiter = entry.firstIndex(of: "="), delimiter > entry.startIndex else { continue }
                legacyEnvironment[String(entry[..<delimiter])] = String(entry[entry.index(after: delimiter)...])
            }
            environment = legacyEnvironment.map { "\($0.key)=\($0.value)" }
        }
        do {
            let currentDirectory = FileManager().currentDirectoryPath
            let tty = TTYBridge()
            defer { tty.restore() }
            // Even a guest without spawn imports needs a retained cwd to
            // resolve a relative replacement image.
            let needsSpawnDirectory = indexedSource != nil || module.imports.contains {
                $0.module == "ashell_v1" && ($0.name == "process_spawn_at" || $0.name == "process_exec_at")
            }
            let processes = try ProcessBridge.make(directory: currentDirectory, environment: environment,
                                                   needsSpawnDirectory: needsSpawnDirectory) { defaults in
                guard (held == nil && indexed == nil) || defaults == .exact else { throw POSIXError(.EINVAL) }
                var fileSystem = WASIBridgeToHost.FileSystemOptions.hostForCommandThread()
                if defaults != .exact {
                    fileSystem = fileSystem.withStdio(stdin: fileno(thread_stdin), stdout: fileno(thread_stdout), stderr: fileno(thread_stderr))
                }
                if defaults == .legacy {
                    fileSystem = fileSystem.withPreopens([.init(guestPath: "/", hostPath: "/")])
                }
                return try WASIBridgeToHost(args: arguments, environmentEntries: environment, fileSystemOptions: fileSystem)
            }
            defer { processes.finish() }
            let exitCode = try ForkRun.execute(module, processes: processes, tty: tty, heldImage: held != nil,
                                               continuation: indexed?.0, indexedSource: indexedSource)
            try processes.wasi.close()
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
        fputs("wasmkit: unable to load the image: \(error)\n", thread_stderr)
        return -1
    }
}



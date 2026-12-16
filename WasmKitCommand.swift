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

    fileprivate static func withoutCancellation<Result>(_ body: () throws -> Result) rethrows -> Result {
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
    let bytes: [UInt8]
    let module: Module
    let digest: [UInt8]
    let snapshot: ForkStoreSnapshot
    let data: UInt32
    let length: UInt32
    let stack: UInt32

    init(image: CInt, continuation: CInt, aotDigest: UnsafeBufferPointer<UInt8>? = nil) throws {
        bytes = try readHeldProcessFile(image)
        digest = Array(SHA256.hash(data: bytes))
        if let aotDigest, !digest.elementsEqual(aotDigest) { throw POSIXError(.ENOEXEC) }
        module = try parseWasm(bytes: bytes)
        let envelope = try readHeldProcessFile(continuation, limit: 16 + ForkStoreSnapshot.maximumWireSize)
        let magic = aotDigest == nil ? "ASW1" : "ASA1"
        guard envelope.count >= 16, envelope.prefix(4).elementsEqual(magic.utf8) else { throw POSIXError(.ENOEXEC) }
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
    private struct Capture {
        let data: UInt32
        let length: UInt32
        let stack: UInt32
    }

    private let image: [UInt8]?
    private let digest: [UInt8]
    private let arguments: [String]
    private let environment: [String]
    private let children = IndexedWorkerChildren()
    private var running = false
    private var capture: Capture?
    private var rewindResult: (Capture, CInt)?

    init(image: [UInt8]? = nil, arguments: [String] = [], environment: [String] = []) {
        self.image = image
        self.digest = image.map { Array(SHA256.hash(data: $0)) } ?? []
        self.arguments = arguments
        self.environment = environment
    }

    func link(to imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "process_fork",
            Function(store: store, parameters: [.i32, .i32], results: [.i32]) { caller, args in
                guard self.running, let instance = caller.instance else { return [.i32(UInt32(bitPattern: -58))] }
                return [.i32(UInt32(bitPattern: try self.fork(instance, data: args[0].i32, length: args[1].i32)))]
            })
        imports.define(module: "ashell_v1", name: "process_wait",
            Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { caller, args in
                guard self.running else { return [.i32(UInt32(bitPattern: -58))] }
                let result: CInt
                do {
                    result = try self.wait(CInt(bitPattern: args[0].i32), flags: args[1].i32,
                                           output: args[2].i32, memory: caller.instance?.exports[memory: "memory"])
                } catch let error as WASIAbi.Errno {
                    result = -CInt(error.rawValue)
                } catch {
                    result = -CInt(WASIAbi.Errno.EFAULT.rawValue)
                }
                return [.i32(UInt32(bitPattern: result))]
            })
    }

    private func wait(_ selector: CInt, flags: UInt32, output: UInt32, memory: Memory?) throws -> CInt {
        let noHang: UInt32 = 1, peek: UInt32 = 2, stopped: UInt32 = 4, continued: UInt32 = 8
        guard flags & ~(noHang | peek | stopped | continued) == 0 else { throw WASIAbi.Errno.EINVAL }
        guard selector > 0 || selector == -1 else { throw WASIAbi.Errno.ENOTSUP }
        let readiness = flags & peek != 0
        if !readiness {
            guard let memory, output != 0 else { throw WASIAbi.Errno.EFAULT }
            // Validate before querying a consuming broker operation.
            try memory.withUnsafeMutableBufferPointer(offset: UInt(output), count: 4) { _ in }
        }
        let requestedEvents = flags & (stopped | continued)
        let events = readiness ? requestedEvents | stopped | peek : requestedEvents
        typealias Control = @convention(c) (CInt, CInt, CInt) -> CInt
        typealias Poll = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<CInt>) -> CInt
        let scope = UnsafeMutableRawPointer(bitPattern: -2)
        let control = dlsym(scope, "ashell_worker_process_control").map { unsafeBitCast($0, to: Control.self) }
        let poll = dlsym(scope, "ashell_worker_poll_indexed_fork").map { unsafeBitCast($0, to: Poll.self) }
        while true {
            let ids = selector == -1 ? children.receipts.keys.sorted() : [selector]
            var pending = false
            for pid in ids {
                guard let child = children.receipts[pid] else { continue }
                var status: CInt = 0
                if events != 0 {
                    guard let control else { throw WASIAbi.Errno.ENOTSUP }
                    let event = WorkerDescriptors.withoutCancellation { control(15, pid, CInt(events)) }
                    if event > 0 {
                        // The guest's waitpid layer maps the raw Darwin stop/continue codes.
                        if !readiness { try writeStatus(event, to: output, in: memory) }
                        return pid
                    }
                    if event < 0 && event != -ESRCH && event != -ECHILD { throw aotErrno(-event) }
                }
                let result: CInt
                if readiness {
                    guard let poll else { throw WASIAbi.Errno.ENOTSUP }
                    result = WorkerDescriptors.withoutCancellation { poll(child.handle, &status) }
                } else {
                    result = WorkerDescriptors.withoutCancellation { child.reap(child.handle, &status) }
                }
                if result == 0 { pending = true; continue }
                if result == 1 {
                    if !readiness {
                        try writeStatus(status, to: output, in: memory)
                        children.receipts.removeValue(forKey: pid)
                    }
                    return pid
                }
                if result == -ESRCH || result == -ECHILD {
                    if !readiness { children.receipts.removeValue(forKey: pid) }
                    continue
                }
                throw result < 0 ? aotErrno(-result) : WASIAbi.Errno.EIO
            }
            guard pending else { throw WASIAbi.Errno.ECHILD }
            if readiness || flags & noHang != 0 { return 0 }
            usleep(10000)
        }
    }

    private func writeStatus(_ status: CInt, to output: UInt32, in memory: Memory?) throws {
        guard let memory else { throw WASIAbi.Errno.EFAULT }
        var value = status.littleEndian
        try memory.withUnsafeMutableBufferPointer(offset: UInt(output), count: 4) { target in
            withUnsafeBytes(of: &value) { target.copyMemory(from: $0) }
        }
    }

    private func fork(_ instance: Instance, data: UInt32, length: UInt32) throws -> CInt {
        let exports = instance.exports
        if let (saved, result) = rewindResult {
            guard data == saved.data, length == saved.length,
                  try exports[function: "asyncify_get_state"]?.invoke() == [.i32(2)],
                  let stop = exports[function: "asyncify_stop_rewind"] else { throw POSIXError(.ENOEXEC) }
            try stop.invoke()
            rewindResult = nil
            return result
        }
        guard image != nil, capture == nil, let memory = exports[memory: "memory"], !memory.type.shared,
              let global = exports[global: "__stack_pointer"], case .i32(let stack) = global.value,
              let unwind = exports[function: "asyncify_start_unwind"],
              let state = exports[function: "asyncify_get_state"],
              exports[function: "asyncify_stop_unwind"] != nil,
              exports[function: "asyncify_start_rewind"] != nil,
              exports[function: "asyncify_stop_rewind"] != nil else { return -58 }
        guard memory.byteCount <= 32 * 1024 * 1024 else { return -48 }
        guard data != 0, data % 4 == 0, length >= 8, UInt64(data) + UInt64(length) <= UInt64(memory.byteCount),
              try state.invoke() == [.i32(0)] else { return -28 }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(data), count: 8) { bytes in
            bytes.storeBytes(of: (data + 8).littleEndian, as: UInt32.self)
            bytes.storeBytes(of: (data + length).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        capture = Capture(data: data, length: length, stack: stack)
        try unwind.invoke([.i32(data)])
        return 0 // Asyncified code unwinds before observing the result.
    }

    func run(_ instance: Instance, wasi: WASIBridgeToHost, restored fork: IndexedWasmKitFork?) throws -> UInt32 {
        // The indexed profile moves the start section to an explicit export.
        // Restoring the snapshot must not run its initializer again.
        if fork == nil && image != nil { try instance.exports[function: "__ashell_fork_v1_start"]?.invoke() }
        running = true
        defer { running = false }
        var status: UInt32
        if let fork {
            let saved = Capture(data: fork.data, length: fork.length, stack: fork.stack)
            status = try rewind(instance, saved: saved, result: 0, wasi: wasi)
        } else {
            status = try wasi.start(instance)
        }
        while let saved = capture {
            let exports = instance.exports
            guard try exports[function: "asyncify_get_state"]?.invoke() == [.i32(1)],
                  let stop = exports[function: "asyncify_stop_unwind"] else { throw POSIXError(.ENOEXEC) }
            try stop.invoke()
            let result: CInt
            do { result = try submit(instance, saved: saved, wasi: wasi) }
            catch let error as WASIAbi.Errno { result = -CInt(error.rawValue) }
            catch { result = -CInt(WASIAbi.Errno.EIO.rawValue) }
            capture = nil
            status = try rewind(instance, saved: saved, result: result, wasi: wasi)
        }
        return status
    }

    private func rewind(_ instance: Instance, saved: Capture, result: CInt, wasi: WASIBridgeToHost) throws -> UInt32 {
        guard let start = instance.exports[function: "asyncify_start_rewind"],
              let stack = instance.exports[global: "__stack_pointer"] else { throw POSIXError(.ENOEXEC) }
        try stack.assign(.i32(saved.stack))
        rewindResult = (saved, result)
        try start.invoke([.i32(saved.data)])
        let status = try wasi.start(instance)
        guard rewindResult == nil else { throw POSIXError(.ENOEXEC) }
        return status
    }

    private func submit(_ instance: Instance, saved: Capture, wasi: WASIBridgeToHost) throws -> CInt {
        guard let image else { throw WASIAbi.Errno.ENOTSUP }
        let snapshot = try instance.captureIndexedForkStore(imageSHA256: digest)
        try snapshot.validateAsyncifyRewind(data: saved.data, length: saved.length, stackPointer: saved.stack)
        var checkpoint = Array("ASW1".utf8)
        for word in [saved.data, saved.length, saved.stack] {
            var bits = word.littleEndian
            withUnsafeBytes(of: &bits) { checkpoint.append(contentsOf: $0) }
        }
        checkpoint += snapshot.encode()
        return try image.withUnsafeBytes { bytes in
            try checkpoint.withUnsafeBytes {
                try children.submit(wasi: wasi, arguments: arguments, environment: environment,
                                    image: bytes, checkpoint: $0)
            }
        }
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
            ProcessBridge().link(to: &imports, store: store)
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

// The expected digest belongs to the embedded adapter, never to the held file.
@_cdecl("ashell_aot_host_prepare")
public func ashell_aot_host_prepare(_ image: CInt, _ checkpoint: CInt, _ digest: UnsafePointer<UInt8>?,
                                    _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CInt {
    guard let output else { return EINVAL }
    output.pointee = nil
    guard let digest else { return EINVAL }
    do {
        let fork = try IndexedWasmKitFork(image: image, continuation: checkpoint,
                                        aotDigest: UnsafeBufferPointer(start: digest, count: 32))
        try fork.module.validateIndexedForkProjection()
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_aot_host_release")
public func ashell_aot_host_release(_ state: UnsafeMutableRawPointer?) {
    ashell_wasmkit_release_indexed_fork(state)
}

private struct AOTMemory: GuestMemory {
    let bytes: UnsafeMutableRawBufferPointer

    func withUnsafeMutableBufferPointer<T>(offset: UInt, count: Int,
        _ body: (UnsafeMutableRawBufferPointer) throws -> T) throws -> T {
        if count == 0 { return try body(.init(start: nil, count: 0)) }
        guard count > 0, count <= bytes.count, offset <= UInt(bytes.count - count) else {
            throw WASIAbi.Errno.EFAULT
        }
        return try body(.init(start: bytes.baseAddress!.advanced(by: Int(offset)), count: count))
    }
}

// Darwin errno values are not the WASI ABI. Errors thrown by WASI already use WASI values.
private func aotErrno(_ error: CInt) -> WASIAbi.Errno {
    switch error {
    case E2BIG: return .E2BIG
    case EACCES: return .EACCES
    case EAGAIN: return .EAGAIN
    case EBADF: return .EBADF
    case ECHILD: return .ECHILD
    case ESRCH: return .ESRCH
    case EFAULT: return .EFAULT
    case EINTR: return .EINTR
    case EINVAL: return .EINVAL
    case EILSEQ: return .EILSEQ
    case EMFILE: return .EMFILE
    case ENOENT: return .ENOENT
    case ENOEXEC: return .ENOEXEC
    case ENOMEM: return .ENOMEM
    case ENOSPC: return .ENOSPC
    case ENOTDIR: return .ENOTDIR
    case ENOTSUP: return .ENOTSUP
    case EPERM: return .EPERM
    case EPIPE: return .EPIPE
    default: return .EIO
    }
}

private final class AOTWorkerChild {
    typealias Submit = @convention(c) (UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CChar>,
        UnsafePointer<UnsafePointer<CChar>?>, UnsafeRawPointer?, Int, CInt, CInt, CInt,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<CInt>) -> CInt
    typealias Reap = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<CInt>) -> CInt
    typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Void
    let handle: UnsafeMutableRawPointer
    let reap: Reap
    let release: Release
    var waitStatus: CInt?

    init(handle: UnsafeMutableRawPointer, reap: Reap, release: Release) {
        self.handle = handle
        self.reap = reap
        self.release = release
    }

    deinit { release(handle) }
}

private func withAOTCStringVector<T>(_ strings: [String],
    _ body: (UnsafePointer<UnsafePointer<CChar>?>) throws -> T) throws -> T {
    var entries: [UnsafePointer<CChar>?] = []
    defer { for entry in entries { free(UnsafeMutablePointer(mutating: entry)) } }
    for string in strings {
        guard !string.utf8.contains(0) else { throw WASIAbi.Errno.EINVAL }
        guard let copy = strdup(string) else { throw WASIAbi.Errno.ENOMEM }
        entries.append(UnsafePointer(copy))
    }
    entries.append(nil)
    return try entries.withUnsafeBufferPointer { try body($0.baseAddress!) }
}

private func withHeldAOTBytes<T>(_ bytes: UnsafeRawBufferPointer, _ body: (CInt) throws -> T) throws -> T {
    var template = Array((NSTemporaryDirectory() + "/ashell-aot.XXXXXX").utf8CString)
    guard mkdtemp(&template) != nil else { throw aotErrno(errno) }
    let directory = String(cString: template)
    defer { _ = rmdir(directory) }
    let path = directory + "/held"
    let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw aotErrno(errno) }
    defer { _ = close(fd) }
    if unlink(path) != 0 {
        let error = aotErrno(errno)
        _ = unlink(path)
        throw error
    }
    var offset = 0
    while offset < bytes.count {
        let written = pwrite(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, off_t(offset))
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { throw written < 0 ? aotErrno(errno) : WASIAbi.Errno.EIO }
        offset += written
    }
    return try body(fd)
}

private final class IndexedWorkerChildren {
    var receipts: [CInt: AOTWorkerChild] = [:]

    func submit(wasi: WASIBridgeToHost, arguments: [String], environment: [String],
                image: UnsafeRawBufferPointer, checkpoint: UnsafeRawBufferPointer) throws -> CInt {
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        guard let submit = dlsym(global, "ashell_worker_submit_indexed_fork"),
              let reap = dlsym(global, "ashell_worker_reap_indexed_fork"),
              let release = dlsym(global, "ashell_worker_release_indexed_fork") else { throw WASIAbi.Errno.ENOTSUP }
        return try WorkerDescriptors.withoutCancellation {
            try wasi.withExactProcessSnapshot { entries, cwd in
                // ashell_process_grant_slot: three 32-bit C ints then an aligned C pointer.
                let labelOffset = 16, stride = 24
                let slots = UnsafeMutableRawBufferPointer.allocate(byteCount: entries.count * stride, alignment: 8)
                defer { slots.deallocate() }
                var labels: [UnsafeMutablePointer<CChar>] = []
                defer { for label in labels { free(label) } }
                for (index, entry) in entries.enumerated() {
                    guard let slot = CInt(exactly: entry.slot) else { throw WASIAbi.Errno.EBADF }
                    let at = index * stride
                    var flags: CInt = entry.closeOnExec ? FD_CLOEXEC : 0
                    var label: UnsafeMutablePointer<CChar>?
                    if case .directory(let name) = entry.kind {
                        flags |= 0x100
                        if let name {
                            guard let copy = strdup(name) else { throw WASIAbi.Errno.ENOMEM }
                            labels.append(copy)
                            label = copy
                        }
                    } else if let access = entry.guestAccess {
                        flags |= 0x200 | (CInt(access.rawValue) << 10)
                    }
                    slots.storeBytes(of: entry.descriptor, toByteOffset: at, as: CInt.self)
                    slots.storeBytes(of: slot, toByteOffset: at + 4, as: CInt.self)
                    slots.storeBytes(of: flags, toByteOffset: at + 8, as: CInt.self)
                    slots.storeBytes(of: UInt(bitPattern: label), toByteOffset: at + labelOffset, as: UInt.self)
                }
                return try withAOTCStringVector(arguments) { arguments in
                    try withAOTCStringVector(environment) { environment in
                        try withHeldAOTBytes(image) { imageFD in
                            try withHeldAOTBytes(checkpoint) { checkpointFD in
                                var handle: UnsafeMutableRawPointer?
                                var pid: CInt = 0
                                let result = FileManager.default.currentDirectoryPath.withCString { path in
                                    unsafeBitCast(submit, to: AOTWorkerChild.Submit.self)(arguments, path, environment,
                                        slots.baseAddress, entries.count, cwd ?? -1, imageFD, checkpointFD, &handle, &pid)
                                }
                                guard result == 0, let handle else {
                                    throw result == 0 ? WASIAbi.Errno.EIO : aotErrno(result)
                                }
                                let child = AOTWorkerChild(handle: handle, reap: unsafeBitCast(reap, to: AOTWorkerChild.Reap.self),
                                    release: unsafeBitCast(release, to: AOTWorkerChild.Release.self))
                                // The app publishes a positive, reserved PID only after commit.
                                // A retained receipt keeps that ID live until it is reaped or released.
                                guard pid > 0, receipts[pid] == nil else { throw WASIAbi.Errno.EIO }
                                receipts[pid] = child
                                return pid
                            }
                        }
                    }
                }
            }
        }
    }

}

private final class AOTHost {
    let wasi: WASIBridgeToHost
    let fork: IndexedWasmKitFork?
    let arguments: [String]
    let environment: [String]
    let hasCwd: Bool
    let preview1: [String: WASIHostFunction<AOTMemory>]
    private let workerChildren = IndexedWorkerChildren()
    private var children: [CInt: AOTWorkerChild] {
        get { workerChildren.receipts }
        set { workerChildren.receipts = newValue }
    }

    init(wasi: WASIBridgeToHost, fork: IndexedWasmKitFork?, arguments: [String], environment: [String], hasCwd: Bool) {
        self.wasi = wasi
        self.fork = fork
        self.arguments = arguments
        self.environment = environment
        self.hasCwd = hasCwd
        preview1 = wasi.wasiHostModules(AOTMemory.self)["wasi_snapshot_preview1"]?.functions ?? [:]
    }

    func submit(image: UnsafeRawBufferPointer, checkpoint: UnsafeRawBufferPointer) throws -> CInt {
        try workerChildren.submit(wasi: wasi, arguments: arguments, environment: environment,
                                  image: image, checkpoint: checkpoint)
    }

    func wait(_ selector: CInt, _ flags: UInt32, _ address: UInt32, in memory: AOTMemory) throws -> CInt {
        guard flags <= 2 else { throw WASIAbi.Errno.EINVAL }
        guard selector > 0 || selector == -1 else { throw WASIAbi.Errno.ENOTSUP }
        if flags != 2 {
            guard address != 0 else { throw WASIAbi.Errno.EFAULT }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: 4) { _ in }
        }
        while true {
            let pids = selector == -1 ? children.keys.sorted() : [selector]
            guard pids.contains(where: { children[$0] != nil }) else { throw WASIAbi.Errno.ECHILD }
            for pid in pids {
                guard let child = children[pid] else { continue }
                if child.waitStatus == nil {
                    var status: CInt = 0
                    let result = child.reap(child.handle, &status)
                    if result < 0 {
                        children.removeValue(forKey: pid)
                        if result == -ESRCH || result == -ECHILD {
                            if selector == -1 { continue }
                            throw WASIAbi.Errno.ECHILD
                        }
                        throw aotErrno(-result)
                    }
                    if result == 1 { child.waitStatus = status }
                }
                guard let status = child.waitStatus else { continue }
                if flags != 2 {
                    try write([UInt32(bitPattern: status)], at: address, in: memory)
                    children.removeValue(forKey: pid)
                }
                return pid
            }
            guard !children.isEmpty else { throw WASIAbi.Errno.ECHILD }
            if flags != 0 { return 0 }
            usleep(20_000)
        }
    }

    private func write(_ words: [UInt32], at address: UInt32, in memory: AOTMemory) throws {
        guard address != 0 else { throw WASIAbi.Errno.EFAULT }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: words.count * 4) { buffer in
            for (index, word) in words.enumerated() {
                withUnsafeBytes(of: word.littleEndian) { bytes in
                    buffer.baseAddress!.advanced(by: index * 4).copyMemory(from: bytes.baseAddress!, byteCount: 4)
                }
            }
        }
    }

    func invoke(_ name: String, _ args: [UInt32], in memory: AOTMemory) throws -> CInt {
        switch (name, args.count) {
        case ("process_dup", 2): return try wasi.duplicateProcessDescriptor(args[0], minimum: args[1])
        case ("process_dup2", 2): try wasi.duplicateProcessDescriptor(args[0], to: args[1]); return 0
        case ("process_fd_flags", 2): return try wasi.processDescriptorFlags(args[0], value: CInt(bitPattern: args[1]))
        case ("process_pipe", 1):
            guard args[0] != 0 else { throw WASIAbi.Errno.EFAULT }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(args[0]), count: 8) { _ in }
            let pair = try wasi.createProcessPipe()
            try write([UInt32(pair.read), UInt32(pair.write)], at: args[0], in: memory)
            return 0
        case ("process_identity", 1):
            try write([getuid(), geteuid(), getgid(), getegid()], at: args[0], in: memory)
            return 0
        case ("process_wait", 3): return try wait(CInt(bitPattern: args[0]), args[1], args[2], in: memory)
        case ("process_has_cwd", 0): return hasCwd ? 1 : 0
        case ("process_control", 3):
            typealias Control = @convention(c) (CInt, CInt, CInt) -> CInt
            guard let control = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_worker_process_control") else {
                throw WASIAbi.Errno.ENOTSUP
            }
            let result = unsafeBitCast(control, to: Control.self)(CInt(bitPattern: args[0]), CInt(bitPattern: args[1]), CInt(bitPattern: args[2]))
            guard result >= 0 else { throw aotErrno(-result) }
            return result
        default: throw WASIAbi.Errno.ENOTSUP
        }
    }
}

public typealias AOTEntry = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer?) -> CInt

@_cdecl("ashell_aot_host_run")
public func ashell_aot_host_run(_ argc: CInt, _ argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?,
    _ envp: UnsafePointer<UnsafePointer<CChar>?>?, _ state: UnsafeMutableRawPointer?,
    _ records: UnsafePointer<CInt>?, _ labels: UnsafePointer<UnsafePointer<CChar>?>?, _ count: Int, _ cwd: CInt,
    _ context: UnsafeMutableRawPointer?, _ entry: AOTEntry) -> CInt {
    guard (1...256).contains(argc), let arguments = convertCArguments(argc: argc, argv: argv) else { return 126 }
    do {
        let fork = state.map { Unmanaged<IndexedWasmKitFork>.fromOpaque($0).takeUnretainedValue() }
        // NULL records with zero count are an empty exact grant, even for a fresh root.
        let exact = try decodeExactGrant(records, labels, count, cwd)
        var environment: [String: String] = [:]
        var environmentEntries: [String] = []
        if let envp {
            var index = 0
            while let item = envp[index] {
                guard index < 256, let entry = String(validatingUTF8: item) else { return 126 }
                let pair = entry.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard pair.count == 2, !pair[0].isEmpty else { return 126 }
                let key = String(pair[0])
                guard environment[key] == nil else { return 126 }
                environment[key] = String(pair[1])
                environmentEntries.append(entry)
                index += 1
            }
        }
        return try WorkerDescriptors.run(arguments: arguments, environment: environment, exact: exact) { wasi, _ in
            let host = AOTHost(wasi: wasi, fork: fork, arguments: arguments, environment: environmentEntries, hasCwd: cwd >= 0)
            return withExtendedLifetime(host) { entry(Unmanaged.passUnretained(host).toOpaque(), context) }
        }
    } catch { return 126 }
}

@_cdecl("ashell_aot_host_call")
public func ashell_aot_host_call(_ context: UnsafeMutableRawPointer, _ base: UnsafeMutableRawPointer?, _ count: Int,
    _ module: UnsafePointer<CChar>, _ name: UnsafePointer<CChar>, _ arguments: UnsafePointer<UInt64>?, _ arity: UInt32) -> UInt32 {
    let module = String(cString: module), name = String(cString: name)
    let process = module == "ashell_v1"
    func error(_ code: WASIAbi.Errno) -> UInt32 {
        process ? 0 &- UInt32(code.rawValue) : UInt32(code.rawValue)
    }
    // The fork store has a smaller wire limit; ordinary imports support all wasm32 memory.
    guard (0...(Int(UInt32.max) + 1)).contains(count), count == 0 || base != nil,
          arity <= 10, arity == 0 || arguments != nil else { return error(.EINVAL) }
    let memory = AOTMemory(bytes: .init(start: base, count: count))
    let args = UnsafeBufferPointer(start: arguments, count: Int(arity))
    let host = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue()
    do {
        if process {
            let words = args.compactMap(UInt32.init(exactly:))
            guard words.count == args.count else { return error(.EINVAL) }
            return UInt32(bitPattern: try host.invoke(name, words, in: memory))
        }
        guard module == "wasi_snapshot_preview1", name != "proc_exit", let function = host.preview1[name],
              function.type.parameters.count == args.count else { return error(.ENOTSUP) }
        let values: [Value] = zip(function.type.parameters, args).compactMap { type, bits in
            switch type {
            case .i32: return UInt32(exactly: bits).map(Value.i32)
            case .i64: return .i64(bits)
            default: return nil
            }
        }
        guard values.count == args.count else { return error(.EINVAL) }
        let result = try function.implementation(memory, values)
        if result.count == 1, case .i32(let code) = result[0] { return code }
        return error(.EIO)
    } catch let code as WASIAbi.Errno { return error(code) }
    catch _ { return error(.EIO) }
}

@_cdecl("ashell_aot_host_submit")
public func ashell_aot_host_submit(_ context: UnsafeMutableRawPointer, _ image: UnsafePointer<UInt8>, _ imageSize: Int,
    _ checkpoint: UnsafePointer<UInt8>, _ checkpointSize: Int) -> CInt {
    guard (8...64 * 1024 * 1024).contains(imageSize),
          (16...16 + ForkStoreSnapshot.maximumWireSize).contains(checkpointSize) else { return -28 }
    let host = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue()
    do {
        return try host.submit(image: .init(start: image, count: imageSize), checkpoint: .init(start: checkpoint, count: checkpointSize))
    } catch let code as WASIAbi.Errno { return -CInt(code.rawValue) }
    catch { return -29 }
}

public typealias AOTRestore = @convention(c) (UnsafeMutableRawPointer?, UnsafeRawPointer?, Int,
    UnsafePointer<UInt64>?, UnsafePointer<UInt8>?, Int, UnsafePointer<UInt32>?, Int,
    UnsafePointer<UInt32>?, Int, UInt32, UInt32, UInt32) -> CInt

@_cdecl("ashell_aot_host_restore")
public func ashell_aot_host_restore(_ context: UnsafeMutableRawPointer, _ instance: UnsafeMutableRawPointer?, _ restore: AOTRestore) -> CInt {
    guard let fork = Unmanaged<AOTHost>.fromOpaque(context).takeUnretainedValue().fork else { return ENOENT }
    return fork.snapshot.withProjection { memory, globals, tables in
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
                        restore(instance, memory.baseAddress, memory.count, values.baseAddress, types.baseAddress,
                            values.count, ends.baseAddress, ends.count, functions.baseAddress, functions.count,
                            fork.data, fork.length, fork.stack)
                    }
                }
            }
        }
    }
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
        guard image.map({ $0 >= 0 }) ?? (fork != nil) else { throw POSIXError(.EINVAL) }
        let grant = try decodeExactGrant(records, labels, count, cwd)
        return runWasmKit(argc: argc, argv: argv, image: image, exact: grant, fork: fork)
    } catch {
        fputs("wasmkit: invalid exact process grant: \(error)\n", thread_stderr)
        return 126
    }
}

private func decodeExactGrant(
    _ records: UnsafePointer<CInt>?, _ labels: UnsafePointer<UnsafePointer<CChar>?>?, _ count: Int, _ cwd: CInt
) throws -> WorkerDescriptors.ExactGrant {
    guard cwd >= -1, (0...256).contains(count), count == 0 || (records != nil && labels != nil) else {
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
    return (entries, cwd)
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

private func checkedIndexedImage(_ module: Module, bytes: [UInt8]) throws -> [UInt8]? {
    guard module.exports.contains(where: { $0.name == "__ashell_fork_v1_memory" }) else { return nil }
    try module.validateIndexedForkProjection()
    return bytes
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
        let indexedImage: [UInt8]?
        if let fork {
            module = fork.module
            indexedImage = fork.bytes
        } else if let image {
            let bytes = try readHeldProcessFile(image)
            module = try parseWasm(bytes: bytes)
            indexedImage = try checkedIndexedImage(module, bytes: bytes)
        } else {
            let input = try parseWasm(filePath: args[1])
            if input.exports.contains(where: { $0.name == "__ashell_fork_v1_memory" }) {
                let descriptor = open(args[1], O_RDONLY | O_CLOEXEC)
                guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { _ = close(descriptor) }
                let bytes = try readHeldProcessFile(descriptor)
                module = try parseWasm(bytes: bytes)
                indexedImage = try checkedIndexedImage(module, bytes: bytes)
            } else {
                module = input
                indexedImage = nil
            }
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
                let process = ProcessBridge(image: indexedImage, arguments: args,
                                            environment: environment.map { "\($0.key)=\($0.value)" })
                process.link(to: &imports, store: store)
                let instance: Instance
                if let fork { instance = try fork.restore(store: store, imports: imports) }
                else { instance = try module.instantiate(store: store, imports: imports) }
                return try process.run(instance, wasi: wasi, restored: fork)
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



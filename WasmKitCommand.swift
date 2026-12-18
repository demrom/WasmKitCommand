//
//  WasmKitCommand.swift
//  WasmKitCommand
//
//  Created by Nicolas Holzschuch on 02/07/2026.
//
@_spi(WASIPlatform) @_spi(OnlyForCLI) internal import WasmKit
internal import WasmKitWASI
@_spi(WASIPlatform) internal import WASI
internal import WAT
import CryptoKit
import Foundation
import JavaScriptCore
internal import SystemPackage
import ios_system

private func commandEnvironment(_ entries: [String]) -> [String: String] {
    var environment: [String: String] = [:]
    for entry in entries {
        if let equals = entry.firstIndex(of: "="), equals != entry.startIndex {
            environment[String(entry[..<equals])] = String(entry[entry.index(after: equals)...])
        }
    }
    return environment
}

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
            cleanup.releaseSceneInput?()
        }
        return error == 0 ? key : nil
    }()

    private var bridges: [WASIBridgeToHost] = []
    private var releaseSceneInput: (() -> Void)?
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

    private static func claimSceneInput(global: UnsafeMutableRawPointer?) throws -> WorkerDescriptors? {
        typealias Claim = @convention(c) (CInt) -> UnsafeMutableRawPointer?
        typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Void
        guard let input = thread_stdin,
              let claim = dlsym(global, "ashell_scene_claim_wasm_input"),
              let release = dlsym(global, "ashell_scene_release_wasm_input") else { return nil }
        let cleanup = try cleanupForCurrentThread()
        guard cleanup.releaseSceneInput == nil,
              let token = unsafeBitCast(claim, to: Claim.self)(fileno(input)) else { return nil }
        cleanup.releaseSceneInput = { unsafeBitCast(release, to: Release.self)(token) }
        return cleanup
    }

    private enum Defaults {
        case legacy, streams, exact
    }

    typealias ExactGrant = (entries: [WASIBridgeToHost.InheritedDescriptor], cwd: CInt)

    static func run<Result>(
        arguments: [String], environment: [String: String], exact: ExactGrant? = nil,
        indexedSceneRoot: Bool = false, _ body: (WASIBridgeToHost, Bool) throws -> Result
    ) throws -> Result {
        if indexedSceneRoot && exact == nil {
            typealias OpenPreopens = @convention(c) (UnsafeMutablePointer<CInt>, UnsafeMutablePointer<CInt>) -> CInt
            let global = UnsafeMutableRawPointer(bitPattern: -2)
            if let symbol = dlsym(global, "ashell_scene_open_indexed_preopens") {
                var cwd: CInt = -1
                var root: CInt = -1
                let error = unsafeBitCast(symbol, to: OpenPreopens.self)(&cwd, &root)
                guard error == 0 else { throw POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO) }
                var entries: [WASIBridgeToHost.InheritedDescriptor] = []
                for (slot, stream) in [thread_stdin, thread_stdout, thread_stderr].enumerated() {
                    if let stream, fileno(stream) >= 0 {
                        entries.append(.init(descriptor: fileno(stream), slot: UInt32(slot), closeOnExec: false))
                    }
                }
                entries.append(.init(descriptor: cwd, slot: 3, closeOnExec: false, kind: .directory(preopen: ".")))
                entries.append(.init(descriptor: root, slot: 4, closeOnExec: false, kind: .directory(preopen: "/")))
                // The SDK resolves absolute paths through a separate retained
                // grant. Keep 3 and 4 for binaries using Preview 1 discovery.
                entries.append(.init(descriptor: root, slot: WASIBridgeToHost.processRootRecordSlot,
                                     closeOnExec: false, kind: .directory(preopen: "/")))
                defer { close(root); close(cwd) }
                let cleanup = try withoutCancellation {
                    try claimSceneInput(global: global)
                }
                defer {
                    withoutCancellation {
                        let release = cleanup?.releaseSceneInput
                        cleanup?.releaseSceneInput = nil
                        release?()
                    }
                }
                return try run(arguments: arguments, environment: environment, exact: (entries, cwd), body)
            }
        }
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

private func heldFileSize(_ descriptor: CInt, limit: Int) throws -> Int {
    var attributes = stat()
    guard fstat(descriptor, &attributes) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    guard attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size > 0 else { throw POSIXError(.ENOEXEC) }
    guard attributes.st_size <= limit else { throw POSIXError(.EFBIG) }
    return Int(attributes.st_size)
}

private func readHeldProcessFile(_ descriptor: CInt, limit: Int = 64 * 1024 * 1024) throws -> [UInt8] {
    try readHeldBytes(descriptor, range: 0..<heldFileSize(descriptor, limit: limit))
}

private func readHeldBytes(_ descriptor: CInt, range: Range<Int>) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: range.count)
    try bytes.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < buffer.count {
            let count = pread(descriptor, buffer.baseAddress!.advanced(by: offset), buffer.count - offset, off_t(range.lowerBound + offset))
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
    private let libraryRecords: [UInt8]
    let sourceImage: [UInt8]?
    let module: Module
    let digest: [UInt8]
    let snapshot: ForkStoreSnapshot
    let data: UInt32
    let length: UInt32
    let stack: UInt32

    init(image: CInt, continuation: CInt, aotDigest: UnsafeBufferPointer<UInt8>? = nil,
         javaScript: Bool = false) throws {
        let bytes = try readHeldProcessFile(image)
        // A restored interpreter can fork again. Keep the validated image
        // rather than reading a changed path or a borrowed descriptor.
        sourceImage = aotDigest == nil ? bytes : nil
        digest = Array(SHA256.hash(data: bytes))
        if let aotDigest, !digest.elementsEqual(aotDigest) { throw POSIXError(.ENOEXEC) }
        module = try parseWasm(bytes: bytes)
        let size = try heldFileSize(continuation, limit: 16 + ForkStoreSnapshot.maximumWireSize)
        guard size >= 24 else { throw POSIXError(.ENOEXEC) }
        let envelope = try readHeldBytes(continuation, range: 0..<24)
        let magic = javaScript ? "ASJ1" : (aotDigest == nil ? "ASW1" : "ASA1")
        guard envelope.prefix(4).elementsEqual(magic.utf8) else { throw POSIXError(.ENOEXEC) }
        func frame(_ offset: Int) -> UInt32 {
            envelope.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
        }
        data = frame(4)
        length = frame(8)
        stack = frame(12)
        let records = try InterpreterLibraries.recordRange(envelope.dropFirst(16), size: size)
        guard records.isEmpty || magic == "ASW1" else { throw POSIXError(.ENOEXEC) }
        libraryRecords = try readHeldBytes(continuation, range: records)
        let identity = InterpreterLibraries.identity(digest, libraryRecords)
        let start = records.upperBound
        if magic == "ASW1" {
            // Freeze the borrowed continuation before admission. Copying an entire
            // Perl image and its heap into arrays exceeds the device worker limit.
            snapshot = try ForkStoreSnapshot.decodeFile(continuation, offset: start, count: size - start,
                imageSHA256: identity, temporaryDirectory: NSTemporaryDirectory())
        } else {
            snapshot = try ForkStoreSnapshot.decode(readHeldBytes(continuation, range: start..<size), imageSHA256: identity)
        }
        try snapshot.validateAsyncifyRewind(data: data, length: length, stackPointer: stack)
    }

    func restore(store: Store, imports: Imports, libraries: InterpreterLibraries) throws -> Instance {
        let instance = try module.restoreIndexedForkStore(snapshot,
            imageSHA256: InterpreterLibraries.identity(digest, libraryRecords), store: store, imports: imports) {
                try libraries.restore(self.libraryRecords, in: $0)
            }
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

// Side modules have the same guest privileges as the executable. The guest
// opens its own files. No host paths or native libraries cross this boundary.
private final class InterpreterLibraries {
    private static let marker = Array("DLK1".utf8)
    private(set) var links: [DynamicLibrary.Link] = []
    private(set) var linking = false
    private(set) var records: [UInt8] = []
    private static let limit = 4 * 1024 * 1024

    static func recordRange(_ header: ArraySlice<UInt8>, size: Int) throws -> Range<Int> {
        guard header.starts(with: marker) else { return 16..<16 }
        guard header.count == 8 else { throw POSIXError(.ENOEXEC) }
        let count = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self))) }
        guard count > 0, count <= limit, count < size - 24 else { throw POSIXError(.ENOEXEC) }
        return 24..<(24 + count)
    }

    static func identity(_ digest: [UInt8], _ records: [UInt8]) -> [UInt8] {
        guard !records.isEmpty else { return digest }
        var hash = SHA256()
        hash.update(data: digest)
        hash.update(data: records)
        return Array(hash.finalize())
    }

    func append(to bytes: inout [UInt8]) {
        guard !records.isEmpty else { return }
        bytes += Self.marker
        withUnsafeBytes(of: UInt32(records.count).littleEndian) { bytes.append(contentsOf: $0) }
        bytes += records
    }

    func restore(_ bytes: [UInt8], in main: Instance) throws -> [DynamicLibrary.Link] {
        var rest = bytes[...]
        while !rest.isEmpty {
            guard links.count < 64, rest.count >= 12 else { throw POSIXError(.ENOEXEC) }
            func word(_ offset: Int) -> UInt32 {
                rest.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            }
            let size = Int(word(0)), base = word(4), slot = word(8)
            guard size > 0, size <= rest.count - 12 else { throw POSIXError(.ENOEXEC) }
            let module = try parseWasm(bytes: Array(rest.dropFirst(12).prefix(size)))
            let library = try DynamicLibrary(module: module)
            links.append(try library.link(to: main, memoryBase: base, tableBase: slot))
            rest = rest.dropFirst(12 + size)
        }
        records = bytes
        return links
    }

    func define(in imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "library_open",
            Function(store: store, parameters: [.i32, .i32], results: [.i32]) { [weak self] caller, args in
                guard let self, let main = caller.instance, let memory = main.exports[memory: "memory"],
                    let allocate = main.exports[function: "malloc"], !self.linking, self.links.count < 64,
                    args[1].i32 > 0, self.records.count + Int(args[1].i32) + 12 <= Self.limit
                else { return [.i32(0)] }
                self.linking = true
                defer { self.linking = false }
                let bytes = try memory.withUnsafeBufferPointer(offset: UInt(args[0].i32), count: Int(args[1].i32)) { Array($0) }
                let library = try DynamicLibrary(module: parseWasm(bytes: bytes))
                let size = UInt64(library.memorySize) + UInt64(library.memoryAlignment) - 1
                guard size <= Self.limit, let result = try allocate.invoke([.i32(UInt32(max(1, size)))]).first,
                    case .i32(let raw) = result, raw > 0 else { return [.i32(0)] }
                let mask = library.memoryAlignment - 1
                let base = (raw &+ mask) & ~mask
                guard base >= raw else { throw POSIXError(.EOVERFLOW) }
                let link = try library.link(to: main, memoryBase: base)
                for name in ["__wasm_apply_data_relocs", "__wasm_call_ctors"] {
                    _ = try link.instance.exports[function: name]?.invoke()
                }
                for value in [UInt32(bytes.count), base, link.tableBase] {
                    withUnsafeBytes(of: value.littleEndian) { self.records.append(contentsOf: $0) }
                }
                self.records += bytes
                self.links.append(link)
                return [.i32(UInt32(self.links.count))]
            })
        imports.define(module: "ashell_v1", name: "library_symbol",
            Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { [weak self] caller, args in
                let index = Int(args[0].i32) - 1
                guard let self, self.links.indices.contains(index), let memory = caller.instance?.exports[memory: "memory"],
                    args[2].i32 <= 4096 else { return [.i32(0)] }
                let name = try memory.withUnsafeBufferPointer(offset: UInt(args[1].i32), count: Int(args[2].i32)) {
                    String(bytes: $0, encoding: .utf8)
                }
                guard let name else { return [.i32(0)] }
                return [.i32((try? self.links[index].bind(name)) ?? 0)]
            })
    }
}

private final class InterpreterParentFork {
    private struct Frame {
        let data: UInt32
        let length: UInt32
        let stack: UInt32
    }

    private let image: [UInt8]
    private let digest: [UInt8]
    private let host: AOTHost
    private let libraries: InterpreterLibraries
    private var pending: Frame?
    private var result: CInt?

    init(resuming fork: IndexedWasmKitFork, host: AOTHost, libraries: InterpreterLibraries) throws {
        guard let image = fork.sourceImage else { throw POSIXError(.ENOEXEC) }
        self.image = image
        digest = fork.digest
        self.host = host
        self.libraries = libraries
        pending = Frame(data: fork.data, length: fork.length, stack: fork.stack)
        result = 0
    }

    init(image: [UInt8], host: AOTHost, libraries: InterpreterLibraries) {
        self.libraries = libraries
        self.image = image
        digest = Array(SHA256.hash(data: Data(image)))
        self.host = host
    }

    func link(to imports: inout Imports, store: Store) {
        imports.define(module: "ashell_v1", name: "process_fork",
            Function(store: store, parameters: [.i32, .i32], results: [.i32]) { [weak self] caller, args in
                guard let self else { throw POSIXError(.ENOEXEC) }
                let result = try self.capture(caller, data: args[0].i32, length: args[1].i32)
                return [.i32(UInt32(bitPattern: result))]
            })
    }

    private func capture(_ caller: borrowing Caller, data: UInt32, length: UInt32) throws -> CInt {
        guard !libraries.linking else { return -58 }
        guard let exports = caller.instance?.exports,
              let state = exports[function: "asyncify_get_state"] else { return -58 }
        if let result {
            guard let pending, pending.data == data, pending.length == length,
                  try state.invoke() == [.i32(2)], let stop = exports[function: "asyncify_stop_rewind"] else {
                throw POSIXError(.ENOEXEC)
            }
            try stop.invoke()
            self.pending = nil
            self.result = nil
            return result
        }
        guard let memory = exports[memory: "memory"], exports[memory: "__ashell_fork_v1_memory"] != nil,
              let stack = exports[global: "__stack_pointer"] else { return -58 }
        // Rewind needs a writable i32 stack pointer. Check before submitting
        // a child, even if a guest exports a malformed fork profile.
        guard case .i32(let savedStack) = stack.value else { return -28 }
        do { try stack.assign(.i32(savedStack)) }
        catch { return -28 }
        let frameEnd = UInt64(data) + UInt64(length)
        guard pending == nil, data > 0, data % 4 == 0, (8...65544).contains(length),
              frameEnd <= UInt64(memory.byteCount), frameEnd <= UInt64(UInt32.max), savedStack <= memory.byteCount,
              try state.invoke() == [.i32(0)], let unwind = exports[function: "asyncify_start_unwind"] else { return -28 }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(data), count: 8) {
            $0.storeBytes(of: (data + 8).littleEndian, as: UInt32.self)
            $0.storeBytes(of: UInt32(frameEnd).littleEndian, toByteOffset: 4, as: UInt32.self)
        }
        pending = Frame(data: data, length: length, stack: savedStack)
        try unwind.invoke([.i32(data)])
        return 0
    }

    func run(_ instance: Instance) throws -> UInt32 {
        if let frame = pending {
            guard let rewind = instance.exports[function: "asyncify_start_rewind"] else { throw POSIXError(.ENOEXEC) }
            try rewind.invoke([.i32(frame.data)])
        }
        var status = try host.wasi.start(instance)
        guard result == nil else { throw POSIXError(.ENOEXEC) }
        while let frame = pending {
            let exports = instance.exports
            guard result == nil, let state = exports[function: "asyncify_get_state"],
                  try state.invoke() == [.i32(1)], let stop = exports[function: "asyncify_stop_unwind"],
                  let rewind = exports[function: "asyncify_start_rewind"],
                  let stack = exports[global: "__stack_pointer"] else { throw POSIXError(.ENOEXEC) }
            try stop.invoke()
            do {
                let snapshot = try instance.captureIndexedForkStore(
                    imageSHA256: InterpreterLibraries.identity(digest, libraries.records), libraries: libraries.links)
                try snapshot.validateAsyncifyRewind(data: frame.data, length: frame.length, stackPointer: frame.stack)
                var bytes = Array("ASW1".utf8)
                for word in [frame.data, frame.length, frame.stack] {
                    var little = word.littleEndian
                    withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
                }
                libraries.append(to: &bytes)
                bytes += snapshot.encode()
                guard bytes.count <= 16 + ForkStoreSnapshot.maximumWireSize else { throw POSIXError(.E2BIG) }
                result = try image.withUnsafeBytes { image in
                    try bytes.withUnsafeBytes { snapshot in try host.submit(image: image, checkpoint: snapshot) }
                }
            } catch let error as WASIAbi.Errno {
                result = -CInt(error.rawValue)
            } catch {
                result = -58
            }
            try stack.assign(.i32(frame.stack))
            try rewind.invoke([.i32(frame.data)])
            status = try host.wasi.start(instance)
            guard result == nil else { throw POSIXError(.ENOEXEC) }
        }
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
            let host = AOTHost(wasi: bridge, fork: fork, arguments: [], environment: [])
            let runner = InterpreterImages(host: host, tty: TTYBridge(), exact: true, allowHostTTY: false)
            _ = try runner.prepare(fork.module, source: nil, continuation: fork, replacement: false)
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

private func changeProcessDirectory(_ wasi: WASIBridgeToHost, _ memory: some GuestMemory,
                                    slot: UInt32, offset: UInt32, length: UInt32) throws {
    guard length != 0 else { throw WASIAbi.Errno.ENOENT }
    guard length < PATH_MAX else { throw WASIAbi.Errno.ENAMETOOLONG }
    let path: String
    do {
        path = try memory.withUnsafeMutableBufferPointer(offset: UInt(offset), count: Int(length)) { bytes in
            guard let path = String(bytes: bytes, encoding: .utf8) else { throw WASIAbi.Errno.EILSEQ }
            return path
        }
    } catch is Trap {
        throw WASIAbi.Errno.EFAULT
    }
    try wasi.changeProcessDirectory(directory: slot, path: path)
}

private func processTerminal(_ wasi: WASIBridgeToHost, _ memory: some GuestMemory,
                             operation: UInt32, slot: UInt32, value: UInt32, pointer: UInt32) throws -> Int32 {
    guard operation <= 3 else { throw WASIAbi.Errno.EINVAL }
    typealias Control = @convention(c) (CInt, CInt, CInt, UnsafeMutableRawPointer?) -> CInt
    guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_process_tty_v1") else {
        throw WASIAbi.Errno.ENOTSUP
    }
    let control = unsafeBitCast(symbol, to: Control.self)
    let result = try WorkerDescriptors.withoutCancellation {
        let fd = try wasi.duplicateProcessFile(at: slot)
        defer { close(fd) }
        if operation >= 2 { return control(fd, CInt(operation), CInt(bitPattern: value), nil) }
        guard pointer != 0 else { throw WASIAbi.Errno.EFAULT }
        do {
            return try memory.withUnsafeMutableBufferPointer(offset: UInt(pointer), count: 44) {
                control(fd, CInt(operation), CInt(bitPattern: value), $0.baseAddress)
            }
        } catch is Trap {
            throw WASIAbi.Errno.EFAULT
        }
    }
    guard result >= 0 else { throw aotErrno(-result) }
    return result
}

private func processControl(_ operation: UInt32, _ target: UInt32, _ value: UInt32) throws -> CInt {
    typealias Control = @convention(c) (CInt, CInt, CInt) -> CInt
    let scope = UnsafeMutableRawPointer(bitPattern: -2)
    // Simulator hosts load the worker into the same process. Only the
    // registered scene can claim this thread's terminal and process group.
    // Only the registered worker owns the guest signal mailbox.
    if operation != 12, let host = dlsym(scope, "ashell_host_process_control") {
        let control = unsafeBitCast(host, to: Control.self)
        let result = control(CInt(bitPattern: operation), CInt(bitPattern: target), CInt(bitPattern: value))
        if result >= 0 { return result }
        guard result == -ENOTSUP else { throw aotErrno(-result) }
    }
    guard let worker = dlsym(scope, "ashell_worker_process_control") else {
        throw WASIAbi.Errno.ENOTSUP
    }
    let control = unsafeBitCast(worker, to: Control.self)
    let result = control(CInt(bitPattern: operation), CInt(bitPattern: target), CInt(bitPattern: value))
    guard result >= 0 else { throw aotErrno(-result) }
    return result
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
    case ENOTTY: return .ENOTTY
    case EPERM: return .EPERM
    case EPIPE: return .EPIPE
    default: return .EIO
    }
}

private final class AOTWorkerChild {
    typealias Submit = @convention(c) (UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CChar>,
        UnsafePointer<UnsafePointer<CChar>?>, UnsafeRawPointer?, Int, CInt, CInt, CInt,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<CInt>) -> CInt
    typealias Spawn = @convention(c) (UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CChar>,
        UnsafePointer<UnsafePointer<CChar>?>, UnsafeRawPointer?, Int, CInt, CInt,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<CInt>) -> CInt
    typealias SpawnWithSetup = @convention(c) (UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CChar>,
        UnsafePointer<UnsafePointer<CChar>?>, UnsafeRawPointer?, Int, CInt, CInt, UnsafePointer<UInt32>,
        UnsafeMutablePointer<UnsafeMutableRawPointer?>, UnsafeMutablePointer<CInt>) -> CInt
    typealias Reap = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<CInt>) -> CInt
    typealias Release = @convention(c) (UnsafeMutableRawPointer) -> Void
    typealias Signal = @convention(c) (UnsafeMutableRawPointer, CInt) -> CInt
    typealias JobEvent = @convention(c) (UnsafeMutableRawPointer, CInt) -> CInt
    let signal: Signal?
    typealias Control = @convention(c) (CInt, CInt, CInt) -> CInt
    let jobEvent: JobEvent?
    let control: Control?
    let handle: UnsafeMutableRawPointer
    let reap: Reap
    let poll: Reap?
    let release: Release
    var waitStatus: CInt?

    init(handle: UnsafeMutableRawPointer, reap: Reap, release: Release, signal: @escaping Signal) {
        self.handle = handle
        self.reap = reap
        self.release = release
        self.signal = signal
        self.jobEvent = nil
        self.control = nil
        self.poll = nil
    }

    init(handle: UnsafeMutableRawPointer, reap: Reap, release: Release, jobEvent: JobEvent?) {
        self.handle = handle
        self.reap = reap
        self.release = release
        self.signal = nil
        self.jobEvent = jobEvent
        let scope = UnsafeMutableRawPointer(bitPattern: -2)
        self.control = dlsym(scope, "ashell_worker_process_control").map { unsafeBitCast($0, to: Control.self) }
        self.poll = dlsym(scope, "ashell_worker_poll_indexed_fork").map { unsafeBitCast($0, to: Reap.self) }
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

private let maximumFileActions = 4096
private let spawnOpenAction: UInt32 = 6
private let spawnActionErrnoBase: CInt = 0x10000
private let spawnTagErrors: UInt32 = 0x8000_0000

private struct ProcessInput<M: GuestMemory> {
    let memory: M

    func string(_ address: UInt32, _ count: UInt32) throws -> String {
        guard count <= 256 * 1024 else { throw WASIAbi.Errno.E2BIG }
        return try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: Int(count)) { bytes in
            guard !bytes.contains(0) else { throw WASIAbi.Errno.EINVAL }
            guard let value = String(bytes: bytes, encoding: .utf8) else { throw WASIAbi.Errno.EILSEQ }
            return value
        }
    }
    func actions(_ address: UInt32, _ length: UInt32, limit: Int = maximumFileActions) throws -> [(UInt32, UInt32, UInt32)] {
        let count = Int(length)
        guard count <= limit else { throw WASIAbi.Errno.E2BIG }
        return try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: count * 12) { bytes in
            (0..<count).map { at in
                (UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at * 12, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at * 12 + 4, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: at * 12 + 8, as: UInt32.self)))
            }
        }
    }
    func openAction(_ address: UInt32) throws -> (path: String, flags: UInt32, mode: UInt32) {
        guard address != 0 else { throw WASIAbi.Errno.EFAULT }
        let fields = try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: 16) { bytes in
            (0..<4).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
        guard fields[1] > 0 else { throw WASIAbi.Errno.ENOENT }
        // WASI libc accepts paths shorter than 4096 bytes. The resolved suffix must fit the host.
        guard fields[1] < 4096 else { throw WASIAbi.Errno.ENAMETOOLONG }
        return (try string(fields[0], fields[1]), fields[2], fields[3])
    }

    func vector(_ address: UInt32, _ count: UInt32) throws -> [String] {
        guard count <= 4096 else { throw WASIAbi.Errno.E2BIG }
        let entries = try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: Int(count) * 8) { bytes in
            (0..<Int(count)).map { index in
                (UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 8, as: UInt32.self)),
                 UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 8 + 4, as: UInt32.self)))
            }
        }
        guard entries.reduce(0, { $0 + UInt64($1.1) }) <= 256 * 1024 else { throw WASIAbi.Errno.E2BIG }
        return try entries.map { try string($0.0, $0.1) }
    }
}

private struct NativeExecReady: Error {}

private final class AOTHost {
    let wasi: WASIBridgeToHost
    let fork: IndexedWasmKitFork?
    var arguments: [String]
    var environment: [String]
    let preview1: [String: WASIHostFunction<AOTMemory>]
    var children: [CInt: AOTWorkerChild] = [:]
    private var subscribedToSignals = false

    init(wasi: WASIBridgeToHost, fork: IndexedWasmKitFork?, arguments: [String], environment: [String]) {
        self.wasi = wasi
        self.fork = fork
        self.arguments = arguments
        self.environment = environment
        preview1 = wasi.wasiHostModules(AOTMemory.self)["wasi_snapshot_preview1"]?.functions ?? [:]
    }

    // Only the child descriptors and executable cross the broker for spawn.
    // Fork additionally transfers a continuation and the original guest image.
    private func submitIndexed(_ entries: [WASIBridgeToHost.InheritedDescriptor], cwd: CInt?,
                               arguments: [String], environment: [String], image: CInt, checkpoint: CInt?,
                               setup: [UInt32]? = nil) throws -> CInt {
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        let symbol: String
        if checkpoint != nil { symbol = "ashell_worker_submit_indexed_fork" }
        else if setup != nil { symbol = "ashell_worker_submit_indexed_spawn_with_setup" }
        else { symbol = "ashell_worker_submit_indexed_spawn" }
        guard let submit = dlsym(global, symbol),
              let reap = dlsym(global, "ashell_worker_reap_indexed_fork"),
              let release = dlsym(global, "ashell_worker_release_indexed_fork") else { throw WASIAbi.Errno.ENOTSUP }
        let jobEvent = dlsym(global, "ashell_worker_wait_indexed_job_event").map { unsafeBitCast($0, to: AOTWorkerChild.JobEvent.self) }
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
        return try withAOTCStringVector(arguments) { argv in
            try withAOTCStringVector(environment) { envp in
                var handle: UnsafeMutableRawPointer?
                var pid: CInt = 0
                let result = FileManager.default.currentDirectoryPath.withCString { path in
                    if let checkpoint {
                        return unsafeBitCast(submit, to: AOTWorkerChild.Submit.self)(argv, path, envp, slots.baseAddress,
                            entries.count, cwd ?? -1, image, checkpoint, &handle, &pid)
                    }
                    if let setup {
                        return setup.withUnsafeBufferPointer { words in
                            unsafeBitCast(submit, to: AOTWorkerChild.SpawnWithSetup.self)(argv, path, envp,
                                slots.baseAddress, entries.count, cwd ?? -1, image, words.baseAddress!, &handle, &pid)
                        }
                    }
                    return unsafeBitCast(submit, to: AOTWorkerChild.Spawn.self)(argv, path, envp, slots.baseAddress,
                        entries.count, cwd ?? -1, image, &handle, &pid)
                }
                guard result == 0, let handle else { throw result == 0 ? WASIAbi.Errno.EIO : aotErrno(result) }
                let child = AOTWorkerChild(handle: handle, reap: unsafeBitCast(reap, to: AOTWorkerChild.Reap.self),
                    release: unsafeBitCast(release, to: AOTWorkerChild.Release.self), jobEvent: jobEvent)
                // A retained receipt keeps the PID reserved until it is reaped or released.
                guard pid > 0, children[pid] == nil else { throw WASIAbi.Errno.EIO }
                children[pid] = child
                return pid
            }
        }
    }

    func submit(image: UnsafeRawBufferPointer, checkpoint: UnsafeRawBufferPointer) throws -> CInt {
        try WorkerDescriptors.withoutCancellation {
            try wasi.withExactProcessSnapshot { entries, cwd in
                try withHeldAOTBytes(image) { imageFD in
                    try withHeldAOTBytes(checkpoint) { checkpointFD in
                        try submitIndexed(entries, cwd: cwd, arguments: arguments, environment: environment,
                                          image: imageFD, checkpoint: checkpointFD)
                    }
                }
            }
        }
    }

    private func spawnImage(_ args: [UInt32], in memory: some GuestMemory) throws -> CInt {
        guard args[4] > 0 else { throw WASIAbi.Errno.EINVAL }
        guard args[9] != 0 else { throw WASIAbi.Errno.EFAULT }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(args[9]), count: 4) { _ in }
        let input = ProcessInput(memory: memory)
        let path = try input.string(args[1], args[2])
        let argv = try input.vector(args[3], args[4])
        let env = try input.vector(args[5], args[6])
        guard env.allSatisfy({ !$0.hasPrefix("=") && $0.contains("=") }) else { throw WASIAbi.Errno.EINVAL }
        // The SDK may append group and signal state after a full list of file actions.
        // Only a valid three-record trailer is exempt from the file action limit.
        let tagsActionErrors = args[8] & spawnTagErrors != 0
        var actions = try input.actions(args[7], args[8] & ~spawnTagErrors, limit: maximumFileActions + 3)
        var setup: [UInt32]?
        if let index = actions.firstIndex(where: { $0.0 == 3 }) {
            guard actions.count - index == 3, actions[index + 1].0 == 4, actions[index + 2].0 == 5 else {
                throw WASIAbi.Errno.EINVAL
            }
            let (_, kind, group) = actions[index]
            guard kind <= 2, group <= Int32.max, kind == 1 || group == 0 else { throw WASIAbi.Errno.EINVAL }
            setup = actions[index...].flatMap { [$0.1, $0.2] }
            actions.removeLast(3)
        }
        guard actions.count <= maximumFileActions else { throw WASIAbi.Errno.E2BIG }
        let pid = try wasi.withProcessExecutable(directory: args[0], path: path) { image in
            do {
                return try withFileActions(actions, input: input) { slots, cwd in
                    let inherited = slots.values.filter { !$0.closeOnExec }.sorted { $0.slot < $1.slot }
                    guard inherited.count <= 256 else { throw WASIAbi.Errno.E2BIG }
                    return try submitIndexed(inherited, cwd: cwd, arguments: ["wasmkit"] + argv, environment: env,
                                             image: image, checkpoint: nil, setup: setup)
                }
            } catch let error as WASIAbi.Errno where tagsActionErrors {
                // Lookup succeeded. The SDK must not search again or fall back
                // to the stock shell after actions or admission failed.
                return -spawnActionErrnoBase - CInt(error.rawValue)
            }
        }
        if pid < 0 { return pid }
        try write([UInt32(bitPattern: pid)], at: args[9], in: memory)
        return 0
    }

    private typealias Descriptor = WASIBridgeToHost.InheritedDescriptor

    private func withFileActions<M: GuestMemory, Result>(
        _ actions: [(UInt32, UInt32, UInt32)], input: ProcessInput<M>, native: Bool = false,
        _ body: ([UInt32: Descriptor], CInt?) throws -> Result
    ) throws -> Result {
        try wasi.withExactProcessSnapshot { entries, cwd in
            var slots = Dictionary(uniqueKeysWithValues: entries.map { ($0.slot, $0) })
            let root = WASIBridgeToHost.processRootRecordSlot
            let limit = slots[root] == nil ? root : WASIBridgeToHost.processRootSelector
            var opened: Set<CInt> = []
            var redirected: Set<UInt32> = []
            defer { for fd in opened { _ = close(fd) } }
            func remove(_ slot: UInt32) {
                guard let removed = slots.removeValue(forKey: slot), opened.contains(removed.descriptor),
                      !slots.values.contains(where: { $0.descriptor == removed.descriptor }) else { return }
                _ = opened.remove(removed.descriptor)
                _ = close(removed.descriptor)
            }
            for (operation, source, target) in actions {
                switch operation {
                case 1:
                    guard source < limit, target < limit, let entry = slots[source] else { throw WASIAbi.Errno.EBADF }
                    let kind: Descriptor.Kind
                    if source != target, case .directory = entry.kind { kind = .directory(preopen: nil) }
                    else { kind = entry.kind }
                    redirected.insert(target)
                    if source != target { remove(target) }
                    slots[target] = .init(descriptor: entry.descriptor, slot: target, closeOnExec: false,
                                          kind: kind, guestAccess: entry.guestAccess)
                case 2:
                    guard source < limit else { throw WASIAbi.Errno.EBADF }
                    remove(source)
                case spawnOpenAction:
                    guard target < limit else { throw WASIAbi.Errno.EBADF }
                    redirected.insert(target)
                    remove(target)
                    let action = try input.openAction(source)
                    let (directory, path) = try spawnOpenPath(action.path, grants: entries, cwd: cwd)
                    let flags = try processOpenFlags(action.flags)
                    let mode = try flags.oflags.contains(.CREAT) ? creationMode(action.mode) : 0
                    let entry = try wasi.openSpawnFile(directory: directory, path: path, oflags: flags.oflags,
                        accessMode: flags.access, fdflags: flags.fdflags, symlinkFollow: flags.follow, mode: mode, target: target)
                    opened.insert(entry.descriptor)
                    slots[target] = entry
                default:
                    throw WASIAbi.Errno.ENOTSUP
                }
            }
            // Stock native commands receive only the three streams today.
            // Intermediate extra slots are valid; silently dropping a final
            // redirection would misrepresent a successful file action.
            if native, redirected.contains(where: { $0 > 2 && slots[$0]?.closeOnExec == false }) {
                throw WASIAbi.Errno.ENOTSUP
            }
            return try body(slots, cwd)
        }
    }

    private func spawnOpenPath(_ path: String, grants: [Descriptor], cwd: CInt?) throws -> (UInt32, String) {
        let root = WASIBridgeToHost.processRootRecordSlot
        guard path.utf8.first == 47 else {
            guard cwd != nil else { throw WASIAbi.Errno.EBADF }
            return (root, path)
        }
        // Match whole guest components without normalizing ".." or the suffix
        // passed to the confined opener (a trailing slash changes open semantics).
        func components(_ value: String) -> [Substring.UTF8View] {
            value.utf8.split(separator: 47).filter { !$0.elementsEqual([46]) }
        }
        let absolute = components(path)
        var best: (slot: UInt32, length: Int, remainder: String)?
        // Closing a child fd must not change which grant resolves an absolute path.
        for entry in grants {
            guard case .directory(let label?) = entry.kind, label.utf8.first == 47 else { continue }
            let prefix = components(label)
            guard absolute.starts(with: prefix, by: { $0.elementsEqual($1) }) else { continue }
            let start = prefix.isEmpty ? path.startIndex : absolute[prefix.count - 1].endIndex
            let relative = String(decoding: path.utf8[start...].drop(while: { $0 == 47 }), as: UTF8.self)
            let slot = entry.slot == root ? WASIBridgeToHost.processRootSelector : entry.slot
            if let best {
                if best.length > prefix.count { continue }
                if best.length == prefix.count, entry.slot != root,
                   best.slot == WASIBridgeToHost.processRootSelector || best.slot <= slot { continue }
            }
            best = (slot, prefix.count, relative.isEmpty ? "." : relative)
        }
        guard let best else { throw WASIAbi.Errno.EACCES }
        return (best.slot, best.remainder)
    }

    func readExec(_ args: [UInt32], in memory: some GuestMemory) throws -> ([UInt8], WASIBridgeToHost.ProcessImageInputs) {
        guard args[4] > 0 else { throw WASIAbi.Errno.EINVAL }
        let input = ProcessInput(memory: memory)
        let path = try input.string(args[1], args[2])
        let arguments = try input.vector(args[3], args[4])
        let environment = try input.vector(args[5], args[6])
        guard environment.allSatisfy({ !$0.hasPrefix("=") && $0.contains("=") }) else { throw WASIAbi.Errno.EINVAL }
        let bytes = try wasi.withProcessExecutable(directory: args[0], path: path) { fd in
            do { return try readHeldProcessFile(fd, limit: 32 * 1024 * 1024) }
            catch let error as POSIXError { throw aotErrno(error.code.rawValue) }
        }
        return (bytes, try .init(arguments: arguments, environment: environment))
    }

    func guestProcessControl(_ operation: UInt32, _ target: UInt32, _ value: UInt32) throws -> CInt {
        let result = try processControl(operation, target, value)
        if operation == 12 { subscribedToSignals = value != 0 }
        return result
    }

    func resetExecSignals() throws {
        // Older brokers reject operation 12 with EINVAL. Only a successful
        // subscription needs draining, and a failed reset must abort exec.
        guard subscribedToSignals else { return }
        _ = try guestProcessControl(12, 0, 0)
    }

    func commitExec(_ inputs: WASIBridgeToHost.ProcessImageInputs) {
        wasi.commitProcessExec(inputs)
        self.arguments = Array(self.arguments.prefix(1)) + inputs.arguments
        self.environment = inputs.environment
    }

    private func nativeStream(_ entry: WASIBridgeToHost.InheritedDescriptor, slot: UInt32) throws -> CInt {
        let needed: FileAccessMode = slot == 0 ? .read : .write
        guard let access = entry.guestAccess, access.contains(needed) else { throw WASIAbi.Errno.EBADF }
        // Native code gets the descriptor itself. A duplicate cannot narrow
        // an O_RDWR backing file to the rights of a restricted guest slot.
        let flags = fcntl(entry.descriptor, F_GETFL)
        guard flags >= 0 else { throw aotErrno(errno) }
        if flags & O_ACCMODE == O_RDWR && access != [.read, .write] { throw WASIAbi.Errno.EBADF }
        return entry.descriptor
    }

    // The worker takes its own copies before the guest unwinds. Its root
    // returns to ios_system to enter the replacement on the existing PID.
    private func stageNativeExec(_ path: String, _ argv: [String], _ env: [String]) throws {
        typealias Stage = @convention(c) (UnsafePointer<CChar>, UnsafePointer<UnsafePointer<CChar>?>,
            UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CInt>, CInt) -> CInt
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_worker_stage_native_exec") else {
            throw WASIAbi.Errno.ENOTSUP
        }
        try WorkerDescriptors.withoutCancellation {
            try wasi.withExactProcessSnapshot { entries, cwd in
                guard let cwd else { throw WASIAbi.Errno.ENOTSUP }
                var streams = [CInt](repeating: -1, count: 3)
                for entry in entries where !entry.closeOnExec {
                    if case .directory = entry.kind { continue }
                    guard entry.slot < 3 else { throw WASIAbi.Errno.ENOTSUP }
                    streams[Int(entry.slot)] = try nativeStream(entry, slot: entry.slot)
                }
                guard !streams.contains(-1) else { throw WASIAbi.Errno.EBADF }
                let error = try withAOTCStringVector(argv) { arguments in
                    try withAOTCStringVector(env) { environment in
                        path.withCString { name in
                            streams.withUnsafeBufferPointer {
                                unsafeBitCast(symbol, to: Stage.self)(name, arguments, environment, $0.baseAddress!, cwd)
                            }
                        }
                    }
                }
                if error != 0 { throw aotErrno(error) }
            }
        }
    }

    private func spawn(_ args: [UInt32], in memory: some GuestMemory, allowExec: Bool) throws -> CInt {
        let flags = args[8], output = args[9]
        let replacing = flags & 4 != 0
        guard flags & ~7 == 0, args[3] != 0, flags & 2 == 0 || args[5] == 0 else { throw WASIAbi.Errno.EINVAL }
        if replacing {
            guard allowExec else { throw WASIAbi.Errno.ENOTSUP }
            guard flags & 2 == 0, args[7] == 0 else { throw WASIAbi.Errno.EINVAL }
        }
        guard output != 0 else { throw WASIAbi.Errno.EFAULT }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(output), count: 4) { _ in }
        let input = ProcessInput(memory: memory)
        let path = try input.string(args[0], args[1])
        let argv = try input.vector(args[2], args[3])
        let env = flags & 2 == 0 ? try input.vector(args[4], args[5]) : environment
        guard env.allSatisfy({ !$0.hasPrefix("=") && $0.contains("=") }) else { throw WASIAbi.Errno.EINVAL }
        if replacing {
            guard !path.isEmpty, flags & 1 != 0 ? !path.contains("/") : path.hasPrefix("/") else {
                throw WASIAbi.Errno.ENOENT
            }
            try stageNativeExec(path, argv, env)
            throw NativeExecReady()
        }
        // argv[0] may be an alias. Only the requested path selects the registered command.
        guard !path.isEmpty else { throw WASIAbi.Errno.ENOENT }
        guard flags & 1 != 0 || path.contains("/") else { throw WASIAbi.Errno.ENOTSUP }
        let tagsActionErrors = args[7] & spawnTagErrors != 0
        let actions = try input.actions(args[6], args[7] & ~spawnTagErrors)
        let global = UnsafeMutableRawPointer(bitPattern: -2)
        guard let submit = dlsym(global, "ashell_wasi_spawn_stock"),
              let reap = dlsym(global, "ashell_wasi_reap_stock"),
              let release = dlsym(global, "ashell_wasi_release_stock"),
              let signal = dlsym(global, "ashell_wasi_signal_stock") else { throw WASIAbi.Errno.ENOTSUP }
        if tagsActionErrors || actions.contains(where: { $0.0 == spawnOpenAction }) {
            typealias Check = @convention(c) (UnsafePointer<CChar>) -> CInt
            guard let check = dlsym(global, "ashell_wasi_check_stock_command") else { throw WASIAbi.Errno.ENOTSUP }
            let error = path.withCString { unsafeBitCast(check, to: Check.self)($0) }
            guard error == 0 else { throw aotErrno(error) }
        }
        typealias Submit = @convention(c) (UnsafePointer<CChar>, CInt, UnsafePointer<UnsafePointer<CChar>?>,
            UnsafePointer<UnsafePointer<CChar>?>, UnsafePointer<CInt>, UnsafeMutablePointer<UnsafeMutableRawPointer?>,
            UnsafeMutablePointer<CInt>) -> CInt
        return try WorkerDescriptors.withoutCancellation {
            do {
                return try withFileActions(actions, input: input, native: true) { slots, cwd in
                    guard let cwd else { throw WASIAbi.Errno.ENOTSUP }
                    let streams = try (UInt32(0)...2).map { slot -> CInt in
                        guard let entry = slots[slot], !entry.closeOnExec else { throw WASIAbi.Errno.EBADF }
                        return try nativeStream(entry, slot: slot)
                    }
                    var receipt: UnsafeMutableRawPointer?
                    var pid: CInt = 0
                    let result = try withAOTCStringVector(argv) { argv in
                        try withAOTCStringVector(env) { env in
                            path.withCString { path in
                                streams.withUnsafeBufferPointer { fds in
                                    unsafeBitCast(submit, to: Submit.self)(path, cwd, argv, env, fds.baseAddress!, &receipt, &pid)
                                }
                            }
                        }
                    }
                    guard result == 0, let receipt else { throw result == 0 ? WASIAbi.Errno.EIO : aotErrno(result) }
                    let child = AOTWorkerChild(handle: receipt, reap: unsafeBitCast(reap, to: AOTWorkerChild.Reap.self),
                        release: unsafeBitCast(release, to: AOTWorkerChild.Release.self),
                        signal: unsafeBitCast(signal, to: AOTWorkerChild.Signal.self))
                    guard pid > 0, children[pid] == nil else { throw WASIAbi.Errno.EIO }
                    children[pid] = child
                    try write([UInt32(bitPattern: pid)], at: output, in: memory)
                    return 0
                }
            } catch WASIAbi.Errno.ENOENT where tagsActionErrors {
                // Registration succeeded. A missing redirect or admission
                // dependency must take precedence over a PATH lookup error.
                return -spawnActionErrnoBase - CInt(WASIAbi.Errno.ENOENT.rawValue)
            }
        }
    }

    func wait(_ selector: CInt, _ flags: UInt32, _ address: UInt32, in memory: some GuestMemory) throws -> CInt {
        let peek = flags & 2 != 0
        guard flags & ~15 == 0 else { throw WASIAbi.Errno.EINVAL }
        guard selector > 0 || selector == -1 else { throw WASIAbi.Errno.ENOTSUP }
        if !peek {
            guard address != 0 else { throw WASIAbi.Errno.EFAULT }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: 4) { _ in }
        }
        while true {
            let pids = selector == -1 ? children.keys.sorted() : [selector]
            var pending = false
            for pid in pids {
                guard let child = children[pid] else { continue }
                if child.waitStatus == nil {
                    // SIGCHLD readiness includes stops. The broker identifies jobs by PID.
                    let events = peek ? (flags & 14) | 4 : flags & 12
                    if events != 0 {
                        let event: CInt
                        if let jobEvent = child.jobEvent {
                            event = jobEvent(child.handle, CInt(events))
                        } else if let control = child.control {
                            let result = WorkerDescriptors.withoutCancellation { control(15, pid, CInt(events)) }
                            // Older workers may expose process control without job events.
                            event = result == -ENOTSUP ? 0 : result
                        } else {
                            event = 0
                        }
                        if event > 0 {
                            if !peek { try write([UInt32(bitPattern: event)], at: address, in: memory) }
                            return pid
                        }
                        if event < 0, event != -ECHILD, event != -ESRCH { throw aotErrno(-event) }
                    }
                    var status: CInt = 0
                    // Poll returns an exit code, not the wait status. Leave the receipt
                    // in the broker until a consuming wait asks for the encoded status.
                    let poll = peek ? child.poll : nil
                    let query = poll ?? child.reap
                    let result = WorkerDescriptors.withoutCancellation { query(child.handle, &status) }
                    if result == 0 { pending = true; continue }
                    if result < 0 && poll == nil { children.removeValue(forKey: pid) }
                    if result == -ESRCH || result == -ECHILD { continue }
                    guard result == 1 else { throw result < 0 ? aotErrno(-result) : WASIAbi.Errno.EIO }
                    if poll != nil { return pid }
                    child.waitStatus = status
                }
                guard let status = child.waitStatus else { continue }
                if !peek {
                    try write([UInt32(bitPattern: status)], at: address, in: memory)
                    children.removeValue(forKey: pid)
                }
                return pid
            }
            guard pending else { throw WASIAbi.Errno.ECHILD }
            if flags & 3 != 0 { return 0 }
            usleep(20_000)
        }
    }

    private func write(_ words: [UInt32], at address: UInt32, in memory: some GuestMemory) throws {
        guard address != 0 else { throw WASIAbi.Errno.EFAULT }
        try memory.withUnsafeMutableBufferPointer(offset: UInt(address), count: words.count * 4) { buffer in
            for (index, word) in words.enumerated() {
                withUnsafeBytes(of: word.littleEndian) { bytes in
                    buffer.baseAddress!.advanced(by: index * 4).copyMemory(from: bytes.baseAddress!, byteCount: 4)
                }
            }
        }
    }

    // ashell_v1 process_stat is independent of Darwin's padding and field widths.
    private func writeStat(_ info: Darwin.stat, at address: UInt32, in memory: some GuestMemory) throws {
        let wide: [Int64] = [
            Int64(info.st_dev), Int64(bitPattern: info.st_ino), Int64(info.st_nlink), Int64(info.st_rdev),
            info.st_size, Int64(info.st_blksize), info.st_blocks,
            Int64(info.st_atimespec.tv_sec), Int64(info.st_mtimespec.tv_sec), Int64(info.st_ctimespec.tv_sec),
        ]
        var words = wide.flatMap { [UInt32(truncatingIfNeeded: $0), UInt32(truncatingIfNeeded: $0 >> 32)] }
        words += [UInt32(info.st_mode), info.st_uid, info.st_gid, UInt32(info.st_atimespec.tv_nsec),
                  UInt32(info.st_mtimespec.tv_nsec), UInt32(info.st_ctimespec.tv_nsec)]
        try write(words, at: address, in: memory)
    }

    private func creationMode(_ requested: UInt32) throws -> UInt32 {
        // Read the logical process mask from the broker. Changing Darwin's
        // process-wide umask would race with commands in other panes.
        let mask = try processControl(7, 1, 0)
        guard mask <= 0o777 else { throw WASIAbi.Errno.EIO }
        return requested & ~UInt32(mask)
    }

    private func processOpenFlags(_ flags: UInt32) throws
        -> (oflags: WASIAbi.Oflags, access: FileAccessMode, fdflags: WASIAbi.Fdflags, follow: Bool)
    {
        // WASI SDK 34 fcntl.h encodes Preview 1 fdflags in the low five
        // bits and oflags at bit 12. Never pass these through as Darwin flags.
        guard flags & ~UInt32(0x1f00_f01f) == 0 else { throw WASIAbi.Errno.EINVAL }
        let access: FileAccessMode
        switch flags & 0x1e00_0000 {
        case 0x0400_0000: access = .read
        case 0x1000_0000: access = .write
        case 0x1400_0000: access = [.read, .write]
        default: throw WASIAbi.Errno.EINVAL
        }
        return (.init(rawValue: (flags >> 12) & 15), access,
                .init(rawValue: UInt16(flags & 31)), flags & 0x0100_0000 == 0)
    }

    private func createFile(directory: UInt32, path: String, flags: UInt32, mode: UInt32) throws -> CInt {
        let open = try processOpenFlags(flags)
        let fd = try wasi.openProcessFile(directory: directory, path: path,
            oflags: open.oflags, accessMode: open.access, fdflags: open.fdflags,
            symlinkFollow: open.follow, mode: creationMode(mode))
        return CInt(bitPattern: fd)
    }

    func invoke(_ name: String, _ args: [UInt32], in memory: some GuestMemory, allowExec: Bool = false) throws -> CInt {
        switch (name, args.count) {
        case ("process_dup", 2): return try wasi.duplicateProcessDescriptor(args[0], minimum: args[1])
        case ("process_dup2", 2): try wasi.duplicateProcessDescriptor(args[0], to: args[1]); return 0
        case ("process_fd_flags", 2): return try wasi.processDescriptorFlags(args[0], value: CInt(bitPattern: args[1]))
        case ("process_fstat", 2):
            try writeStat(wasi.processStat(at: args[0]), at: args[1], in: memory)
            return 0
        case ("process_chmod_at", 4), ("process_stat_at", 5), ("process_open_at", 5), ("process_mkdir_at", 4):
            guard args[2] != 0 else { throw WASIAbi.Errno.ENOENT }
            guard args[2] < PATH_MAX else { throw WASIAbi.Errno.ENAMETOOLONG }
            let path = try ProcessInput(memory: memory).string(args[1], args[2])
            switch name {
            case "process_stat_at":
                guard args[3] <= 1 else { throw WASIAbi.Errno.EINVAL }
                let info = try wasi.processStat(directory: args[0], path: path, symlinkFollow: args[3] != 0)
                try writeStat(info, at: args[4], in: memory)
            case "process_open_at":
                return try createFile(directory: args[0], path: path, flags: args[3], mode: args[4])
            case "process_mkdir_at":
                try wasi.createProcessDirectory(directory: args[0], path: path, mode: creationMode(args[3]))
            default:
                try wasi.setProcessPermissions(directory: args[0], path: path, mode: args[3])
            }
            return 0
        case ("process_fchmod", 2):
            try wasi.setProcessPermissions(at: args[0], mode: args[1])
            return 0
        case ("process_pipe", 1):
            guard args[0] != 0 else { throw WASIAbi.Errno.EFAULT }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(args[0]), count: 8) { _ in }
            let pair = try wasi.createProcessPipe()
            try write([UInt32(pair.read), UInt32(pair.write)], at: args[0], in: memory)
            return 0
        case ("process_identity", 1):
            try write([getuid(), geteuid(), getgid(), getegid()], at: args[0], in: memory)
            return 0
        case ("process_spawn_at", 10): return try spawnImage(args, in: memory)
        case ("process_spawn", 10): return try spawn(args, in: memory, allowExec: allowExec)
        case ("process_wait", 3): return try wait(CInt(bitPattern: args[0]), args[1], args[2], in: memory)
        case ("process_getcwd", 2):
            guard args[0] != 0 else { throw WASIAbi.Errno.EFAULT }
            let bytes = Array(try wasi.processWorkingDirectoryPath().utf8) + [UInt8(0)]
            guard bytes.count <= args[1] else { throw WASIAbi.Errno.ERANGE }
            try memory.withUnsafeMutableBufferPointer(offset: UInt(args[0]), count: bytes.count) { buffer in
                bytes.withUnsafeBytes { source in
                    buffer.baseAddress!.copyMemory(from: source.baseAddress!, byteCount: bytes.count)
                }
            }
            return 0
        case ("process_has_root", 0): return wasi.hasProcessRootDirectory ? 1 : 0
        case ("process_has_cwd", 0): return wasi.hasProcessWorkingDirectory ? 1 : 0
        case ("process_tty", 4):
            return try processTerminal(wasi, memory, operation: args[0], slot: args[1], value: args[2], pointer: args[3])
        case ("process_chdir_at", 3):
            try changeProcessDirectory(wasi, memory, slot: args[0], offset: args[1], length: args[2])
            return 0
        case ("process_kill", 2):
            guard args[1] < 65 else { throw WASIAbi.Errno.EINVAL }
            let target = CInt(bitPattern: args[0])
            let signal: CInt
            switch args[1] {
            case 0, 15: signal = CInt(args[1])
            case 2 where target > 0: signal = SIGINT
            case 18: signal = SIGCONT
            case 19: signal = SIGSTOP
            case 20: signal = SIGTSTP
            default: throw WASIAbi.Errno.ENOTSUP
            }
            if target < -1, target != CInt.min,
               let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_host_signal_group") {
                typealias SignalGroup = @convention(c) (CInt, CInt) -> CInt
                let result = unsafeBitCast(symbol, to: SignalGroup.self)(-target, signal)
                guard result == 0 else { throw aotErrno(result) }
                return 0
            }
            guard let child = children[target] else { throw WASIAbi.Errno.ESRCH }
            let send: AOTWorkerChild.Signal
            if let saved = child.signal { send = saved }
            else if let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_worker_signal_indexed_fork") {
                send = unsafeBitCast(symbol, to: AOTWorkerChild.Signal.self)
            } else { throw WASIAbi.Errno.ENOTSUP }
            let result = send(child.handle, signal)
            guard result == 0 else { throw aotErrno(result) }
            return 0
        case ("process_control", 3):
            return try guestProcessControl(args[0], args[1], args[2])
        default: throw WASIAbi.Errno.ENOTSUP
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
        var nativeExec = false
        var replacement: (JSCWASICommand, WASIBridgeToHost.ProcessImageInputs)?
    }

    private static let processArity = [
        "process_fork": 2, "process_pipe": 1, "process_wait": 3, "process_kill": 2, "process_tty": 4,
        "process_dup": 2, "process_dup2": 2, "process_fd_flags": 2, "process_identity": 1,
        "process_control": 3, "process_has_cwd": 0, "process_has_root": 0, "process_getcwd": 2, "process_chdir_at": 3,
        "process_chmod_at": 4, "process_fchmod": 2, "process_stat_at": 5, "process_fstat": 2,
        "process_open_at": 5, "process_mkdir_at": 4,
        "process_spawn": 10, "process_spawn_at": 10, "process_exec_at": 7,
    ]

    private let context: JSContext
    private let result: Result
    private let host: AOTHost

    convenience init(fork: IndexedWasmKitFork, host: AOTHost) throws {
        guard let bytes = fork.sourceImage else { throw POSIXError(.ENOEXEC) }
        try fork.module.validateIndexedForkProjection()
        try self.init(bytes: bytes, module: fork.module, host: host)
        try restore(fork)
    }

    private init(bytes: [UInt8], module: Module, host: AOTHost) throws {
        self.host = host
        let api = host.preview1
        for item in module.imports {
            guard case .function(let index) = item.descriptor, let actual = module.functionType(at: index) else {
                throw POSIXError(.ENOEXEC)
            }
            let expected: FunctionType?
            switch (item.module, item.name) {
            case ("wasi_snapshot_preview1", _): expected = api[item.name]?.type
            case ("ashell_v1", _):
                expected = Self.processArity[item.name].map {
                    FunctionType(parameters: .init(repeating: .i32, count: $0), results: [.i32])
                }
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
            let parameters = function?.type.parameters ?? Self.processArity[name].map {
                Array(repeating: ValueType.i32, count: $0)
            }
            guard let parameters, parameters.count == arguments.count else { return -1 }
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
            if name == "process_exec_at" {
                do {
                    guard result.replacement == nil else { throw WASIAbi.Errno.EINVAL }
                    // Copy all inputs and read the held file before invoking
                    // JavaScriptCore again; the old memory pointer is temporary.
                    let (bytes, inputs) = try host.readExec(values.map(\.i32),
                        in: AOTMemory(bytes: UnsafeMutableRawBufferPointer(start: base, count: count)))
                    let module = try parseWasm(bytes: bytes)
                    try module.validateWASICommandShape()
                    let command = try JSCWASICommand(bytes: bytes, module: module, host: host)
                    try host.resetExecSignals()
                    result.replacement = (command, inputs)
                    return 1
                } catch let error as WASIAbi.Errno { return -Int32(error.rawValue) }
                catch { return -Int32(WASIAbi.Errno.ENOEXEC.rawValue) }
            }
            do {
                let memory = AOTMemory(bytes: UnsafeMutableRawBufferPointer(start: base, count: count))
                guard let function else {
                    do { return try host.invoke(name, values.map(\.i32), in: memory, allowExec: true) }
                    catch is NativeExecReady { result.nativeExec = true; return 1 }
                    catch let error as WASIAbi.Errno { return -Int32(error.rawValue) }
                    catch { return -Int32(WASIAbi.Errno.EIO.rawValue) }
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
        try bytes.withUnsafeBytes { try Self.setBytes($0, named: "imageBytes", in: context) }
        context.evaluateScript("""
            const image = new WebAssembly.Module(imageBytes);
            imageBytes = undefined;
            let instance;
            let rewindFrame;
            let rewound = false;
            const ashell = {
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
            const typed = WebAssembly.Module.imports(image);
            const call = (name, args) => {
                const values = args.map(v => String(typeof v === 'bigint' ? BigInt.asUintN(64, v) : v >>> 0));
                const view = new Uint8Array(instance.exports.memory.buffer);
                return nativeWasi(name, view, values);
            };
            const imports = Object.fromEntries(typed.filter(item => item.module === 'wasi_snapshot_preview1')
                .map(({name}) => [name, (...args) => {
                    const code = call(name, args);
                    if (code === -1) throw new Error('WASI import ended: ' + name);
                    return code;
                }]));
            for (const {module, name} of typed) {
                if (module === 'ashell_v1' && name !== 'process_fork') ashell[name] = (...args) => {
                    const code = call(name, args);
                    if ((name === 'process_exec_at' || name === 'process_spawn') && code === 1) throw new Error("exec ready");
                    return code;
                };
            }
            instance = new WebAssembly.Instance(image, {
                wasi_snapshot_preview1: imports, ashell_v1: ashell,
            });
            """)
        if let error = result.exception { throw JavaScriptError(description: error) }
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

    private func restore(_ continuation: IndexedWasmKitFork) throws {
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
                if (!(mem instanceof WebAssembly.Memory) || mem !== exp.memory ||
                    mem.buffer.byteLength > forkMemory.length ||
                    !["_start", "asyncify_start_rewind", "asyncify_get_state", "asyncify_stop_rewind"]
                        .every(name => typeof exp[name] === "function"))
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

    func run() throws -> Int32 {
        var image = self
        while true {
            let status = try image.start()
            guard let (next, inputs) = image.result.replacement else { return status }
            image.result.replacement = nil
            host.commitExec(inputs)
            image = next
        }
    }

    private func start() throws -> Int32 {
        context.evaluateScript("""
            if (rewindFrame) instance.exports.asyncify_start_rewind(rewindFrame[0]);
            instance.exports._start();
            """)
        // proc_exit raises the sentinel JS exception to stop _start. Confirm
        // that it was reached on the resumed branch before accepting status.
        if context.evaluateScript("rewindFrame && !rewound")?.toBool() == true {
            throw JavaScriptError(description: "Indexed fork rewind was not consumed")
        }
        if result.nativeExec || result.replacement != nil { return 0 }
        if let code = result.exitCode { return Int32(bitPattern: code) }
        if let error = result.exception { throw JavaScriptError(description: error) }
        return 0
    }
}

@_cdecl("ashell_wasm_jsc_prepare_indexed_fork")
public func ashell_wasm_jsc_prepare_indexed_fork(_ image: CInt, _ continuation: CInt,
    _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CInt {
    guard let output else { return EINVAL }
    output.pointee = nil
    do {
        let fork = try IndexedWasmKitFork(image: image, continuation: continuation, javaScript: true)
        let wasi = try WASIBridgeToHost(args: [], environment: [:], fileSystem: .host())
        try wasi.runAndClose { bridge in
            _ = try JSCWASICommand(fork: fork,
                host: AOTHost(wasi: bridge, fork: fork, arguments: [], environment: []))
        }
        output.pointee = Unmanaged.passRetained(fork).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasm_jsc_release_indexed_fork")
public func ashell_wasm_jsc_release_indexed_fork(_ state: UnsafeMutableRawPointer?) {
    ashell_wasmkit_release_indexed_fork(state)
}

@_cdecl("wasm_jsc_with_indexed_process_grant")
public func wasmJSCWithIndexedProcessGrant(
    argc: CInt, argv: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?, state: UnsafeMutableRawPointer?,
    records: UnsafePointer<CInt>?, labels: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, cwd: CInt
) -> CInt {
    guard let state, (2...256).contains(argc), let args = convertCArguments(argc: argc, argv: argv) else { return 126 }
    let fork = Unmanaged<IndexedWasmKitFork>.fromOpaque(state).takeUnretainedValue()
    do {
        let grant = try decodeExactGrant(records, labels, count, cwd)
        let rawEnvironment = environmentAsArray()?.compactMap { $0 as? String } ?? []
        let environment = commandEnvironment(rawEnvironment)
        return try WorkerDescriptors.run(arguments: Array(args.dropFirst()), environment: environment, exact: grant) { wasi, _ in
            try JSCWASICommand(fork: fork, host: AOTHost(wasi: wasi, fork: fork, arguments: args,
                environment: rawEnvironment)).run()
        }
    } catch {
        fputs("wasm-jsc: indexed resume failed: \(error)\n", thread_stderr)
        return 126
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
            let host = AOTHost(wasi: wasi, fork: fork, arguments: arguments, environment: environmentEntries)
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

// The broker may release the image descriptor as soon as preparation returns.
// Keep the exact child program, without copying any part of the parent heap.
private final class SpawnImage {
    let module: Module
    let source: [UInt8]?

    init(image: CInt) throws {
        let bytes = try readHeldProcessFile(image, limit: 32 * 1024 * 1024)
        let parsed = try parseWasm(bytes: bytes)
        try parsed.validateWASICommandShape()
        module = parsed
        source = usesIndexedFork(parsed) ? bytes : nil
    }
}

@_cdecl("ashell_wasmkit_prepare_indexed_spawn")
public func prepareIndexedSpawn(_ image: CInt, _ unused: CInt,
                                _ output: UnsafeMutablePointer<UnsafeMutableRawPointer?>?) -> CInt {
    guard let output else { return EINVAL }
    output.pointee = nil
    guard unused == -1 else { return EINVAL }
    do {
        output.pointee = Unmanaged.passRetained(try SpawnImage(image: image)).toOpaque()
        return 0
    } catch let error as POSIXError { return error.code.rawValue }
    catch { return ENOEXEC }
}

@_cdecl("ashell_wasmkit_release_indexed_spawn")
public func releaseIndexedSpawn(_ state: UnsafeMutableRawPointer?) {
    if let state { Unmanaged<SpawnImage>.fromOpaque(state).release() }
}

@_cdecl("wasmkit_with_spawn_process_grant")
public func wasmkitWithSpawnProcessGrant(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, state: UnsafeMutableRawPointer?,
    records: UnsafePointer<CInt>?, labels: UnsafePointer<UnsafePointer<CChar>?>?, count: Int, cwd: CInt
) -> Int32 {
    guard let state, let grant = try? decodeExactGrant(records, labels, count, cwd) else { return 126 }
    let spawn = Unmanaged<SpawnImage>.fromOpaque(state).takeUnretainedValue()
    return runWasmKit(argc: argc, argv: argv, image: nil, exact: grant, spawn: spawn)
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

private func linkInterpreterDescriptors(to imports: inout Imports, store: Store, host: AOTHost) {
    for (name, arity) in [("process_dup", 2), ("process_dup2", 2), ("process_fd_flags", 2),
                          ("process_chmod_at", 4), ("process_fchmod", 2),
                          ("process_stat_at", 5), ("process_fstat", 2), ("process_getcwd", 2), ("process_open_at", 5), ("process_mkdir_at", 4),
                          ("process_pipe", 1), ("process_identity", 1), ("process_spawn", 10),
                          ("process_spawn_at", 10), ("process_wait", 3), ("process_kill", 2)] {
        imports.define(module: "ashell_v1", name: name,
            Function(store: store, parameters: .init(repeating: .i32, count: arity), results: [.i32]) { caller, args in
                guard let memory = caller.instance?.exports[memory: "memory"] else {
                    return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EFAULT.rawValue)))]
                }
                do {
                    let result = try host.invoke(name, args.map(\.i32), in: memory, allowExec: true)
                    return [.i32(UInt32(bitPattern: result))]
                } catch let ready as NativeExecReady {
                    throw ready
                } catch let error as WASIAbi.Errno {
                    return [.i32(UInt32(bitPattern: -Int32(error.rawValue)))]
                } catch is Trap {
                    return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EFAULT.rawValue)))]
                } catch {
                    return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EIO.rawValue)))]
                }
            })
    }
}

private func linkProcessControl(to imports: inout Imports, store: Store, host: AOTHost) {
    imports.define(module: "ashell_v1", name: "process_control",
        Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { _, args in
            do {
                let result = try host.guestProcessControl(args[0].i32, args[1].i32, args[2].i32)
                return [.i32(UInt32(bitPattern: result))]
            } catch let error as WASIAbi.Errno {
                return [.i32(UInt32(bitPattern: -Int32(error.rawValue)))]
            } catch {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EIO.rawValue)))]
            }
        })
}

private func linkProcessDirectory(to imports: inout Imports, store: Store, exactWASI: WASIBridgeToHost?) {
    imports.define(module: "ashell_v1", name: "process_has_root",
        Function(store: store, parameters: [], results: [.i32]) { _, _ in
            [.i32(exactWASI?.hasProcessRootDirectory == true ? 1 : 0)]
        })
    imports.define(module: "ashell_v1", name: "process_has_cwd",
        Function(store: store, parameters: [], results: [.i32]) { _, _ in
            [.i32(exactWASI?.hasProcessWorkingDirectory == true ? 1 : 0)]
        })
    imports.define(module: "ashell_v1", name: "process_chdir_at",
        Function(store: store, parameters: [.i32, .i32, .i32], results: [.i32]) { caller, args in
            guard let wasi = exactWASI else {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.ENOTSUP.rawValue)))]
            }
            guard let memory = caller.instance?.exports[memory: "memory"] else {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EFAULT.rawValue)))]
            }
            do {
                try changeProcessDirectory(wasi, memory, slot: args[0].i32, offset: args[1].i32, length: args[2].i32)
                return [.i32(0)]
            } catch let error as WASIAbi.Errno {
                return [.i32(UInt32(bitPattern: -Int32(error.rawValue)))]
            } catch {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EIO.rawValue)))]
            }
        })
}

private func linkProcessTerminal(to imports: inout Imports, store: Store, wasi: WASIBridgeToHost) {
    imports.define(module: "ashell_v1", name: "process_tty",
        Function(store: store, parameters: [.i32, .i32, .i32, .i32], results: [.i32]) { caller, args in
            guard let memory = caller.instance?.exports[memory: "memory"] else {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EFAULT.rawValue)))]
            }
            do {
                let result = try processTerminal(wasi, memory, operation: args[0].i32, slot: args[1].i32,
                                                 value: args[2].i32, pointer: args[3].i32)
                return [.i32(UInt32(bitPattern: result))]
            } catch let error as WASIAbi.Errno {
                return [.i32(UInt32(bitPattern: -Int32(error.rawValue)))]
            } catch {
                return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EIO.rawValue)))]
            }
        })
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

private func usesIndexedFork(_ module: Module) -> Bool {
    module.imports.contains { $0.module == "ashell_v1" && $0.name == "process_fork" }
}

private final class InterpreterImages {
    struct Prepared {
        let start: () throws -> UInt32
    }
    private struct Ready: Error {}

    private let engine = Engine()
    private let host: AOTHost
    private let tty: TTYBridge
    private let exact: Bool
    private let allowHostTTY: Bool
    private var staged: (Prepared, WASIBridgeToHost.ProcessImageInputs)?

    init(host: AOTHost, tty: TTYBridge, exact: Bool, allowHostTTY: Bool) {
        self.host = host
        self.tty = tty
        self.exact = exact
        self.allowHostTTY = allowHostTTY
    }

    func prepare(_ module: Module, source: [UInt8]?, continuation: IndexedWasmKitFork?, replacement: Bool) throws -> Prepared {
        let store = Store(engine: engine)
        let wasi = host.wasi
        var imports = Imports()
        wasi.link(to: &imports, store: store)
        linkInterpreterDescriptors(to: &imports, store: store, host: host)
        linkProcessControl(to: &imports, store: store, host: host)
        linkProcessDirectory(to: &imports, store: store, exactWASI: exact ? wasi : nil)
        // A host exports either the combined process hook or the split terminal hooks.
        if dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_process_tty_v1") != nil {
            linkProcessTerminal(to: &imports, store: store, wasi: wasi)
        } else {
            tty.linkProcessTTY(to: &imports, store: store, wasi: wasi)
        }
        if exact { linkExactProcessRestrictions(to: &imports, store: store) }
        tty.link(to: &imports, store: store, allowHostTTY: allowHostTTY)
        imports.define(module: "ashell_v1", name: "process_exec_at",
            Function(store: store, parameters: Array(repeating: .i32, count: 7), results: [.i32]) { [unowned self] caller, args in
                guard self.exact, let memory = caller.instance?.exports[memory: "memory"] else {
                    return [.i32(UInt32(bitPattern: -58))]
                }
                do {
                    try self.stage(args.map(\.i32), memory: memory)
                } catch let error as WASIAbi.Errno {
                    return [.i32(UInt32(bitPattern: -Int32(error.rawValue)))]
                } catch is Trap {
                    return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.EFAULT.rawValue)))]
                } catch {
                    return [.i32(UInt32(bitPattern: -Int32(WASIAbi.Errno.ENOEXEC.rawValue)))]
                }
                throw Ready()
            })
        let libraries = InterpreterLibraries()
        libraries.define(in: &imports, store: store)
        if let continuation {
            let rewind = try InterpreterParentFork(resuming: continuation, host: host, libraries: libraries)
            rewind.link(to: &imports, store: store)
            let instance = try continuation.restore(store: store, imports: imports, libraries: libraries)
            return Prepared { try withExtendedLifetime(libraries) { try rewind.run(instance) } }
        }
        let parent = source.map { InterpreterParentFork(image: $0, host: host, libraries: libraries) }
        parent?.link(to: &imports, store: store)
        let instance = try replacement ? module.prepareWASICommand(store: store, imports: imports) :
            module.instantiate(store: store, imports: imports)
        return Prepared { try withExtendedLifetime(libraries) { try parent?.run(instance) ?? wasi.start(instance) } }
    }

    private func stage(_ args: [UInt32], memory: Memory) throws {
        guard staged == nil, args[4] > 0 else { throw WASIAbi.Errno.EINVAL }
        let (bytes, inputs) = try host.readExec(args, in: memory)
        let module = try parseWasm(bytes: bytes)
        let next = try prepare(module, source: usesIndexedFork(module) ? bytes : nil, continuation: nil, replacement: true)
        try host.resetExecSignals()
        staged = (next, inputs)
    }

    func run(_ first: Prepared) throws -> UInt32 {
        var active = first
        while true {
            do { return try active.start() }
            catch is NativeExecReady { return 0 }
            catch is Ready {
                guard let (next, inputs) = staged else { throw POSIXError(.ENOEXEC) }
                staged = nil
                host.commitExec(inputs)
                active = next
            }
        }
    }
}

private func runWasmKit(
    argc: Int32, argv: UnsafeMutablePointer<UnsafeMutablePointer<Int8>?>?, image: CInt?,
    exact: WorkerDescriptors.ExactGrant? = nil, fork: IndexedWasmKitFork? = nil, spawn: SpawnImage? = nil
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
        let parentImage: [UInt8]?
        if let spawn {
            module = spawn.module
            parentImage = spawn.source
        } else if let fork {
            module = fork.module
            parentImage = nil
        } else if let image {
            let bytes = try readHeldProcessFile(image)
            module = try parseWasm(bytes: bytes)
            parentImage = usesIndexedFork(module) ? bytes : nil
        } else {
            let path = args[1]
            let loaded = try parseWasm(filePath: path)
            if usesIndexedFork(loaded) {
                let fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)
                guard fd >= 0 else { throw aotErrno(errno) }
                defer { close(fd) }
                let bytes = try readHeldProcessFile(fd)
                // Instantiate exactly the bytes the broker will receive.
                module = try parseWasm(bytes: bytes)
                parentImage = usesIndexedFork(module) ? bytes : nil
            } else {
                module = loaded
                parentImage = nil
            }
        }
        
        do {
            // Create a WASI instance forwarding to the host environment.
            var arguments = args
            arguments.removeFirst()
            if exact == nil && arguments[0].hasSuffix(".wasm3") {
                arguments[0].removeLast(".wasm3".count)
            }
            let environment = commandEnvironment(environmentAsArray()?.compactMap { $0 as? String } ?? [])
            let tty = TTYBridge()
            defer { tty.restore() }
            let needsExact = parentImage != nil || module.imports.contains {
                $0.module == "ashell_v1" && ($0.name == "process_exec_at" || $0.name == "process_spawn_at" || $0.name == "process_spawn" ||
                    $0.name == "process_has_root" || $0.name == "process_getcwd" || $0.name == "process_chmod_at" || $0.name == "process_fchmod" ||
                    $0.name == "process_stat_at" || $0.name == "process_fstat" ||
                    $0.name == "process_open_at" || $0.name == "process_mkdir_at")
            }
            let exitCode = try WorkerDescriptors.run(arguments: arguments, environment: environment, exact: exact,
                                                       indexedSceneRoot: needsExact) { wasi, allowTTY in
                // The bridge now owns its copies. A parked writer would prevent
                // the child from seeing EOF after both guests close their writers.
                if let state = (fork as AnyObject?) ?? spawn,
                   let finish = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "ashell_worker_finish_indexed_grant") {
                    WorkerDescriptors.withoutCancellation {
                        typealias Finish = @convention(c) (UnsafeMutableRawPointer) -> Void
                        unsafeBitCast(finish, to: Finish.self)(Unmanaged.passUnretained(state).toOpaque())
                    }
                }
                let host = AOTHost(wasi: wasi, fork: fork, arguments: args,
                                   environment: environment.map { "\($0.key)=\($0.value)" })
                let runner = InterpreterImages(host: host, tty: tty, exact: exact != nil || wasi.hasProcessWorkingDirectory,
                                               allowHostTTY: allowTTY)
                return try runner.run(runner.prepare(module, source: parentImage, continuation: fork, replacement: false))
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



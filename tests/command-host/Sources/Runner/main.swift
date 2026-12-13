import WasmKitCommand
import ios_system
import Darwin

initializeStreams()
let arguments = (["wasmkit"] + CommandLine.arguments.dropFirst()).map { strdup($0) }
defer { arguments.forEach { free($0) } }
var argv = arguments + [nil]
let status = argv.withUnsafeMutableBufferPointer { buffer -> Int32 in
    let argc = Int32(arguments.count)
    if getenv("TEST_EXPLICIT_WORKER_GRANT") != nil {
        typealias Entry = @convention(c) (Int32, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?) -> Int32
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "check_explicit_process_grant") else { return 79 }
        return unsafeBitCast(symbol, to: Entry.self)(argc, buffer.baseAddress)
    }
    return wasmkit(argc: argc, argv: buffer.baseAddress)
}
exit(status)

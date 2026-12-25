import Foundation

/// Runs keymirror-helper, which sends the touches to the iPhone over USB.
/// Commands go to its stdin, one line each. Its stdout carries [tag u8][len u32 LE][payload] messages.
/// Use it from the main thread only, except for the reader thread it starts.
final class Helper {
    private let process = Process()
    private let input = Pipe(), output = Pipe()
    private let fd: Int32
    private var stopped = false

    /// `onMessage` runs on the reader thread. `onExit` runs on the main thread.
    init(_ executable: URL, arguments: [String] = ["--app"], onMessage: @escaping (UInt8, [UInt8]) -> Void,
         onExit: @escaping (Int32) -> Void) throws {
        process.executableURL = executable
        process.arguments = arguments
        process.standardInput = input
        process.standardOutput = output
        process.terminationHandler = { p in DispatchQueue.main.async { onExit(p.terminationStatus) } }
        fd = input.fileHandleForWriting.fileDescriptor
        try process.run()
        let out = output.fileHandleForReading.fileDescriptor
        let reader = Thread {
            while let head = readExactly(out, 5) {
                let len = Int(head[1]) | Int(head[2]) << 8 | Int(head[3]) << 16 | Int(head[4]) << 24
                guard len < 1 << 26, let body = readExactly(out, len) else { break }
                onMessage(head[0], body)
            }
        }
        reader.qualityOfService = .userInteractive
        reader.start()
    }

    /// Sends one command with write(2): no buffering, so the helper can read it at once.
    func send(_ command: String) {
        guard !stopped else { return }
        let bytes = Array((command + "\n").utf8)
        _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    /// Closes the helper's stdin: it lifts all fingers and exits. It is killed if it still runs after 3 s.
    func stop() {
        stopped = true
        try? input.fileHandleForWriting.close()
        let p = process
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { if p.isRunning { p.terminate() } }
    }
}

/// Reads exactly n bytes. Returns nil at end of file.
func readExactly(_ fd: Int32, _ n: Int) -> [UInt8]? {
    var buf = [UInt8](repeating: 0, count: n)
    var got = 0
    while got < n {
        let r = buf.withUnsafeMutableBytes { read(fd, $0.baseAddress! + got, n - got) }
        if r < 0 && errno == EINTR { continue }
        if r <= 0 { return nil }
        got += r
    }
    return buf
}

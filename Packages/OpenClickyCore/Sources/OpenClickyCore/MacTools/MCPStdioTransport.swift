import Darwin
import Foundation

// One line read from the client, as `MCPStdioLineReader` hands it on.
public enum MCPStdioInputLine: Hashable, Sendable {
    case message(String)
    // A line longer than `MCPStdioServer.maximumMessageLineByteCount`: its bytes were
    // dropped as they arrived, never kept, and it is answered with
    // `MCPStdioServer.oversizedLineResponse`.
    case tooLong
}

// Splits the bytes read from stdin into lines, holding at most
// `MCPStdioServer.maximumMessageLineByteCount` bytes of a line at a time. A line that
// grows past that is dropped as it is read, up to its newline, so a client that writes
// without ever ending a line can't make the helper hold more than the cap (M5 S5 review:
// splitting first and checking afterwards would keep the whole line in memory).
public struct MCPStdioLineReader: Sendable {
    let maximumLineByteCount: Int
    private var pendingLineBytes: [UInt8] = []
    // Set from the moment the line in progress passes the cap until its newline.
    private var isDiscardingOversizedLine = false

    public init() {
        self.init(maximumLineByteCount: MCPStdioServer.maximumMessageLineByteCount)
    }

    init(maximumLineByteCount: Int) {
        self.maximumLineByteCount = maximumLineByteCount
    }

    // The bytes of the unfinished line held now: never more than the cap.
    var heldByteCount: Int { pendingLineBytes.count }

    // The lines `bytes` finished, in order.
    public mutating func lines(appending bytes: some Collection<UInt8>) -> [MCPStdioInputLine] {
        var finishedLines: [MCPStdioInputLine] = []
        var remainingBytes = bytes[...]
        while !remainingBytes.isEmpty {
            let newlineIndex = remainingBytes.firstIndex(of: UInt8(ascii: "\n"))
            let lineBytes = remainingBytes[..<(newlineIndex ?? remainingBytes.endIndex)]
            if !isDiscardingOversizedLine {
                if pendingLineBytes.count + lineBytes.count > maximumLineByteCount {
                    pendingLineBytes.removeAll(keepingCapacity: false)
                    isDiscardingOversizedLine = true
                } else {
                    pendingLineBytes.append(contentsOf: lineBytes)
                }
            }
            guard let newlineIndex else { break }
            finishedLines.append(finishLine())
            remainingBytes = remainingBytes[remainingBytes.index(after: newlineIndex)...]
        }
        return finishedLines
    }

    // At the end of input: the last line if it had no newline, nil when nothing is held.
    public mutating func lineAtEndOfInput() -> MCPStdioInputLine? {
        guard isDiscardingOversizedLine || !pendingLineBytes.isEmpty else { return nil }
        return finishLine()
    }

    private mutating func finishLine() -> MCPStdioInputLine {
        defer {
            pendingLineBytes.removeAll(keepingCapacity: true)
            isDiscardingOversizedLine = false
        }
        if isDiscardingOversizedLine { return .tooLong }
        // JSON-RPC over stdio is UTF-8; a line that isn't decodes with replacement
        // characters and then fails JSON parsing, which the server answers as a parse error.
        return .message(String(decoding: pendingLineBytes, as: UTF8.self))
    }
}

// Runs an `MCPStdioServer` on two file descriptors (the helper's stdin and stdout) until
// the input ends or the output is closed.
//
// `read` blocks, so it runs on a dispatch queue of its own, never Swift's cooperative pool,
// and waits after each line until the server has answered it: one line is in flight at a
// time, so a client writing faster than the tools answer can't grow a queue in memory.
public enum MCPStdioTransport {
    // How much is read at once. Claude Code's messages are a few kilobytes.
    static let readChunkByteCount = 64 * 1024

    public enum EndReason: Hashable, Sendable {
        case inputEnded
        case inputFailed(errorNumber: Int32)
        // The client closed its end (EPIPE) or a write failed otherwise.
        case outputFailed(errorNumber: Int32)
    }

    public static func serve(_ server: MCPStdioServer, readingFrom inputFileDescriptor: Int32, writingTo outputFileDescriptor: Int32) async -> EndReason {
        let (inputLines, inputLinesContinuation) = AsyncStream.makeStream(of: MCPStdioInputLine.self, bufferingPolicy: .unbounded)
        // Signalled once each line has been answered, so the reader holds one line at most.
        let lineAnswered = DispatchSemaphore(value: 0)
        let inputEndReason = InputEndReason()
        DispatchQueue(label: "OpenClicky MCP stdio input").async {
            var lineReader = MCPStdioLineReader()
            var readBuffer = [UInt8](repeating: 0, count: readChunkByteCount)
            func hand(_ inputLine: MCPStdioInputLine) -> Bool {
                guard case .enqueued = inputLinesContinuation.yield(inputLine) else { return false }
                lineAnswered.wait()
                return true
            }
            readLoop: while true {
                let readByteCount = readBuffer.withUnsafeMutableBytes { readBytes in
                    Darwin.read(inputFileDescriptor, readBytes.baseAddress, readBytes.count)
                }
                if readByteCount < 0 {
                    if errno == EINTR { continue }
                    inputEndReason.set(.inputFailed(errorNumber: errno))
                    break
                }
                if readByteCount == 0 {
                    if let lastLine = lineReader.lineAtEndOfInput() { _ = hand(lastLine) }
                    break
                }
                for inputLine in lineReader.lines(appending: readBuffer[..<readByteCount]) {
                    // The consumer stopped (the output closed): stop reading.
                    guard hand(inputLine) else { break readLoop }
                }
            }
            inputLinesContinuation.finish()
        }

        for await inputLine in inputLines {
            let responseLine: String?
            switch inputLine {
            case .message(let messageLine):
                responseLine = await server.handle(line: messageLine)
            case .tooLong:
                responseLine = MCPStdioServer.oversizedLineResponse
            }
            if let responseLine, let writeErrorNumber = writeLine(responseLine, to: outputFileDescriptor) {
                inputLinesContinuation.finish()
                lineAnswered.signal()
                return .outputFailed(errorNumber: writeErrorNumber)
            }
            lineAnswered.signal()
        }
        return inputEndReason.value ?? .inputEnded
    }

    // Writes the line and its newline in full; the errno of a failed write, else nil.
    static func writeLine(_ line: String, to outputFileDescriptor: Int32) -> Int32? {
        let lineBytes = Array((line + "\n").utf8)
        var writtenByteCount = 0
        while writtenByteCount < lineBytes.count {
            let result = lineBytes[writtenByteCount...].withUnsafeBytes { unwrittenBytes in
                Darwin.write(outputFileDescriptor, unwrittenBytes.baseAddress, unwrittenBytes.count)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return errno
            }
            writtenByteCount += result
        }
        return nil
    }

    private final class InputEndReason: @unchecked Sendable {
        private let lock = NSLock()
        private var endReason: EndReason?
        func set(_ newEndReason: EndReason) { lock.withLock { endReason = newEndReason } }
        var value: EndReason? { lock.withLock { endReason } }
    }
}

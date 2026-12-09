import Darwin
import Dispatch
import Foundation

public enum PipeReadError: Error, Sendable, Equatable {
    case readFailed(errorNumber: Int32)
}

// Delivers whatever a child writes to a pipe as soon as it is written.
//
// `FileHandle.bytes` can't be used for this: on a pipe it holds data back until its
// internal buffer fills or the writer closes (measured on macOS 27: a line `cat`
// echoed arrived only when its stdin closed), which would stall every streamed
// answer. A dispatch read source fires as soon as the pipe is readable.
enum PipeChunks {
    // Large enough to take a whole burst of stream-json events in one read.
    static let readBufferByteCount = 64 * 1024

    static func chunks(from pipeReader: FileHandle) -> AsyncThrowingStream<Data, any Error> {
        let (chunks, chunksContinuation) = AsyncThrowingStream.makeStream(of: Data.self, throwing: (any Error).self)
        let readSource = DispatchSource.makeReadSource(
            fileDescriptor: pipeReader.fileDescriptor,
            queue: DispatchQueue(label: "com.openclicky.core.pipe-reader")
        )
        var readBuffer = [UInt8](repeating: 0, count: readBufferByteCount)
        readSource.setEventHandler {
            let readByteCount = read(pipeReader.fileDescriptor, &readBuffer, readBuffer.count)
            if readByteCount > 0 {
                chunksContinuation.yield(Data(readBuffer[0..<readByteCount]))
            } else if readByteCount == 0 {
                readSource.cancel()
                chunksContinuation.finish()
            } else if errno != EAGAIN && errno != EINTR {
                let readErrorNumber = errno
                readSource.cancel()
                chunksContinuation.finish(throwing: PipeReadError.readFailed(errorNumber: readErrorNumber))
            }
        }
        // The handler captures `pipeReader`, keeping its descriptor open until the
        // source is cancelled at end-of-file.
        readSource.setCancelHandler {
            _ = pipeReader
        }
        readSource.activate()
        return chunks
    }
}

// Splits a stream of byte chunks on "\n" only.
//
// `AsyncBytes.lines` would also split on "\r", U+0085, U+2028 and U+2029. JSON encoders
// such as Node's emit U+2028 and U+2029 unescaped inside strings, so model text
// containing them would cut a JSON line in half. Splitting on the newline byte alone
// is exactly the newline-delimited JSON framing both CLIs use.
struct NewlineDelimitedLines<Chunks: AsyncSequence>: AsyncSequence where Chunks.Element == Data {
    typealias Element = String

    let chunks: Chunks

    struct AsyncIterator: AsyncIteratorProtocol {
        var chunkIterator: Chunks.AsyncIterator
        var unterminatedBytes = Data()
        var hasReachedEndOfChunks = false

        mutating func next() async throws -> String? {
            while true {
                if let newlineIndex = unterminatedBytes.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: unterminatedBytes[unterminatedBytes.startIndex..<newlineIndex], as: UTF8.self)
                    unterminatedBytes = Data(unterminatedBytes[unterminatedBytes.index(after: newlineIndex)...])
                    return line
                }
                guard !hasReachedEndOfChunks else {
                    // A final line without a trailing newline is still a line.
                    guard !unterminatedBytes.isEmpty else { return nil }
                    defer { unterminatedBytes = Data() }
                    return String(decoding: unterminatedBytes, as: UTF8.self)
                }
                if let chunk = try await chunkIterator.next() {
                    unterminatedBytes.append(chunk)
                } else {
                    hasReachedEndOfChunks = true
                }
            }
        }
    }

    func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(chunkIterator: chunks.makeAsyncIterator())
    }
}

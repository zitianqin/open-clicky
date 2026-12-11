import Darwin
import Foundation

// Writes every byte to a file descriptor, retrying a write interrupted by a signal
// (EINTR). Returns nil once all of it is written, or the errno of the write that failed
// (EPIPE when the reader went away). Used by `AgentProcess` (a connector job's fd-3
// configuration), `MCPStdioTransport` (the helper's replies) and `NativeMessagingChannel`
// (browser and broker frames).
enum FileDescriptorWriting {
    static func writeFully(_ bytes: some ContiguousBytes, to fileDescriptor: Int32) -> Int32? {
        bytes.withUnsafeBytes { allBytes in
            var writtenByteCount = 0
            while writtenByteCount < allBytes.count {
                let writeResult = Darwin.write(fileDescriptor, allBytes.baseAddress! + writtenByteCount, allBytes.count - writtenByteCount)
                if writeResult < 0 {
                    let writeErrorNumber = errno
                    if writeErrorNumber == EINTR { continue }
                    return writeErrorNumber
                }
                writtenByteCount += writeResult
            }
            return nil
        }
    }
}

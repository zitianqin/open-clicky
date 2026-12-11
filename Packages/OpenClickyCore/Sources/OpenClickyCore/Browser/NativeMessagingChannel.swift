import Darwin
import Foundation

// Whole native-messaging frames over a pair of file descriptors: a browser's stdin and
// stdout in the bridge, or one connected Unix socket in the broker, the bridge and the
// helper. Reads come from a dispatch read source as soon as bytes arrive (no polling);
// writes go out on a serial queue of their own in order, so a peer that stops reading
// holds only that queue. Any read error, end of input, oversize frame or failed write
// ends `messages` and closes the channel.
final class NativeMessagingChannel: @unchecked Sendable {
    static let readChunkByteCount = 64 * 1024

    let messages: AsyncStream<Data>
    private let messagesContinuation: AsyncStream<Data>.Continuation
    private let readDescriptor: Int32
    private let writeDescriptor: Int32
    private let closesDescriptorsWhenDone: Bool
    private let maximumOutgoingMessageByteCount: Int
    private let readSource: DispatchSourceRead
    private let writeQueue: DispatchQueue
    // Touched only on the read source's queue.
    private var frameReader: NativeMessagingFrameReader
    private let stateLock = NSLock()
    private var isClosed = false

    init(readDescriptor: Int32, writeDescriptor: Int32, closesDescriptorsWhenDone: Bool, maximumIncomingMessageByteCount: Int, maximumOutgoingMessageByteCount: Int, label: String) {
        self.readDescriptor = readDescriptor
        self.writeDescriptor = writeDescriptor
        self.closesDescriptorsWhenDone = closesDescriptorsWhenDone
        self.maximumOutgoingMessageByteCount = maximumOutgoingMessageByteCount
        self.frameReader = NativeMessagingFrameReader(maximumIncomingMessageByteCount: maximumIncomingMessageByteCount)
        (messages, messagesContinuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .unbounded)
        let readQueue = DispatchQueue(label: "OpenClicky \(label) read")
        writeQueue = DispatchQueue(label: "OpenClicky \(label) write")
        readSource = DispatchSource.makeReadSource(fileDescriptor: readDescriptor, queue: readQueue)
        readSource.setEventHandler { [weak self] in self?.readAvailableBytes() }
        // The handler holds the descriptors itself, not the channel, so they are closed
        // even when the channel is released before the cancel is carried out.
        let writeQueue = writeQueue
        readSource.setCancelHandler {
            Self.closeDescriptors(readDescriptor: readDescriptor, writeDescriptor: writeDescriptor, closesDescriptorsWhenDone: closesDescriptorsWhenDone, writeQueue: writeQueue)
        }
        readSource.resume()
    }

    // A connected Unix socket, used both ways and closed with the channel.
    convenience init(connectedSocket socketDescriptor: Int32, maximumIncomingMessageByteCount: Int, maximumOutgoingMessageByteCount: Int, label: String) {
        self.init(readDescriptor: socketDescriptor, writeDescriptor: socketDescriptor, closesDescriptorsWhenDone: true, maximumIncomingMessageByteCount: maximumIncomingMessageByteCount, maximumOutgoingMessageByteCount: maximumOutgoingMessageByteCount, label: label)
    }

    deinit {
        close()
    }

    // Frames and queues one message. False when it is over the outgoing cap or the channel
    // is closed; a write that fails later closes the channel.
    @discardableResult
    func send(_ message: Data) -> Bool {
        guard !stateLock.withLock({ isClosed }) else { return false }
        let frame: Data
        do {
            frame = try NativeMessagingFrame.framed(message, maximumByteCount: maximumOutgoingMessageByteCount)
        } catch {
            return false
        }
        writeQueue.async { [self] in
            guard !stateLock.withLock({ isClosed }) else { return }
            if !Self.writeFully(frame, to: writeDescriptor) { close() }
        }
        return true
    }

    func close() {
        let wasOpen = stateLock.withLock {
            defer { isClosed = true }
            return !isClosed
        }
        guard wasOpen else { return }
        messagesContinuation.finish()
        readSource.cancel()
    }

    private func readAvailableBytes() {
        var readBuffer = [UInt8](repeating: 0, count: Self.readChunkByteCount)
        let readByteCount = readBuffer.withUnsafeMutableBytes { readBytes in
            Darwin.read(readDescriptor, readBytes.baseAddress, readBytes.count)
        }
        if readByteCount < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard readByteCount > 0 else {
            close()
            return
        }
        do {
            for message in try frameReader.messages(appending: Data(readBuffer[..<readByteCount])) {
                messagesContinuation.yield(message)
            }
        } catch {
            close()
        }
    }

    private static func closeDescriptors(readDescriptor: Int32, writeDescriptor: Int32, closesDescriptorsWhenDone: Bool, writeQueue: DispatchQueue) {
        // Writes already queued run first, so nothing is written to a closed number.
        writeQueue.sync {}
        guard closesDescriptorsWhenDone else { return }
        Darwin.close(readDescriptor)
        if writeDescriptor != readDescriptor { Darwin.close(writeDescriptor) }
    }

    static func writeFully(_ bytes: Data, to fileDescriptor: Int32) -> Bool {
        var writtenByteCount = 0
        while writtenByteCount < bytes.count {
            let result = bytes[(bytes.startIndex + writtenByteCount)...].withUnsafeBytes { unwrittenBytes in
                Darwin.write(fileDescriptor, unwrittenBytes.baseAddress, unwrittenBytes.count)
            }
            if result < 0 {
                if errno == EINTR { continue }
                return false
            }
            writtenByteCount += result
        }
        return true
    }
}

import Foundation

// Chrome's native-messaging framing: each message is UTF-8 JSON preceded by its length as
// a 32-bit unsigned integer in the machine's own byte order.
// https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging
enum NativeMessagingFrame {
    static let lengthPrefixByteCount = MemoryLayout<UInt32>.size
    // The browser refuses a message from the host longer than 1 MiB (1024 × 1024), and
    // drops the connection, so nothing longer is ever written.
    static let maximumOutgoingMessageByteCount = 1024 * 1024
    // The browser lets the extension send far more, so what OpenClicky reads is capped by
    // what its extension can need: a page cut to `BrowserReadLimits.standard` is well under
    // 1 MiB of JSON even with every character escaped, and four times that leaves room
    // without letting a runaway sender grow the reader without bound.
    static let maximumExtensionMessageByteCount = 4 * 1024 * 1024

    // The message with its length in front, or a refusal when it is longer than the
    // browser accepts. Between OpenClicky's own processes (the broker's socket) the same
    // framing is used with the larger cap the extension's messages need.
    static func framed(_ message: Data, maximumByteCount: Int = maximumOutgoingMessageByteCount) throws(NativeMessagingFrameError) -> Data {
        guard message.count <= maximumByteCount else {
            throw .messageTooLong(byteCount: message.count, maximumByteCount: maximumByteCount)
        }
        var frame = withUnsafeBytes(of: UInt32(message.count)) { Data($0) }
        frame.append(message)
        return frame
    }
}

enum NativeMessagingFrameError: Error, Hashable, Sendable {
    case messageTooLong(byteCount: Int, maximumByteCount: Int)
}

// Turns bytes as they arrive (a read can end anywhere: inside the length, inside a
// message, or across several messages) into whole messages. A length over the cap is
// refused as soon as it is read, before its message arrives, and the reader then refuses
// everything after it: the stream can't be trusted to be in step any more. Messages that
// were complete before that length are still returned: the call that read them returns
// them, and the refusal is thrown by that call only when it completed none, else by the
// next call.
struct NativeMessagingFrameReader: Sendable {
    let maximumIncomingMessageByteCount: Int
    // A smaller cap for the very first message, when given: the broker's hello, which
    // comes before the peer is known (a few KiB rather than 4 MiB).
    let maximumFirstMessageByteCount: Int?
    private var hasCompletedFirstMessage = false
    private var refusedMaximumByteCount = 0
    private var bufferedBytes: [UInt8] = []
    // Where the next unread byte is; consumed bytes are dropped once they're half the
    // buffer, so reading many small messages stays linear.
    private var readOffset = 0
    private var refusedLength: Int?

    init(maximumIncomingMessageByteCount: Int = NativeMessagingFrame.maximumExtensionMessageByteCount, maximumFirstMessageByteCount: Int? = nil) {
        self.maximumIncomingMessageByteCount = maximumIncomingMessageByteCount
        self.maximumFirstMessageByteCount = maximumFirstMessageByteCount
    }

    // Every message completed by these bytes, in order.
    mutating func messages(appending receivedBytes: Data) throws(NativeMessagingFrameError) -> [Data] {
        if let refusedLength {
            throw .messageTooLong(byteCount: refusedLength, maximumByteCount: refusedMaximumByteCount)
        }
        bufferedBytes.append(contentsOf: receivedBytes)
        var completedMessages: [Data] = []
        while bufferedBytes.count - readOffset >= NativeMessagingFrame.lengthPrefixByteCount {
            let lengthEndOffset = readOffset + NativeMessagingFrame.lengthPrefixByteCount
            let messageByteCount = Int(bufferedBytes[readOffset..<lengthEndOffset].withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            let maximumByteCount = hasCompletedFirstMessage ? maximumIncomingMessageByteCount : (maximumFirstMessageByteCount ?? maximumIncomingMessageByteCount)
            guard messageByteCount <= maximumByteCount else {
                refusedLength = messageByteCount
                refusedMaximumByteCount = maximumByteCount
                bufferedBytes = []
                readOffset = 0
                guard !completedMessages.isEmpty else {
                    throw .messageTooLong(byteCount: messageByteCount, maximumByteCount: maximumByteCount)
                }
                return completedMessages
            }
            guard bufferedBytes.count - lengthEndOffset >= messageByteCount else { break }
            completedMessages.append(Data(bufferedBytes[lengthEndOffset..<(lengthEndOffset + messageByteCount)]))
            hasCompletedFirstMessage = true
            readOffset = lengthEndOffset + messageByteCount
        }
        if readOffset * 2 >= bufferedBytes.count {
            bufferedBytes.removeFirst(readOffset)
            readOffset = 0
        }
        return completedMessages
    }
}

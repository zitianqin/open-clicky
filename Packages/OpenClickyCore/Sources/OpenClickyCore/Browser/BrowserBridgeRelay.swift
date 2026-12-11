import Darwin
import Foundation

// What the `openclicky-browser-bridge` executable does (plan Revision 1 item 6). The
// browser starts it for the extension's native-messaging port with stdin and stdout as
// the port; it relays each whole frame between the port and the broker's socket, as it
// is, without reading it. It connects only to the main executable of the app it is
// bundled in, and while OpenClicky isn't running (no socket, or a refused one) it waits
// for the socket's folder to change rather than polling. It ends when the browser closes
// stdin (the port was disconnected, or the browser quit).
public enum BrowserBridgeRelay {
    // Runs until the browser closes the port. Exit status 0.
    public static func run() async -> Int32 {
        let browserChannel = NativeMessagingChannel(
            readDescriptor: STDIN_FILENO, writeDescriptor: STDOUT_FILENO, closesDescriptorsWhenDone: false,
            maximumIncomingMessageByteCount: NativeMessagingFrame.maximumExtensionMessageByteCount,
            maximumOutgoingMessageByteCount: NativeMessagingFrame.maximumOutgoingMessageByteCount,
            label: "browser bridge port")
        await relay(browserChannel: browserChannel, socketURL: BrowserBrokerSocketLocation.socketURL, serverCheck: .forEnclosingApp())
        return 0
    }

    static func relay(browserChannel: NativeMessagingChannel, socketURL: URL, serverCheck: BrowserBrokerServerCheck) async {
        let brokerConnection = BrokerConnectionHolder()
        let brokerTask = Task {
            await keepConnectedToBroker(socketURL: socketURL, serverCheck: serverCheck, browserChannel: browserChannel, brokerConnection: brokerConnection)
        }
        for await browserMessage in browserChannel.messages {
            // With OpenClicky not connected there is nobody to give it to; the extension
            // only answers commands, and its waiter has gone with the old connection.
            brokerConnection.current?.send(browserMessage)
        }
        brokerTask.cancel()
        brokerConnection.current?.close()
    }

    private static func keepConnectedToBroker(socketURL: URL, serverCheck: BrowserBrokerServerCheck, browserChannel: NativeMessagingChannel, brokerConnection: BrokerConnectionHolder) async {
        let socketFolderURL = socketURL.deletingLastPathComponent()
        while !Task.isCancelled {
            // The watch starts before the attempt, so a socket made meanwhile (OpenClicky
            // starting, or restarting while this bridge was connected) is never missed;
            // and a refused or ended connection waits for a change rather than retrying
            // in a loop. Until the socket's folder exists, its nearest existing parent is
            // watched, and looked at again once the watch is in place, in case the folder
            // was made just before.
            let watchedFolderURL = nearestExistingFolder(of: socketFolderURL)
            let folderWatch = FolderChangeWatch(watching: watchedFolderURL)
            defer { folderWatch.stop() }
            if watchedFolderURL.standardizedFileURL.path == socketFolderURL.standardizedFileURL.path {
                if let brokerChannel = connectedBrokerChannel(socketURL: socketURL, serverCheck: serverCheck) {
                    brokerConnection.current = brokerChannel
                    for await brokerMessage in brokerChannel.messages {
                        browserChannel.send(brokerMessage)
                    }
                    brokerConnection.current = nil
                }
            } else if nearestExistingFolder(of: socketFolderURL).standardizedFileURL.path != watchedFolderURL.standardizedFileURL.path {
                continue
            }
            await folderWatch.nextChange()
        }
    }

    private static func connectedBrokerChannel(socketURL: URL, serverCheck: BrowserBrokerServerCheck) -> NativeMessagingChannel? {
        guard let connectedSocket = try? UnixDomainSocket.connect(to: socketURL) else { return nil }
        guard serverCheck.acceptsServer(onSocket: connectedSocket) else {
            close(connectedSocket)
            return nil
        }
        let brokerChannel = NativeMessagingChannel(connectedSocket: connectedSocket, maximumIncomingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, maximumOutgoingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, label: "browser bridge broker")
        guard let encodedHello = try? JSONEncoder().encode(BrowserBrokerHello.bridge()), brokerChannel.send(encodedHello) else {
            brokerChannel.close()
            return nil
        }
        return brokerChannel
    }

    static func nearestExistingFolder(of folderURL: URL) -> URL {
        var candidateURL = folderURL
        var isDirectory: ObjCBool = false
        while !(FileManager.default.fileExists(atPath: candidateURL.path, isDirectory: &isDirectory) && isDirectory.boolValue), candidateURL.path != "/" {
            candidateURL = candidateURL.deletingLastPathComponent()
        }
        return candidateURL
    }

    // The broker channel the browser's messages go to, set and read from the relay's two
    // tasks.
    private final class BrokerConnectionHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var channel: NativeMessagingChannel?

        var current: NativeMessagingChannel? {
            get { lock.withLock { channel } }
            set { lock.withLock { channel = newValue } }
        }
    }
}

// Tells when anything in one folder changes (an item added, removed or renamed), from a
// vnode dispatch source: no polling. A change before `nextChange()` is asked for is kept.
final class FolderChangeWatch: @unchecked Sendable {
    private let changes: AsyncStream<Void>
    private let folderSource: DispatchSourceFileSystemObject?

    init(watching folderURL: URL) {
        let (changes, changesContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.changes = changes
        let folderDescriptor = open(folderURL.path, O_EVTONLY | O_CLOEXEC)
        guard folderDescriptor >= 0 else {
            // Unwatchable: treated as changed at once, and the caller looks again.
            changesContinuation.yield()
            folderSource = nil
            return
        }
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: folderDescriptor, eventMask: [.write, .delete, .rename, .link, .revoke], queue: DispatchQueue(label: "OpenClicky folder watch"))
        source.setEventHandler { changesContinuation.yield() }
        source.setCancelHandler {
            close(folderDescriptor)
            changesContinuation.finish()
        }
        source.resume()
        folderSource = source
    }

    deinit {
        stop()
    }

    // Returns at the next change, or at once on cancellation or after `stop()`.
    func nextChange() async {
        var changeIterator = changes.makeAsyncIterator()
        _ = await changeIterator.next()
    }

    func stop() {
        folderSource?.cancel()
    }
}

import Darwin
import Foundation
import os

// What the `openclicky-browser-bridge` executable does (plan Revision 1 item 6). The
// browser starts it for the extension's native-messaging port with stdin and stdout as
// the port; it relays each whole frame between the port and the broker's socket, as it
// is, without reading it. It runs only when started by a supported browser for
// OpenClicky's extension (`BrowserLaunchCheck`), and connects only to the exact build of
// the app it is bundled in. While OpenClicky isn't running (no socket, or one another
// program holds) it waits for the socket's folder to change rather than polling. It ends
// when the browser closes stdin (the port was disconnected, or the browser quit), and
// also when OpenClicky refuses it before anything was relayed (an old bridge after an
// update), so the port disconnects and the extension starts the new one.
public enum BrowserBridgeRelay {
    private static let logger = Logger(subsystem: "com.openclicky", category: "BrowserBridge")

    // Runs until the browser closes the port. Exit status 0, or 1 when the launch check
    // refuses or the socket's folder can't be watched.
    public static func run() async -> Int32 {
        if let refusal = BrowserLaunchCheck.real.refusal(commandLineArguments: CommandLine.arguments, parentProcessIdentifier: getppid()) {
            logger.error("The browser bridge won't run: \(refusal, privacy: .public)")
            return 1
        }
        let browserChannel = NativeMessagingChannel(
            readDescriptor: STDIN_FILENO, writeDescriptor: STDOUT_FILENO, closesDescriptorsWhenDone: false,
            maximumIncomingMessageByteCount: NativeMessagingFrame.maximumExtensionMessageByteCount,
            maximumOutgoingMessageByteCount: NativeMessagingFrame.maximumOutgoingMessageByteCount,
            label: "browser bridge port")
        let relayEnd = await relay(browserChannel: browserChannel, socketURL: BrowserBrokerSocketLocation.socketURL, serverCheck: .forEnclosingApp())
        return relayEnd == .folderUnwatchable ? 1 : 0
    }

    enum RelayEnd: Equatable, Sendable {
        case browserClosedThePort
        case refusedByOpenClicky
        case folderUnwatchable
    }

    static func relay(browserChannel: NativeMessagingChannel, socketURL: URL, serverCheck: BrowserBrokerServerCheck) async -> RelayEnd {
        let brokerConnection = BrokerConnectionHolder()
        let brokerTask = Task {
            await keepConnectedToBroker(socketURL: socketURL, serverCheck: serverCheck, browserChannel: browserChannel, brokerConnection: brokerConnection)
        }
        for await browserMessage in browserChannel.messages {
            // With OpenClicky not connected there is nobody to give it to; the extension
            // only answers commands, and its waiter has gone with the old connection.
            if let brokerChannel = brokerConnection.current {
                brokerConnection.noteTrafficRelayed()
                brokerChannel.send(browserMessage)
            }
        }
        // The port closed, or the broker loop closed it to end the bridge.
        brokerTask.cancel()
        brokerConnection.current?.close()
        return await brokerTask.value ?? .browserClosedThePort
    }

    // Returns why the bridge must end, closing the port first; nil when cancelled because
    // the browser closed the port.
    private static func keepConnectedToBroker(socketURL: URL, serverCheck: BrowserBrokerServerCheck, browserChannel: NativeMessagingChannel, brokerConnection: BrokerConnectionHolder) async -> RelayEnd? {
        let socketFolderURL = socketURL.deletingLastPathComponent()
        while !Task.isCancelled {
            // The watch starts before the attempt, so a socket made meanwhile (OpenClicky
            // starting, or restarting while this bridge was connected) is never missed;
            // and a connection the server check refuses waits for a change rather than
            // retrying in a loop. Until the socket's folder exists, its nearest existing
            // parent is watched, and looked at again once the watch is in place, in case
            // the folder was made just before.
            let watchedFolderURL = nearestExistingFolder(of: socketFolderURL)
            guard let folderWatch = FolderChangeWatch(watching: watchedFolderURL) else {
                logger.error("The browser bridge can't watch the folder OpenClicky's socket appears in")
                browserChannel.close()
                return .folderUnwatchable
            }
            defer { folderWatch.stop() }
            if watchedFolderURL.standardizedFileURL.path == socketFolderURL.standardizedFileURL.path {
                if let brokerChannel = connectedBrokerChannel(socketURL: socketURL, serverCheck: serverCheck) {
                    brokerConnection.start(brokerChannel)
                    for await brokerMessage in brokerChannel.messages {
                        brokerConnection.noteTrafficRelayed()
                        browserChannel.send(brokerMessage)
                    }
                    if !brokerConnection.finishAndReportWhetherTrafficFlowed() {
                        // OpenClicky closed the connection before anything was relayed:
                        // it refused this bridge (another build). Ending lets the browser
                        // start the bridge the app now holds.
                        logger.notice("OpenClicky refused this browser bridge; ending so the browser starts the current one")
                        browserChannel.close()
                        return .refusedByOpenClicky
                    }
                }
            } else if nearestExistingFolder(of: socketFolderURL).standardizedFileURL.path != watchedFolderURL.standardizedFileURL.path {
                continue
            }
            await folderWatch.nextChange()
        }
        return nil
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

    // The broker channel the browser's messages go to, and whether anything has been
    // relayed over it, set and read from the relay's two tasks.
    private final class BrokerConnectionHolder: @unchecked Sendable {
        private let lock = NSLock()
        private var channel: NativeMessagingChannel?
        private var hasRelayedTraffic = false

        var current: NativeMessagingChannel? {
            lock.withLock { channel }
        }

        func start(_ newChannel: NativeMessagingChannel) {
            lock.withLock {
                channel = newChannel
                hasRelayedTraffic = false
            }
        }

        func noteTrafficRelayed() {
            lock.withLock { hasRelayedTraffic = true }
        }

        func finishAndReportWhetherTrafficFlowed() -> Bool {
            lock.withLock {
                channel = nil
                return hasRelayedTraffic
            }
        }
    }
}

// Tells when anything in one folder changes (an item added, removed or renamed), from a
// vnode dispatch source: no polling. A change before `nextChange()` is asked for is kept.
// Nil when the folder can't be opened for watching.
final class FolderChangeWatch: @unchecked Sendable {
    private let changes: AsyncStream<Void>
    private let folderSource: DispatchSourceFileSystemObject

    init?(watching folderURL: URL) {
        let folderDescriptor = open(folderURL.path, O_EVTONLY | O_CLOEXEC)
        guard folderDescriptor >= 0 else { return nil }
        let (changes, changesContinuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.changes = changes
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
        folderSource.cancel()
    }
}

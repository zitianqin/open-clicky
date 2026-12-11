import Darwin
import Foundation
import os

// The app's end of the browser connection (plan Revision 1 items 1, 6 and 8). It listens
// on one socket; each browser that runs OpenClicky's extension starts the bridge, which
// connects as a `bridge`, and each job turn with browser tools starts the Mac apps helper,
// which connects as a `helper` with the turn's one-shot token. The broker routes each
// helper tool call to the right bridge, waits at most `requestTimeout` for its answer,
// cuts it to the read limits and checks every address it returns against the site policy
// again, whatever the extension did.
//
// Bridge connections are numbered from 1 in the order they arrive; a tab is named by its
// connection number and the browser's own tab id (`BrowserTabReference`), so tabs of two
// browsers never mix. Every connection's peer must be exactly the bundled bridge or
// helper (the same code directory hash, read from the app's own bundle at launch); any
// other peer is closed at once, and a peer must say hello (one small frame) within
// `helloTimeout`. A bridge is answered with `BrowserBrokerAccepted`; one from an earlier
// build is closed at accept, before that frame, so it exits and the browser starts the
// current one.
public actor BrowserBroker: BrowserTurnTokenIssuing {
    static let defaultRequestTimeout: Duration = .seconds(20)
    static let defaultHelloTimeout: Duration = .seconds(5)
    // How long accepting rests after a failure other than an interruption.
    static let acceptFailurePause: DispatchTimeInterval = .milliseconds(500)
    // A hello is a version, a role and a 64-character token; anything bigger is refused
    // before the peer is accepted.
    static let maximumHelloByteCount = 4 * 1024
    // The broker's socket carries the extension's messages, up to their cap, both ways.
    static let maximumSocketMessageByteCount = NativeMessagingFrame.maximumExtensionMessageByteCount

    private struct PendingExtensionRequest {
        let bridgeConnectionNumber: Int64
        let continuation: CheckedContinuation<ExtensionRequestOutcome, Never>
        let timeoutTask: Task<Void, Never>
    }

    enum ExtensionRequestOutcome: Sendable {
        case answered(BrowserExtensionResponse)
        case refused(BrowserBrokerRefusal)
    }

    private static let logger = Logger(subsystem: "com.openclicky", category: "BrowserBroker")
    private let peerIdentityReader: any BrowserPeerIdentityReading
    private let expectedBridgeIdentity: BrowserCodeIdentity?
    private let expectedHelperIdentity: BrowserCodeIdentity?
    private let blockedSitesProvider: @Sendable () async -> [BrowserSitePattern]
    private let requestTimeout: Duration
    private let helloTimeout: Duration
    private let readLimits: BrowserReadLimits

    private var bridgeChannelsByConnectionNumber: [Int64: NativeMessagingChannel] = [:]
    private var nextBridgeConnectionNumber: Int64 = 1
    private var pendingExtensionRequestsByID: [Int64: PendingExtensionRequest] = [:]
    private var nextExtensionRequestID: Int64 = 1
    // Tokens issued and not yet spent or dropped. A token is spent by the helper
    // connection that presents it (one-shot: a helper that disconnects can't come back
    // with it); its channel stays under the token until the turn drops it.
    private var liveTurnTokens: Set<String> = []
    private var helperChannelsByTurnToken: [String: NativeMessagingChannel] = [:]
    private var acceptSource: DispatchSourceRead?
    // Set by `shutDown()`: a connection admitted just before it, still on its way to the
    // actor, is closed rather than registered.
    private var isShutDown = false

    // `expectedBridgeIdentity` and `expectedHelperIdentity` are the bundled programs'
    // (`BrowserCodeIdentity.ofExecutable`); nil (one missing from the bundle) refuses
    // every peer in that role.
    public init(expectedBridgeExecutableURL: URL?, expectedHelperExecutableURL: URL?, blockedSitesProvider: @escaping @Sendable () async -> [BrowserSitePattern]) {
        self.init(
            peerIdentityReader: SecurityFrameworkPeerIdentityReader(),
            expectedBridgeIdentity: expectedBridgeExecutableURL.flatMap(BrowserCodeIdentity.ofExecutable(at:)),
            expectedHelperIdentity: expectedHelperExecutableURL.flatMap(BrowserCodeIdentity.ofExecutable(at:)),
            blockedSitesProvider: blockedSitesProvider,
            requestTimeout: Self.defaultRequestTimeout,
            readLimits: .standard)
    }

    init(peerIdentityReader: any BrowserPeerIdentityReading, expectedBridgeIdentity: BrowserCodeIdentity?, expectedHelperIdentity: BrowserCodeIdentity?, blockedSitesProvider: @escaping @Sendable () async -> [BrowserSitePattern], requestTimeout: Duration, helloTimeout: Duration = defaultHelloTimeout, readLimits: BrowserReadLimits) {
        self.peerIdentityReader = peerIdentityReader
        self.expectedBridgeIdentity = expectedBridgeIdentity
        self.expectedHelperIdentity = expectedHelperIdentity
        self.blockedSitesProvider = blockedSitesProvider
        self.requestTimeout = requestTimeout
        self.helloTimeout = helloTimeout
        self.readLimits = readLimits
    }

    // Makes the socket folder and listens in it. Connections are taken as they arrive
    // (a dispatch read source on the listening socket; no polling).
    public func startListening() throws(BrowserBrokerSocketError) {
        try startListening(inBaseFolder: BrowserBrokerSocketLocation.folderBaseURL)
    }

    func startListening(inBaseFolder baseFolderURL: URL) throws(BrowserBrokerSocketError) {
        // A broker shut down before it got to listen (the switch turned off at once) stays off.
        guard acceptSource == nil, !isShutDown else { return }
        try BrowserBrokerSocketLocation.prepareFolder(inBaseFolder: baseFolderURL)
        let listeningSocket = try UnixDomainSocket.listen(at: BrowserBrokerSocketLocation.socketURL(inBaseFolder: baseFolderURL))
        let acceptQueue = DispatchQueue(label: "OpenClicky browser broker accept")
        let newAcceptSource = DispatchSource.makeReadSource(fileDescriptor: listeningSocket, queue: acceptQueue)
        // Touched only on the accept queue.
        let acceptPause = AcceptPause()
        newAcceptSource.setEventHandler { [weak self, weak newAcceptSource] in
            let connectedSocket = accept(listeningSocket, nil, nil)
            guard connectedSocket >= 0 else {
                let acceptErrorNumber = errno
                guard ![EINTR, EAGAIN, ECONNABORTED].contains(acceptErrorNumber), let newAcceptSource else { return }
                // Out of descriptors (EMFILE, ENFILE) or worse: the pending connection
                // stays readable, so the source would fire again at once. It rests for a
                // moment instead, logged once per run of failures.
                if !acceptPause.hasLoggedFailure {
                    acceptPause.hasLoggedFailure = true
                    Self.logger.error("Accepting a browser connection failed: \(String(cString: strerror(acceptErrorNumber)), privacy: .public); pausing")
                }
                newAcceptSource.suspend()
                acceptQueue.asyncAfter(deadline: .now() + Self.acceptFailurePause) { newAcceptSource.resume() }
                return
            }
            acceptPause.hasLoggedFailure = false
            guard let self else {
                close(connectedSocket)
                return
            }
            UnixDomainSocket.prepare(connectedSocket)
            self.admitConnection(connectedSocket)
        }
        newAcceptSource.setCancelHandler { close(listeningSocket) }
        newAcceptSource.resume()
        acceptSource = newAcceptSource
    }

    // Closes the socket and every connection; waiting calls are answered as not connected.
    public func shutDown() {
        isShutDown = true
        acceptSource?.cancel()
        acceptSource = nil
        bridgeChannelsByConnectionNumber.values.forEach { $0.close() }
        helperChannelsByTurnToken.values.forEach { $0.close() }
        for requestID in Array(pendingExtensionRequestsByID.keys) {
            finishExtensionRequest(requestID, with: .refused(.browserNotConnected))
        }
    }

    public func issueTurnToken() -> String {
        let token = BrowserHelperTurnToken.generate()
        liveTurnTokens.insert(token)
        return token
    }

    // The turn ended: its token can't be spent any more, and its helper is disconnected.
    public func dropTurnToken(_ token: String) {
        liveTurnTokens.remove(token)
        helperChannelsByTurnToken.removeValue(forKey: token)?.close()
    }

    private final class AcceptPause: @unchecked Sendable {
        var hasLoggedFailure = false
    }

    // One accepted (or, in tests, paired) socket. The peer's identity is read here, on
    // the caller's queue rather than the actor (Security's calls can take a while), and
    // a peer that is neither bundled program, another build of the bridge included, is
    // closed unread; only a matching one reaches the actor.
    nonisolated func admitConnection(_ connectedSocket: Int32) {
        guard let peerIdentity = peerIdentityReader.identityOfPeer(onSocket: connectedSocket),
              peerIdentity == expectedBridgeIdentity || peerIdentity == expectedHelperIdentity else {
            Self.logger.error("Refused a browser connection: not the bundled bridge or helper")
            close(connectedSocket)
            return
        }
        Task { await self.adoptConnection(connectedSocket, peerIdentity: peerIdentity) }
    }

    // Its first message must be a small hello, within `helloTimeout`, for the role the
    // peer is. A bridge is answered with `BrowserBrokerAccepted`.
    private func adoptConnection(_ connectedSocket: Int32, peerIdentity: BrowserCodeIdentity) async {
        guard !isShutDown else {
            close(connectedSocket)
            return
        }
        let channel = NativeMessagingChannel(connectedSocket: connectedSocket, maximumIncomingMessageByteCount: Self.maximumSocketMessageByteCount, maximumFirstIncomingMessageByteCount: Self.maximumHelloByteCount, maximumOutgoingMessageByteCount: Self.maximumSocketMessageByteCount, label: "browser broker connection")
        let helloTimeout = self.helloTimeout
        let helloDeadline = Task {
            try? await Task.sleep(for: helloTimeout)
            guard !Task.isCancelled else { return }
            channel.close()
        }
        // Also for a peer that closes before saying hello.
        defer { helloDeadline.cancel() }
        var acceptedPeer: AcceptedPeer?
        for await message in channel.messages {
            switch acceptedPeer {
            case nil:
                helloDeadline.cancel()
                acceptedPeer = acceptPeer(saying: message, peerIdentity: peerIdentity, over: channel)
                if acceptedPeer == nil {
                    channel.close()
                    return
                }
            case .bridge(let bridgeConnectionNumber):
                receiveExtensionMessage(message, fromBridge: bridgeConnectionNumber)
            case .helper:
                receiveHelperMessage(message, over: channel)
            }
        }
        switch acceptedPeer {
        case nil:
            break
        case .bridge(let bridgeConnectionNumber):
            bridgeChannelsByConnectionNumber.removeValue(forKey: bridgeConnectionNumber)
            Self.logger.info("Browser \(bridgeConnectionNumber) disconnected")
            for (requestID, pendingRequest) in pendingExtensionRequestsByID where pendingRequest.bridgeConnectionNumber == bridgeConnectionNumber {
                finishExtensionRequest(requestID, with: .refused(.browserNotConnected))
            }
        case .helper(let turnToken):
            // Tokens are one-shot, so this channel is the only one ever under its token.
            helperChannelsByTurnToken.removeValue(forKey: turnToken)
        }
    }

    private enum AcceptedPeer {
        case bridge(connectionNumber: Int64)
        case helper(turnToken: String)
    }

    private func acceptPeer(saying helloMessage: Data, peerIdentity: BrowserCodeIdentity, over channel: NativeMessagingChannel) -> AcceptedPeer? {
        guard let hello = try? JSONDecoder().decode(BrowserBrokerHello.self, from: helloMessage),
              hello.version == BrowserWireProtocol.version else {
            Self.logger.error("Refused a browser connection: no readable hello of this version")
            return nil
        }
        switch hello.role {
        case .bridge:
            guard peerIdentity == expectedBridgeIdentity else {
                Self.logger.error("Refused a bridge connection: not the bundled bridge")
                return nil
            }
            let bridgeConnectionNumber = nextBridgeConnectionNumber
            nextBridgeConnectionNumber += 1
            guard let encodedAccepted = try? JSONEncoder().encode(BrowserBrokerAccepted.current), channel.send(encodedAccepted) else {
                Self.logger.error("Couldn't tell a bridge it was accepted")
                return nil
            }
            bridgeChannelsByConnectionNumber[bridgeConnectionNumber] = channel
            Self.logger.info("Browser \(bridgeConnectionNumber) connected")
            return .bridge(connectionNumber: bridgeConnectionNumber)
        case .helper:
            guard peerIdentity == expectedHelperIdentity else {
                Self.logger.error("Refused a helper connection: not the bundled helper")
                return nil
            }
            guard let token = hello.token, liveTurnTokens.remove(token) != nil else {
                Self.logger.error("Refused a helper connection: its turn token is unknown, spent or dropped")
                return nil
            }
            helperChannelsByTurnToken[token] = channel
            return .helper(turnToken: token)
        }
    }

    private func receiveHelperMessage(_ message: Data, over channel: NativeMessagingChannel) {
        guard let toolCall = try? JSONDecoder().decode(BrowserBrokerToolCall.self, from: message) else {
            // A call with no readable id can't be answered (S2 rule b); one with an id is
            // answered as unreadable.
            if let envelope = try? JSONDecoder().decode(BrowserMessageIDEnvelope.self, from: message) {
                send(BrowserBrokerToolResult(callID: envelope.id, outcome: .refused(.responseUnreadable)), to: channel)
            }
            return
        }
        // Each call runs on its own, so a slow page doesn't hold up a listing.
        Task {
            let outcome = await self.outcome(of: toolCall.request)
            self.send(BrowserBrokerToolResult(callID: toolCall.callID, outcome: outcome), to: channel)
        }
    }

    private func send(_ toolResult: BrowserBrokerToolResult, to channel: NativeMessagingChannel) {
        guard let encodedResult = try? JSONEncoder().encode(toolResult), channel.send(encodedResult) else {
            Self.logger.error("Couldn't send a browser tool result to the helper")
            return
        }
    }

    // One tool call's result. Every address that comes back is checked against the site
    // policy here, with the blocked sites as they are now.
    func outcome(of request: BrowserToolRequest) async -> BrowserBrokerToolResult.Outcome {
        let blockedSites = await blockedSitesProvider()
        let sitePolicy = BrowserSitePolicy(blockedSites: blockedSites)
        switch request {
        case .listSharedTabs:
            let connectionNumbers = bridgeChannelsByConnectionNumber.keys.sorted()
            guard !connectionNumbers.isEmpty else { return .refused(.noBrowserConnected) }
            // Every browser is asked at once, so one slow browser costs one timeout, not
            // one each; the answers are joined in connection order.
            let outcomesByConnectionNumber = await withTaskGroup(of: (Int64, ExtensionRequestOutcome).self) { askingGroup in
                for connectionNumber in connectionNumbers {
                    askingGroup.addTask {
                        (connectionNumber, await self.askExtension(onBridge: connectionNumber, body: .listSharedTabs, blockedSites: blockedSites))
                    }
                }
                var outcomesByConnectionNumber: [Int64: ExtensionRequestOutcome] = [:]
                for await (connectionNumber, outcome) in askingGroup {
                    outcomesByConnectionNumber[connectionNumber] = outcome
                }
                return outcomesByConnectionNumber
            }
            var sharedTabs: [BrowserBrokerSharedTab] = []
            var didAnyBrowserList = false
            var firstRefusal: BrowserBrokerRefusal?
            for connectionNumber in connectionNumbers {
                switch outcomesByConnectionNumber[connectionNumber] ?? .refused(.browserNotConnected) {
                case .answered(let response):
                    switch response.outcome {
                    case .sharedTabs(let browserSharedTabs):
                        didAnyBrowserList = true
                        sharedTabs += browserSharedTabs
                            .filter { sitePolicy.refusal(forAddress: $0.address) == nil }
                            .map { BrowserBrokerSharedTab(browserConnectionNumber: connectionNumber, tabID: $0.tabID, address: $0.address, title: $0.title) }
                    case .refused(let commandRefusal):
                        firstRefusal = firstRefusal ?? .extensionRefused(commandRefusal)
                    case .page:
                        firstRefusal = firstRefusal ?? .responseUnreadable
                    }
                case .refused(let brokerRefusal):
                    firstRefusal = firstRefusal ?? brokerRefusal
                }
            }
            // One browser listing is enough; only when none did is the first reason given,
            // since an empty list would hide why (paused, no answer).
            if !didAnyBrowserList, let firstRefusal {
                return .refused(firstRefusal)
            }
            return .sharedTabs(sharedTabs)
        case .readPage(let tab, let address):
            if let siteRefusal = sitePolicy.refusal(forAddress: address) {
                return .refused(.siteNotAllowed(reason: siteRefusal.description))
            }
            switch await askExtension(onBridge: tab.browserConnectionNumber, body: .readPage(tabID: tab.tabID, address: address), blockedSites: blockedSites) {
            case .answered(let response):
                switch response.outcome {
                case .page(let pageContent):
                    // The page may have moved (a redirect, a script) since it was asked for.
                    if let siteRefusal = sitePolicy.refusal(forAddress: pageContent.address) {
                        return .refused(.siteNotAllowed(reason: siteRefusal.description))
                    }
                    return .page(pageContent)
                case .refused(let commandRefusal):
                    return .refused(.extensionRefused(commandRefusal))
                case .sharedTabs:
                    return .refused(.responseUnreadable)
                }
            case .refused(let brokerRefusal):
                return .refused(brokerRefusal)
            }
        }
    }

    // Sends one command to one bridge and waits for its answer, the bridge going away or
    // the timeout, whichever comes first. The answer is cut to the read limits.
    func askExtension(onBridge bridgeConnectionNumber: Int64, body: BrowserExtensionCommand.Body, blockedSites: [BrowserSitePattern]) async -> ExtensionRequestOutcome {
        guard let bridgeChannel = bridgeChannelsByConnectionNumber[bridgeConnectionNumber] else {
            return .refused(.browserNotConnected)
        }
        let requestID = nextExtensionRequestID
        nextExtensionRequestID += 1
        let command = BrowserExtensionCommand(requestID: requestID, blockedSites: blockedSites, limits: readLimits, body: body)
        guard let encodedCommand = try? JSONEncoder().encode(command) else {
            return .refused(.responseUnreadable)
        }
        return await withCheckedContinuation { continuation in
            let requestTimeout = self.requestTimeout
            let timeoutTask = Task {
                try? await Task.sleep(for: requestTimeout)
                guard !Task.isCancelled else { return }
                self.finishExtensionRequest(requestID, with: .refused(.browserDidNotAnswer))
            }
            pendingExtensionRequestsByID[requestID] = PendingExtensionRequest(bridgeConnectionNumber: bridgeConnectionNumber, continuation: continuation, timeoutTask: timeoutTask)
            if !bridgeChannel.send(encodedCommand) {
                finishExtensionRequest(requestID, with: .refused(.browserNotConnected))
            }
        }
    }

    private func receiveExtensionMessage(_ message: Data, fromBridge bridgeConnectionNumber: Int64) {
        let decoder = JSONDecoder()
        let outcome: ExtensionRequestOutcome
        let requestID: Int64
        do {
            let response = try decoder.decode(BrowserExtensionResponse.self, from: message)
            requestID = response.requestID
            outcome = .answered(response.boundedBy(readLimits))
        } catch {
            // No readable id: nothing to answer, the waiter times out.
            guard let envelope = try? decoder.decode(BrowserMessageIDEnvelope.self, from: message) else {
                Self.logger.error("Browser \(bridgeConnectionNumber) sent a message with no readable id")
                return
            }
            requestID = envelope.id
            outcome = .refused(error is BrowserWireProtocolVersionMismatch ? .extensionVersionMismatch : .responseUnreadable)
        }
        // Only the bridge a request went to may answer it.
        guard pendingExtensionRequestsByID[requestID]?.bridgeConnectionNumber == bridgeConnectionNumber else {
            Self.logger.error("Browser \(bridgeConnectionNumber) answered a request it wasn't sent")
            return
        }
        finishExtensionRequest(requestID, with: outcome)
    }

    private func finishExtensionRequest(_ requestID: Int64, with outcome: ExtensionRequestOutcome) {
        guard let pendingRequest = pendingExtensionRequestsByID.removeValue(forKey: requestID) else { return }
        pendingRequest.timeoutTask.cancel()
        pendingRequest.continuation.resume(returning: outcome)
    }

    // For tests: whether a bridge is connected under this number yet.
    func isBridgeConnected(_ bridgeConnectionNumber: Int64) -> Bool {
        bridgeChannelsByConnectionNumber[bridgeConnectionNumber] != nil
    }

    func isHelperConnected(withTurnToken token: String) -> Bool {
        helperChannelsByTurnToken[token] != nil
    }
}

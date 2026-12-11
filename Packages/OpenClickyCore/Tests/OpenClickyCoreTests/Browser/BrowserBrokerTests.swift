import Darwin
import Foundation
import Testing
@testable import OpenClickyCore

// The broker over socket pairs, with a fake signature reader: which peers it lets in, how
// it routes and checks answers, and the bridge's frame-by-frame relay.
struct BrowserBrokerTests {
    static let bridgeIdentity = BrowserCodeIdentity(codeDirectoryHash: Data([1, 1, 1]), teamIdentifier: nil, signingIdentifier: "openclicky-browser-bridge")
    static let helperIdentity = BrowserCodeIdentity(codeDirectoryHash: Data([2, 2, 2]), teamIdentifier: nil, signingIdentifier: "openclicky-mac-tools")
    static let appIdentity = BrowserCodeIdentity(codeDirectoryHash: Data([3, 3, 3]), teamIdentifier: nil, signingIdentifier: "com.openclicky.app")
    static let otherProgramIdentity = BrowserCodeIdentity(codeDirectoryHash: Data([9, 9, 9]), teamIdentifier: nil, signingIdentifier: "openclicky-browser-bridge")

    // The identity each socket's peer is said to have, by descriptor.
    final class FakePeerIdentityReader: BrowserPeerIdentityReading, @unchecked Sendable {
        private let lock = NSLock()
        private var identitiesBySocket: [Int32: BrowserCodeIdentity] = [:]
        private let identityForUnknownSockets: BrowserCodeIdentity?

        init(identityForUnknownSockets: BrowserCodeIdentity? = nil) {
            self.identityForUnknownSockets = identityForUnknownSockets
        }

        func setIdentity(_ identity: BrowserCodeIdentity?, forSocket socketDescriptor: Int32) {
            lock.withLock { identitiesBySocket[socketDescriptor] = identity }
        }

        func identityOfPeer(onSocket socketDescriptor: Int32) -> BrowserCodeIdentity? {
            lock.withLock { identitiesBySocket[socketDescriptor] ?? identityForUnknownSockets }
        }
    }

    let identityReader = FakePeerIdentityReader()

    func makeBroker(blockedSites: [BrowserSitePattern] = [], requestTimeout: Duration = .seconds(5)) -> BrowserBroker {
        BrowserBroker(
            peerIdentityReader: identityReader,
            expectedBridgeIdentity: Self.bridgeIdentity,
            expectedHelperIdentity: Self.helperIdentity,
            blockedSitesProvider: { blockedSites },
            requestTimeout: requestTimeout,
            readLimits: .standard)
    }

    // A peer on a socket pair: the broker adopts one end, the test holds the other.
    func connectPeer(to broker: BrowserBroker, signedAs identity: BrowserCodeIdentity) throws -> Int32 {
        let (brokerSocket, peerSocket) = try #require(UnixDomainSocket.connectedPair())
        identityReader.setIdentity(identity, forSocket: brokerSocket)
        Task { await broker.adoptConnection(brokerSocket) }
        return peerSocket
    }

    func connectBridge(to broker: BrowserBroker, signedAs identity: BrowserCodeIdentity = bridgeIdentity) throws -> NativeMessagingChannel {
        let peerSocket = try connectPeer(to: broker, signedAs: identity)
        let bridgeChannel = NativeMessagingChannel(connectedSocket: peerSocket, maximumIncomingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, maximumOutgoingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, label: "test bridge")
        bridgeChannel.send(try JSONEncoder().encode(BrowserBrokerHello.bridge()))
        return bridgeChannel
    }

    func connectHelper(to broker: BrowserBroker, turnToken: String, signedAs identity: BrowserCodeIdentity = helperIdentity) throws -> BrowserBrokerClient {
        let peerSocket = try connectPeer(to: broker, signedAs: identity)
        let serverIdentityReader = FakePeerIdentityReader(identityForUnknownSockets: Self.appIdentity)
        let serverCheck = BrowserBrokerServerCheck(peerIdentityReader: serverIdentityReader, expectedServerIdentity: Self.appIdentity)
        return try #require(BrowserBrokerClient.connect(overConnectedSocket: peerSocket, turnToken: turnToken, serverCheck: serverCheck))
    }

    func waitUntil(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !(await condition()) {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // A fake extension on a bridge channel: answers each command with what `answer` gives,
    // or nothing for nil.
    func answerCommands(on bridgeChannel: NativeMessagingChannel, with answer: @escaping @Sendable (BrowserExtensionCommand) -> Data?) {
        Task {
            for await message in bridgeChannel.messages {
                guard let command = try? JSONDecoder().decode(BrowserExtensionCommand.self, from: message) else { continue }
                if let answerData = answer(command) { bridgeChannel.send(answerData) }
            }
        }
    }

    static func encoded(_ response: BrowserExtensionResponse) -> Data {
        try! JSONEncoder().encode(response)
    }

    static func page(at address: String) -> BrowserPageContent {
        BrowserPageContent(title: "Title", address: address, text: "Text", isTextTruncated: false, elements: [], isElementListTruncated: false)
    }

    @Test func aBridgeWithAnotherSignatureIsRefused() async throws {
        let broker = makeBroker()
        let bridgeChannel = try connectBridge(to: broker, signedAs: Self.otherProgramIdentity)
        for await _ in bridgeChannel.messages {}
        #expect(await broker.isBridgeConnected(1) == false)
        #expect(await broker.outcome(of: .listSharedTabs) == .refused(.noBrowserConnected))
    }

    @Test func aHelperIsLetInOnlyWithALiveUnspentTokenAndItsSignature() async throws {
        let broker = makeBroker()
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: BrowserHelperTurnToken.generate()) == false)

        let firstTurnToken = await broker.issueTurnToken()
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: firstTurnToken, signedAs: Self.bridgeIdentity) == false)
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: firstTurnToken) == true)
        // Spent: a second connection with the same token is refused.
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: firstTurnToken) == false)

        // The turn ends: its helper is disconnected, and its token no longer works while
        // another turn's does.
        let secondTurnToken = await broker.issueTurnToken()
        await broker.dropTurnToken(firstTurnToken)
        #expect(await broker.isHelperConnected(withTurnToken: firstTurnToken) == false)
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: firstTurnToken) == false)
        #expect(await connectHelperAndSeeIfLetIn(broker: broker, turnToken: secondTurnToken) == true)
    }

    private func connectHelperAndSeeIfLetIn(broker: BrowserBroker, turnToken: String, signedAs identity: BrowserCodeIdentity = helperIdentity) async -> Bool {
        guard let helperClient = try? connectHelper(to: broker, turnToken: turnToken, signedAs: identity) else { return false }
        // A refused helper's calls end as not connected; one let in reaches the broker,
        // which has no browser.
        return await helperClient.call(.listSharedTabs) == .refused(.noBrowserConnected)
    }

    @Test func aBrowserThatDoesNotAnswerTimesOut() async throws {
        let broker = makeBroker(requestTimeout: .milliseconds(100))
        let bridgeChannel = try connectBridge(to: broker)
        answerCommands(on: bridgeChannel) { _ in nil }
        try await waitUntil { await broker.isBridgeConnected(1) }
        let readOutcome = await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 7), address: "https://example.com/"))
        #expect(readOutcome == .refused(.browserDidNotAnswer))
    }

    @Test func everyReturnedAddressIsCheckedAgainstTheSitePolicy() async throws {
        let broker = makeBroker(blockedSites: [try BrowserSitePattern(validating: "blocked.example")])
        let bridgeChannel = try connectBridge(to: broker)
        answerCommands(on: bridgeChannel) { command in
            switch command.body {
            case .listSharedTabs:
                return Self.encoded(BrowserExtensionResponse(requestID: command.requestID, outcome: .sharedTabs([
                    BrowserSharedTab(tabID: 1, address: "https://example.com/", title: "Fine"),
                    BrowserSharedTab(tabID: 2, address: "https://www.blocked.example/", title: "Blocked"),
                    BrowserSharedTab(tabID: 3, address: "http://localhost:3000/", title: "Local"),
                ])))
            case .readPage(let tabID, _):
                // Tab 1 was redirected to a blocked site after it was listed.
                let pageAddress = tabID == 1 ? "https://blocked.example/landing" : "https://example.com/"
                return Self.encoded(BrowserExtensionResponse(requestID: command.requestID, outcome: .page(Self.page(at: pageAddress))))
            }
        }
        try await waitUntil { await broker.isBridgeConnected(1) }

        #expect(await broker.outcome(of: .listSharedTabs) == .sharedTabs([
            BrowserBrokerSharedTab(browserConnectionNumber: 1, tabID: 1, address: "https://example.com/", title: "Fine"),
        ]))
        let redirectedOutcome = await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 1), address: "https://example.com/"))
        guard case .refused(.siteNotAllowed) = redirectedOutcome else {
            Issue.record("A redirect to a blocked site was read: \(redirectedOutcome)")
            return
        }
        let askedForBlockedOutcome = await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 2), address: "https://blocked.example/"))
        guard case .refused(.siteNotAllowed) = askedForBlockedOutcome else {
            Issue.record("A blocked site was asked for: \(askedForBlockedOutcome)")
            return
        }
        let fineOutcome = await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 4), address: "https://example.com/"))
        #expect(fineOutcome == .page(Self.page(at: "https://example.com/")))
    }

    @Test func unreadableAnswersAreRefusedByTheirIdAndOnesWithoutAnIdTimeOut() async throws {
        let broker = makeBroker(requestTimeout: .milliseconds(200))
        let bridgeChannel = try connectBridge(to: broker)
        answerCommands(on: bridgeChannel) { command in
            switch command.body {
            case .listSharedTabs:
                return Data(#"{"version":2,"id":\#(command.requestID),"result":"shared_tabs","tabs":[]}"#.utf8)
            case .readPage(let tabID, _):
                if tabID == 1 { return Data(#"{"version":1,"id":\#(command.requestID),"result":"nonsense"}"#.utf8) }
                if tabID == 2 { return Data(#"{"version":1,"result":"refused","refusal":"paused"}"#.utf8) }
                return Self.encoded(BrowserExtensionResponse(requestID: command.requestID, outcome: .refused(.commandUnreadable)))
            }
        }
        try await waitUntil { await broker.isBridgeConnected(1) }
        #expect(await broker.outcome(of: .listSharedTabs) == .refused(.extensionVersionMismatch))
        #expect(await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 1), address: "https://example.com/")) == .refused(.responseUnreadable))
        #expect(await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 2), address: "https://example.com/")) == .refused(.browserDidNotAnswer))
        #expect(await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 1, tabID: 3), address: "https://example.com/")) == .refused(.extensionRefused(.commandUnreadable)))
    }

    @Test func callsGoToTheBrowserTheTabCameFromAndEndWhenItLeaves() async throws {
        let broker = makeBroker()
        let firstBridgeChannel = try connectBridge(to: broker)
        try await waitUntil { await broker.isBridgeConnected(1) }
        let secondBridgeChannel = try connectBridge(to: broker)
        try await waitUntil { await broker.isBridgeConnected(2) }
        for (bridgeChannel, pageAddress) in [(firstBridgeChannel, "https://one.example/"), (secondBridgeChannel, "https://two.example/")] {
            answerCommands(on: bridgeChannel) { command in
                switch command.body {
                case .listSharedTabs:
                    return Self.encoded(BrowserExtensionResponse(requestID: command.requestID, outcome: .sharedTabs([BrowserSharedTab(tabID: 5, address: pageAddress, title: "Tab")])))
                case .readPage:
                    return Self.encoded(BrowserExtensionResponse(requestID: command.requestID, outcome: .page(Self.page(at: pageAddress))))
                }
            }
        }
        #expect(await broker.outcome(of: .listSharedTabs) == .sharedTabs([
            BrowserBrokerSharedTab(browserConnectionNumber: 1, tabID: 5, address: "https://one.example/", title: "Tab"),
            BrowserBrokerSharedTab(browserConnectionNumber: 2, tabID: 5, address: "https://two.example/", title: "Tab"),
        ]))
        #expect(await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 2, tabID: 5), address: "https://two.example/")) == .page(Self.page(at: "https://two.example/")))
        secondBridgeChannel.close()
        try await waitUntil { await !broker.isBridgeConnected(2) }
        #expect(await broker.outcome(of: .readPage(tab: BrowserTabReference(browserConnectionNumber: 2, tabID: 5), address: "https://two.example/")) == .refused(.browserNotConnected))
    }

    // The bridge waits for the socket to appear, refuses a server that isn't its app, and
    // relays whole frames both ways as they are.
    @Test func theBridgeRelaysFramesOnceItsAppListens() async throws {
        let scratchFolderURL = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "oc-relay-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        try FileManager.default.createDirectory(at: scratchFolderURL, withIntermediateDirectories: true)
        let socketURL = BrowserBrokerSocketLocation.socketURL(inBaseFolder: scratchFolderURL)

        let (browserSideSocket, bridgeSideSocket) = try #require(UnixDomainSocket.connectedPair())
        let bridgePortChannel = NativeMessagingChannel(connectedSocket: bridgeSideSocket, maximumIncomingMessageByteCount: NativeMessagingFrame.maximumExtensionMessageByteCount, maximumOutgoingMessageByteCount: NativeMessagingFrame.maximumOutgoingMessageByteCount, label: "test port")
        let browserChannel = NativeMessagingChannel(connectedSocket: browserSideSocket, maximumIncomingMessageByteCount: NativeMessagingFrame.maximumExtensionMessageByteCount, maximumOutgoingMessageByteCount: NativeMessagingFrame.maximumExtensionMessageByteCount, label: "test browser")
        let serverCheck = BrowserBrokerServerCheck(peerIdentityReader: FakePeerIdentityReader(identityForUnknownSockets: Self.appIdentity), expectedServerIdentity: Self.appIdentity)
        let relayTask = Task { await BrowserBridgeRelay.relay(browserChannel: bridgePortChannel, socketURL: socketURL, serverCheck: serverCheck) }

        // The socket appears after the bridge started.
        try await Task.sleep(for: .milliseconds(50))
        try BrowserBrokerSocketLocation.prepareFolder(inBaseFolder: scratchFolderURL)
        let listeningSocket = try UnixDomainSocket.listen(at: socketURL)
        defer { close(listeningSocket) }
        // `accept` blocks, so it runs off Swift's cooperative pool, which the bridge needs.
        let acceptedSocket = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: accept(listeningSocket, nil, nil)) }
        }
        #expect(acceptedSocket >= 0)
        let brokerSideChannel = NativeMessagingChannel(connectedSocket: acceptedSocket, maximumIncomingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, maximumOutgoingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, label: "test broker")
        var brokerMessages = brokerSideChannel.messages.makeAsyncIterator()
        let hello = try JSONDecoder().decode(BrowserBrokerHello.self, from: try #require(await brokerMessages.next()))
        #expect(hello == .bridge())

        // Broker to browser, then browser to broker, each frame as it was.
        let commandBytes = Data(#"{"any":"bytes, not read by the bridge"}"#.utf8)
        brokerSideChannel.send(commandBytes)
        var browserMessages = browserChannel.messages.makeAsyncIterator()
        #expect(await browserMessages.next() == commandBytes)
        let largeAnswer = Data(repeating: UInt8(ascii: "a"), count: NativeMessagingFrame.maximumOutgoingMessageByteCount + 1)
        browserChannel.send(largeAnswer)
        #expect(await brokerMessages.next() == largeAnswer)

        // A message for the browser over its 1 MiB limit isn't written to the port.
        brokerSideChannel.send(largeAnswer)
        brokerSideChannel.send(commandBytes)
        #expect(await browserMessages.next() == commandBytes)

        // The browser closing the port ends the bridge.
        browserChannel.close()
        await relayTask.value
    }

    @Test func theBridgeRefusesAServerThatIsNotItsApp() async throws {
        let (brokerSocket, bridgeSocket) = try #require(UnixDomainSocket.connectedPair())
        defer { close(brokerSocket) }
        let serverCheck = BrowserBrokerServerCheck(peerIdentityReader: FakePeerIdentityReader(identityForUnknownSockets: Self.otherProgramIdentity), expectedServerIdentity: Self.appIdentity)
        #expect(serverCheck.acceptsServer(onSocket: bridgeSocket) == false)
        #expect(BrowserBrokerClient.connect(overConnectedSocket: bridgeSocket, turnToken: BrowserHelperTurnToken.generate(), serverCheck: serverCheck) == nil)
    }

    @Test func aDeveloperIDBuildOfTheSameProgramCountsAsTheSameProgram() {
        let installedBuild = BrowserCodeIdentity(codeDirectoryHash: Data([1]), teamIdentifier: "TEAM123456", signingIdentifier: "com.openclicky.app")
        let updatedBuild = BrowserCodeIdentity(codeDirectoryHash: Data([2]), teamIdentifier: "TEAM123456", signingIdentifier: "com.openclicky.app")
        let otherTeamBuild = BrowserCodeIdentity(codeDirectoryHash: Data([2]), teamIdentifier: "OTHERTEAM1", signingIdentifier: "com.openclicky.app")
        let adHocBuild = BrowserCodeIdentity(codeDirectoryHash: Data([2]), teamIdentifier: nil, signingIdentifier: "com.openclicky.app")
        let adHocInstalledBuild = BrowserCodeIdentity(codeDirectoryHash: Data([1]), teamIdentifier: nil, signingIdentifier: "com.openclicky.app")
        #expect(updatedBuild.isSameProgram(as: installedBuild))
        #expect(!updatedBuild.isSameBuild(as: installedBuild))
        #expect(!otherTeamBuild.isSameProgram(as: installedBuild))
        #expect(!adHocBuild.isSameProgram(as: adHocInstalledBuild))
    }

    @Test func theSocketFolderIsOnlyTheUsersAndALinkOnTheWayIsRefused() throws {
        let scratchFolderURL = URL(filePath: "/tmp", directoryHint: .isDirectory).appending(path: "oc-folder-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratchFolderURL) }
        try FileManager.default.createDirectory(at: scratchFolderURL.appending(path: "OpenClicky/Browser"), withIntermediateDirectories: true)
        try BrowserBrokerSocketLocation.prepareFolder(inBaseFolder: scratchFolderURL)
        let folderPermissions = try FileManager.default.attributesOfItem(atPath: scratchFolderURL.appending(path: "OpenClicky/Browser").path)[.posixPermissions] as? Int
        #expect(folderPermissions == 0o700)

        let linkedBaseURL = scratchFolderURL.appending(path: "linked", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: linkedBaseURL, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkedBaseURL.appending(path: "OpenClicky"), withDestinationURL: scratchFolderURL.appending(path: "OpenClicky"))
        #expect(throws: BrowserBrokerSocketError.folderNotUsable(detail: "a link is in the way")) {
            try BrowserBrokerSocketLocation.prepareFolder(inBaseFolder: linkedBaseURL)
        }
        #expect(throws: BrowserBrokerSocketError.self) {
            _ = try UnixDomainSocket.listen(at: scratchFolderURL.appending(path: String(repeating: "x", count: 120)))
        }
    }

    @Test func aTurnTokenIsReadFromTheEnvironmentOnlyWhenWellFormed() {
        let token = BrowserHelperTurnToken.generate()
        #expect(BrowserHelperTurnToken.fromEnvironment([BrowserHelperTurnToken.environmentVariableName: token]) == token)
        #expect(BrowserHelperTurnToken.fromEnvironment([BrowserHelperTurnToken.environmentVariableName: "short"]) == nil)
        #expect(BrowserHelperTurnToken.fromEnvironment([:]) == nil)
        #expect(BrowserHelperTurnToken.generate() != token)
    }
}

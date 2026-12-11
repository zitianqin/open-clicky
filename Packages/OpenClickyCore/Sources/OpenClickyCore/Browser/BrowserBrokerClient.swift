import Darwin
import Foundation

// The helper's end of the broker's socket: one connection per helper process, made with
// the turn's token, checked to be OpenClicky before anything is sent, and one tool call
// answered at a time per id. S4's browser tools call it.
actor BrowserBrokerClient {
    private let channel: NativeMessagingChannel
    private var waitingCallsByID: [Int64: CheckedContinuation<BrowserBrokerToolResult.Outcome, Never>] = [:]
    private var nextCallID: Int64 = 1
    private var isDisconnected = false

    // Connects and says hello, or nil when OpenClicky isn't listening, isn't the app this
    // helper is bundled in, or the hello can't be sent.
    static func connect(turnToken: String, socketURL: URL = BrowserBrokerSocketLocation.socketURL, serverCheck: BrowserBrokerServerCheck = .forEnclosingApp()) -> BrowserBrokerClient? {
        guard let connectedSocket = try? UnixDomainSocket.connect(to: socketURL) else { return nil }
        return connect(overConnectedSocket: connectedSocket, turnToken: turnToken, serverCheck: serverCheck)
    }

    static func connect(overConnectedSocket connectedSocket: Int32, turnToken: String, serverCheck: BrowserBrokerServerCheck) -> BrowserBrokerClient? {
        guard serverCheck.acceptsServer(onSocket: connectedSocket) else {
            close(connectedSocket)
            return nil
        }
        let channel = NativeMessagingChannel(connectedSocket: connectedSocket, maximumIncomingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, maximumOutgoingMessageByteCount: BrowserBroker.maximumSocketMessageByteCount, label: "browser helper")
        guard let encodedHello = try? JSONEncoder().encode(BrowserBrokerHello.helper(turnToken: turnToken)), channel.send(encodedHello) else {
            channel.close()
            return nil
        }
        let client = BrowserBrokerClient(channel: channel)
        Task { await client.receiveResults() }
        return client
    }

    private init(channel: NativeMessagingChannel) {
        self.channel = channel
    }

    func call(_ request: BrowserToolRequest) async -> BrowserBrokerToolResult.Outcome {
        guard !isDisconnected else { return .refused(.notConnectedToOpenClicky) }
        let callID = nextCallID
        nextCallID += 1
        guard let encodedCall = try? JSONEncoder().encode(BrowserBrokerToolCall(callID: callID, request: request)) else {
            return .refused(.notConnectedToOpenClicky)
        }
        return await withCheckedContinuation { continuation in
            waitingCallsByID[callID] = continuation
            if !channel.send(encodedCall) {
                waitingCallsByID.removeValue(forKey: callID)?.resume(returning: .refused(.notConnectedToOpenClicky))
            }
        }
    }

    private func receiveResults() async {
        for await message in channel.messages {
            guard let toolResult = try? JSONDecoder().decode(BrowserBrokerToolResult.self, from: message) else { continue }
            waitingCallsByID.removeValue(forKey: toolResult.callID)?.resume(returning: toolResult.outcome)
        }
        // The broker went away or dropped the turn's token: every waiting call ends.
        isDisconnected = true
        let waitingCalls = waitingCallsByID.values
        waitingCallsByID.removeAll()
        waitingCalls.forEach { $0.resume(returning: .refused(.notConnectedToOpenClicky)) }
    }
}

import Foundation

// What the bridge and the helper require of the process listening on the broker's
// socket: the main executable of the app they are bundled in, the same build or, for a
// Developer ID build, the same program from the same team (`isSameProgram`), so another
// program of the user's that took the socket's name gets nothing.
struct BrowserBrokerServerCheck: Sendable {
    let peerIdentityReader: any BrowserPeerIdentityReading
    let expectedServerIdentity: BrowserCodeIdentity?

    // The real check: the enclosing app's main executable, read from its signature.
    static func forEnclosingApp() -> BrowserBrokerServerCheck {
        BrowserBrokerServerCheck(
            peerIdentityReader: SecurityFrameworkPeerIdentityReader(),
            expectedServerIdentity: BrowserCodeIdentity.enclosingAppMainExecutableURL().flatMap(BrowserCodeIdentity.ofExecutable(at:)))
    }

    func acceptsServer(onSocket connectedSocket: Int32) -> Bool {
        guard let expectedServerIdentity, let serverIdentity = peerIdentityReader.identityOfPeer(onSocket: connectedSocket) else { return false }
        return serverIdentity.isSameProgram(as: expectedServerIdentity)
    }
}

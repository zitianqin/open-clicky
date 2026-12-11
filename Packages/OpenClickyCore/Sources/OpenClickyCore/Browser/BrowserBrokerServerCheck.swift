import Foundation

// What the bridge and the helper require of the process listening on the broker's
// socket: exactly the build of the main executable of the app they are bundled in, read
// from disk at each check (so after an update in place the new app is expected), so
// another program of the user's that took the socket's name gets nothing.
struct BrowserBrokerServerCheck: Sendable {
    let peerIdentityReader: any BrowserPeerIdentityReading
    let expectedServerIdentity: @Sendable () -> BrowserCodeIdentity?

    // The real check: the enclosing app's main executable, read from its signature.
    static func forEnclosingApp() -> BrowserBrokerServerCheck {
        BrowserBrokerServerCheck(peerIdentityReader: SecurityFrameworkPeerIdentityReader()) {
            BrowserCodeIdentity.enclosingAppMainExecutableURL().flatMap(BrowserCodeIdentity.ofExecutable(at:))
        }
    }

    func acceptsServer(onSocket connectedSocket: Int32) -> Bool {
        guard let expectedIdentity = expectedServerIdentity(), let serverIdentity = peerIdentityReader.identityOfPeer(onSocket: connectedSocket) else { return false }
        return serverIdentity == expectedIdentity
    }
}

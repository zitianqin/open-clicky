import Darwin
import Foundation
import Security

// Who signed a program, as the broker and the bridge compare it (plan Revision 1 items 1
// and 6, FINDINGS §33 A8): the code directory hash, which identifies one build exactly
// whether it is signed ad hoc or with Developer ID, plus the team and signing identifier,
// which only Developer ID builds carry meaningfully (an ad-hoc or linker-signed build has
// no team, and its identifier can be just its file name).
struct BrowserCodeIdentity: Hashable, Sendable {
    let codeDirectoryHash: Data
    let teamIdentifier: String?
    let signingIdentifier: String

    // The same build: what the broker requires of the bridge and of the helper, both read
    // from the app's own bundle at runtime, so nothing is fixed at build time.
    func isSameBuild(as expectedIdentity: BrowserCodeIdentity) -> Bool {
        codeDirectoryHash == expectedIdentity.codeDirectoryHash
    }

    // The same build, or a build of the same program by the same Developer ID team: what
    // the bridge requires of the app it connects to, so an app updated in place while the
    // browser kept an old bridge running is still accepted. Without a team (ad hoc), only
    // the hash counts.
    func isSameProgram(as expectedIdentity: BrowserCodeIdentity) -> Bool {
        if isSameBuild(as: expectedIdentity) { return true }
        guard let teamIdentifier, !teamIdentifier.isEmpty else { return false }
        return teamIdentifier == expectedIdentity.teamIdentifier && signingIdentifier == expectedIdentity.signingIdentifier
    }
}

// Reads the signing identity of whatever is at the other end of a connected Unix socket.
// Behind a protocol so the broker's and the bridge's tests can use socket pairs between
// test code and a fake.
protocol BrowserPeerIdentityReading: Sendable {
    func identityOfPeer(onSocket socketDescriptor: Int32) -> BrowserCodeIdentity?
}

// The real reader: `LOCAL_PEERTOKEN` gives the peer's audit token (pinned to the process
// that connected, so a reused pid can't stand in), Security turns it into the running
// code, checks that it is validly signed, and reads its signing information.
struct SecurityFrameworkPeerIdentityReader: BrowserPeerIdentityReading {
    func identityOfPeer(onSocket socketDescriptor: Int32) -> BrowserCodeIdentity? {
        var auditToken = audit_token_t()
        var auditTokenByteCount = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socketDescriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &auditToken, &auditTokenByteCount) == 0,
              auditTokenByteCount == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return nil
        }
        let auditTokenData = withUnsafeBytes(of: &auditToken) { Data($0) }
        var runningCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit: auditTokenData] as CFDictionary, [], &runningCode) == errSecSuccess,
              let runningCode,
              SecCodeCheckValidity(runningCode, [], nil) == errSecSuccess else {
            return nil
        }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(runningCode, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return BrowserCodeIdentity.reading(staticCode)
    }
}

extension BrowserCodeIdentity {
    // The identity of the program file at `executableURL` (the bundled bridge or helper,
    // or the app the bridge sits in), read from its signature without running it.
    static func ofExecutable(at executableURL: URL) -> BrowserCodeIdentity? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executableURL as CFURL, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        return reading(staticCode)
    }

    fileprivate static func reading(_ staticCode: SecStaticCode) -> BrowserCodeIdentity? {
        var signingInformation: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInformation) == errSecSuccess,
              let signingInformation = signingInformation as? [String: Any],
              let codeDirectoryHash = signingInformation[kSecCodeInfoUnique as String] as? Data,
              let signingIdentifier = signingInformation[kSecCodeInfoIdentifier as String] as? String else {
            return nil
        }
        return BrowserCodeIdentity(
            codeDirectoryHash: codeDirectoryHash,
            teamIdentifier: signingInformation[kSecCodeInfoTeamIdentifier as String] as? String,
            signingIdentifier: signingIdentifier)
    }

    // The main executable of the app whose `Contents/MacOS` holds the running program:
    // what the bridge and the helper accept as the broker. Nil when the program isn't in
    // an app bundle's `Contents/MacOS` (a test build).
    static func enclosingAppMainExecutableURL() -> URL? {
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(getpid(), &pathBuffer, UInt32(pathBuffer.count)) > 0 else { return nil }
        let executableFolderURL = URL(fileURLWithPath: String(cString: pathBuffer)).resolvingSymlinksInPath().deletingLastPathComponent()
        let contentsFolderURL = executableFolderURL.deletingLastPathComponent()
        let appBundleURL = contentsFolderURL.deletingLastPathComponent()
        guard executableFolderURL.lastPathComponent == "MacOS", contentsFolderURL.lastPathComponent == "Contents",
              appBundleURL.pathExtension == "app" else {
            return nil
        }
        return Bundle(url: appBundleURL)?.executableURL
    }
}

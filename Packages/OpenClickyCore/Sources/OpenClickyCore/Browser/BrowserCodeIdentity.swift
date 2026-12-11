import Darwin
import Foundation
import Security

// Which build of a program is running, as the broker, the bridge and the helper compare
// it (plan Revision 1 items 1 and 6, FINDINGS §33 A8): the code directory hash, which
// identifies one build exactly whether it is signed ad hoc or with Developer ID. Every
// side reads the expected hash from the app's own bundle at the moment it checks, so an
// app updated in place expects the new copies, and an old bridge or helper left running
// is refused (the bridge then exits, so the browser starts the new one).
struct BrowserCodeIdentity: Hashable, Sendable {
    let codeDirectoryHash: Data
}

// Reads the signing identity of whatever is at the other end of a connected Unix socket.
// Behind a protocol so the broker's and the bridge's tests can use socket pairs between
// test code and a fake.
protocol BrowserPeerIdentityReading: Sendable {
    func identityOfPeer(onSocket socketDescriptor: Int32) -> BrowserCodeIdentity?
}

// The real reader: `LOCAL_PEERTOKEN` gives the peer's audit token (pinned to the process
// that connected, so a reused pid can't stand in), Security turns it into the running
// code, checks that it is validly signed, and reads its code directory hash.
struct SecurityFrameworkPeerIdentityReader: BrowserPeerIdentityReading {
    func identityOfPeer(onSocket socketDescriptor: Int32) -> BrowserCodeIdentity? {
        var auditToken = audit_token_t()
        var auditTokenByteCount = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socketDescriptor, SOL_LOCAL, LOCAL_PEERTOKEN, &auditToken, &auditTokenByteCount) == 0,
              auditTokenByteCount == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return nil
        }
        let auditTokenData = withUnsafeBytes(of: &auditToken) { Data($0) }
        guard let runningCode = BrowserCodeIdentity.validRunningCode(guestAttributes: [kSecGuestAttributeAudit: auditTokenData]) else { return nil }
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
        guard let signingInformation = signingInformation(of: staticCode),
              let codeDirectoryHash = signingInformation[kSecCodeInfoUnique as String] as? Data else {
            return nil
        }
        return BrowserCodeIdentity(codeDirectoryHash: codeDirectoryHash)
    }

    static func signingInformation(of staticCode: SecStaticCode) -> [String: Any]? {
        var signingInformation: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &signingInformation) == errSecSuccess else {
            return nil
        }
        return signingInformation as? [String: Any]
    }

    // The running code a guest attribute (an audit token or a pid) names, if it is
    // validly signed.
    static func validRunningCode(guestAttributes: [CFString: Any]) -> SecCode? {
        var runningCode: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, guestAttributes as CFDictionary, [], &runningCode) == errSecSuccess,
              let runningCode,
              SecCodeCheckValidity(runningCode, [], nil) == errSecSuccess else {
            return nil
        }
        return runningCode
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

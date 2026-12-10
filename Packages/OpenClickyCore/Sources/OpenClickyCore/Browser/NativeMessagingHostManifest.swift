import CryptoKit
import Foundation

// OpenClicky's browser extension's identity. Chrome derives an unpacked extension's id
// from the `key` in its manifest, so with one committed public key the id, and with it
// the host manifest's `allowed_origins`, is the same on every Mac (plan Revision 1 item
// 4). Only the public half exists: the private one was never kept, and nothing is packed.
// https://developer.chrome.com/docs/extensions/reference/manifest/key
public enum BrowserExtensionIdentity {
    // Base64 of the RSA public key's DER SubjectPublicKeyInfo, as the extension's manifest
    // carries it in `key`.
    public static let publicKeyBase64 = "MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArOpMhfAUsIsvWb7CcJuu5OfzFlxtqt08mKvVLt8toK4d9nL+fFAh6eEt3aoB+Ogd2szdvtMi7zU0UDg2OSvVIW+EkpSdRUlSVKrONbRTtDhvb6ujeLx71oBpE8Yg0V0F3LK1WZad3iA6/CoWMCONghuA1knIwnT198qFKXLUzDvPipZKjjshtFUzBqETYrTLxJbHPrGjPV8LRFVibLlsj1hr8dKw/At/CtBIz3vJoNXVcBQlavcC3SCaUmS/H1l5VtNoot9amjCEKjGBHyTMvTyoBnuTja5u42V/JfKpLFHHoVKaWVya2TBLb+UkCQXxh+YLCZNbGPn/E2PwJt0aLQIDAQAB"

    public static var extensionID: String {
        guard let publicKeyDER = Data(base64Encoded: publicKeyBase64) else {
            preconditionFailure("BrowserExtensionIdentity.publicKeyBase64 isn't base64")
        }
        return extensionID(ofPublicKeyDER: publicKeyDER)
    }

    // How the browser names the extension when it starts the host, and what
    // `allowed_origins` lists.
    public static var origin: String {
        "chrome-extension://\(extensionID)/"
    }

    // The first 128 bits of the key's SHA-256, each hexadecimal digit written as a letter
    // from a (0) to p (15). Measured equal to `chrome.runtime.id` (FINDINGS §33).
    static func extensionID(ofPublicKeyDER publicKeyDER: Data) -> String {
        let firstAlphabetScalarValue = Unicode.Scalar("a").value
        var extensionID = ""
        for digestByte in SHA256.hash(data: publicKeyDER).prefix(extensionIDByteCount) {
            for nibble in [digestByte >> 4, digestByte & 0x0F] {
                extensionID.unicodeScalars.append(Unicode.Scalar(firstAlphabetScalarValue + UInt32(nibble))!)
            }
        }
        return extensionID
    }

    private static let extensionIDByteCount = 16
}

// The file that tells a browser where OpenClicky's native-messaging host is and which
// extension may start it, written as `<NativeMessagingHosts folder>/<name>.json`
// (`BrowserFamily`). `path` is the bridge in the running app, rewritten at each launch, so
// a moved app heals itself.
// https://developer.chrome.com/docs/extensions/develop/concepts/native-messaging
public struct NativeMessagingHostManifest: Codable, Hashable, Sendable {
    public let name: String
    public let description: String
    public let path: String
    public let type: String
    public let allowedOrigins: [String]

    // The browser starts the host itself and talks to it on its stdin and stdout, the only
    // type there is.
    static let standardInputOutputType = "stdio"
    static let bridgeDescription = "Lets the OpenClicky browser extension talk to the OpenClicky app."

    // The manifest for the bridge at `bridgeExecutablePath`, which must be absolute (the
    // browser requires it on macOS).
    public static func forBridge(atExecutablePath bridgeExecutablePath: String) -> NativeMessagingHostManifest? {
        guard bridgeExecutablePath.hasPrefix("/") else { return nil }
        return NativeMessagingHostManifest(
            name: BrowserWireProtocol.nativeMessagingHostName,
            description: bridgeDescription,
            path: bridgeExecutablePath,
            type: standardInputOutputType,
            allowedOrigins: [BrowserExtensionIdentity.origin])
    }

    // The bytes to write: keys sorted and slashes unescaped, so the same manifest is always
    // the same file and comparing before rewriting is a byte comparison.
    public func encodedFileContents() throws -> Data {
        let manifestEncoder = JSONEncoder()
        manifestEncoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try manifestEncoder.encode(self)
    }

    // The file name the browser looks for.
    public var fileName: String { "\(name).json" }

    private enum CodingKeys: String, CodingKey {
        case name, description, path, type
        case allowedOrigins = "allowed_origins"
    }
}

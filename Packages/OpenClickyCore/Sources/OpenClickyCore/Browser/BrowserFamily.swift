import Foundation

// The browsers OpenClicky's extension supports (plan Revision 1 item 11) and where each
// keeps its per-user data. A browser reads user-level host manifests only from
// `<its default user data folder>/NativeMessagingHosts`, never from a `--user-data-dir`
// one (measured, FINDINGS §33), so that is where the manifest goes.
//
// Folders, relative to ~/Library/Application Support:
// - Chrome's channels: https://chromium.googlesource.com/chromium/src/+/HEAD/docs/user_data_dir.md
// - Edge's channels ("Microsoft Edge" plus " Beta", " Dev" or " Canary"):
//   https://learn.microsoft.com/en-us/microsoft-edge/extensions/developer-guide/native-messaging
// - Brave publishes none. A Chromium build names its folder by the `CrProductDirName` key
//   of its Info.plist (https://chromium.googlesource.com/chromium/src/+/HEAD/chrome/common/chrome_paths_mac.mm),
//   and Brave's reads "BraveSoftware/Brave-Browser" (measured on Brave 159).
public enum BrowserFamily: String, CaseIterable, Hashable, Sendable {
    case chrome
    case chromeBeta
    case chromeDev
    case chromeCanary
    case edge
    case edgeBeta
    case edgeDev
    case edgeCanary
    case brave

    public var displayName: String {
        switch self {
        case .chrome: return "Google Chrome"
        case .chromeBeta: return "Google Chrome Beta"
        case .chromeDev: return "Google Chrome Dev"
        case .chromeCanary: return "Google Chrome Canary"
        case .edge: return "Microsoft Edge"
        case .edgeBeta: return "Microsoft Edge Beta"
        case .edgeDev: return "Microsoft Edge Dev"
        case .edgeCanary: return "Microsoft Edge Canary"
        case .brave: return "Brave"
        }
    }

    // The stable channel of the browser this one is a channel of (itself for a stable
    // one), so "Google Chrome Beta" can be named as the product, "Google Chrome".
    public var stableChannel: BrowserFamily {
        switch self {
        case .chrome, .chromeBeta, .chromeDev, .chromeCanary: return .chrome
        case .edge, .edgeBeta, .edgeDev, .edgeCanary: return .edge
        case .brave: return .brave
        }
    }

    // The code-signing identifier of the browser's app (its bundle identifier); its
    // helper processes' identifiers start with it and a dot. And the Developer ID team
    // that signs it. What the bridge requires of the process that started it
    // (`BrowserLaunchCheck`). Sources:
    // - Brave: measured on Brave 159 (`codesign -dv`: com.brave.Browser, KL8N8XSYF4).
    // - Chrome stable: measured (`codesign -dv`: com.google.Chrome, team EQHXZ8M8AV;
    //   helpers com.google.Chrome.helper and com.google.Chrome.helper.renderer).
    // - Chrome Beta, Dev and Canary, and Edge in every channel: not measured; the bundle
    //   identifiers and team ids widely reported for them (Microsoft Corporation
    //   UBF8T346G9). A wrong value only makes the bridge refuse that browser, never
    //   accept another. To be confirmed with `codesign -dv` in the M7 QA (follow-up).
    var signingIdentifier: String {
        switch self {
        case .chrome: return "com.google.Chrome"
        case .chromeBeta: return "com.google.Chrome.beta"
        case .chromeDev: return "com.google.Chrome.dev"
        case .chromeCanary: return "com.google.Chrome.canary"
        case .edge: return "com.microsoft.edgemac"
        case .edgeBeta: return "com.microsoft.edgemac.Beta"
        case .edgeDev: return "com.microsoft.edgemac.Dev"
        case .edgeCanary: return "com.microsoft.edgemac.Canary"
        case .brave: return "com.brave.Browser"
        }
    }

    var developerTeamIdentifier: String {
        switch self {
        case .chrome, .chromeBeta, .chromeDev, .chromeCanary: return "EQHXZ8M8AV"
        case .edge, .edgeBeta, .edgeDev, .edgeCanary: return "UBF8T346G9"
        case .brave: return "KL8N8XSYF4"
        }
    }

    // The family whose app or helper a signing identifier belongs to. The longest
    // matching identifier wins, so a beta's helper isn't read as the stable channel's.
    static func family(ofSigningIdentifier signingIdentifier: String) -> BrowserFamily? {
        allCases
            .filter { signingIdentifier == $0.signingIdentifier || signingIdentifier.hasPrefix($0.signingIdentifier + ".") }
            .max { $0.signingIdentifier.count < $1.signingIdentifier.count }
    }

    // The browser's default user data folder, relative to Application Support.
    var userDataFolderRelativePath: String {
        switch self {
        case .chrome: return "Google/Chrome"
        case .chromeBeta: return "Google/Chrome Beta"
        case .chromeDev: return "Google/Chrome Dev"
        case .chromeCanary: return "Google/Chrome Canary"
        case .edge: return "Microsoft Edge"
        case .edgeBeta: return "Microsoft Edge Beta"
        case .edgeDev: return "Microsoft Edge Dev"
        case .edgeCanary: return "Microsoft Edge Canary"
        case .brave: return "BraveSoftware/Brave-Browser"
        }
    }

    // `applicationSupportFolderURL` is the user's (`FileManager`'s
    // `.applicationSupportDirectory` in the user domain), passed in so tests use a
    // temporary folder.
    func userDataFolderURL(inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        applicationSupportFolderURL.appending(path: userDataFolderRelativePath, directoryHint: .isDirectory)
    }

    func nativeMessagingHostsFolderURL(inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        userDataFolderURL(inApplicationSupportFolder: applicationSupportFolderURL)
            .appending(path: Self.nativeMessagingHostsFolderName, directoryHint: .isDirectory)
    }

    func hostManifestURL(for hostManifest: NativeMessagingHostManifest, inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        nativeMessagingHostsFolderURL(inApplicationSupportFolder: applicationSupportFolderURL)
            .appending(path: hostManifest.fileName, directoryHint: .notDirectory)
    }

    static let nativeMessagingHostsFolderName = "NativeMessagingHosts"
}

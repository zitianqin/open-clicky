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
    public func userDataFolderURL(inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        applicationSupportFolderURL.appending(path: userDataFolderRelativePath, directoryHint: .isDirectory)
    }

    public func nativeMessagingHostsFolderURL(inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        userDataFolderURL(inApplicationSupportFolder: applicationSupportFolderURL)
            .appending(path: Self.nativeMessagingHostsFolderName, directoryHint: .isDirectory)
    }

    public func hostManifestURL(for hostManifest: NativeMessagingHostManifest, inApplicationSupportFolder applicationSupportFolderURL: URL) -> URL {
        nativeMessagingHostsFolderURL(inApplicationSupportFolder: applicationSupportFolderURL)
            .appending(path: hostManifest.fileName, directoryHint: .notDirectory)
    }

    static let nativeMessagingHostsFolderName = "NativeMessagingHosts"
}

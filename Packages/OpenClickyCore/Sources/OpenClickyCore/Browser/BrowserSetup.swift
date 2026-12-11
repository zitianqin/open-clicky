import Foundation

// Whether a browser has OpenClicky's native-messaging host manifest, as Settings shows it.
public enum BrowserHostManifestState: Hashable, Sendable {
    case notSetUp
    case setUp
    // A file under OpenClicky's name that isn't this app's manifest: an older copy of the
    // app, or the app moved since. Setting up again rewrites it.
    case needsUpdate
}

// Puts OpenClicky's native-messaging host manifest (`NativeMessagingHostManifest`, naming
// the bridge in the running app) into each supported browser's own `NativeMessagingHosts`
// folder, the only place a browser reads it (FINDINGS §33), and takes it out again.
//
// A browser counts as installed only when its user data folder exists: that folder is
// never made, so OpenClicky never creates a browser's data. Its `NativeMessagingHosts`
// folder is made inside it when missing (a browser that never had a native app has none).
// Every folder is opened from Application Support without following a link, and only
// OpenClicky's own file name is ever written or removed there; other apps' manifests share
// the folder.
public struct BrowserHostManifestInstallation: Sendable {
    // The bridge's file name in `Contents/MacOS`: the Xcode target's product name.
    public static let bridgeExecutableName = "openclicky-browser-bridge"

    public let applicationSupportFolderURL: URL
    let manifestFileContents: Data
    let manifestFileName: String

    // Nil when the bridge path isn't absolute (the browser requires it) or the manifest
    // can't be encoded.
    public init?(bridgeExecutableURL: URL, applicationSupportFolderURL: URL) {
        guard let hostManifest = NativeMessagingHostManifest.forBridge(atExecutablePath: bridgeExecutableURL.path),
              let manifestFileContents = try? hostManifest.encodedFileContents() else {
            return nil
        }
        self.applicationSupportFolderURL = applicationSupportFolderURL
        self.manifestFileContents = manifestFileContents
        self.manifestFileName = hostManifest.fileName
    }

    // The supported browsers whose user data folder exists, in `BrowserFamily` order.
    public func installedBrowsers() -> [BrowserFamily] {
        BrowserFamily.allCases.filter { browserFamily in
            (try? NoFollowOpenFolder.open(userDataPathComponents(of: browserFamily), in: applicationSupportFolderURL)) != nil
        }
    }

    public func state(for browserFamily: BrowserFamily) throws(NoFollowFolderFilesError) -> BrowserHostManifestState {
        let hostsFolder: NoFollowOpenFolder
        do {
            hostsFolder = try NoFollowOpenFolder.open(hostsFolderPathComponents(of: browserFamily), in: applicationSupportFolderURL)
        } catch .folderMissing {
            return .notSetUp
        }
        let existingContents: Data?
        do {
            existingContents = try hostsFolder.contents(ofFileNamed: manifestFileName)
        } catch .linkOnTheWay {
            return .needsUpdate
        }
        guard let existingContents else { return .notSetUp }
        return existingContents == manifestFileContents ? .setUp : .needsUpdate
    }

    public func setUp(_ browserFamily: BrowserFamily) throws(NoFollowFolderFilesError) {
        let hostsFolder = try NoFollowOpenFolder.open(hostsFolderPathComponents(of: browserFamily), in: applicationSupportFolderURL, creating: .lastFolder)
        try hostsFolder.replaceFile(named: manifestFileName, with: manifestFileContents)
    }

    public func remove(from browserFamily: BrowserFamily) throws(NoFollowFolderFilesError) {
        let hostsFolder: NoFollowOpenFolder
        do {
            hostsFolder = try NoFollowOpenFolder.open(hostsFolderPathComponents(of: browserFamily), in: applicationSupportFolderURL)
        } catch .folderMissing {
            return
        }
        try hostsFolder.removeFile(named: manifestFileName)
    }

    // Rewrites the manifest in every browser that has one that isn't this app's (the app
    // moved, or was updated), so the bridge path follows the app. Browsers without one are
    // left alone: only the user's Set up adds it. Returns the browsers it failed for.
    public func refreshOutdatedManifests() -> [BrowserFamily: NoFollowFolderFilesError] {
        var failuresByBrowser: [BrowserFamily: NoFollowFolderFilesError] = [:]
        for browserFamily in installedBrowsers() {
            do {
                if try state(for: browserFamily) == .needsUpdate {
                    try setUp(browserFamily)
                }
            } catch {
                failuresByBrowser[browserFamily] = error
            }
        }
        return failuresByBrowser
    }

    private func userDataPathComponents(of browserFamily: BrowserFamily) -> [String] {
        browserFamily.userDataFolderRelativePath.split(separator: "/").map(String.init)
    }

    private func hostsFolderPathComponents(of browserFamily: BrowserFamily) -> [String] {
        userDataPathComponents(of: browserFamily) + [BrowserFamily.nativeMessagingHostsFolderName]
    }
}

public enum BrowserExtensionCopyError: Error, Hashable, Sendable, CustomStringConvertible {
    case bundledExtensionMissing
    case folder(NoFollowFolderFilesError)

    public var description: String {
        switch self {
        case .bundledExtensionMissing: return "This copy of OpenClicky has no browser extension in it."
        case .folder(let folderError): return folderError.description
        }
    }
}

// Copies the extension the app ships (`Contents/Resources/BrowserExtension`, the files the
// build's allow list puts there) into `~/Library/Application Support/OpenClicky/
// BrowserExtension`, the folder the user picks in the browser's Load unpacked. A copy rather
// than the bundle itself, so the browser keeps a folder that doesn't move with the app or
// change under it while it runs. Written file by file with `NoFollowOpenFolder` (atomic, no
// link followed); anything the app doesn't ship (a file, a link or a folder) is removed, so
// the copy is exactly the bundled extension.
public struct BrowserExtensionCopy: Sendable {
    // The extension folder's name, in the app's Resources and in the copy's place.
    public static let extensionFolderName = "BrowserExtension"
    public static let folderPathComponents = ["OpenClicky", extensionFolderName]
    // What says a folder holds an extension.
    static let manifestFileName = "manifest.json"

    public let bundledFolderURL: URL?
    public let applicationSupportFolderURL: URL

    public init(bundledFolderURL: URL?, applicationSupportFolderURL: URL) {
        self.bundledFolderURL = bundledFolderURL
        self.applicationSupportFolderURL = applicationSupportFolderURL
    }

    public var copiedFolderURL: URL {
        Self.folderPathComponents.reduce(applicationSupportFolderURL) { folderURL, pathComponent in
            folderURL.appending(path: pathComponent, directoryHint: .isDirectory)
        }
    }

    // Whether a copy is there (its manifest is), whatever its version.
    public func isCopied() -> Bool {
        guard let copiedFolder = try? NoFollowOpenFolder.open(Self.folderPathComponents, in: applicationSupportFolderURL) else { return false }
        return (try? copiedFolder.contents(ofFileNamed: Self.manifestFileName)) != nil
    }

    // The bundled extension's files, by name: the regular files directly in the folder
    // (the shipped extension is flat; the build stops on anything else).
    func bundledFiles() throws(BrowserExtensionCopyError) -> [String: Data] {
        guard let bundledFolderURL,
              let bundledFolder = try? NoFollowOpenFolder.open([], in: bundledFolderURL) else {
            throw .bundledExtensionMissing
        }
        var bundledFilesByName: [String: Data] = [:]
        do throws(NoFollowFolderFilesError) {
            for folderEntry in try bundledFolder.entries() where folderEntry.kind == .regularFile && !folderEntry.name.hasPrefix(".") {
                if let fileContents = try bundledFolder.contents(ofFileNamed: folderEntry.name) {
                    bundledFilesByName[folderEntry.name] = fileContents
                }
            }
        } catch {
            throw .folder(error)
        }
        guard bundledFilesByName[Self.manifestFileName] != nil else { throw .bundledExtensionMissing }
        return bundledFilesByName
    }

    public func copy() throws(BrowserExtensionCopyError) {
        let bundledFilesByName = try bundledFiles()
        do throws(NoFollowFolderFilesError) {
            let copiedFolder = try NoFollowOpenFolder.open(Self.folderPathComponents, in: applicationSupportFolderURL, creating: .everyFolder)
            for (fileName, fileContents) in bundledFilesByName {
                // Unchanged files are left as they are; a link or anything unreadable in a
                // file's place is replaced.
                let copiedContents = try? copiedFolder.contents(ofFileNamed: fileName)
                if copiedContents != fileContents {
                    try copiedFolder.replaceFile(named: fileName, with: fileContents)
                }
            }
            for leftoverEntry in try copiedFolder.entries() where bundledFilesByName[leftoverEntry.name] == nil {
                if leftoverEntry.kind == .folder {
                    try copiedFolder.removeFolderTree(named: leftoverEntry.name)
                } else {
                    try copiedFolder.removeFile(named: leftoverEntry.name)
                }
            }
        } catch {
            throw .folder(error)
        }
    }

    // Brings an existing copy up to the bundled one (after an update); does nothing when
    // the user never copied it.
    public func refreshIfCopied() throws(BrowserExtensionCopyError) {
        guard isCopied() else { return }
        try copy()
    }
}

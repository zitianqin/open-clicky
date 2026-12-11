import Foundation
import Testing
@testable import OpenClickyCore

// Setting a browser up (the host manifest in its own NativeMessagingHosts folder) and the
// copy of the extension for Load unpacked, in a scratch folder standing in for Application
// Support. Nothing here touches a real browser folder.
struct BrowserSetupTests {
    private struct Scratch {
        let applicationSupportURL: URL

        init() throws {
            applicationSupportURL = FileManager.default.temporaryDirectory
                .appending(path: "openclicky-browser-setup-\(UUID().uuidString)", directoryHint: .isDirectory)
                .resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: applicationSupportURL, withIntermediateDirectories: true)
        }

        func remove() {
            try? FileManager.default.removeItem(at: applicationSupportURL)
        }

        func makeFolder(_ relativePath: String) throws {
            try FileManager.default.createDirectory(at: applicationSupportURL.appending(path: relativePath, directoryHint: .isDirectory), withIntermediateDirectories: true)
        }

        func url(_ relativePath: String) -> URL {
            applicationSupportURL.appending(path: relativePath)
        }
    }

    private static let bridgeURL = URL(filePath: "/Applications/OpenClicky.app/Contents/MacOS/openclicky-browser-bridge")
    private static let manifestFileName = "\(BrowserWireProtocol.nativeMessagingHostName).json"

    // Only a browser whose data folder exists is listed; setting it up makes its
    // NativeMessagingHosts folder when missing and writes exactly the manifest, beside
    // another app's file, which stays; Remove takes only OpenClicky's file out.
    @Test func setsUpOnlyBrowsersThatExistAndTouchesOnlyItsOwnFile() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeFolder("Google/Chrome/NativeMessagingHosts")
        try Data("other".utf8).write(to: scratch.url("Google/Chrome/NativeMessagingHosts/com.example.other.json"))
        try scratch.makeFolder("BraveSoftware/Brave-Browser")
        let installation = try #require(BrowserHostManifestInstallation(bridgeExecutableURL: Self.bridgeURL, applicationSupportFolderURL: scratch.applicationSupportURL))

        #expect(installation.installedBrowsers() == [.chrome, .brave])
        #expect(try installation.state(for: .chrome) == .notSetUp)
        #expect(try installation.state(for: .brave) == .notSetUp)

        try installation.setUp(.chrome)
        try installation.setUp(.brave)
        #expect(try installation.state(for: .chrome) == .setUp)
        #expect(try installation.state(for: .brave) == .setUp)
        let writtenManifest = try JSONDecoder().decode(NativeMessagingHostManifest.self, from: Data(contentsOf: scratch.url("BraveSoftware/Brave-Browser/NativeMessagingHosts/\(Self.manifestFileName)")))
        #expect(writtenManifest == NativeMessagingHostManifest.forBridge(atExecutablePath: Self.bridgeURL.path))

        // A browser that isn't there is never created.
        #expect(throws: NoFollowFolderFilesError.folderMissing) { try installation.setUp(.edge) }
        #expect(!FileManager.default.fileExists(atPath: scratch.url("Microsoft Edge").path))

        try installation.remove(from: .chrome)
        try installation.remove(from: .edge)
        #expect(try installation.state(for: .chrome) == .notSetUp)
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url("Google/Chrome/NativeMessagingHosts").path) == ["com.example.other.json"])
    }

    // An app moved or updated leaves a manifest naming another bridge; the refresh rewrites
    // it, and leaves browsers the user never set up alone.
    @Test func refreshRewritesOnlyOutdatedManifests() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeFolder("Google/Chrome/NativeMessagingHosts")
        try scratch.makeFolder("Microsoft Edge")
        let oldInstallation = try #require(BrowserHostManifestInstallation(bridgeExecutableURL: URL(filePath: "/Volumes/Old/OpenClicky.app/Contents/MacOS/openclicky-browser-bridge"), applicationSupportFolderURL: scratch.applicationSupportURL))
        try oldInstallation.setUp(.chrome)
        let installation = try #require(BrowserHostManifestInstallation(bridgeExecutableURL: Self.bridgeURL, applicationSupportFolderURL: scratch.applicationSupportURL))
        #expect(try installation.state(for: .chrome) == .needsUpdate)

        #expect(installation.refreshOutdatedManifests().isEmpty)
        #expect(try installation.state(for: .chrome) == .setUp)
        #expect(try installation.state(for: .edge) == .notSetUp)
        #expect(!FileManager.default.fileExists(atPath: scratch.url("Microsoft Edge/NativeMessagingHosts").path))
    }

    // A link in the folder's place is never written through; one in the file's place is
    // replaced by the file, never followed.
    @Test func neverWritesThroughALink() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeFolder("Google/Chrome")
        try scratch.makeFolder("elsewhere")
        try FileManager.default.createSymbolicLink(at: scratch.url("Google/Chrome/NativeMessagingHosts"), withDestinationURL: scratch.url("elsewhere"))
        let installation = try #require(BrowserHostManifestInstallation(bridgeExecutableURL: Self.bridgeURL, applicationSupportFolderURL: scratch.applicationSupportURL))
        #expect(throws: NoFollowFolderFilesError.linkOnTheWay) { try installation.setUp(.chrome) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: scratch.url("elsewhere").path).isEmpty)

        try scratch.makeFolder("BraveSoftware/Brave-Browser/NativeMessagingHosts")
        let targetURL = scratch.url("elsewhere/target.json")
        try Data("keep".utf8).write(to: targetURL)
        try FileManager.default.createSymbolicLink(at: scratch.url("BraveSoftware/Brave-Browser/NativeMessagingHosts/\(Self.manifestFileName)"), withDestinationURL: targetURL)
        #expect(try installation.state(for: .brave) == .needsUpdate)
        try installation.setUp(.brave)
        #expect(try installation.state(for: .brave) == .setUp)
        #expect(try String(contentsOf: targetURL, encoding: .utf8) == "keep")
    }

    // The copy is exactly the bundled files: new ones written, changed ones replaced, ones
    // the app no longer ships removed; the refresh does nothing until the user copied it.
    @Test func copiesTheExtensionExactly() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeFolder("bundle/BrowserExtension")
        try Data("{}".utf8).write(to: scratch.url("bundle/BrowserExtension/manifest.json"))
        try Data("worker".utf8).write(to: scratch.url("bundle/BrowserExtension/service-worker.js"))
        try scratch.makeFolder("support")
        let extensionCopy = BrowserExtensionCopy(bundledFolderURL: scratch.url("bundle/BrowserExtension"), applicationSupportFolderURL: scratch.url("support"))

        try extensionCopy.refreshIfCopied()
        #expect(!extensionCopy.isCopied())
        try extensionCopy.copy()
        #expect(extensionCopy.isCopied())
        #expect(extensionCopy.copiedFolderURL.path == scratch.url("support/OpenClicky/BrowserExtension").path)

        try Data("old".utf8).write(to: extensionCopy.copiedFolderURL.appending(path: "removed-since.js"))
        // A leftover folder goes too, a link in it removed without touching its target.
        try scratch.makeFolder("support/OpenClicky/BrowserExtension/old/deeper")
        try scratch.makeFolder("elsewhere")
        try Data("keep".utf8).write(to: scratch.url("elsewhere/target.js"))
        try FileManager.default.createSymbolicLink(at: scratch.url("support/OpenClicky/BrowserExtension/old/deeper/link.js"), withDestinationURL: scratch.url("elsewhere/target.js"))
        try FileManager.default.createSymbolicLink(at: scratch.url("support/OpenClicky/BrowserExtension/folder-link"), withDestinationURL: scratch.url("elsewhere"))
        try Data("worker 2".utf8).write(to: scratch.url("bundle/BrowserExtension/service-worker.js"))
        try extensionCopy.refreshIfCopied()
        #expect(try FileManager.default.contentsOfDirectory(atPath: extensionCopy.copiedFolderURL.path).sorted() == ["manifest.json", "service-worker.js"])
        #expect(try String(contentsOf: extensionCopy.copiedFolderURL.appending(path: "service-worker.js"), encoding: .utf8) == "worker 2")
        #expect(try String(contentsOf: scratch.url("elsewhere/target.js"), encoding: .utf8) == "keep")
    }

    @Test func refusesABundleWithoutTheExtension() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeFolder("bundle/BrowserExtension")
        #expect(throws: BrowserExtensionCopyError.bundledExtensionMissing) {
            try BrowserExtensionCopy(bundledFolderURL: scratch.url("bundle/BrowserExtension"), applicationSupportFolderURL: scratch.applicationSupportURL).copy()
        }
        #expect(throws: BrowserExtensionCopyError.bundledExtensionMissing) {
            try BrowserExtensionCopy(bundledFolderURL: nil, applicationSupportFolderURL: scratch.applicationSupportURL).copy()
        }
    }
}

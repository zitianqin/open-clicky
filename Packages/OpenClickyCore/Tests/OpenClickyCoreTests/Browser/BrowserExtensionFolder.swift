import Foundation

// `BrowserExtension/` at the repo root, whose files the extension and these tests both read.
enum BrowserExtensionFolder {
    static func fileURL(_ pathInFolder: String) -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent() // Browser
            .deletingLastPathComponent() // OpenClickyCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // OpenClickyCore
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent()
            .appending(path: "BrowserExtension/\(pathInFolder)")
    }
}

import Foundation
import Testing

// The app ships only the extension files `scripts/copy-browser-extension.xcfilelist` lists
// (the build's allow list). A file added to the extension must be listed, or left out on
// purpose here, so nothing the browser loads goes missing and nothing else ships unseen.
struct BrowserExtensionFileListTests {
    // In the folder for development only: the tests' package file, the readme, and the JSON
    // the shipped `wire-protocol.js` is generated from.
    private static let developmentOnlyFileNames: Set<String> = ["package.json", "README.md", "wire-protocol.json"]
    private static let listedPathPrefix = "$(SRCROOT)/BrowserExtension/"

    @Test func theAllowListNamesEveryShippedFileAndNothingElse() throws {
        let fileListURL = BrowserExtensionFolder.fileURL("../scripts/copy-browser-extension.xcfilelist")
        let listedPaths = try String(contentsOf: fileListURL, encoding: .utf8)
            .split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        #expect(listedPaths.allSatisfy { $0.hasPrefix(Self.listedPathPrefix) })
        let listedFileNames = listedPaths.map { String($0.dropFirst(Self.listedPathPrefix.count)) }
        #expect(Set(listedFileNames).count == listedFileNames.count)

        let extensionFolderURL = BrowserExtensionFolder.fileURL("")
        let folderFileNames = try FileManager.default.contentsOfDirectory(at: extensionFolderURL, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            .filter { fileURL in
                let resourceValues = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                return resourceValues?.isRegularFile == true && resourceValues?.isSymbolicLink != true
            }
            .map(\.lastPathComponent)
            .filter { !$0.hasPrefix(".") }
        #expect(Set(listedFileNames) == Set(folderFileNames).subtracting(Self.developmentOnlyFileNames))
        #expect(listedFileNames.contains("manifest.json"))
    }
}

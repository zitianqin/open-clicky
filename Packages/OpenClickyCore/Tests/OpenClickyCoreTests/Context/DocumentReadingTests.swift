import AppKit
import CoreText
import Foundation
import Testing
@testable import OpenClickyCore

// `FocusedDocumentReference` and `DocumentTextExtraction`, on files made in a temporary
// folder (no binary fixtures are committed).
final class DocumentReadingTests {
    private let folderURL: URL

    init() throws {
        folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("DocumentReadingTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: folderURL)
    }

    private func write(_ text: String, named fileName: String) throws -> URL {
        let fileURL = folderURL.appendingPathComponent(fileName)
        try Data(text.utf8).write(to: fileURL)
        return fileURL
    }

    private func reference(_ fileURL: URL) throws -> FocusedDocumentReference {
        try #require(FocusedDocumentReference.resolve(accessibilityDocumentValue: fileURL.absoluteString))
    }

    // A PDF with real text on each page, drawn with Core Text.
    private func writePDF(pageTexts: [String], named fileName: String) throws -> URL {
        let fileURL = folderURL.appendingPathComponent(fileName)
        var mediaBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdfContext = try #require(CGContext(fileURL as CFURL, mediaBox: &mediaBox, nil))
        let font = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        for pageText in pageTexts {
            pdfContext.beginPDFPage(nil)
            let framesetter = CTFramesetterCreateWithAttributedString(NSAttributedString(string: pageText, attributes: [.font: font]))
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), CGPath(rect: mediaBox.insetBy(dx: 40, dy: 40), transform: nil), nil)
            CTFrameDraw(frame, pdfContext)
            pdfContext.endPDFPage()
        }
        pdfContext.closePDF()
        return fileURL
    }

    @Test func onlyFileURLsAreDocuments() {
        #expect(FocusedDocumentReference.resolve(accessibilityDocumentValue: "https://example.com/report.pdf") == nil)
        #expect(FocusedDocumentReference.resolve(accessibilityDocumentValue: "not a url at all") == nil)
        #expect(FocusedDocumentReference.resolve(accessibilityURLValue: URL(string: "ftp://example.com/a.txt")!) == nil)
    }

    @Test func aRegularLocalFileIsReadableWithItsNameAndType() throws {
        let fileURL = try write("hello", named: "Notes for Tuesday.txt")
        let documentReference = try reference(fileURL)
        #expect(documentReference.displayName == "Notes for Tuesday.txt")
        #expect(documentReference.contentType == .plainText)
        guard case .readable(let identity) = documentReference.readability else {
            Issue.record("expected readable, got \(documentReference.readability)")
            return
        }
        #expect(identity.byteCount == 5)
    }

    @Test func linksFIFOsPackagesFoldersOversizeAndMissingFilesAreNotRead() throws {
        let targetURL = try write("secret", named: "target.txt")
        let linkURL = folderURL.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: targetURL)
        #expect(try reference(linkURL).readability == .notRead(.link))

        let fifoURL = folderURL.appendingPathComponent("pipe.txt")
        #expect(mkfifo(fifoURL.path, 0o600) == 0)
        #expect(try reference(fifoURL).readability == .notRead(.notARegularFile))

        let packageURL = folderURL.appendingPathComponent("Letter.rtfd")
        try FileManager.default.createDirectory(at: packageURL, withIntermediateDirectories: false)
        let packageReference = try reference(packageURL)
        #expect(packageReference.readability == .notRead(.package))
        #expect(packageReference.displayName == "Letter.rtfd")

        let plainFolderURL = folderURL.appendingPathComponent("Just a folder")
        try FileManager.default.createDirectory(at: plainFolderURL, withIntermediateDirectories: false)
        #expect(try reference(plainFolderURL).readability == .notRead(.notARegularFile))

        // Sparse, so the test writes nothing to disk.
        let oversizeURL = try write("", named: "huge.txt")
        let fileHandle = try FileHandle(forWritingTo: oversizeURL)
        try fileHandle.truncate(atOffset: UInt64(FocusedDocumentReference.maximumReadableDocumentByteCount + 1))
        try fileHandle.close()
        #expect(try reference(oversizeURL).readability == .notRead(.tooLarge))

        #expect(try reference(folderURL.appendingPathComponent("gone.txt")).readability == .notRead(.missing))
    }

    @Test func plainTextIsReadUpToTheExcerpt() throws {
        let shortExcerpt = try DocumentTextExtraction.excerpt(of: reference(write("Line one\nLine two", named: "short.md")))
        #expect(shortExcerpt == DocumentExcerpt(text: "Line one\nLine two", isTruncated: false, pageCount: nil))

        // One ASCII letter then three-byte characters, so the read stops inside a character.
        let longText = "a" + String(repeating: "€", count: 20_000)
        let longExcerpt = try DocumentTextExtraction.excerpt(of: reference(write(longText, named: "long.txt")))
        #expect(longExcerpt.isTruncated)
        #expect(longExcerpt.text.count == DocumentTextExtraction.maximumExcerptCharacterCount)
        #expect(longExcerpt.text.hasPrefix("a€€"))
    }

    @Test func utf16TextIsDetected() throws {
        let fileURL = folderURL.appendingPathComponent("wide.txt")
        try #require("Grüße aus Wien".data(using: .utf16)).write(to: fileURL)
        #expect(try DocumentTextExtraction.excerpt(of: reference(fileURL)).text == "Grüße aus Wien")
    }

    @Test func rtfIsReadAsText() throws {
        let attributedText = NSAttributedString(string: "Budget memo: travel is frozen.", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        let rtfData = try attributedText.data(from: NSRange(location: 0, length: attributedText.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        let fileURL = folderURL.appendingPathComponent("memo.rtf")
        try rtfData.write(to: fileURL)
        let excerpt = try DocumentTextExtraction.excerpt(of: reference(fileURL))
        #expect(excerpt.text.trimmingCharacters(in: .whitespacesAndNewlines) == "Budget memo: travel is frozen.")
        #expect(!excerpt.isTruncated)
    }

    @Test func pdfTextIsReadPageByPageWithThePageCount() throws {
        let fileURL = try writePDF(pageTexts: ["First page says hello.", "Second page says goodbye.", "Third page."], named: "three pages.pdf")
        let excerpt = try DocumentTextExtraction.excerpt(of: reference(fileURL))
        #expect(excerpt.pageCount == 3)
        #expect(excerpt.text.contains("First page says hello."))
        #expect(excerpt.text.contains("Second page says goodbye."))
        #expect(!excerpt.isTruncated)
    }

    @Test func aPDFWithNoTextLayerSaysSo() throws {
        let fileURL = try writePDF(pageTexts: ["", ""], named: "scan.pdf")
        #expect(throws: DocumentTextExtractionFailure.noTextLayer) {
            try DocumentTextExtraction.excerpt(of: reference(fileURL))
        }
    }

    @Test func aTypeWithNoTextIsUnsupported() throws {
        let fileURL = try write("not really an image", named: "picture.png")
        #expect(throws: DocumentTextExtractionFailure.unsupportedType) {
            try DocumentTextExtraction.excerpt(of: reference(fileURL))
        }
    }

    // The reader re-checks the file it opens: one edited or swapped for a link after the
    // check is refused, never read.
    @Test func aFileChangedOrSwappedAfterTheCheckIsRefused() throws {
        let editedURL = try write("original", named: "edited.txt")
        let editedReference = try reference(editedURL)
        try Data("original, now longer".utf8).write(to: editedURL)
        #expect(throws: DocumentTextExtractionFailure.changedSinceChecked) {
            try DocumentTextExtraction.excerpt(of: editedReference)
        }

        let swappedURL = try write("mine", named: "swapped.txt")
        let swappedReference = try reference(swappedURL)
        let otherURL = try write("someone else's", named: "other.txt")
        try FileManager.default.removeItem(at: swappedURL)
        try FileManager.default.createSymbolicLink(at: swappedURL, withDestinationURL: otherURL)
        #expect(throws: DocumentTextExtractionFailure.notReadable(.link)) {
            try DocumentTextExtraction.excerpt(of: swappedReference)
        }
    }

    // A second ask about the same file is answered from the cache without reading it (here
    // it no longer exists), and a different file replaces the cached one.
    @Test func theCacheAnswersTheSameFileWithoutReadingIt() throws {
        let extractionCache = DocumentTextExtractionCache()
        let firstURL = try write("first document", named: "first.txt")
        let firstReference = try reference(firstURL)
        #expect(try extractionCache.excerpt(of: firstReference).text == "first document")
        try FileManager.default.removeItem(at: firstURL)
        #expect(try extractionCache.excerpt(of: firstReference).text == "first document")

        let secondReference = try reference(write("second document", named: "second.txt"))
        #expect(try extractionCache.excerpt(of: secondReference).text == "second document")
        #expect(throws: DocumentTextExtractionFailure.unreadable(errnoCode: ENOENT)) {
            try extractionCache.excerpt(of: firstReference)
        }
    }
}

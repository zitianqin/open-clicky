import AppKit
import Darwin
import Foundation
import PDFKit
import UniformTypeIdentifiers
import os

// The opening text of the focused document (`FocusedDocumentReference`), for the chat's
// screen context block. Routed by the file's `UTType`:
// - PDF through PDFKit's text layer, page by page, stopping once the excerpt is full or
//   after `maximumPDFPagesRead` pages (no OCR: a scanned PDF has no text layer);
// - RTF, flat RTFD, Word and OpenDocument text through `NSAttributedString`, always with
//   the document type named, so nothing is ever sniffed as HTML (which needs WebKit);
// - anything else conforming to `.text` (plain text, source, Markdown, CSV, JSON, HTML
//   source) decoded as text, reading only as many bytes as the excerpt can need.
// The file is opened without following links, and must still be the regular file
// `resolve` checked (same device, inode, size and modification time).
//
// Synchronous and possibly slow (a large .docx parses whole, spike R7: about 0.6 s for
// 5 MB; `open` can wait on a folder-consent dialog), so call it off the main actor.
public enum DocumentTextExtraction {
    // About 3,000 tokens, roughly two screenshots: enough for the opening pages of most
    // documents, while a turn with a document open costs at most that much more. The
    // screen context block caps the excerpt it quotes with this same value.
    public static let maximumExcerptCharacterCount = 12_000
    // Bounds the work on a PDF whose pages have little or no text, so it can't read
    // hundreds of pages to fill the excerpt (spike R7: about 1.2 ms a page, so ~120 ms).
    static let maximumPDFPagesRead = 100
    // Enough bytes for the excerpt in any encoding: a character is at most four bytes in
    // UTF-8 or UTF-16 for nearly all text. More would only be decoded and thrown away.
    static let maximumTextBytesRead = maximumExcerptCharacterCount * 4

    // The rich-text types read through `NSAttributedString`, by the type each is read as.
    // Word and OpenDocument have no `UTType` constant, so they are looked up by identifier.
    static let attributedStringDocumentTypes: [(contentType: UTType, documentType: NSAttributedString.DocumentType)] = {
        let candidates: [(UTType?, NSAttributedString.DocumentType)] = [
            (UTType.rtf, .rtf),
            (UTType.flatRTFD, .rtfd),
            (UTType("com.microsoft.word.doc"), .docFormat),
            (UTType("org.openxmlformats.wordprocessingml.document"), .officeOpenXML),
            (UTType("org.oasis-open.opendocument.text"), .openDocument),
        ]
        return candidates.compactMap { contentType, documentType in
            contentType.map { (contentType: $0, documentType: documentType) }
        }
    }()

    public static func excerpt(of documentReference: FocusedDocumentReference) throws(DocumentTextExtractionFailure) -> DocumentExcerpt {
        let checkedIdentity: DocumentFileIdentity
        switch documentReference.readability {
        case .readable(let identity):
            checkedIdentity = identity
        case .notRead(let notReadReason):
            throw .notReadable(notReadReason)
        }
        guard let contentType = documentReference.contentType else { throw .unsupportedType }

        if contentType.conforms(to: .pdf) {
            let fileData = try readCheckedFile(at: documentReference.fileURL, expectedIdentity: checkedIdentity, byteLimit: nil)
            return try pdfExcerpt(from: fileData)
        }
        if let documentType = attributedStringDocumentTypes.first(where: { contentType.conforms(to: $0.contentType) })?.documentType {
            let fileData = try readCheckedFile(at: documentReference.fileURL, expectedIdentity: checkedIdentity, byteLimit: nil)
            return try attributedStringExcerpt(from: fileData, documentType: documentType)
        }
        if contentType.conforms(to: .text) {
            let leadingData = try readCheckedFile(at: documentReference.fileURL, expectedIdentity: checkedIdentity, byteLimit: maximumTextBytesRead)
            let isFileLongerThanRead = checkedIdentity.byteCount > Int64(leadingData.count)
            return try plainTextExcerpt(from: leadingData, isFileLongerThanRead: isFileLongerThanRead)
        }
        throw .unsupportedType
    }

    // Opens without following a link, checks the opened file is still the one checked, and
    // reads it (or only its first `byteLimit` bytes).
    static func readCheckedFile(at fileURL: URL, expectedIdentity: DocumentFileIdentity, byteLimit: Int?) throws(DocumentTextExtractionFailure) -> Data {
        // O_NONBLOCK so a FIFO swapped in after the check can't hold the open.
        let fileDescriptor = open(fileURL.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fileDescriptor >= 0 else {
            let openError = errno
            if openError == ELOOP { throw .notReadable(.link) }
            if openError == EPERM || openError == EACCES { throw .notReadable(.notPermitted) }
            throw .unreadable(errnoCode: openError)
        }
        defer { close(fileDescriptor) }
        var openedFileStatus = stat()
        guard fstat(fileDescriptor, &openedFileStatus) == 0 else { throw .unreadable(errnoCode: errno) }
        guard openedFileStatus.st_mode & S_IFMT == S_IFREG,
              DocumentFileIdentity(fileStatus: openedFileStatus) == expectedIdentity
        else { throw .changedSinceChecked }

        let byteCountToRead = min(Int(openedFileStatus.st_size), byteLimit ?? Int.max)
        var fileData = Data(count: byteCountToRead)
        var totalBytesRead = 0
        while totalBytesRead < byteCountToRead {
            let bytesRead = fileData.withUnsafeMutableBytes { buffer in
                read(fileDescriptor, buffer.baseAddress! + totalBytesRead, byteCountToRead - totalBytesRead)
            }
            if bytesRead < 0 {
                let readError = errno
                if readError == EINTR { continue }
                throw .unreadable(errnoCode: readError)
            }
            // The file shrank since `fstat`: it changed while being read.
            guard bytesRead > 0 else { throw .changedSinceChecked }
            totalBytesRead += bytesRead
        }
        return fileData
    }

    static func pdfExcerpt(from fileData: Data) throws(DocumentTextExtractionFailure) -> DocumentExcerpt {
        guard let pdfDocument = PDFDocument(data: fileData) else { throw .undecodable }
        guard !pdfDocument.isLocked else { throw .encrypted }
        var pageTexts: [String] = []
        var collectedCharacterCount = 0
        var pagesRead = 0
        while pagesRead < pdfDocument.pageCount, pagesRead < maximumPDFPagesRead, collectedCharacterCount <= maximumExcerptCharacterCount {
            if let pageText = pdfDocument.page(at: pagesRead)?.string, !pageText.isEmpty {
                pageTexts.append(pageText)
                collectedCharacterCount += pageText.count
            }
            pagesRead += 1
        }
        guard collectedCharacterCount > 0 else { throw .noTextLayer }
        let collectedText = pageTexts.joined(separator: "\n")
        return DocumentExcerpt(
            text: String(collectedText.prefix(maximumExcerptCharacterCount)),
            isTruncated: collectedText.count > maximumExcerptCharacterCount || pagesRead < pdfDocument.pageCount,
            pageCount: pdfDocument.pageCount
        )
    }

    static func attributedStringExcerpt(from fileData: Data, documentType: NSAttributedString.DocumentType) throws(DocumentTextExtractionFailure) -> DocumentExcerpt {
        let documentText: String
        do {
            documentText = try NSAttributedString(data: fileData, options: [.documentType: documentType], documentAttributes: nil).string
        } catch {
            throw .undecodable
        }
        return DocumentExcerpt(
            text: String(documentText.prefix(maximumExcerptCharacterCount)),
            isTruncated: documentText.count > maximumExcerptCharacterCount,
            pageCount: nil
        )
    }

    // UTF-8 first (with up to three trailing bytes dropped when the read stopped inside a
    // character), then the encoding Foundation detects (UTF-16 with a byte-order mark, the
    // legacy encodings), never a lossy conversion.
    static func plainTextExcerpt(from leadingData: Data, isFileLongerThanRead: Bool) throws(DocumentTextExtractionFailure) -> DocumentExcerpt {
        guard let decodedText = decodedText(from: leadingData, mayEndInsideCharacter: isFileLongerThanRead) else {
            throw .undecodable
        }
        return DocumentExcerpt(
            text: String(decodedText.prefix(maximumExcerptCharacterCount)),
            isTruncated: isFileLongerThanRead || decodedText.count > maximumExcerptCharacterCount,
            pageCount: nil
        )
    }

    private static func decodedText(from leadingData: Data, mayEndInsideCharacter: Bool) -> String? {
        let longestUTF8SequenceTail = mayEndInsideCharacter ? 3 : 0
        for droppedTrailingByteCount in 0...min(longestUTF8SequenceTail, leadingData.count) {
            if let utf8Text = String(data: leadingData.dropLast(droppedTrailingByteCount), encoding: .utf8) {
                return utf8Text
            }
        }
        var convertedText: NSString?
        let detectedEncoding = NSString.stringEncoding(
            for: leadingData,
            encodingOptions: [.allowLossyKey: false],
            convertedString: &convertedText,
            usedLossyConversion: nil
        )
        guard detectedEncoding != 0, let convertedText else { return nil }
        return convertedText as String
    }
}

public struct DocumentExcerpt: Hashable, Sendable {
    // At most `DocumentTextExtraction.maximumExcerptCharacterCount` characters.
    public let text: String
    // More of the document exists than the excerpt holds, so the agent can offer a job
    // that reads the whole file.
    public let isTruncated: Bool
    // A PDF's page count (counting characters would mean reading every page); nil for
    // other types.
    public let pageCount: Int?
}

public enum DocumentTextExtractionFailure: Error, Hashable, Sendable {
    case notReadable(FocusedDocumentReference.NotReadReason)
    case unsupportedType
    case noTextLayer
    case encrypted
    case undecodable
    // The file was replaced, edited or became a link after it was checked.
    case changedSinceChecked
    case unreadable(errnoCode: Int32)

    // Whether the same file (same identity and type) would fail the same way again, so the
    // failure can be cached like an excerpt.
    var isSameForTheSameFile: Bool {
        switch self {
        case .unsupportedType, .noTextLayer, .encrypted, .undecodable:
            return true
        case .notReadable, .changedSinceChecked, .unreadable:
            return false
        }
    }

    // A few words for the chat on why there is no excerpt.
    public var reasonForChat: String {
        switch self {
        case .notReadable(let notReadReason):
            return notReadReason.rawValue
        case .unsupportedType:
            return "OpenClicky can't read this type of file"
        case .noTextLayer:
            return "it has no text layer (a scan or images)"
        case .encrypted:
            return "it is password protected"
        case .undecodable:
            return "its contents couldn't be decoded"
        case .changedSinceChecked:
            return "it changed while being read"
        case .unreadable:
            return "it couldn't be read"
        }
    }
}

// One cached excerpt (or lasting failure), for the file last read: asking twice about one
// PDF parses it once, and a read that outlives a turn's wait (a large .docx, a folder
// consent dialog) is ready for the next turn. Keyed by the file's identity and type, so an
// edit, a replacement or a rename to another type misses the cache.
public final class DocumentTextExtractionCache: Sendable {
    private struct CacheKey: Hashable {
        let identity: DocumentFileIdentity
        let contentTypeIdentifier: String?
    }

    private struct CachedEntry {
        let key: CacheKey
        let result: Result<DocumentExcerpt, DocumentTextExtractionFailure>
    }

    private let cachedEntry = OSAllocatedUnfairLock<CachedEntry?>(initialState: nil)

    public init() {}

    // The cached result for this file, or a fresh extraction (which then replaces the
    // cached one). A reference that isn't readable is never cached.
    public func excerpt(of documentReference: FocusedDocumentReference) throws(DocumentTextExtractionFailure) -> DocumentExcerpt {
        guard case .readable(let checkedIdentity) = documentReference.readability else {
            return try DocumentTextExtraction.excerpt(of: documentReference)
        }
        let cacheKey = CacheKey(identity: checkedIdentity, contentTypeIdentifier: documentReference.contentType?.identifier)
        if let cachedResult = cachedEntry.withLock({ $0?.key == cacheKey ? $0?.result : nil }) {
            return try cachedResult.get()
        }
        let freshResult: Result<DocumentExcerpt, DocumentTextExtractionFailure>
        do {
            freshResult = .success(try DocumentTextExtraction.excerpt(of: documentReference))
        } catch {
            freshResult = .failure(error)
        }
        if case .failure(let failure) = freshResult, !failure.isSameForTheSameFile {
            return try freshResult.get()
        }
        cachedEntry.withLock { $0 = CachedEntry(key: cacheKey, result: freshResult) }
        return try freshResult.get()
    }
}

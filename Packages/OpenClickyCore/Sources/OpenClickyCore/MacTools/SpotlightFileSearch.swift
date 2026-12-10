import CoreServices
import Foundation

// `spotlight_search` through `MDQuery`, run synchronously (R6: 13–63 ms warm, no run loop
// needed) over the user's home folder, the only folder `JobAttachmentCopy` copies from.
// The query string and its cap come only from `SpotlightQuery`, so the user's words are
// always escaped and the cap always set. Spotlight's index is read through `mds`, so the
// search itself opens no file and causes no folder-consent prompt. `MDQueryExecute`
// blocks, so it runs on `spotlightQueue` within `MacToolBlockingCall.maximumFrameworkCallWait`.
public struct SpotlightFileSearch: MacFileSearch {
    private let spotlightQueue = DispatchQueue(label: "OpenClicky Mac apps Spotlight")

    public init() {}

    public func files(matching spotlightQuery: SpotlightQuery) async throws(MacDataAccessError) -> [MacFileSearchResult] {
        let callResult = await MacToolBlockingCall.value(on: spotlightQueue, waitingAtMost: MacToolBlockingCall.maximumFrameworkCallWait) {
            Result { () throws(MacDataAccessError) in try Self.runQuery(spotlightQuery) }
        }
        guard let callResult else { throw .didNotAnswerInTime(.files, isChange: false) }
        return try callResult.get()
    }

    private static func runQuery(_ spotlightQuery: SpotlightQuery) throws(MacDataAccessError) -> [MacFileSearchResult] {
        guard let metadataQuery = MDQueryCreate(kCFAllocatorDefault, spotlightQuery.queryString as CFString, nil, nil) else {
            throw .failed(detail: "Spotlight couldn't read the search")
        }
        // Always set: without it a query matching everything returned 914,108 items (R6).
        MDQuerySetMaxCount(metadataQuery, spotlightQuery.maximumResultCount)
        MDQuerySetSearchScope(metadataQuery, [kMDQueryScopeHome] as CFArray, 0)
        guard MDQueryExecute(metadataQuery, CFOptionFlags(kMDQuerySynchronous.rawValue)) else {
            throw .failed(detail: "Spotlight couldn't run the search")
        }
        let resultCount = min(MDQueryGetResultCount(metadataQuery), spotlightQuery.maximumResultCount)
        var results: [MacFileSearchResult] = []
        for resultIndex in 0..<resultCount {
            guard let itemPointer = MDQueryGetResultAtIndex(metadataQuery, resultIndex) else { continue }
            let metadataItem = Unmanaged<MDItem>.fromOpaque(itemPointer).takeUnretainedValue()
            // An item with no path (deleted since it was indexed) can't be copied or named.
            guard let path = MDItemCopyAttribute(metadataItem, kMDItemPath) as? String else { continue }
            let displayName = MDItemCopyAttribute(metadataItem, kMDItemDisplayName) as? String ?? (path as NSString).lastPathComponent
            results.append(MacFileSearchResult(
                path: path,
                displayName: displayName,
                contentTypeIdentifier: MDItemCopyAttribute(metadataItem, kMDItemContentType) as? String,
                modificationDate: MDItemCopyAttribute(metadataItem, kMDItemContentModificationDate) as? Date))
        }
        return results
    }
}

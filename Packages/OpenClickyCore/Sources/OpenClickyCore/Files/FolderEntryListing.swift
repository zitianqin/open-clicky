import Darwin

// One item directly in a folder, as `readdir` gives it: its name and what kind of item it
// is, without following a link (a link is `.link`, whatever it points to).
struct FolderEntry: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case regularFile
        case folder
        case link
        case other
    }

    let name: String
    let kind: Kind
}

// Lists a folder open on a descriptor, which stays open and unchanged (the listing reads a
// duplicate, rewound first, since a duplicate shares the read offset an earlier listing may
// have moved). `.` and `..` are left out. A kind `readdir` doesn't report is read with
// `fstatat` and `AT_SYMLINK_NOFOLLOW`. Throws the errno of a failure. The one folder lister
// for the MCP log cleanup and `NoFollowOpenFolder`.
enum FolderEntryListing {
    static func entries(inFolder folderDescriptor: Int32) throws(FolderEntryListingError) -> [FolderEntry] {
        let listingDescriptor = dup(folderDescriptor)
        guard listingDescriptor >= 0 else { throw FolderEntryListingError(errorNumber: errno) }
        guard let folderListing = fdopendir(listingDescriptor) else {
            let listingErrorNumber = errno
            close(listingDescriptor)
            throw FolderEntryListingError(errorNumber: listingErrorNumber)
        }
        defer { closedir(folderListing) }
        rewinddir(folderListing)
        var folderEntries: [FolderEntry] = []
        while let entry = readdir(folderListing) {
            let name = withUnsafeBytes(of: entry.pointee.d_name) { nameBytes in
                String(decoding: nameBytes.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            }
            guard name != "." && name != ".." else { continue }
            folderEntries.append(FolderEntry(name: name, kind: kind(ofEntryType: Int32(entry.pointee.d_type), named: name, inFolder: folderDescriptor)))
        }
        return folderEntries
    }

    private static func kind(ofEntryType entryType: Int32, named name: String, inFolder folderDescriptor: Int32) -> FolderEntry.Kind {
        switch entryType {
        case DT_REG: return .regularFile
        case DT_DIR: return .folder
        case DT_LNK: return .link
        case DT_UNKNOWN:
            var itemStatus = stat()
            guard fstatat(folderDescriptor, name, &itemStatus, AT_SYMLINK_NOFOLLOW) == 0 else { return .other }
            switch itemStatus.st_mode & S_IFMT {
            case S_IFREG: return .regularFile
            case S_IFDIR: return .folder
            case S_IFLNK: return .link
            default: return .other
            }
        default: return .other
        }
    }
}

struct FolderEntryListingError: Error, Hashable, Sendable {
    let errorNumber: Int32
}

import Darwin
import Foundation

public enum BrowserBrokerSocketError: Error, Hashable, Sendable, CustomStringConvertible {
    // `sockaddr_un` holds at most 103 bytes of path; a long home folder path can pass it.
    case pathTooLong(byteCount: Int, maximumByteCount: Int)
    case folderNotUsable(detail: String)
    case socketCallFailed(call: String, detail: String)

    public var description: String {
        switch self {
        case .pathTooLong(let byteCount, let maximumByteCount):
            return "The browser connection's socket path is \(byteCount) bytes, over the \(maximumByteCount) macOS allows."
        case .folderNotUsable(let detail):
            return "The browser connection's folder can't be used: \(detail)"
        case .socketCallFailed(let call, let detail):
            return "The browser connection's socket failed (\(call)): \(detail)"
        }
    }
}

// Where the broker listens and the bridge and helper connect: one socket in
// `~/Library/Application Support/OpenClicky/Browser`, a folder only the user can enter
// (0700), made without following a link on the way. The folder's permissions keep other
// users out. Each side checks the other's exact build (code directory hash) on every
// connection, so the user's other programs can't connect as the bridge or the helper,
// and the bridge runs only when a supported browser starts it for OpenClicky's
// extension (`BrowserLaunchCheck`). What that doesn't stop: another program that gets a
// real browser to launch the bridge (a profile it controls with an extension of
// OpenClicky's id loaded) can feed it tabs; a helper needs a live turn's token.
enum BrowserBrokerSocketLocation {
    static let folderBaseURL = URL.applicationSupportDirectory
    static let folderRelativePathComponents = ["OpenClicky", "Browser"]
    static let socketFileName = "broker.sock"
    static let folderPermissions: mode_t = 0o700

    static var socketURL: URL {
        socketURL(inBaseFolder: folderBaseURL)
    }

    static func socketURL(inBaseFolder baseFolderURL: URL) -> URL {
        folderRelativePathComponents.reduce(baseFolderURL) { folderURL, pathComponent in
            folderURL.appending(path: pathComponent, directoryHint: .isDirectory)
        }.appending(path: socketFileName, directoryHint: .notDirectory)
    }

    static func prepareFolder(inBaseFolder baseFolderURL: URL) throws(BrowserBrokerSocketError) {
        do throws(NoFollowFolderCreationError) {
            try NoFollowFolderCreation.createFolder(at: folderRelativePathComponents, in: baseFolderURL, lastFolderPermissions: folderPermissions)
        } catch {
            switch error {
            case .linkOnTheWay: throw .folderNotUsable(detail: "a link is in the way")
            case .failed(let detail): throw .folderNotUsable(detail: detail)
            }
        }
    }
}

// The few socket calls the broker, the bridge and the helper share. Every descriptor is
// close-on-exec and never raises SIGPIPE.
enum UnixDomainSocket {
    static var maximumPathByteCount: Int {
        MemoryLayout.size(ofValue: sockaddr_un().sun_path) - 1
    }

    // Listens at `socketURL`, replacing a socket left there by an earlier run (only a
    // socket: anything else in its place is refused, never removed). The socket is bound
    // and listening under a temporary name first, then renamed into place, so a bridge
    // that sees the name appear can always connect (bound but not yet listening would
    // refuse it, and it would wait for a change that had already happened).
    // The temporary name is new for each start, so two starts (the switch turned off and on
    // while the old broker still starts) can't remove each other's socket.
    static func listen(at socketURL: URL) throws(BrowserBrokerSocketError) -> Int32 {
        let temporarySocketURL = socketURL.deletingLastPathComponent().appending(path: temporarySocketFileName(), directoryHint: .notDirectory)
        try removeLeftoverSocket(at: socketURL)
        var address = try socketAddress(for: temporarySocketURL)
        _ = try socketAddress(for: socketURL)
        let socketDescriptor = try newSocket()
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        let failedCall: String?
        if bindResult != 0 {
            failedCall = "bind"
        } else if Darwin.listen(socketDescriptor, SOMAXCONN) != 0 {
            failedCall = "listen"
        } else if rename(temporarySocketURL.path, socketURL.path) != 0 {
            failedCall = "rename"
        } else {
            failedCall = nil
        }
        if let failedCall {
            let failure = BrowserBrokerSocketError.socketCallFailed(call: failedCall, detail: String(cString: strerror(errno)))
            close(socketDescriptor)
            unlink(temporarySocketURL.path)
            throw failure
        }
        return socketDescriptor
    }

    static let temporarySocketFileNamePrefix = "listening.new."
    // Eight random hex digits keep the path well inside `sockaddr_un`'s limit.
    static let temporarySocketRandomHexadecimalDigitCount = 8

    static func temporarySocketFileName() -> String {
        let randomValue = UInt32.random(in: .min ... .max)
        let hexadecimalValue = String(randomValue, radix: 16)
        return temporarySocketFileNamePrefix + String(repeating: "0", count: temporarySocketRandomHexadecimalDigitCount - hexadecimalValue.count) + hexadecimalValue
    }

    private static func removeLeftoverSocket(at socketURL: URL) throws(BrowserBrokerSocketError) {
        var existingItemStatus = stat()
        guard lstat(socketURL.path, &existingItemStatus) == 0 else { return }
        guard existingItemStatus.st_mode & S_IFMT == S_IFSOCK else {
            throw .folderNotUsable(detail: "something other than a socket is at \(socketURL.lastPathComponent)")
        }
        unlink(socketURL.path)
    }

    static func connect(to socketURL: URL) throws(BrowserBrokerSocketError) -> Int32 {
        var address = try socketAddress(for: socketURL)
        let socketDescriptor = try newSocket()
        let connectResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(socketDescriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connectResult == 0 else {
            let failure = BrowserBrokerSocketError.socketCallFailed(call: "connect", detail: String(cString: strerror(errno)))
            close(socketDescriptor)
            throw failure
        }
        return socketDescriptor
    }

    // A connected pair, for tests and nothing else.
    static func connectedPair() -> (Int32, Int32)? {
        var socketDescriptors: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &socketDescriptors) == 0 else { return nil }
        socketDescriptors.forEach(prepare)
        return (socketDescriptors[0], socketDescriptors[1])
    }

    static func prepare(_ socketDescriptor: Int32) {
        _ = fcntl(socketDescriptor, F_SETFD, FD_CLOEXEC)
        var noSIGPIPE: Int32 = 1
        _ = setsockopt(socketDescriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSIGPIPE, socklen_t(MemoryLayout<Int32>.size))
    }

    private static func newSocket() throws(BrowserBrokerSocketError) -> Int32 {
        let socketDescriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard socketDescriptor >= 0 else {
            throw .socketCallFailed(call: "socket", detail: String(cString: strerror(errno)))
        }
        prepare(socketDescriptor)
        return socketDescriptor
    }

    private static func socketAddress(for socketURL: URL) throws(BrowserBrokerSocketError) -> sockaddr_un {
        let pathBytes = Array(socketURL.path.utf8)
        guard pathBytes.count <= maximumPathByteCount else {
            throw .pathTooLong(byteCount: pathBytes.count, maximumByteCount: maximumPathByteCount)
        }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { pathBuffer in
            pathBuffer.copyBytes(from: pathBytes)
        }
        return address
    }
}

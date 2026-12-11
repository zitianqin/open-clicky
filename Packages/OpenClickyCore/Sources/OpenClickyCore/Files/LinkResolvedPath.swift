import Foundation

// A path as the kernel names it, with every link resolved: what `getcwd()` gives a
// process running in that folder, and how Claude Code and Codex report a working
// folder (/tmp/… comes back as /private/tmp/…).
enum LinkResolvedPath {
    // `realpath(3)`, or nil when the path can't be resolved (it doesn't exist, or a
    // folder on the way can't be searched).
    static func of(_ path: String) -> String? {
        guard let resolvedPath = realpath(path, nil) else { return nil }
        defer { free(resolvedPath) }
        return String(cString: resolvedPath)
    }
}

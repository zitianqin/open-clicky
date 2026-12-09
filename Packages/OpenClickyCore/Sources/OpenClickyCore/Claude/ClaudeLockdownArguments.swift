// The `claude` flags every OpenClicky process starts with, the chat harness and
// background jobs alike: print mode speaking stream-json both ways, and none of the
// user's own Claude Code setup. Each caller adds its tools, permissions and prompt.
//
// Measured on 2.1.340: `--safe-mode` alone still loaded 9 of the user's plugins, 20
// skills and their agents (`system/init`). With `--restricted --strict-mcp-config
// --disable-slash-commands` as well, init lists none of them, no hook events fire
// (checked with `--include-hook-events`), and turns still work with subscription
// sign-in. Only admin-managed policy plugins remain; no flag removes them.
// `--restricted` also confines the file tools to the working folder (jobs FINDINGS §2).
enum ClaudeLockdownArguments {
    static let arguments = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        // Print mode only emits stream-json output with --verbose.
        "--verbose",
        // None of the user's hooks, plugins, CLAUDE.md or other customisation.
        "--safe-mode",
        "--restricted",
        "--strict-mcp-config",
        "--disable-slash-commands",
    ]
}

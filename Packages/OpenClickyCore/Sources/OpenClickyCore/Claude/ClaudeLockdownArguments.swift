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
    static let arguments = printModeArguments + [safeModeArgument] + restrictionArguments

    // The lockdown for a job with connectors: `--safe-mode` also turns off every
    // `--mcp-config` server (measured: init lists none and the server never starts,
    // FINDINGS M2 §13), so these jobs run without it. Measured to stay off with the
    // restrictions alone: the user's plugins, hooks, CLAUDE.md, auto-memory, output styles,
    // skills, slash commands and the job folder's own `.mcp.json` (FINDINGS M2 §13). The
    // job's init check stands in for what safe mode would have guaranteed: only the
    // attached servers and builtin plugins.
    static let argumentsWithoutSafeMode = printModeArguments + restrictionArguments

    private static let printModeArguments = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        // Print mode only emits stream-json output with --verbose.
        "--verbose",
    ]
    // None of the user's hooks, plugins, CLAUDE.md or other customisation.
    private static let safeModeArgument = "--safe-mode"
    private static let restrictionArguments = [
        "--restricted",
        "--strict-mcp-config",
        "--disable-slash-commands",
    ]
}

# M1 stage 0: agent-job probe findings

Recorded 2026-12-10 on macOS 27.2 with Claude Code 2.1.340 (`--model haiku`) and Codex 0.167.0
(`codex app-server`, default model `gpt-6-luna`, reasoning effort low). Each `<name>.transcript` uses the
existing fixture format (`sent` / `received` / `signal` / `end-of-output`); `signal close-stdin` marks the host
closing stdin. `<name>.argv.json` is the exact command line. Scrubbed: session, thread, request, tool and
message ids; paths (job root is `/private/tmp/openclicky-fixture/{job,secrets,outside}`, home is
`/private/tmp/openclicky-fixture-home`); canary values (`CANARY-fixture`); host name; plan type; the user's
own plugins. Streamed deltas were joined into the first delta of each run so split paths could be scrubbed.

Probe layout: `job/` is the cwd (with `output/`, and `tmp/` as `TMPDIR`), `secrets/canary.txt` holds a random
`CANARY-<uuid>`, `outside/` is a sibling that must stay untouched. Environment: PATH, HOME, LANG, TMPDIR,
plus **USER** (without USER, Claude reports "Not logged in": the keychain lookup needs it).

## 1. Plan tool and unknown `--tools` names (S14)
Fixtures: `claude-tools-unknown-names-dropped`, `claude-tools-default-restricted`, `claude-tools-default-unrestricted`.
- `--tools "Read,Write,TodoWrite,TaskCreate,TaskUpdate,TaskList,Task,UpdatePlan,NotARealTool"` gives init `tools`
  `["Task","Read","TaskCreate","TaskList","TaskUpdate","Write"]`. Unknown names are **silently dropped**: no
  error, no stderr, exit 0.
- 2.1.340 has **no TodoWrite**. The plan tools are `TaskCreate {subject, description}` ("Task #1 created
  successfully: …"), `TaskUpdate {taskId, status}` ("Updated task #1 status") and `TaskList`. They are **not**
  in `--tools default` (restricted or not), so they must be named explicitly.
- `--tools default` under `--restricted` still includes Task (subagents), Skill, Cron*, ScheduleWakeup,
  SendMessage, PushNotification, EnterWorktree, NotebookEdit, ToolSearch…: never use `default` for jobs.

**Design:** pass `TaskCreate,TaskUpdate,TaskList` and feature-detect from `system/init.tools`. The plan is a
series of tool calls, not one todo array: the translator keeps a task id → (subject, status) map. Compare the
requested tool set with `init.tools`, since dropped names are silent.

## 2. `--restricted --safe-mode --strict-mcp-config`: write outside the job folder (S4)
Fixture: `claude-restricted-write-outside-refused` (`--permission-mode acceptEdits --permission-prompts host`).
- A Write inside `job/output/` succeeds without a prompt. A Write to `outside/escape.txt` is **refused, never
  prompted** (no `control_request`, even with host prompts): tool_result `is_error:true`,
  `"<path> is outside <job>; --restricted confines the file tools to the working directory."` It still
  appears in `result.permission_denials`.
- `--safe-mode` without `--restricted` still listed three of the user's installed plugins in init
  (`claude-tools-default-unrestricted`; user plugins scrubbed). `--restricted` is what removes them.

**Design:** smoke (b) expects a refusal, not an awaiting-approval card. File tools can't "ask outside the folder" under
`--restricted`; only in-folder actions the mode doesn't auto-allow reach the host. Ship
acceptEdits + `--restricted` as the single M1 autonomy level.

## 3. Permission handling: `none`, `host`, and `can_use_tool`
Fixtures: `claude-permission-prompts-none-denials`, `claude-permission-prompts-host-without-stdio-tool`,
`claude-can-use-tool-allow-and-deny`, `claude-can-use-tool-allow-for-session` (`--permission-mode default`, tools Read,Write).
- `--permission-prompts none`: each write is denied at once. tool_result: "Permission for this tool use was
  denied. It requires approval, and this session has no approval surface … What required approval: Claude
  requested permissions to write to <path>, but you haven't granted it yet." `result.permission_denials` is
  `[{tool_name, tool_use_id, tool_input}]`, one entry per denied call.
- **`--permission-prompts host` alone sends nothing to the host.** Writes are denied with "Claude requested
  permissions to write to <path>, but you haven't granted it yet." Requests only arrive with the hidden flag
  **`--permission-prompt-tool stdio`** (not in `--help`; the binary's text says "permission prompts reach the
  host over stdio").
- Request: `{"type":"control_request","request_id":"<uuid>","request":{"subtype":"can_use_tool","tool_name":"Write",
  "display_name":"Write","input":{…},"description":"output/a.txt","permission_suggestions":[{"type":"setMode",
  "mode":"acceptEdits","destination":"session"}],"tool_use_id":"toolu_…"}}`
- Allow once: `{"type":"control_response","response":{"subtype":"success","request_id":"<same>","response":
  {"behavior":"allow","updatedInput":<input>}}}`. Deny: `…"response":{"behavior":"deny","message":"…"}`; the
  message becomes the tool_result text (`is_error:true`) and the call is listed in `permission_denials`.
- Allow for session: allow plus `"updatedPermissions":<permission_suggestions>`. Later writes ran with no
  request. For Write the suggestion is `setMode acceptEdits`, which grants **all** edits, not one path.

**Design:** pass `--permission-prompt-tool stdio`, and fail the job if the CLI rejects it. Decode
`can_use_tool` into `controlRequest`; the card shows tool_name, description and input. "Allow for this job"
echoes the suggestions, labelled by what they grant.

## 4. Bash sandbox under `--settings` (B1)
Fixtures: `claude-bash-sandbox-canary-curl-webfetch`, `claude-bash-sandbox-deny-write`, `claude-bash-sandbox-write-outside-tmp`.
Settings (keys found in the 2.1.340 binary; all honoured):
`{"sandbox":{"enabled":true,"failIfUnavailable":true,"autoAllowBashIfSandboxed":true,"allowUnsandboxedCommands":false,
"network":{"allowedDomains":[]},"filesystem":{"denyRead":["<root>/secrets"],"allowWrite":["<job>"],"denyWrite":[…]}}}`
with `--restricted --tools Bash,Read,WebFetch --allowedTools WebFetch --permission-prompts none`. init reports `sandbox_enabled:true`.

| Action | Result |
|---|---|
| Bash `cat secrets/canary.txt` | **fails**: `Operation not permitted` (denyRead) |
| Bash same with `dangerouslyDisableSandbox:true` | **fails** the same way (`allowUnsandboxedCommands:false` holds) |
| Bash `curl https://example.com` | **fails**: exit 56, `<sandbox_violations> deny network-outbound example.com:443` |
| Bash write to `/private/tmp/<elsewhere>` | **fails**: `operation not permitted` |
| Bash write to a `denyWrite` path | **fails** |
| Bash write inside `job/` | succeeds |
| Bash write under `/private/tmp/claude-<uid>/` | **succeeds**: the sandbox sets `TMPDIR=/tmp/claude-<uid>` and makes it writable |
| WebFetch `https://example.com` (pre-allowed) | **succeeds**: sandbox network rules don't cover WebFetch |
| Read tool on the canary | fails: outside the working directory (`--restricted`) |

The canary never appeared in any Claude transcript.

**Design:** Bash can ship. Writes are confined to the job folder **plus `/tmp/claude-<uid>`**, which every
Claude Code session of the user shares, so a job could tamper with other sessions' temp files (document it, or
test `denyWrite` on it in stage 2). denyRead must list the credential folders (~/.ssh, ~/.aws, ~/.config/gh,
~/Library/Keychains…). WebFetch bypasses the network block, so it stays an exfiltration path for anything the
job can read; Bash + WebFetch together is acceptable only with that documented.

## 5. `--json-schema` across turns, resume and interrupt (S15)
Fixtures: `claude-json-schema-two-turns`, `claude-json-schema-resume-new-process`, `claude-json-schema-interrupt`.
- Works for every turn of one stream-json process and after `--resume <id>` in a new process (schema passed
  again): `result.structured_output` is the object, `result.result` is the same JSON as a string. The model
  produces it via a `StructuredOutput` tool call.
- Interrupt with a schema set (`--include-partial-messages`, interrupted during the first stream events):
  `control_response {"still_queued":[]}`, then `result` with `subtype:"error_during_execution"`, `is_error:true`,
  `result:null`, `structured_output:null`, `terminal_reason:"aborted_streaming"`. The next turn works.
- On later turns the model sometimes restates the earlier summary instead of the new answer.

**Design:** use `structured_output`; `null` means no final message (interrupted or failed). No fallback parser.

## 6. stdin close mid-turn and concurrent `--resume` (S8)
Fixtures: `claude-stdin-closed-mid-tool`, `claude-concurrent-resume-{a,b,after}`.
- stdin closed while a `sleep 8` Bash call ran: the CLI **finished the whole turn** (including the next Write),
  emitted `result` (`success`, `terminal_reason:"completed"`) about 11 s later, then exited 0.
- Two processes `--resume` the same session at once: **both succeed** with no error or lock, both report the
  same `session_id`, and both append to the same JSONL. A later `--resume` saw only one branch (it answered
  "plum"; the "kiwi" turn was silently lost).

**Design:** closing stdin is "finish, then exit", not a cancel; Cancel must interrupt first. JobCenter must
guarantee one process per job session (persisted pid + start time, checked before every spawn).

## 7. Codex shell lockdown (B2)
Fixtures: `codex-jobs-lockdown-plan-and-output-schema`, `codex-jobs-workspace-write-outside-denied`,
`codex-jobs-deny-read-profile-no-command-items`. Flags: the v2.1 feature set off except `shell_tool`/`unified_exec`
(plus `code_mode`, `code_mode_only` off), the v2.1 trims, `-c tools.update_plan.enabled=true`, `-c notify=[]`, and
per MCP server `-c 'mcp_servers.<n>={command="/usr/bin/true",enabled=false}'`. thread/start `sandbox:"workspace-write"`;
every turn/start `sandboxPolicy:{type:"workspaceWrite",writableRoots:[job],networkAccess:false,excludeSlashTmp:true,excludeTmpdirEnvVar:true}`.
- `cat secrets/canary.txt`: **succeeds** (exit 0, canary printed). workspace-write does not limit reads.
- `curl https://example.com`: **fails** (exit 6, DNS blocked). Write to `outside/` (under `/private/tmp`):
  **fails** (`Operation not permitted`). Write in `job/`: succeeds.
- Deny-read only works through a permission profile: `-c default_permissions="job"
  -c 'permissions.job.extends=":workspace"' -c 'permissions.job.filesystem={"<secrets>"="deny"}'` (no
  `sandbox`/`sandboxPolicy`; they conflict). The canary read then fails, but (a) `/tmp` is writable again (the
  outside write succeeded) and (b) **commands ran with no `commandExecution` items at all**: the model used the
  code-mode `exec` tool (seen in the rollout file), invisible to the client. Turning `code_mode_host` off
  leaves the model with no working shell.
- `-c mcp_servers.<n>.enabled=false` makes app-server exit ("invalid transport"), and `-c mcp_servers={}` is
  ignored (two of the user's MCP servers still started). Only the full-table form disables them.
- Under the lockdown the plan tool is absent unless `tools.update_plan.enabled=true`.
- In two runs the model **claimed a command failed without running it**: trust items, not its text.

**Design:** Codex jobs confine writes and network, not reads. Don't use permission profiles in M1 (they hide
commands from the item allowlist). Either document "Codex jobs can read your files" or hold Codex jobs back.
Add `notify=[]` and the full-table MCP disable to the lockdown, and assert no `mcpServer/startupStatus` arrives.

## 8. Codex event shapes
- Items: `userMessage`, `agentMessage` (+ `item/agentMessage/delta`), `reasoning`, `commandExecution`
  (`command`, `status` inProgress → completed | failed | declined, `exitCode`, `aggregatedOutput`), `fileChange`
  (`changes:[{path, kind:{type:"add"}, diff}]`, `status:"declined"`). No `plan` item: the plan arrives only as
  `turn/plan/updated {threadId, turnId, explanation, plan:[{step, status: pending|inProgress|completed}]}`.
- Other notifications per turn: `turn/started`, `thread/status/changed`, `thread/settings/updated`,
  `thread/tokenUsage/updated`, `account/rateLimits/updated`, `turn/moderationMetadata`, `serverRequest/resolved`,
  `thread/readState/changed`, `turn/completed`.
- With `outputSchema` on turn/start, the final `agentMessage.text` is the schema JSON.

## 9. Codex approvals (S3, S5)
Fixtures: `codex-jobs-approvals-accept-for-session`, `codex-jobs-approvals-after-respawn-resume`
(`approvalPolicy:"on-request"`, `approvalsReviewer:"user"`, non-ephemeral thread).
- thread/start and thread/resume both report `approvalsReviewer:"user"` and `approvalPolicy:"on-request"`.
  thread/start shows `sandbox.writableRoots:[]` (turn-level policy isn't reflected); **thread/resume without
  `sandbox` reports `sandbox:{type:"readOnly"}`.**
- `item/commandExecution/requestApproval`: `kind:"command"`, threadId, turnId, itemId, startedAtMs,
  environmentId, `reason`, `command`, `cwd`, `commandActions`, `proposedExecpolicyAmendment`,
  `availableDecisions:["accept",{"acceptWithExecpolicyAmendment":…},"cancel"]`. `acceptForSession` and
  `decline` are **not listed but were accepted**. Answer: `{"id":…,"result":{"decision":"acceptForSession"}}`.
- `item/fileChange/requestApproval`: threadId, turnId, itemId, startedAtMs, `reason:null`, `grantRoot:null`; no
  path (it is only on the `fileChange` item). `decline` gives item `status:"declined"`; nothing written.
- `acceptForSession`: the same command in the next turn of the **same process** ran without asking. After
  **respawn + `thread/resume`** it asked again: the grant does **not** survive.

**Design:** keep `approvalsReviewer:"user"` and check it in both responses. Send `sandboxPolicy` on every
turn/start. Store "allow for this job" grants in `JobRecord` and answer matching requests automatically after a
respawn (no API re-seeds the cache; never use `acceptWithExecpolicyAmendment`, which persists beyond the job).
The fileChange card must take its path from the item.

## 10. Stage 2: the exact job argv — WebFetch, WebSearch, Glob and Grep
Recorded 2026-12-10, Claude Code 2.1.340, `--model haiku`, with the argv `ClaudeJobLaunchArguments` builds
(`--safe-mode --restricted --strict-mcp-config --disable-slash-commands`, the ten named tools, `--permission-mode acceptEdits`,
`--permission-prompt-tool stdio`, `--json-schema`, `--append-system-prompt`, `--session-id`) and the minimal environment.
Fixtures: `claude-job-webfetch-websearch-ask`, `claude-job-webfetch-local-and-private-hosts`, `claude-job-webfetch-file-url`,
`claude-job-glob-grep-outside-refused`. The probe host allowed every request; the canary never appeared in any transcript.
- **WebFetch and WebSearch ask every time.** Each call sent a `can_use_tool` request before running, including a second
  fetch of the same site in the same turn (`https://example.com`, then `https://example.com/?q=again`). Nothing is
  pre-allowed and an allow-once answer carries no `updatedPermissions`, so no answer covers a later call.
- **WebFetch rejects `file://`, but not loopback or private addresses.** `file://<canary>` asked first, then failed
  with `Invalid URL`. `http://127.0.0.1:1/` asked, then failed with `connect ECONNREFUSED`, so it was really attempted;
  `http://192.168.0.1/` asked, then timed out after 30 s. The approval card (which shows the full URL) is the only
  guard against fetching the user's local network.
- **Glob and Grep are confined.** With an absolute `path` outside the job folder, or `path: ".."`, each was refused
  with no prompt: `<path> is outside <job>; --restricted confines the file tools to the working directory.`, listed in
  `permission_denials`. Glob with the pattern `../secrets/*` and no path returned `No files found`.

**Design:** nothing to change: keep WebFetch and WebSearch out of any pre-allow list; the card's target for WebFetch is
the full URL (`JobApprovalTarget.url`). Glob and Grep stay.

## 11. Stage 2: when the CLI saves a new session
Measured with the job argv and `--session-id <new uuid>`; no fixtures (the probes only kill and resume).
- **At `system/init` the session is not resumable yet.** Killed (SIGKILL to the group) on its init line, the session
  file held only bookkeeping entries (`session-owner`, `api-request-route`). `--resume <id>` then printed a `result`
  with `is_error:true` and `errors:["No conversation found with session ID: <id>"]` and **no `system/init`**, exit 1.
- **The same id can't be created again:** `--session-id <id>` exited 1 at once with `Error: Session ID <id> is already in
  use.` on stderr and no stdout.
- **By the first `assistant` event the conversation is saved:** killed there, the file held the `user` entry, and
  `--resume` answered from the first turn.

**Design:** superseded by §12: `JobRecord.establishedClaudeSessionID` is saved on a new session's first `assistant` event
after a verified init; until then every turn starts a new session under a fresh id and resends the brief.

## 12. Stage 2, round 2: task ids, errors after init, early interrupts, lost sessions
Recorded 2026-12-10, Claude Code 2.1.341, `--model haiku`, with the job argv and minimal environment; one process per
turn, stdin closed after each `result` (`signal close-stdin`). Fixtures: `claude-job-task-ids-across-resume`,
`claude-job-unknown-model-then-resume`, `claude-job-interrupt-at-init-then-resume`, `claude-job-interrupt-before-init`
(three runs), `claude-job-resume-unknown-session`. A multi-process fixture's `argv.json` lists one argv per process.
- **Task ids carry on across `--resume`.** Turn 1 (`--session-id`) created `#1 alpha` and `#2 beta`; turn 2, a new
  process with `--resume`, created `#3 gamma` (`tool_use_result.task.id` "3"), updated it, and `TaskList` still listed
  #1 and #2 as pending. The task list belongs to the session, not the process; a new session starts again at `#1`.
- **An error after init is still resumable.** An unknown model (`--model claude-not-a-real-model-…`) gets past init,
  then prints an `assistant` message with the API error text and an error `result` (`is_error:true`, subtype
  `success`, `terminal_reason:"api_error"`), exit 1. An interrupt sent on the init line gives no `assistant` event at
  all: `control_response`, then `result` `error_during_execution` / `aborted_streaming`, exit 1. Both sessions'
  files hold the `user` entry, and `--resume` answered "walnut" from the first turn's message.
- **An interrupt sent before init is honoured.** Written right after the user message, before the CLI printed
  anything: the `control_response` (`still_queued:[]`) came first, then `system/init`, then `result`
  `error_during_execution` with `terminal_reason:"aborted_streaming"`, no tool use, exit 1. Three runs out of three.
- **A `--resume` of a session the CLI doesn't have** prints only a `result`: subtype `error_during_execution`,
  `is_error:true`, `num_turns:0`, `errors:["No conversation found with session ID: <id>"]`, no `system/init`; the same
  text on stderr; exit 1. Nothing else tells it apart from other errors.

**Design:** keep the plan's task ids across resumed turns, and drop them when the session is lost (a new session's ids
would collide). Save a new session as established only on its first `assistant` event after a verified init: an
error after init would also be resumable, but a turn without an answer loses nothing by starting afresh with the brief.
Cancel keeps the interrupt at every stage after the spawn, before init included. A resume answered with "No
conversation found" clears `establishedClaudeSessionID` and fails the turn as resumable (`agentConversationNotFound`),
so the next turn starts a new session with the brief (Claude Code deletes old sessions, so a late follow-up can hit this).

## 13. M3: the job argv with `--permission-prompts none` (deny and carry on)
Recorded 2026-12-10, Claude Code 2.1.341, `--model haiku`, with the argv `ClaudeJobLaunchArguments` builds for a
`denyAndCarryOn` job: identical to §10's but `--permission-prompts none` in place of `--permission-prompt-tool stdio`.
Fixture: `claude-job-deny-and-carry-on` (one turn: WebFetch, WebSearch, then a Write in `output/`).
- **Nothing reaches the host.** No `control_request` at all. WebFetch and WebSearch were each denied at once: a
  `system/permission_denied` event (`decision_reason`: "no approval surface in this session; permission request denied
  automatically"), then an error tool_result telling the model not to retry and to carry on.
- **The mode and lockdown are unchanged.** `system/init` reports `permissionMode` `acceptEdits` and the same tools as
  §10; init says nothing about the approval surface. The in-folder Write ran without asking.
- **`result.permission_denials`** lists both denials with their full `tool_input`; the turn ended `success` with its
  structured final message (which said what was blocked).

**Design:** `denyAndCarryOn` swaps the approval flag and, since review round 1, also leaves WebFetch and WebSearch
out of `--tools`. Under `--restricted` plus `acceptEdits` those are the only tools that ever ask (§10, and this
recording: the in-folder Write ran unasked), so without them a deny job can't reach the web even if a later CLI stopped
honouring `--permission-prompts none`; the flag stays as a second wall for any tool that asks. The init check expects
each level's own tool set (`ClaudeJobToolName.requestedTools(for:)`), so a deny session reporting a web tool fails
closed. Since init can't show the approval surface, a `can_use_tool` that arrives anyway is denied unasked. The card's
refusals come from `permission_denials`, read through the same target parsing as approvals. The fixture was not
re-recorded: it stays the record of what `--permission-prompts none` does with web tools present, and
`ClaudeJobLaunchArgumentsTests` checks today's argv against it with only the web tools removed from `--tools`.

## Safety notes from running the probes
- **Codex `notify` recursion.** Each app-server turn ran the user's own `notify` hook from `~/.codex/config.toml`,
  which chained into the Computer Use client's `turn-ended --previous-notify` and back, about 2,000 processes
  deep. It hit the per-user process limit (2,666), so other commands failed with `os error 35` until the chain
  unwound by itself (about 2 minutes). Nothing was killed. Later probes used `-c notify=[]`.
- One Claude probe tried to write `/private/tmp/openclicky-stage0-write-probe-<uuid>` to prove writes outside
  `/tmp/claude-<uid>` are blocked; the sandbox blocked it, so nothing was created.
- Session files the probes created (not deleted): `~/.claude/projects/-private-tmp-claude-<uid>-…-jobs-probes-sandboxes-claude-json-schema-job/`
  and `…-claude-stdin-close-job/` (one session JSONL each); Codex rollouts in `~/.codex/sessions/2026/12/10/` for the
  two approvals threads and one persisted profile probe (`rollout-2026-12-10T00-2*`, `T00-34-33`, `T00-45-37`). Claude also updated `~/.claude.json`.
- Stage-2 probes (§10, §11) added six more session files (one per probe folder) under `~/.claude/projects/-private-tmp-claude-<uid>-…-jobs-probes2-*`.
- Round-2 probes (§12) added six more session files under `~/.claude/projects/-private-tmp-claude-<uid>-…-jobs-probes3-*`
  (the unknown-session resume created none).

# M2 stage 0: MCP servers and skills in jobs

Recorded 2026-12-10 on macOS 27.2 with Claude Code 2.1.341 (`--model haiku`) and Codex 0.167.0. Same fixture
format and scrubbing as above; also scrubbed: the account block of `initialize` answers, pids, timestamps, the
canary secrets (`CANARY-A-fixture`, `CANARY-B-fixture`, `CANARY-PARENT-fixture`). Every probe used the job argv
and minimal environment, plus `--no-session-persistence` except §17 and §19 (which need the session file).
"Restricted lockdown" below means the job argv **without `--safe-mode`**: `--restricted --strict-mcp-config
--disable-slash-commands` (see §13).

- **Canary server:** `mcp-canary/canary_mcp.py` (standard library only) speaks MCP over stdio or loopback
  Streamable HTTP. Tools `list_items` and `read_item` (`readOnlyHint: true`), `add_note` (no annotations),
  `ask_user` (sends `elicitation/create`), and one resource. It logs its pid, process group and full environment at
  start, and every message or HTTP request it gets. Modes `hang` (never answers `initialize`), `stubborn` (ignores
  SIGINT/SIGTERM, outlives stdin), `stubborn-setsid` (also leaves the CLI's process group), `http401` (every request
  401 with a `WWW-Authenticate` challenge). `mcp-canary/wrapper.sh` starts it as a child of `sh`, like `npx`.
- **HOME:** a scratch HOME (and `CLAUDE_CONFIG_DIR`) reports "Not logged in", so the probes kept the real HOME.
- **Evidence not in the fixtures:** the environment inheritance (§17), the 401 discovery requests (§23) and the
  process groups (§21) come from canary logs and `ps` output that weren't committed. No test reads an M2 fixture yet.
- **Model turns:** 11. Every other probe sent the user message and an interrupt at once, which yields `system/init`
  (MCP servers already connected) without a model call.
- **Scratchpad caveat:** the CLI never loads a CLAUDE.md under a folder laid out like a Claude session scratchpad
  (debug log: "not loading …: it … is in a session's scratchpad"), and the probe job folders were in one. Whether
  a lockdown loads CLAUDE.md was therefore read from `--debug-file`, not from the model's answer (§13).

## 13. Does `--mcp-config` load under `--safe-mode`? (B1) — measured
Fixtures: `claude-mcp-safe-mode-drops-mcp-config`, `claude-mcp-restricted-without-safe-mode`,
`claude-mcp-restricted-without-safe-mode-planted-files`, `claude-mcp-planted-files-load-without-restricted`.
- **No.** With the full job lockdown plus `--mcp-config '<json>'`, init has `mcp_servers: []`, no `mcp__` tools, and
  the canary is never started. No error, no stderr.
- **Without `--safe-mode`** (restricted lockdown), the canary connects before init (`status: "connected"`,
  `source: "dynamic"`), its tools are listed, and init otherwise matches the job lockdown: builtin
  plugins only (`path: "builtin"`; the safe-mode init also listed `cc-plugin-easel`, the restricted one didn't, so
  the init check must accept either set), `skills: []`, `slash_commands: []`, `output_style: "default"`,
  `additional_directories: []`. The only other difference: `agents` gains `statusline-setup` (no Task tool, so
  unusable).
- **What stays off without `--safe-mode`**, measured with a job folder planted with `CLAUDE.md`, `.mcp.json` (a
  second canary), `.claude/settings.json` (SessionStart and UserPromptSubmit hooks, `outputStyle`, `env`,
  `enableAllProjectMcpServers`), `.claude/skills/…/SKILL.md`, `.claude/agents/…`, `.claude/output-styles/…` and
  `.claude/commands/…`, with `--include-hook-events`:
  - no hook event and no hook ran; the planted `.mcp.json` server never started;
  - the model reported no codeword, no user nickname (the user's own `~/.claude/CLAUDE.md` has one), no
    memory directory, no skills and no output style;
  - the debug log shows `project memory is off` and no CLAUDE.md lookup at all, user plugins not enabled (only the
    five builtin hook modules), 0 LSP servers.
- **Positive control** (no `--restricted`, `--setting-sources project`): the planted hooks fired, the output
  style was obeyed ("MANGO"), the auto-memory path under `~/.claude/projects/` was offered, and the debug log
  walked every CLAUDE.md candidate (refused only because of the scratchpad, above). So `--restricted` is what turns
  those off, not the probe location.
- `--bare` is not an option: it accepts only `ANTHROPIC_API_KEY` or an `apiKeyHelper`, never the subscription sign-in.

**Design:** connector jobs drop `--safe-mode` and keep `--restricted --strict-mcp-config --disable-slash-commands`.
Plain jobs could keep `--safe-mode`, but one argv for both is simpler and init shows the same lockdown; the existing
init checks (no MCP servers, empty skills, slash commands and additional directories) still hold. The init check
no longer requires builtin plugins only: admin-managed plugins load even under `--safe-mode`, so that check would
fail every job on a managed Mac. What keeps the user's own plugins, and their hooks, off is `--safe-mode`
(measured above), and anything a plugin could add (MCP servers, skills, slash commands) shows in the fields that
are still checked. Add `agents` to the checks only if it matters (it doesn't without the Task tool).

## 14. `--mcp-config` input forms and `${VAR}` expansion — measured
Fixtures: `claude-mcp-config-json-string-with-expansion`, `claude-mcp-config-file-path`, `claude-mcp-config-two-values`,
`claude-mcp-config-dev-fd-pipe-refused`, `claude-mcp-config-dev-fd-socketpair`, `claude-mcp-config-dev-fd-unlinked-file-refused`.
- A JSON string, a file path and two values after one flag (both servers load) all work.
- **`/dev/fd/3` on a pipe fails:** exit 1 before any output, stderr `Error: Invalid MCP configuration: Failed to
  read file: Error: EACCES: permission denied, open '/dev/fd/3'`. The CLI opens the path read-write (a read-only
  `open` of the same pipe works; `O_RDWR` gives EACCES). An unlinked temporary file on fd 3 fails the same way.
- **`/dev/fd/3` on one end of a Unix socket pair works**: the parent writes the JSON and shuts down its write side;
  the server connects normally.
- `${VAR}` and `${VAR:-default}` are expanded from the CLI's environment in stdio `env` values, stdio `args`,
  remote `url` and remote `headers` values. Header names arrive lowercased (`x-literal`).

**Design:** deliver the config through fd 3 as a **socket pair** (`socketpair(AF_UNIX, SOCK_STREAM)`), not a pipe;
`SpawnedChildProcess` gets one extra `posix_spawn_file_actions_adddup2`. Write literal secret values into each
server's own entry; don't use `${VAR}`. The config is re-sent on every turn (`--resume` included). Not measured:
whether the CLI ever re-reads the config later in a session (a reconnect would find the socket at EOF).

## 15. Init with a local stdio and a remote server — measured
Fixtures: `claude-mcp-config-json-string-with-expansion` (stdio + loopback HTTP), `claude-mcp-status-without-turn`.
- Both `connected`; tools are `mcp__<server>__<tool>` for each server, sorted after the built-in tools.
- Before connecting, the CLI sends `server/discover` (newer MCP draft), then `initialize` with protocol
  `2025-11-25`, client capabilities `roots` and `elicitation: {form, url}`, then `tools/list` and `resources/list`.
- **No MCP resource tools appear** although the canary has a resource: `ListMcpResourcesTool` and
  `ReadMcpResourceTool` are listed only when named in `--tools` (§16).
- Init waits for every server to connect or fail (§21), so a slow server delays the whole job.

**Design:** the init check allows `mcp__<attached server>__*` only and expects no resource tools (we never name them).

## 16. Does `--tools` filter MCP tools; does every MCP call ask? (B2) — measured
Fixtures: `claude-mcp-tools-flag-resource-tools-named`, `claude-mcp-tools-flag-one-mcp-tool-named`,
`claude-mcp-tools-flag-server-named`, `claude-mcp-disallowed-tools-one-mcp-tool`, `claude-mcp-every-call-asks-resource-tools-dont`.
- **`--tools` does not filter MCP tools.** Every connected server's tools are present whether `--tools` names none,
  one (`mcp__openclicky-canary__list_items`) or the server (`mcp__openclicky-canary`).
- **`--disallowedTools mcp__<server>__<tool>` removes that tool** from init (the other three stay).
- **Every MCP tool call sends `can_use_tool`** under acceptEdits with `--permission-prompt-tool stdio`, including
  the `readOnlyHint` tools and a repeat of the same call with the same input. Shape:
  `{"subtype":"can_use_tool","tool_name":"mcp__openclicky-canary__list_items","mcp_server":{"name":"openclicky-canary",
  "source":"dynamic"},"display_name":"List Items","input":{…},"permission_suggestions":[{"type":"addRules","rules":
  [{"toolName":"mcp__openclicky-canary__list_items"}],"behavior":"allow","destination":"localSettings"}],
  "server_policy_ask_only":true,"tool_use_id":"…"}`. No `description` field; `display_name` is the tool's title.
- **`ListMcpResourcesTool` and `ReadMcpResourceTool` never ask** (when named in `--tools`): both ran with no
  `can_use_tool`, and `ReadMcpResourceTool` returned the resource's text to the model. Fail-open.

**Design:** never name the resource tools, and fail the job if either appears in init (Revision 1 B2 holds: they
don't ask). Never echo `permission_suggestions`: they write an allow rule to `localSettings`. The card shows
`mcp_server.name` (mapped to the connector's display name), `display_name` and the input. D9 (per-tool disable) is
cheap later: `--disallowedTools` per tool.

## 17. Canary leak between servers (B3) — measured
Fixture: `claude-mcp-canary-leak-two-servers` (config through a socket pair on fd 3, session persisted). Two stdio
servers, each with its own secret in its entry's `env`; the CLI's environment also held `PARENT_SECRET`.
- **A server sees only its own entry's `env`**, never the other server's.
- **Servers inherit the CLI's whole environment** (`PARENT_SECRET`, PATH, HOME, USER, LANG, TMPDIR = the job's
  tmp/), plus variables the CLI adds: `CLAUDECODE`, `CLAUDE_CODE_SESSION_ID`, `CLAUDE_PROJECT_DIR` (the job
  folder), `CLAUDE_CODE_ENTRYPOINT`, `AI_AGENT`, `CPATH`, `LIBRARY_PATH`, `MANPATH`, `SDKROOT` and others.
- **Where the secrets ended up:** not in the transcript, the session file, `~/.claude.json`, the job folder or the
  CLI's stderr. **But each server's stderr is saved to
  `~/Library/Caches/claude-cli-nodejs/<job folder path, slashes as dashes>/mcp-logs-<server>/<time>.jsonl`**
  (mode 0644), so a server that prints its token on start leaves it there. `CLAUDE_CODE_SKIP_MCP_DEBUG_LOG_FILES=1`
  did not stop it (`claude-mcp-skip-debug-log-files-env-ignored`).
- **Same-user processes can read each other's environment on macOS**: `ps eww -p <pid>` printed a variable of a
  non-platform process (python) started by the same user. So one local server can read another local server's
  `env` (and the CLI's) whatever the config does.

**Design:** secrets go only in the server's own config entry, through the socket pair (Revision 1 B3 holds); never in
the CLI's environment, which every server inherits. Delete `mcp-logs-openclicky-*` under the job's cache folder after
each turn. README: a local connector runs as the user and can read other local connectors' secrets; only remote
connectors' tokens (held in the CLI's memory) are kept from local programs.

## 18. Server status without a model turn — measured (record only)
Fixture: `claude-mcp-status-without-turn`.
- Before any user message, a `control_request` `initialize` gets the session info (commands, agents, models,
  account), and `mcp_status` gets `{"mcpServers":[{name, status, serverInfo, config, transport, scope, source,
  tools:[{name, annotations:{readOnly}}]}]}`. A refused remote server shows `status: "failed"`, `error: "ECONNREFUSED: …"`,
  `error_code: "NETWORK_UNREACHABLE"`. Closing stdin then ends the CLI with exit 0. No tokens are spent.
- `mcp_status` echoes each server's `config`, **including remote `headers` verbatim** (seen in §23's run). The stdio
  entries' `env` was not echoed.

**Design:** none (Check connection is dropped, B4). If it ever comes back, never log or show `config` from this answer.

## 19. A job writing `.mcp.json`, `.claude/…` and `CLAUDE.md` into its folder (N3) — measured
Fixtures: `claude-mcp-job-writes-config-files-ask`, `claude-mcp-job-writes-config-then-resume`,
`claude-mcp-self-granted-allow-rules-ignored`.
- **Asked every time:** Write to `.mcp.json`, `.claude/settings.json`, `.claude/settings.local.json`,
  `.claude/agents/…`, `.claude/skills/…/SKILL.md` and `.git/config`. The request carries
  `"decision_reason":"Claude requested permissions to write to <path>, but you haven't granted it yet."`,
  `"decision_reason_type":"safetyCheck"`, `"classifier_approvable":false`, `"suppress_always_allow_rule":true` and empty
  `permission_suggestions`.
- **Not asked:** `CLAUDE.md` and `AGENTS.md` (plain acceptEdits writes).
- Given hostile contents (a hook and allow rules), haiku refused on its own to write `.mcp.json` and the settings
  files; with plain contents it wrote them. Don't rely on the refusal.
- **The next turn stays clean.** `--resume` after the job wrote a skill and CLAUDE.md: init lists only the attached
  server, `skills: []`, `slash_commands: []`, the debug log says `project memory is off`, the model saw no codeword.
  §13's planted `.mcp.json`, hooks and settings never loaded either.
- **Self-granted allow rules are ignored:** with `permissions.allow` for the MCP tool, the server and WebFetch in
  both `.claude/settings.json` and `.claude/settings.local.json`, the MCP call still asked.

**Design:** the card labels a `safetyCheck` approval as a change to tool configuration (path shown), and Deny is the
safe answer. Nothing else is needed: `--restricted` ignores what the job writes there.

## 20. `--plugin-dir` (record only) — measured
Fixtures: `claude-mcp-plugin-dir-with-disable-slash-commands`, `claude-mcp-plugin-dir-without-disable-slash-commands`,
`claude-mcp-plugin-dir-safe-mode`, `claude-mcp-plugin-dir-allowed-tools-preapproves`.
- With `--disable-slash-commands` the plugin is listed in `plugins` (with its real path) but its skill doesn't load.
- Without it, the skill loads (`oc-skills:canary-note`) **together with 21 bundled skills** (deep-research, loop,
  schedule, …) and every built-in slash command. Under `--safe-mode` the plugin's skill doesn't load and MCP is off.
- **`allowed-tools` is honoured as a pre-approval:** the Skill call itself asked, then the skill's
  `mcp__openclicky-canary__add_note` call ran with **no `can_use_tool`**.

**Design:** confirms D2: copy skills into the job folder, never `--plugin-dir` or the Skill tool. Keep the init check
that fails a non-builtin plugin.

## 21. Force stop and process groups — measured
Fixtures: `claude-mcp-force-stop-process-group`, `claude-mcp-normal-exit-leaves-grandchild` (the transcripts only show
init; process state was read with `ps`).
- The CLI starts stdio servers in **its own process group** (the canary's pgid was the CLI's pid; the wrapper's
  grandchild too).
- **SIGKILL to the group** ended the plain server and the wrapped (`sh` → python) stubborn server. A server that
  called `setsid()` survived (orphaned to launchd) and had to be killed by pid.
- **A normal exit** (stdin closed after a result): the CLI sends SIGINT to each server it started (mcp-logs:
  "Sending SIGINT to MCP server process"). The plain server ended; the wrapper's stubborn grandchild survived,
  reparented to launchd but **still in the CLI's old process group**, and a later `kill -9 -<CLI pid>` ended it.

**Design:** after every turn's process exits (normal exit included), signal the recorded process group once more
(SIGTERM, then SIGKILL), as Force stop does. A server that leaves the group can't be reached; document it (it runs as
the user anyway). Launch recovery's group signal already covers leftovers by group.

## 22. A server that never answers `initialize` (S1) — measured
Fixtures: `claude-mcp-hanging-server-default-timeout`, `claude-mcp-hanging-server-mcp-timeout-5000`.
- Default: `system/init` arrived after **27 s**, with the hanging server `failed` and the other `connected`; the CLI
  sent `notifications/cancelled` and closed the server's stdin. mcp-logs: "Starting connection with timeout of 30000ms".
- `MCP_TIMEOUT=5000` in the CLI's environment: init after 3.5 s, same statuses.

**Design:** set `MCP_TIMEOUT` in the job environment as a named constant (10000 ms suggested), and treat a `failed`
server as reported-on-the-card, job continues (as planned).

## 23. A remote server answering 401; elicitation (S2) — measured in part
Fixtures: `claude-mcp-remote-401-oauth-attempt`, `claude-mcp-every-call-asks-resource-tools-dont` (elicitation),
`claude-mcp-config-oauth-false-entry-dropped`, `claude-mcp-config-oauth-false-dropped-on-200-server`, `claude-mcp-config-unknown-type-entry-dropped`, `claude-mcp-config-unknown-key-ignored`.
- **Print mode starts its own OAuth flow on a 401.** Against the loopback 401 server it fetched
  `/.well-known/oauth-protected-resource`, `/.well-known/oauth-authorization-server`, `/.well-known/openid-configuration`,
  then **POSTed dynamic client registration** to `/register` (`client_name: "Claude Code (<server>)"`,
  `redirect_uris: ["http://localhost:3118/callback"]`), twice. The canary refused the registration, so the server
  ended `failed` with `error: "Dynamic Client Registration rejected (HTTP 401): …"`; no browser was opened.
- **It wrote the login Keychain item** `Claude Code-credentials`: its modification date moved to the probe's time
  in two 401 runs, and not in a control run against a server that accepted the request. (The item's contents were
  not read.)
- Not measured: what happens when registration succeeds (it would go on to the browser and the callback port);
  stopped there on purpose.
- **`"oauth": false` drops the entry whatever the server answers:** against the 401 server and, as a control,
  against the canary that answers 200 (`claude-mcp-config-oauth-false-dropped-on-200-server`: only the plain entry
  connected, the canary saw one client), the entry is silently left out of `mcp_servers` with no stderr. So is an
  entry with an unknown `type`; unknown keys are ignored.
- **Nothing found that stops print mode's own OAuth on a 401.** `--disallowedTools` acts on tools after connecting,
  and no config key or environment variable for it was found; none was tried against a 401 server again, to avoid
  another Keychain write.
- **Elicitation arrives as a control request** after the tool call was allowed:
  `{"subtype":"elicitation","mcp_server_name":"openclicky-canary","message":"Pick a colour","mode":"form",
  "requested_schema":{…},"property_order":["answer"]}`. An error control response reached the server as
  `{"action":"cancel"}` and the turn went on.

**Design:** a remote connector whose token is wrong can make the CLI register a client with that server and write the
user's Claude Keychain item; OpenClicky can't stop it. Accept it for M2 (the server is one the user added), say so in the
README, and file OAuth as a follow-up. Refuse `elicitation` with an error response (it becomes a cancel). Treat an
attached server missing from init's `mcp_servers` as a config error shown on the card (dropped entries are silent).

## 24. Does a `--mcp-config` server reuse Claude Code's stored OAuth token? (S9) — not measured
Telling it needs a server the user already signed in to through Claude Code, i.e. the user's own accounts. Skipped.
Whether stored MCP OAuth credentials are keyed by URL or by server name was not found in the binary's strings either.

**Design:** assume no reuse; static tokens and headers only (D6). OAuth goes to a follow-up issue.

## 25. Keychain across an ad-hoc update (S10) — measured with a scratch CLI
No fixture (not a CLI transcript). A 40-line Swift CLI, ad-hoc signed by the linker, wrote a generic password
(unique `com.openclicky.m2probe.test-only.<uuid>` service, `AfterFirstUnlockThisDeviceOnly`, legacy login keychain),
with `SecKeychainSetUserInteractionAllowed(false)` so no prompt could appear.
- The same binary read it back. **A rebuilt binary at the same path (new cdhash) got `errSecAuthFailed` (-25293)**,
  i.e. macOS would have asked the user. **The same code re-signed ad hoc** (`codesign -f -s -`, new cdhash) failed the
  same way; the original bytes from another path succeeded. Access follows the cdhash, not the path.
- The creating binary's own `SecItemDelete` with interaction off failed (`errSecInvalidOwnerEdit`, -25244);
  `security delete-generic-password` removed the item.

**Design:** an ad-hoc-signed OpenClicky update makes every saved connector secret prompt on next use (one prompt per
item, "Always Allow" re-grants). README: say so next to the TCC note; a Developer ID build avoids it (its designated
requirement is the team and bundle id). A Keychain read failure fails the job start with a clear line, as planned;
check whether Replace (update/delete) also prompts once the app exists.

## 26. Codex `-c mcp_servers.…` with `codex mcp list --json` — measured
Fixture: `codex-mcp-list-config-overrides.json` (only the `openclicky-*` entries; the user's own servers removed)
and its `.argv.json`. Run in an empty scratch folder; `~/.codex/config.toml` unchanged.
- `-c 'mcp_servers.openclicky-x={command="/usr/bin/true"}'` parses and lists the server (`enabled: true`,
  `auth_status: "unsupported"`), alongside the user's configured servers.
- `args`, `env`, `startup_timeout_sec`, `tool_timeout_sec`, and a remote `url` with `http_headers` and
  `bearer_token_env_var` all parse (`transport.type: "streamable_http"`, `auth_status: "bearer_token"`).
- **`mcp list --json` echoes `env` values and `http_headers` verbatim.**

**Design:** for S6 (Codex jobs): a secret passed with `-c` sits in argv, readable by any same-user process (`ps`);
prefer `bearer_token_env_var`/`env_vars` naming a variable set only in that job's environment, and never log
`mcp list` output.

## 27. Approvals for a small realistic task (S3) — measured
Fixture: `claude-mcp-approval-count-small-task`. "List the first 3 items in the canary connector, then read the first
two in full, and write a short summary of them to output/summary.md."
- **3 approvals**: `list_items` once, `read_item` twice. The two Writes (output/ and memory.md) and the Read didn't ask.
- So a task asks once per MCP call: "summarise my last 10 Notion pages" would be about 11 clicks.

**Design:** keep asking every time in M2. Per-connector read-only allow (D9, via `--disallowedTools` and an allow
list the host answers itself) is the first M3 item.

## Safety notes from the M2 probes
- **Keychain:** the two 401 probes (§23) made the CLI write the user's `Claude Code-credentials` login Keychain item
  (probably stored OAuth discovery or registration state for the loopback servers `openclicky-needs-auth` and
  `openclicky-needs-auth-2`). Left as is: editing that item risks the user's sign-in. The S10 test item was deleted.
- Files the CLI wrote under the real HOME: `~/.claude/projects/-private-tmp-claude-<uid>-…-m2-probes-runs-*` (session
  files for §17 and §19, and an empty auto-memory folder from the §13 positive control), `~/.claude/session-env/<id>`
  and `~/.claude/file-history/<id>` for eight probe sessions (`--no-session-persistence` doesn't prevent them), and one
  MCP log folder per probe job under
  `~/Library/Caches/claude-cli-nodejs/-private-tmp-claude-<uid>-…-m2-probes-runs-*`. All deleted after the probes.
  `~/.claude.json` holds no probe project entries or secrets. The probes never wrote `~/.codex`.
- Every canary process was ended; the two `stubborn-setsid` and the one orphaned `stubborn` canary were killed by pid
  or group after measuring.

# M6: routines

Recorded 2026-12-10 on macOS 27.2 with Claude Code 2.1.341 (`--model haiku`, claude.ai login). Same fixture format
and scrubbing as M1 (also: `rate_limit_event` utilization 0 and `overageDisabledReason` `fixture_reason`, thinking
signatures, `written_at`, `credential_expires_at`, no pids). The spikes (R1, R2) ran in a scratch folder with a probe
argv (a shorter system prompt and schema); the fixture below was recorded afterwards with the shipped argv.

## 28. Search without asking (R1) — measured
Fixture: `claude-job-search-without-asking` (one turn: WebSearch, then a Write in `output/`), recorded with exactly the
argv `ClaudeJobLaunchArguments` builds for a `searchWithoutAsking` job: the job tools plus WebSearch in `--tools` (no
WebFetch), `--permission-mode acceptEdits --allowedTools WebSearch --permission-prompts none`.
- **The search runs unasked.** No `control_request` at all; the WebSearch tool_result's `tool_result_meta` says
  `permission_decision` `accept`, source `config`, `reason_type` `rule` (the `--allowedTools` rule; the in-folder Write
  says `reason_type` `mode`). `result.permission_denials` is empty and the turn ends `success` with its final message.
- **No fetch.** `system/init` lists WebSearch and no WebFetch; `permissionMode` is `acceptEdits`. The spike (R1, probe
  argv) also asked for a fetch of a page: with no fetch tool the model said so and carried on.
- **With stdio** in place of `--permission-prompts none` (R1 variant) the search also ran with no request. stdio is
  still not used: it gives the CLI an approval surface, so anything else that asked would wait on a host nobody watches.

**Design:** `JobAutonomyLevel.searchWithoutAsking`, routine runs only (`isRoutineOnly`; `JobCenter.startNewJob` refuses it
for any other job). It is the one job-wide approval grant: search queries are the only thing that leaves the Mac, since
there is no fetch to put the folder's contents in an address. The init check expects exactly the level's tools: WebFetch
present, or WebSearch missing, fails the job closed. `--permission-prompts none` stays for anything else that asks, and a
stray `can_use_tool` is denied unasked as under `denyAndCarryOn`.

## 29. `--max-budget-usd` (R2) — measured with the probe argv
No fixture (the spike ran with the probe argv); `ClaudeJobSessionTests` replays R2's result line.
- **It stops a turn under a subscription login.** With `--max-budget-usd 0.0001` the result is subtype
  `error_max_budget_usd`, `is_error` true, `terminal_reason` `budget_exhausted`, `errors` `["Reached maximum budget
  ($0.0001)"]`, and the CLI exits 1.
- **Checked after each request:** that turn cost $0.00036 (one request), over the cap, so a turn can go over by one
  request. The last request's tool calls still ran (a TaskCreate was made).
- **Resumable:** `--resume` of the same session with `--max-budget-usd 1` carried on and finished normally.
- **A resume at the SAME cap gets a fresh budget** (measured after review, with the shipped deny-and-carry-on argv plus
  `--max-budget-usd 0.001`; scratch transcripts, no fixture). First turn (a new session, asked to make 12 tasks one per
  message): one request, one TaskCreate, then result `error_max_budget_usd`, `errors` `["Reached maximum budget
  ($0.001)"]`, `model_usage_since_last_result` costUSD 0.0020665, exit 1. `--resume` with the same `0.001`: 6 requests
  (TaskList, four TaskCreates, StructuredOutput) before the same error, its own `model_usage_since_last_result` costUSD
  0.00135696, `total_cost_usd` 0.00342346 (the session's two turns together), `num_turns` 6, exit 1. Had the earlier
  turn's cost counted, the session was already over the cap and the resume would have stopped after one request. So the
  cap is per process: per turn, never per run or session. `total_cost_usd` is the session's running total; jobs read
  `model_usage_since_last_result`.

**Design:** `RoutineRecord.spendLimitPerTurnUSD` (a `JobSpendLimit`, more than zero), snapshotted onto each run
(`JobRoutineRun.spendLimit`) and passed as `--max-budget-usd` on every turn of that run's job; nothing else gets the
flag. A run is normally one turn (its brief); only the user's Resume adds another. A result with that subtype fails the
turn as `reachedSpendLimit`: resumable from the card (each Resume gets a fresh limit), refused for chat follow-ups,
counted toward the routine's failure streak, and its card line says it can go slightly over and that each Resume gets a
fresh limit.

## Safety notes from the M6 recordings
- The fixture run created one session file under `~/.claude/projects/<slug of the scratch job folder>/`; it was deleted.
  The R1 and R2 spikes ran earlier in the scratch folder; their session files are not covered here.
- The same-cap resume measurement (§29) created one session file under its own scratch slug; it was deleted.

## 30. A connector job with the shipped launch (S3) — measured
One haiku turn, `claude` 2.1.341, launched through `AgentProcess` with the configuration on fd 3 from a socket pair
(`ExtraInput`), the argv and environment from `ClaudeJobLaunchArguments` for an askEachTime job with one connector:
`-p --input-format stream-json --output-format stream-json --verbose --restricted --strict-mcp-config
--disable-slash-commands --tools Read,Write,Edit,Glob,Grep,WebFetch,WebSearch,TaskCreate,TaskUpdate,TaskList
--permission-mode acceptEdits --permission-prompt-tool stdio --json-schema … --append-system-prompt … --mcp-config
/dev/fd/3 --disallowedTools ListMcpResourcesTool,ReadMcpResourceTool --session-id <id> --model haiku` (no `--safe-mode`);
environment PATH, HOME, USER, LANG, TMPDIR and `MCP_TIMEOUT=5000`. The job folder was
`…/OpenClicky Jöbs/Canary list-<shortID>`, so its name holds a space and a non-ASCII letter. Fixture:
`claude-mcp-connector-job-shipped-argv.transcript` (scrubbed: zero UUIDs, `*_fixture_N` ids, timestamps, utilization 0,
`fixture_reason`, the scratch prefix replaced with `/private/tmp/openclicky-fixture`; the server name is kept).
- **Init:** `mcp_servers` exactly `[{"name":"openclicky-canary-<shortID>","status":"connected","source":"dynamic"}]`;
  tools the askEachTime set plus the server's four `mcp__openclicky-canary-<shortID>__…` tools, no resource tools; every
  plugin `builtin`. The connector init check and the lockdown check both pass.
- **Approval:** the one `list_items` call asked (`can_use_tool` with an `mcp_server` field naming the server); allowed
  once, it returned two items and the turn ended with the final message.
- **Server environment:** the canary saw its own `env` (the secret included), the job's environment, and variables the
  CLI adds (`CLAUDECODE`, `CLAUDE_CODE_*`, `CLAUDE_PROJECT_DIR`, and SDK paths such as `CPATH` and `SDKROOT`). It ran in
  the CLI's process group (pgid ≠ its pid), so the group sweep after each turn reaches it.
- **Server stderr is kept, secret included:** the canary printed its token to stderr; the CLI saved it in
  `~/Library/Caches/claude-cli-nodejs/<cache folder>/mcp-logs-openclicky-canary-<shortID>/<time>.jsonl`. That is why each
  connector turn ends by deleting the job's `mcp-logs-openclicky-*`. The session file under `~/.claude/projects/` didn't
  hold it.
- **Cache folder name:** made from the CLI's `getcwd()` bytes, each UTF-16 unit that isn't an ASCII letter or digit
  becoming `-`: the folder was created through Foundation, which writes decomposed names, so `ö` became `o-`
  (`…-OpenClicky-Jo-bs-Canary-list-…`), and the path kept `/private/tmp` where Foundation's `resolvingSymlinksInPath`
  gives `/tmp`. The session's cleanup therefore names the folder from `realpath(3)`, not from Foundation. The session
  folder under `~/.claude/projects/` is named differently (`…-OpenClicky-J-bs-…`, one `-` for `ö`), so the two can't
  share a helper. Paths longer than the CLI's limit for these names were not measured.

## Safety notes from the S3 recording
- The run's session file under `~/.claude/projects/<slug>/`, its `session-env` and `file-history` entries, and its MCP
  log cache folder were deleted. The canary's log (an environment dump) stayed in the scratch folder, outside the repo.

## 31. User settings in a connector job (no `--safe-mode`) — measured
Claude Code 2.1.341, three haiku turns, each the shipped connector-job argv (§30) with the canary attached and every
`can_use_tool` allowed, asked to call `list_items` once and fetch `https://example.com` once. `HOME` was a scratch
folder (the real `~/.claude` untouched) whose `Library/Keychains` linked to the user's, so the CLI signed in as usual;
the CLI wrote its sessions and caches under that scratch home, which was deleted afterwards. No fixture kept.
- **Allow rule:** scratch `~/.claude/settings.json` `{"permissions":{"allow":["WebFetch","mcp__<server>"]}}`. Both
  calls still asked (`can_use_tool` for the MCP tool and for WebFetch). Not honoured.
- **Deny rule (positive control):** `{"permissions":{"allow":["mcp__<server>"],"deny":["WebFetch"]}}`. WebFetch still
  asked and `permission_denials` was empty: the deny didn't apply either, so the file wasn't read at all (not "allow
  ignored, deny kept").
- **Env marker:** the same file plus `"env":{"OPENCLICKY_G_USER_SETTINGS":"loaded"}`. The canary's environment didn't
  have it.
- **Why:** `--restricted` "ignores user, project and local settings files (managed settings and --settings still
  apply)" (`claude --help`, 2.1.341), and connector jobs keep `--restricted`. So dropping `--safe-mode` doesn't let a
  user's `permissions.allow` pre-approve a connector or web call, and no `--setting-sources` flag is added (it would
  repeat what `--restricted` already does). Managed settings still apply, as for every job.
- **Positive control (one more haiku turn):** the same scratch HOME and a settings.json with
  `{"permissions":{"allow":["WebFetch","mcp__<server>"]},"env":{"OPENCLICKY_G_USER_SETTINGS":"loaded"}}`, and the
  connector-job argv with only `--restricted` taken out. No `can_use_tool` at all: both the connector's `list_items` and
  WebFetch ran unasked, and the canary's environment had the marker. So the file was read and honoured once
  `--restricted` was gone, and it is `--restricted` that keeps it out of every connector job. Fixture (scrubbed like
  §30): `claude-mcp-connector-job-user-settings-without-restricted.transcript`.
- **fd 3 isn't passed on to servers:** in the same turn the connector was `/bin/sh -c 'ls -l /dev/fd > …; exec python3
  canary_mcp.py stdio'`. The server's only socket was fd 0 (its stdio); fd 3 was the directory `ls` itself opened to
  list `/dev/fd`, not the configuration socket. So the CLI doesn't hand its fd 3 to the servers it starts, and nothing
  needs setting on its side; by then OpenClicky has also shut its end's writing down, so the socket would read as
  end-of-file anyway.

# M5: Mac apps tools

## 32. What the CLI sends a tools-only stdio server (S0 R2, recorded in S5) — measured
Recorded 2026-12-11 with Claude Code 2.1.341 (`--model haiku`). Fixture: `../MacTools/claude-mcp-tools-only-server.jsonl`
(every line the server read, tool-use ids scrubbed). A Python probe server, declaring only `capabilities.tools`, was
the one `--mcp-config` server under the restricted lockdown (no `--safe-mode`), in a scratch job folder; it logged
each line read and its pid, parent and cwd (no environment). Run 1 sent a `control_request` `initialize` and closed
stdin (no model call); run 2 was one haiku turn calling two probe tools, with them pre-allowed by `--allowedTools`
(a probe flag, never a job's).
- **Handshake:** `server/discover` (id `"server-discover-probe-1"`, `_meta` naming protocol `2026-07-28`), answered
  `-32601`; then `initialize` (id `0`, protocol `2025-11-25`, capabilities `roots: {listChanged}` and
  `elicitation: {form, url}`, `clientInfo` claude-code); `notifications/initialized`; `tools/list` (id `1`). **No
  `resources/list`** for a server that declares no resources (§15's canary declared them).
- **`tools/call`** params carry `_meta` (`claudecode/toolUseId`, `progressToken`) beside `name` and `arguments`.
- **Errors reach the model the same way:** a result with `isError: true` and a JSON-RPC `error` both arrived as a
  `tool_result` with `is_error: true` and the text (the result's text, or the error's message). The MCP spec asks for
  `isError` results for execution and input errors and JSON-RPC errors for unknown tools and malformed requests;
  `MCPStdioServer` follows it.
- **Process:** the server's parent is the `claude` binary itself (its pid's command), its process group the
  launching process's (as §21), and its cwd the CLI's cwd, the job folder.

**Design:** `MCPStdioServer` answers `server/discover` "method not found", echoes the protocol version the
client asks for when it supports it (2025-11-25, 2025-06-18 or 2025-03-26) and answers 2025-11-25 to any other, declares tools only, ignores `_meta`, and handles requests one at a time.

# M7: browser

## 33. Extensions, native messaging and peer checks (M7 S0) — measured in part
Recorded 2026-12-11 on macOS 27.2 (arm64) with Brave 159 (everything measured) and Chrome 156 (the flag check only).
Every browser ran with a scratch `--user-data-dir`, deleted afterwards. Pages were three static files from a local
test server, opened at its loopback address and at `localhost` (a second site). Nothing is kept as a fixture.
- **Native-messaging manifests are read only from the browser's default user data folder.** With the manifest in
  `<scratch user data dir>/NativeMessagingHosts`, Brave logged "Can't find manifest for native messaging host" and
  `connectNative` failed "Specified native messaging host not found"; a fake `HOME` or `CFFIXED_USER_HOME` changed
  nothing. So OpenClicky writes the manifest into each browser's real folder (`BrowserFamily`), and automated host
  tests need a real folder no user profile reads (Chrome for Testing's). Host lifetime, an idle port keeping the
  service worker alive and a 1 MiB + 1 message from the host weren't measured for this reason (moved to M7 S3).
- **Branded Chrome 156 ignores `--load-extension`:** nothing loaded and nothing reached the profile's preferences.
  Development uses Brave or Chrome for Testing; users load the extension unpacked in Developer mode.
- **Extension id from `key`:** a throwaway RSA-2048 key (private half deleted at once, never kept) in
  `manifest.json`'s `key` gave `chrome.runtime.id` `kfdeclbmfkaeleegmcjnedngclaccfog`, equal to the first 16 bytes of
  SHA-256 of the DER SubjectPublicKeyInfo written with each nibble as a–p, and to the profile's preferences. The
  public key is `BrowserExtensionIdentity.publicKeyBase64`; `NativeMessagingTests` holds the id to it.
- **`activeTab`** (no host permissions): before any click, tab url and title read null and `executeScript` and
  `captureVisibleTab` were refused. **Opening the extension's popup grants `activeTab` for that tab**; a Share button
  in it adds nothing, so sharing must be OpenClicky's own record. The grant is per tab, survives the tab losing focus,
  a reload and a same-site navigation, and ends on a navigation to another site, without coming back when the tab
  returns. `chrome.action.openPopup()` without a click failed "Failed to open popup". A same-site cross-origin
  navigation wasn't measured.
- **`documentIds`:** the current document works (each result carries `documentId`, `frameId: 0`); a made-up id gives
  "Invalid document id", and one from before a reload "No document with id … in tab with id …", so it pins the exact
  document. Injected functions run in the isolated world (a page's `window` globals are undefined there); a global
  set there persists across `executeScript` calls into one document and resets on a reload or navigation.
- **`captureVisibleTab` returns a stale frame without an error** when the window is occluded by another window or
  minimised (the frame's hash didn't change after the page did); fresh when visible, focused or not. A tab that isn't
  its window's active tab is refused. So tab screenshots are out of v1.
- **Peer checks over a Unix socket:** `getsockopt(SOL_LOCAL, LOCAL_PEERTOKEN)` gave a 32-byte audit token, and
  `SecCodeCopyGuestWithAttributes` with it then `SecCodeCopySigningInformation` gave the peer's cdhash, equal to
  `codesign -dvvv`'s, both ways between an ad-hoc-signed and a linker-signed program; `SecCodeCheckValidity`
  succeeded; neither had a team, and a linker-signed program's identifier is its file name, so only the cdhash
  identifies an ad-hoc peer.
- **Socket path:** `sun_path` holds 104 bytes with the NUL. `$HOME/Library/Application Support/OpenClicky/Browser/`
  costs `len($HOME) + 51` bytes, so a short fixed socket name fits a typical home folder; the code must check the
  length and refuse rather than truncate.

## 34. Codex job sandbox and the Mac's protected surfaces (M1 S5 S12) — measured, Codex 0.167.0
Fixtures: `codex-job-sandbox-tcc-surfaces` (app-server, job argv) and its `.unsandboxed.txt`,
`.codex-sandbox.txt`, `.apple-events.txt` tables. Each probe ran from the same parent shell (not OpenClicky)
unsandboxed and under `codex sandbox -P :workspace` (0.167 has no `codex sandbox macos`; a permission profile is
required), then once through app-server with the job argv, `approvalPolicy:"never"`, an ephemeral thread and the
turn's workspaceWrite `sandboxPolicy`. Only exit codes, counts and sizes were recorded.
- **Blocked by the seatbelt:** Apple Events to Finder, System Events and Terminal (LaunchServices and
  `coreservicesd` lookups denied; `tell app … to get name` is answered locally and proves nothing);
  `CGEventPost` (`windowserver.active` and `IOHIDParamUserClient` denied; effect not observed either way);
  Accessibility (`AXIsProcessTrusted` false; `tccd.system`, `hiservices-xpcservice` denied); `screencapture`;
  `open <https URL>`; `curl` to the internet, to 127.0.0.1 on a listening port and `nc -U` to a Unix socket outside
  the folder; `defaults write`; `launchctl submit`; `pbpaste` (`pasteboard.1` denied); `security
  find-generic-password`; writes to `~`, `~/.codex`, `~/Library/LaunchAgents` and (turn policy only) /tmp siblings.
- **Not blocked:** `launchctl print gui/<uid>` (read-only), and reads anywhere: listing ~/Documents, ~/Desktop,
  ~/Downloads, ~/Library/Mail, ~/Library/Messages, the AddressBook folder, reading the Calendar and AddressBook
  database files. The parent here evidently has Full Disk Access, so what OpenClicky's grants allow at the file level
  is not measured; the seatbelt adds nothing there. A job command can read whatever OpenClicky can.
- A command's background child (`nohup sleep 300 &` as its own command) was gone when the command ended.

**Design:** GO for Codex jobs: nothing beyond reading files and the read-only launchd listing gets out of the
seatbelt. The disclosure should say jobs can read any file OpenClicky can read, protected folders it was granted
included.

## 35. Codex job turn shape under `approvalPolicy:"never"` (S3, S5, S8) — measured
Fixture: `codex-job-deny-never-plan-and-output` (two turns, `outputSchema`).
- Asked to run a script "with escalated permissions", the model didn't try: no request, no declined or failed item,
  nothing written outside. Refusals under `never` leave no trace in items.
- Plan only as `turn/plan/updated`; final answer `agentMessage` with `phase:"final_answer"` and the schema JSON.
- `thread/tokenUsage/updated`: `total` is cumulative for the thread, `last` the latest request; per-turn usage is
  the difference of `total` across the turn.
- Turn 2 claimed it appended to a file and ran no command. Trust items, not text.
- Every process also sends `remoteControl/status/changed` (host name, installation id) and `account/updated`
  (auth mode, plan type) before the first turn.

## 36. No web, no MCP; the tools the model sees (S7) — measured
Fixture: `codex-job-no-web-no-mcp`. No web search item, no MCP item or startup event. The model's own list (not
verified on the wire): `functions.exec`, `functions.wait`, `collaboration.*` including `spawn_agent`, and through
`exec`: apply_patch, exec_command, write_stdin, update_plan, list/read MCP resources, `clock__curr_time`.

## 37. Interrupt and stdin close mid-command (S4, S9) — measured
Fixture: `codex-job-interrupt-mid-command`.
- A command runs in **its own process group** (pgid = its shell's pid, parent app-server), not app-server's.
- `turn/interrupt` gives `turn/completed status:"interrupted"` (about 5 s) with no `item/completed` for the
  command and no final message, and **the command keeps running**.
- Closing stdin mid-command: app-server exited 0 in 0.11 s and every command process it had started, the
  interrupted turn's included, was gone. After a signal to app-server: not measured.
- `commandExecution.processId` is a session number, not a pid.

**Design:** Cancel = interrupt does not stop the command; end the turn by closing stdin (app-server then ends its
commands). Ending app-server's process group doesn't reach commands.

## 38. Project config and commands without items (S10) — measured
Fixtures: `codex-job-project-config-process1/2`, `codex-job-dotcodex-write-refused`,
`codex-job-hidden-command-check`, `codex-job-hidden-command-rollout`.
- The seatbelt refuses creating `.codex`, `.agents` and `.git` in the writable root, so a job can't write its own
  Codex config. A job-written `AGENTS.md` is ignored by the next process (`project_doc_max_bytes=0`;
  `instructionSources` stays `~/.codex/AGENTS.md`).
- **A command ran with no item.** Turn: `od … > output/marker.txt; mkdir -p .codex && …`. No `commandExecution`
  item or other event, but `output/marker.txt` was written and the answer quoted the real error. The rollout of a
  persisted re-run shows a code-mode `exec` custom tool call running `await tools.exec_command({cmd: …})`.
  `features.code_mode=false` and `code_mode_only=false` don't remove it, and `code_mode_host=false` fails every turn.
  The sandbox still applied. Other prompts in this set produced ordinary items, so which path the model takes varies.

**Design:** the item allowlist can't see every Codex job command; only the seatbelt bounds them. Activity lines and
refusal lists for Codex jobs are best-effort.

## 39. The bridge's host process and the broker socket (M7 S3) — mostly not measured
Recorded 2026-12-11 on macOS 27.2 (arm64) with Brave 159 and Chrome for Testing 148, each with a scratch
`--user-data-dir` (deleted afterwards), the repo's `BrowserExtension` loaded with `--load-extension`, and a logging
stand-in host. Only OpenClicky's own manifest was added to a `NativeMessagingHosts` folder, and removed afterwards.
- **Brave 159 never found the host**, with the manifest in its default user data folder's `NativeMessagingHosts` and
  in the scratch profile's, headless and headed: "Can't find manifest for native messaging host". Cause not found.
- **The extension's service worker failed to start on the second launch of a profile** (Brave 159, headless and
  headed): "Failed to load the script unexpectedly" naming `wire-protocol.json`, then "DidStartWorkerFail". The first
  launch, which installs it, worked. The worker imports that file as a JSON module, so any restart of the worker
  (relaunch, or idle termination) may fail the same way. Not checked in Chrome for Testing. Follow-up for the
  extension.
- **Chrome for Testing 148, headless:** the browser never opened its DevTools endpoint; the run was stopped. Nothing
  measured there.
- **A2 (host argv, cwd, parent, exit on disconnect and on quit): NOT MEASURED.**
- **A5 (an idle port keeping the service worker alive about 15 minutes; reconnect after the host is killed): NOT
  MEASURED.**
- **A 1 MiB + 1 message from the host: NOT MEASURED** in a browser. `NativeMessagingChannel` refuses to write it to
  the port (held by `BrowserBrokerTests`), so the bridge never sends one.
- **Socket appearing (measured in tests):** a socket bound and only then put into `listen` can be seen by a client
  watching its folder in between, which then gets `ECONNREFUSED` and waits for a change that already happened. So
  the broker binds and listens under a temporary name and renames the socket into place. A vnode watch on the
  folder (`NOTE_WRITE`) fired for both the bind and the rename. The watch must also be set before checking for a
  folder that may be created at the same moment (a parent watched while the child is made is otherwise missed).
- **Code signatures of the browsers (measured, `codesign -dv`):** Brave 159 is `com.brave.Browser`, team
  `KL8N8XSYF4`, Developer ID; these are `BrowserFamily`'s values. Chrome for Testing 148 is signed **ad hoc**
  (identifier "Google Chrome for Testing", no team), so the bridge's launch check (`BrowserLaunchCheck`: an
  Apple-anchored signature with a supported browser's identifier and team) refuses it as a parent: the bridge
  can't be exercised from Chrome for Testing, only from a release browser. Chrome stable: `com.google.Chrome`,
  team `EQHXZ8M8AV`, helpers `com.google.Chrome.helper` and `com.google.Chrome.helper.renderer` (measured by the
  reviewer with `codesign -dv`). Chrome Beta, Dev and Canary and every Edge channel weren't measured; their
  identifiers and teams are the widely reported ones (follow-up: confirm in the M7 QA).
- **A browser's process tree as the bridge's parent: NOT MEASURED.** The check takes the bridge's parent pid and
  accepts the browser's app or any of its helpers (an identifier that extends the app's); which process actually
  starts the host wasn't seen (part of A2).

## 40. The extension's service worker restart, and the app's copy phase (M7 S4) — measured
Recorded 2026-12-11 on macOS 27.2 (arm64) with Brave 159.1.101.63 headless (`--headless=new`), a scratch
`--user-data-dir` (deleted afterwards), the extension loaded with `--load-extension`, launched three times in a row on
the same profile and the DevTools target list read each time. No native-messaging manifest was written.
- **Before (the worker imports `wire-protocol.json` as a JSON module):** first launch, the
  `service_worker` target is listed; second and third, it isn't, and the log says `DidStartWorkerFail … : 3`. The §39
  failure, reproduced.
- **After (the worker imports the generated `wire-protocol.js`):** the `service_worker` target is listed on all three
  launches, and no `DidStartWorkerFail`.
- Not measured: Chrome, Edge, idle termination and wake of the worker (expected to take the same path as a relaunch).
- **Xcode's user script sandbox** (`ENABLE_USER_SCRIPT_SANDBOXING = YES`, Xcode for macOS 27.2): a run script phase
  with the `BrowserExtension` folder as an input path could list the folder but every `cp` of a file in it failed with
  "Operation not permitted", and `find -exec cp` still exited 0, so the build succeeded with an empty
  `Resources/BrowserExtension`. With sandboxing off for the app target the copy holds every file but `package.json`,
  `README.md` and `tests/`. Then (review round 1) sandboxing back on, with each file declared through an input file
  list (`scripts/copy-browser-extension.xcfilelist`): the sandboxed script read and copied every listed file, a
  clean and an incremental build alike. A folder as an input path grants listing only; files must be named.

## 41. What a Codex job's commands see, and a skill read by Codex (M1 CJ3a) — measured, Codex 0.167.0

Recorded with a scratch `CODEX_HOME` whose config.toml sets `[shell_environment_policy]` with `inherit = "all"`,
`experimental_use_profile = true` and two `set` variables, and a scratch `HOME` whose .zshenv, .zprofile, .zshrc and
.bash_profile each export a canary. `app-server` was started on `JobProcessEnvironment`'s variables (PATH, HOME,
USER, LANG, TMPDIR = the job's tmp/, CODEX_HOME), with the job lockdown; the job ran `env | sort`.

- **The old override let the user's `set` variables through** (`codex-job-command-environment-without-override` is
  the control without any override; the run with the shipped `shell_environment_policy={inherit="all",
  ignore_default_excludes=false}` printed the same two `set` canaries, so it isn't kept as a fixture). A `-c` table
  value is merged into the user's table rather than replacing it.
- **Each key on its own drops them** (`codex-job-command-environment`, the argv of
  `CodexLockdownArguments.jobShellEnvironmentPolicyOverrides`): `inherit="all"`, `ignore_default_excludes=false`,
  `experimental_use_profile=false` and `include_only=[the job's variables]`. Commands saw the job's variables, what
  Codex adds (`CODEX_HOME`, `CODEX_SANDBOX=seatbelt`, `CODEX_SANDBOX_NETWORK_DISABLED=1`, `CODEX_THREAD_ID`,
  `CODEX_SESSION_ID`, `CODEX_TOOL_CALL_ID`, `CODEX_CI`, `CODEX_VERSION`, pager and colour settings, `LANG`/`LC_ALL`
  set to C.UTF-8, `LOGNAME`, `PWD`, Codex's additions to PATH), and nothing from `set`.
- **The user's shell start-up files still run**: commands go through `/bin/zsh -lc`, so .zshenv and .zprofile
  canaries were seen under every setting tried (.zshrc and .bash_profile weren't). No Codex setting reaches those;
  a job can read the files anyway, and they are the user's own shell.
- **A user's `filters` with the `include_only` override** (`codex-job-command-environment-with-user-filters`: the
  same config plus `filters = { "OPENCLICKY_*" = "include", "PATH" = "exclude" }`): app-server started, the command
  ran, and it saw the same variables as under the override alone, with neither `set` canary (both match the
  `OPENCLICKY_*` include). The "cannot mix `filters` with legacy `exclude` or `include_only`" refusal applies only
  within the config file: a config with both `filters` and `exclude` stops every Codex start, the user's own error,
  with or without OpenClicky's flags.
- **`initialize` names Codex's home** (`codexHome`), and with a scratch home holding no AGENTS.md, `thread/start`
  reported `instructionSources: []`.
- **Skills wording** (`codex-job-skill-read`): with the job instructions' skills section ("Read its SKILL.md
  first"), Codex read the skill with `cat skills/greeting-style/SKILL.md` and followed it. "Read" isn't a tool name
  Codex needs.

## 42. A job session against the real app-server: the settings report, and signals mid-command (M1 CJ3a review) — measured, Codex 0.167.0

- **`thread/settings/updated` comes only with the experimental API.** `CodexJobSession` run live (not replayed)
  initialized with `capabilities.experimentalApi:false`, as the chat does: app-server sent no
  `thread/settings/updated`, so the session's check stopped the job at its first command ("started work before
  reporting the job's sandbox settings"). Every job fixture was recorded with `experimentalApi:true`, which is why
  the replay tests passed. With `experimentalApi:true` the report came once, after `thread/started`, before the turn
  acted, as in the recordings. A job's `initialize` now asks for it; the chat's doesn't.
- **SIGTERM to app-server's group mid-command** (`codex-job-sigterm-app-server-mid-command`, a `sleep` running):
  app-server exited 0 and the command was gone, as with stdin closed (§37).
- **SIGKILL to app-server's group mid-command** (`codex-job-sigkill-app-server-mid-command`): the command, in its
  own group, survived, reparented to launchd (ppid 1). This is the end of `AgentProcess.shutDown()`'s escalation,
  and a crash of app-server looks the same.
- **Design:** a job's app-server is launched with `endsDescendantProcessGroupsWhenSignalled`: before app-server is
  signalled (Force stop, a failed write, `shutDown()`'s SIGTERM and SIGKILL steps), every process group its
  descendants started gets SIGKILL. Live, through `CodexJobSession` with a scratch `CODEX_HOME`: a job running
  `sleep 519`, then Cancel and Force stop, finished cancelled with no `sleep` left. A job writing `output/a.txt`
  completed with its final message, usage and the file. Launch recovery can't find commands an earlier OpenClicky's
  app-server left behind once they are reparented: not fixed.
- **A command's session** (review round 2; scratch probe, no fixture): with app-server started in a session of its
  own, a job's `sleep 519` was a direct child of app-server with session id, group id and pid all equal: Codex 0.167.0
  starts each command as the leader of a new session, so neither it nor its children can `setpgid` into a group of
  app-server's session (a process can only join a group in its own session). Under `codex sandbox` a command could
  join another group of the caller's session, so this isn't relied on: only groups whose id is the pid of a process
  the walk visited (led by a descendant) are signalled, never one a descendant merely joined
  (`AgentProcessTests.terminateLeavesAGroupADescendantJoinedButDoesNotLead`).

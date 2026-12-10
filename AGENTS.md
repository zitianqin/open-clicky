# OpenClicky - Agent Instructions

<!-- This is the single source of truth for all AI coding agents. CLAUDE.md is a symlink to this file. -->
<!-- AGENTS.md spec: https://github.com/agentsmd/agents.md — supported by Claude Code, Cursor, Copilot, Gemini CLI, and others. -->

## Overview

macOS menu bar companion app. Lives entirely in the macOS status bar (no dock icon, no main window). Clicking the menu bar icon opens a custom floating panel with companion voice controls. Push-to-talk (ctrl+option by default, recordable in Settings › Shortcut) records the user's voice, transcribes it on-device with Apple's Speech framework, and sends the transcript plus a screenshot of every screen to the user's own local agent CLI (Claude Code or Codex, the user's pick). The answer streams back, is spoken sentence by sentence with the Mac's built-in speech synthesizer, and a blue cursor overlay can fly to and point at UI elements the agent references on any connected monitor.

There is no server, telemetry or API key. The app makes no network requests itself; the agent CLI does its own networking under the user's account.

## Architecture

- **App Type**: Menu bar-only (`LSUIElement=true`), no dock icon or main window. Not sandboxed (hardened runtime only), so it can launch the agent CLI.
- **Framework**: SwiftUI (macOS native) with AppKit bridging for menu bar panel and cursor overlay
- **Pattern**: MVVM with `@StateObject` / `@Published` state management
- **Agent**: the user's Claude Code or Codex CLI, behind the `AgentHarness` protocol from the local `OpenClickyCore` package, as one long-running process (pre-warmed at launch and on switching, shut down on quit). `ClaudeCodeHarness` drives `claude -p` over stream-json with `--safe-mode --restricted --strict-mcp-config --disable-slash-commands --tools "" --no-session-persistence` (measured on 2.1.340: no tools, MCP servers, skills or user plugins load and no hooks fire; admin-managed plugins remain); `CodexHarness` drives `codex app-server` over JSON-RPC (see Codex Harness). Both run in an empty working directory and can only look and talk. The harness keeps the conversation's memory; the app stores no history.
- **Speech-to-Text**: Apple Speech (`SFSpeechRecognizer`), on-device only (`requiresOnDeviceRecognition`), in the listening language from Settings › Voice (see Listening Language and Custom Words). If that language has no on-device model, dictation refuses and the panel says "Turn on Dictation and download your language in System Settings".
- **Text-to-Speech**: `LocalSpeechSynthesizer`, one long-lived `AVSpeechSynthesizer` that renders with `write(_:toBufferCallback:)` into OpenClicky's own `AVAudioEngine` + `AVAudioPlayerNode`, so speech plays on the speaker chosen in Settings (see Speech Playback). Voices come from `AVSpeechSynthesisVoice.speechVoices()` for the listening language (`SpeechVoiceSelection`: every region's, the listening region's first, then best quality; novelty voices and duplicate listings excluded). A voice speaks the language when its language code matches or CLDR gives the two language-and-region pairs a common parent (`Locale.Language.hasCommonParent`), which links the recognizer's Cantonese `zh-HK` to the Cantonese voice `yue-HK` (measured) without matching different languages that share a region (`en-CA` and `fr-CA`); the first offered voice (the best one for the listening region when it has one) is used until the user picks one, and a pick that isn't offered for the current language is kept but not used, so switching back restores it. The speed is `AVSpeechUtteranceDefaultSpeechRate` until the user picks one in Settings › Voice (saved as `selectedSpeechRate`; Default removes it), set on each utterance.
- **Streamed speech**: harness text deltas feed one OpenClickyCore `AgentReplyStreamParser` per reply, which returns each sentence as soon as it's complete (through `SpokenSentenceChunker`) and, at the end, the POINT target and any JOB directive. Text from the first `[` is held back so a `[POINT:…]` tag or a job brief is never spoken.
- **Screen Capture**: ScreenCaptureKit (macOS 14.2+), multi-monitor support
- **Voice Input**: Push-to-talk via `AVAudioEngine`, bound to the microphone chosen in Settings (see Audio Devices). System-wide shortcut through a listen-only CGEvent tap (modifier-only shortcuts) or a Carbon hot key (shortcuts with a key); see Global Push-To-Talk Shortcut.
- **Element Pointing**: The agent ends answers with `[POINT:x,y:label:screenN]` tags. `AgentReplyStreamParser` is the only parser for them (any case); the app maps the coordinates to the correct monitor and the overlay animates the blue cursor along a bezier arc to the target.
- **Concurrency**: `@MainActor` isolation (the app target's default), async/await throughout. Each harness is an actor in the package.
- **Analytics**: None. The app sends no telemetry.

### OpenClickyCore (`Packages/OpenClickyCore`)

A local Swift package holding all non-UI agent logic, linked by the app target:

- `Process/`: `SpawnedChildProcess` (`posix_spawn` in its own process group, reaped exactly once), `PipeChunks` (a dispatch read source that delivers pipe output as soon as it is written), `AgentProcess` (long-running child with line-based stdout, stderr ring buffer, generation numbers) and `OneShotCommandRunner`.
- `Locator/`: `AgentExecutableLocator` finds a CLI through the user's login-shell environment, then a documented list of install directories.
- `Harness/`: the agent-neutral seam the app uses, plus what both harnesses share: `AgentHarnessLimits` (turns per session, remembered exchanges, stall timeout, interrupt grace period) and `AgentConversationMemory`, next to the turn types in `AgentHarnessTypes.swift`, and `AgentTurnWatchdog` (stall watchdog and interrupt grace timer). `AgentHarness` (the protocol both harnesses implement: `start()`, `respond(to:onTextDelta:)`, `changeModel(to:)`, `shutDown()`, and `statusUpdates` of `AgentHarnessStatus`: state plus `AgentModelOption`s with value, display name, `isOverflow` and `isDefault`), `AgentKind` (Claude Code or Codex: display name, install, login and update hints, `checkSetup` for version and sign-in, `makeHarness`), the turn types, `AgentCLIVersion` and `AgentTurnScheduler` (at most one running and one pending turn).
- `Claude/`: `ClaudeCodeHarness` (turn queue, interrupt, stall watchdog, model change, session recycling), `ClaudeLockdownArguments` (the print-mode and lockdown flags chat and jobs share), the stream-json wire types, `ClaudeCodeVersion` and `ClaudeCodeAuthStatus`.
- `Codex/`: `CodexHarness`, `CodexTurnTracker` (the fail-closed item check), the JSON-RPC wire types, `CodexLockdownArguments`, `CodexModelOption`, `CodexVersion` and `CodexLoginStatus`.
- `Speech/`: `SpokenSentenceChunker`, `SpeechPlaybackQueue` (see Speech Playback) and `SpeechVoiceSelection` (which installed voices are offered for the listening language).
- `Dictation/`: `ListeningLocaleResolution` (the saved language while on-device, else the system language and the saved one named) and `SpeechRecognitionVocabulary` (built-in words, cleaning and merging the user's words into `contextualStrings`, the cap).
- `Audio/`: `AudioDevice`, `SavedAudioDeviceChoice` and `AudioDeviceResolution` (see Audio Devices).
- `Shortcut/`: the push-to-talk shortcut model: `PushToTalkShortcut` (Codable modifiers plus optional key code, `defaultShortcut` ⌃⌥, display and spoken text), `PushToTalkShortcutPressTracker` (press/release), validation (`PushToTalkShortcutRejection`, `SystemKeyboardShortcut` from `CopySymbolicHotKeys`), `PushToTalkShortcutRecording` (the recorder's steps) and `PushToTalkKeyName`.
- `Jobs/`: the background-job model and the Claude Code job runner (see Agent jobs below).

Only the seam (`AgentHarness`, `AgentKind`, the turn and status types), the locator, the sentence chunker, the speech playback queue, the audio device choice and the shortcut model are public; everything agent-specific is internal. Its tests use recorded, scrubbed CLI fixtures. See Build & Run for how to run them.

### Key Architecture Decisions

**Menu Bar Panel Pattern**: The companion panel (status, permissions, the agent and model, Settings… and Quit) uses `NSStatusItem` for the menu bar icon and a custom borderless `NSPanel` for the floating control panel. This gives full control over appearance (dark, rounded corners, custom shadow) and avoids the standard macOS menu/popover chrome. The panel is non-activating so it doesn't steal focus. A global event monitor auto-dismisses it on outside clicks. The panel re-fits its height through `onGeometryChange` whenever lines appear or disappear.

**Settings Window**: `SettingsWindowController` owns one titled `NSWindow` hosting `SettingsView` through an `NSHostingController`, which re-fits the window to the content. Tabs: General (launch at login, replay onboarding tour, which also closes the window so the tour isn't behind it), Shortcut (the push-to-talk recorder), Voice (Microphone with its live level, Language with a link to Dictation settings, Custom words as removable chips, Speaker, the voice picker, speech speed and Captions; the device rows sit here rather than in an Audio tab because they're about speech in and out; the custom-word chips scroll after four lines, so the list can't grow the window without limit), Cursor (Always show cursor, Show in screen recordings). Each setting lives only there; the UserDefaults keys are unchanged. It is an `NSWindow`, not SwiftUI's `Settings` scene, because opening it must activate the app (a menu bar app is rarely active, so the window would open behind the user's app) and re-read launch-at-login status, and the panel's view is hosted outside any scene, so it can't use `openSettings`. The panel's Settings… button and the app menu's Settings… command (cmd+,, replaced through `CommandGroup(replacing: .appSettings)` on the empty `Settings` scene) both call `showSettingsWindow()`, which also dismisses the panel. Activation is cooperative since macOS 14 (`NSApp.activate()` may be declined), so the window is also `orderFrontRegardless`'d. The window closes on Esc and cmd+W itself (Caps Lock ignored), because the app has no File menu.

**Audio Devices**: `AudioDeviceCatalog` (created once by `CompanionManager`, shared with dictation, speech and Settings) is the single source of truth for which microphone and speaker OpenClicky uses. It reads `kAudioHardwarePropertyDevices` (a device is a microphone or speaker if its input or output `kAudioDevicePropertyStreamConfiguration` has channels), each device's name and `kAudioDevicePropertyDeviceUID`, and the default input and output devices, and re-reads them from `AudioObjectAddPropertyListenerBlock` listeners on the device list and both defaults (no polling). A pick is saved by UID plus its name (`selectedMicrophoneDeviceUID`/`Name`, `selectedSpeakerDeviceUID`/`Name`); nothing saved means System default. The package's `AudioDeviceResolution.resolve` turns the saved pick, the connected devices and the default into the device to bind: the saved device while connected (matched by UID only, since `AudioObjectID`s change on reconnect), otherwise the system default with the saved name, which the row shows as "<name> isn't connected" until it returns or the user picks again. Engines are bound with `kAudioOutputUnitProperty_CurrentDevice` on the node's audio unit (`AudioDeviceCatalog.bindAudioUnit`), on a stopped engine, before anything reads the node's format.
- **Configuration changes**: binding a device posts `AVAudioEngineConfigurationChange` while the engine keeps running (measured), so every observer treats only a change that left the engine stopped as the hardware really going away.
- **Dictation**: `BuddyDictationManager` keeps its engine between recordings and builds a fresh one whenever the resolved microphone differs from the one it was bound to (a reconnected device counts, it has a new `AudioObjectID`), then reads the input format. Before tapping, the input node's tap format is checked against the hardware format (`inputFormat` and `outputFormat` on bus 0): a 0 Hz rate or a sample-rate mismatch would make `installTap` raise an uncatchable exception, so it fails as `audioCaptureFailed` instead (dictation also drops its engine) and the meter shows why. If the engine stops mid-recording, the recording ends with the spoken `audioCaptureFailed` message.
- **Level meter**: Settings › Voice shows the chosen microphone's live level from a separate short-lived engine. `SettingsWindowController` runs it only while the Voice tab is on screen and microphone access is granted (the window is kept hidden after closing, so it uses the window's close and show, not SwiftUI appear events). It never holds the microphone together with push-to-talk: a press stops it before dictation starts its engine, and it resumes once the dictation session is over.

**Speech Playback**: `AVSpeechSynthesizer.speak` can only play on the system default output, so `LocalSpeechSynthesizer` renders each sentence with `write(_:toBufferCallback:)` and plays the buffers on an `AVAudioPlayerNode` whose engine's output unit is bound to the chosen speaker. The pure `SpeechPlaybackQueue` (package) holds the rules and returns commands (`startRendering`, `schedule`, `speakingStarted`, `utterancePlaybackStarted`, `queueEmptied`) that the synthesizer performs; its public API (`speak`, `stopSpeaking`, `isSpeaking`, `hasQueuedSpeech`, voice and speed) is unchanged, so `CompanionManager` is unaware of the switch. Measured on this Mac (macOS 27.2, Karen): first buffer 115 ms after `write` for a short sentence and 170 ms for a long one (about 500 ms on the very first, cold), versus `speak` starting the output device after 145 ms and 190 ms; an engine restart takes about 10 ms. Rules, each from a measurement:
- **One utterance renders at a time**: back-to-back `write` calls rendered out of order, so the next is written once the previous one has finished rendering (once the first buffer arrives, rendering runs about 100 times faster than real time: 2.2 s of audio in 22 ms, 6.3 s in 49 ms, so this leaves no gap).
- **End of utterance**: the synthesizer delegate's `didFinish` (`didCancel` is handled the same way, though never seen with `write`). It fired for every written utterance, on the main thread like the buffers, and in 256 utterances no audio buffer came after it; both hop to the main queue the same way, which keeps the last buffer ahead of it. Zero-length buffers are not the end and are ignored: a long utterance sent one every couple of sentences, a stop sent one mid-render, and one came after `didFinish`. A repeated end for the same utterance is ignored.
- **Stops**: `stopSpeaking` doesn't stop a `write` (it returned false; the stopped utterance rendered to the end alongside the next one, then reported `didFinish`), and the player's `stop()` calls every dropped buffer's completion handler. Each ticket carries a stop generation and older ones are ignored, so `isSpeaking` turns off at once and late events can't touch speech queued after the stop.
- **Formats**: a voice may render at its own sample rate; buffers of a new format wait until the old format's buffers have played, then the player is reconnected (reconnecting cuts off whatever is still playing).
- **Playback start**: rendering runs far ahead of playback, so the moment a sentence is heard is tracked from the player, not the synthesizer. The queue counts scheduled buffers per utterance in play order; `utterancePlaybackStarted(utterance)` comes when an utterance's first buffer is scheduled on an idle player, or when the previous utterance's last buffer reports `.dataPlayedBack`. Once per utterance; never for one with no audio or one stopped before it played. The synthesizer publishes it as `sentenceBeingSpoken`, cleared on `queueEmptied`.
- **Engine**: made at the first buffer, stopped when the queue empties (so the speaker can idle), replaced when the resolved speaker changes (speech already playing is stopped, since an engine can't change device while it plays; sentences queued afterwards play on the new speaker) and when it stops by itself (unplugged, AirPods' call profile), which also stops speech so `isSpeaking` and `hasQueuedSpeech` can't stick. The output records when OpenClicky stops the engine; a stopped engine without that record found while scheduling (the system stopped it and its configuration change hasn't been handled yet) is treated the same way rather than restarted. A playback failure is logged and shown under the Speaker row.

**Main Menu**: `LSUIElement` hides the menu bar, but SwiftUI still installs its standard main menu, with the Edit menu, and its key equivalents reach whichever OpenClicky window is key. So text fields get Undo, Redo, Cut, Copy, Paste and Select All without a menu of our own (measured on macOS 27.2: with an empty main menu, cmd+A did nothing in a key panel's text field). Don't replace `NSApp.mainMenu`.

**Hidden From Screen Recordings**: Settings › Cursor › "Show in screen recordings" (`isShownInScreenRecordings`, on by default) sets the overlay windows' and the menu panel's `sharingType` to `.none` when off. Measured on macOS 27.2: ScreenCaptureKit screenshots and stream frames and `screencapture` all leave a `.none` window out. OpenClicky's own screenshots for the agent already exclude its windows either way. The setter only stores; `OverlayWindowManager` and `MenuBarPanelManager` each subscribe to `$isShownInScreenRecordings` and set it on windows they create. Any new window that can show user content must subscribe the same way. Open pop-up menus and tooltips are separate system windows and may still appear in captures (accepted).

**Cursor Overlay**: One full-screen transparent borderless `NSWindow` per screen (`OverlayWindow`) hosts the blue cursor companion. It can't become key or main, ignores mouse events, joins all Spaces, and never steals focus. The cursor position, response text, waveform, and pointing animations all render in this overlay via SwiftUI through `NSHostingView`.

**Captions**: Settings › Voice › "Captions" (`isCaptionsEnabled`, off by default) shows `LocalSpeechSynthesizer.sentenceBeingSpoken` in a caption at the bottom centre of the screen the buddy is on, above the Dock (the live screen's `visibleFrame`, re-read each time the caption is laid out). It changes when the next sentence is heard and disappears when the queue empties or speech stops. It lives in the overlay windows, so "Show in screen recordings" covers it, and it adds no transient-hide condition: it is cleared exactly when `hasQueuedSpeech` turns false, which the hide already waits for. Hidden from VoiceOver, since the words are already spoken aloud and an announcement would talk over them.

**Global Push-To-Talk Shortcut**: `GlobalPushToTalkShortcutMonitor` is the one owner of the shortcut (`@Published pushToTalkShortcut`, saved as JSON under `pushToTalkShortcut`; nothing saved means ⌃⌥, and choosing the default removes the key) and of listening for it. It publishes press/release from OpenClickyCore's `PushToTalkShortcutPressTracker`.
- **Modifier-only** (like ⌃⌥): a listen-only `CGEvent` tap on `flagsChanged` (an AppKit global monitor misses some in the background). Pressed when exactly the shortcut's modifiers are held (⌃⌥⌘ is not ⌃⌥; the old code accepted extra modifiers), released when any of them is let go. Left and right modifiers aren't told apart.
- **With a key** (like ⇧⌘Space): a Carbon hot key (`RegisterEventHotKey` with `kEventHotKeyExclusive`, handler on the application event target). It swallows the key and reports press and release. `eventHotKeyExistsErr` means another app holds it exclusively; non-exclusive registrations by other apps can't be detected.
- **Changing it**: `changePushToTalkShortcut(to:)` refuses enabled macOS shortcuts (`CopySymbolicHotKeys`, read fresh each time) and the shape rules (a key needs Control or Command, because Option plus a key types a character; Command plus a single key is refused because it's an app menu shortcut; modifier-only needs two or more modifiers), then trial-registers a key shortcut, then saves and swaps the tap and the hot key. A refused shortcut keeps the old one. A saved shortcut that fails the shape rules on launch falls back to the default; one that fails to register shows its reason under the shortcut in Settings.
- **Recording** (`PushToTalkShortcutRecorder`, owned by `SettingsWindowController`): suspends the listener, switches off macOS's own shortcuts with `PushSymbolicHotKeyMode` (so ⌘Space reaches the window and is refused instead of opening Spotlight; needs Accessibility, and macOS undoes it if the app is deactivated), and swallows key events with a local `NSEvent` monitor. A key press records it with the held modifiers; letting go of all modifiers with no key records the largest set held; Esc alone cancels. Leaving the tab, the window losing key or closing, or the app resigning active cancels.
- **Naming**: keys that type a character are named by the current layout (`TISCopyCurrentKeyboardLayoutInputSource` + `UCKeyTranslate`); keys that type nothing visible (Space, Return, arrows, F-keys) by their `kVK_` code in `PushToTalkKeyName`. `displayTextForCurrentKeyboardLayout` draws ⌃⌥⇧⌘ plus the key; `spokenTextForCurrentKeyboardLayout` reads "control option" or "command shift space", letter keys uppercase (order: control, option, command, shift). The panel's "Hold … to talk." and the onboarding prompt use these; nothing names a fixed shortcut.

**Agent Setup**: `AgentSetupManager` owns the selected agent's lifecycle and everything the panel's Agent section shows, and only talks to `AgentKind` and `any AgentHarness`. The agent's name in the Agent section is a menu that switches between Claude Code and Codex; the pick is saved in UserDefaults (`selectedAgentKind`). Switching ends the old harness in the background (its running turn is dropped silently) and checks and pre-warms the new one. A check resolves the CLI, then `AgentKind.checkSetup` reads its version (older than the minimum tested → "needs update") and sign-in state (signed out → "not logged in"; the sign-in method, such as Claude subscription or ChatGPT, is shown so the user sees which account or bill turns go to); only then is the harness made and started. Any status short of ready is checked again each time the panel opens, so installing, logging in or updating needs no restart. Models come live from the harness: Claude Code's handshake (pinned `overflow` models under "More models") or Codex's `model/list` (hidden models under "More models"). The app names no model: each agent's pick is saved separately (`selectedModelValue.<agentKind>`), and nil means the CLI's own default (no `--model`, or no `model` in `thread/start`). Picking the entry marked `isDefault` clears the saved choice; if a saved pick is no longer offered, it is cleared, the default is used and the panel says so. Quitting waits (`applicationShouldTerminate` → `.terminateLater`) for the current harness and any replaced ones to stop their processes.

**Codex Harness**: one `codex app-server` process. Start-up sends `initialize`, then `thread/start` (read-only sandbox, approval policy `never`, an ephemeral thread, and OpenClicky's instructions plus recent history as base instructions) with `model/list` alongside, so the list never delays the thread. Each `turn/start` asks for `low` reasoning effort (shorter waits for spoken answers) only when the model the `thread/start` answer names lists it in `supportedReasoningEfforts`; otherwise it sends none.
- **Fail-closed check**: `CodexTurnTracker` allows only `userMessage`, `agentMessage` and `reasoning` items. Any other item, an unreadable item event, a `hook/*` or `turn/diff/updated` event, or any request Codex makes of the app is declined, the turn is interrupted with `turn/interrupt`, and the turn fails with `forbiddenAgentActivity` ("Codex tried to use a tool, so I stopped it"). With no turn running the thread is still discarded. The one exception is `account/chatgptAuthTokens/refresh`, which acts on nothing: it is only declined, mid-turn or not. Legacy `execCommandApproval` / `applyPatchApproval` requests are scoped by their `conversationId`.
- **Sub-agents**: no flag turns `spawn_agent` off (measured on 0.167.0 with every lockdown flag: a turn asked to spawn one did, and a child thread ran). Any message for a thread other than OpenClicky's interrupts that thread's turn (`turn/interrupt` with the child's own `threadId`) and fails the running turn the same way. A child can finish one model round trip before its interrupt lands.
- **Discarded threads**: after any forbidden activity the tracker emits `discardThread`. The harness holds the next turn back and replaces the process (killing the thread and any child) once no turn is running; the new thread is re-seeded from the remembered exchanges, which never include the stopped turn. A process that acts, or exits, before it was sent any turn leaves the harness failed instead (both harnesses, for exits), so it can't relaunch in a loop; `start()` or the next turn retries.
- **Lockdown flags (always required)**: `CodexLockdownArguments` passes `-c features.<name>=false` for the tool-bearing features (not `code_mode_host`: turning it off fails every turn), replaces every server from `codex mcp list --json` (run in the agent workspace, like app-server, so project config resolves the same) with a disabled one (`-c 'mcp_servers.<name>={command="/usr/bin/true",enabled=false}'`; the `.enabled=false` form stops start-up with "invalid transport" when a listed server isn't in the config file), `-c notify=[]` (a user's notify program ran after every turn and once started a runaway process chain), and instruction trims (unknown keys only produce a `configWarning`; a bad value stops start-up). A server name with characters other than letters, digits, `-` and `_` can't be addressed by `-c`, so start-up stops with the names (logged privately, shown in the panel) and asks the user to rename or remove them. If the list can't be read, or Codex exits before a thread starts, the harness fails and never runs Codex without the flags. An exit before `initialize` may be a flag a newer Codex rejects, an error in the user's Codex config, a missing `node` or a crash, so the panel says "Codex exited while starting (it may have rejected OpenClicky's safety settings, or your Codex config has an error)" with Codex's stderr. Admin-managed Codex config may outrank `-c` overrides (not measured), so a managed MCP server or feature might stay on; the fail-closed check stops the turn and discards the session once it acts, but an MCP call goes out before the tracker can react, so that first call can complete.
- **Models**: live from `model/list` (all pages). Codex's internal `codex-auto-review` and models without image input are left out; hidden models go under "More models". Only the model a thread started without a choice actually ran is marked `isDefault` (the user's Codex config can name a different one than `model/list` does), so picking the default stores no choice only once that is known.
- **Limits**: usage and rate limits fail the turn with `usageLimitReached`, spoken as "Codex usage limit reached". Codex always reads the user's global `~/.codex/AGENTS.md` (no flag turns it off); the README says so.

**Listening Language and Custom Words**: `SpeechRecognitionSettings` (created once by `CompanionManager`, shared with dictation, the speech synthesizer, the panel and Settings) is the single source of truth for both.
- **Language:** the menu lists `SFSpeechRecognizer.supportedLocales()` whose recognizer `supportsOnDeviceRecognition` (nothing hardcoded; 5 of 62 on a Mac with only English downloaded), named with `Locale.current.localizedString(forIdentifier:)` and sorted, after "System default (<language>)", named from the locale the system recognizer reports (`SFSpeechRecognizer(locale: .autoupdatingCurrent)?.locale`, read with the list), or just "System default" before the first read and when the system language isn't on-device. The pick is saved as `listeningLocaleIdentifier`; nil means the system language, which is asked of the framework directly (`SFSpeechRecognizer(locale: .autoupdatingCurrent)`), because it maps locales it doesn't list (`en_US_POSIX` → `en-AU`, measured) and a matcher of ours would disagree. `ListeningLocaleResolution` falls back to the system language when the saved one isn't on-device any more, and the row says so in one line.
- **Refresh:** the on-device list is read off the main actor (one recognizer per supported locale: ~140 ms the first time, ~10 ms after, measured) at launch, when the panel opens or the settings window becomes key, and on every push-to-talk (for the next press). Until the first read, the system language is assumed on-device, so no warning flashes at launch on Macs where dictation works. If a press's resolved language was removed since the last read, its recognizer refuses it and the press retries at once in the system language, reporting "Turn on Dictation" only if that fails too. `SFSpeechRecognizerDelegate.availabilityDidChange` isn't used: it reports `isAvailable`, which was true for French before French was on-device. A newer read wins over an older one finishing late.
- **Follows the language:** the voice list (above) and the agent's prompt rule "reply in the language the user spoke in", which needs no session restart when the language changes.
- **Custom words:** saved as `customVocabularyWords`, cleaned by `SpeechRecognitionVocabulary` (whitespace and control characters collapsed, trimmed, empties and case-insensitive duplicates dropped). Each request's `contextualStrings` are the user's words first, then the built-in names. Apple's documentation says to keep `contextualStrings` to no more than 100 phrases, so the user gets 100 minus the built-in words (92).

**Response Pipeline**: Hotkey release → on-device transcript → screenshots → `AgentSetupManager.respond` → sentences spoken as they complete and `[POINT:]` read at the end, both by one `AgentReplyStreamParser` (the onboarding demo runs its whole answer through one too). Until jobs are wired up, the parser is given no job ids and a JOB directive is only logged. The cursor shows the spinner until the first audio of the answer is rendered (`isSpeaking`), then the speaking state until its last queued sentence has played. Pressing the hotkey again, Start, or replaying onboarding calls `endInFlightVoiceInteraction()`, which cancels the response task (interrupting the agent turn through Task cancellation) and stops speech. Failures are spoken with the same voice, with a specific message for every `AgentTurnError` and setup status (agent not installed, logged in or up to date, agent error, usage limit, forbidden tool use, stalled, dictation unavailable).

**Onboarding Sequence**: Pressing Start (or Replay in Settings › General) plays one sequence, owned by `CompanionManager`: the "hey! i'm openclicky" welcome bubble → when its fade-out animation completes, the overlay calls `onboardingWelcomeAnimationDidFinish`, which starts the demo task: one screenshot of the cursor's screen is sent to the agent on the shared session, with the demo instructions as the user's message → when the pointing flight finishes, the overlay calls `detectedElementPointingDidFinish` and the "press <shortcut> and introduce yourself" prompt (the shortcut's spoken text, fixed when typing starts) streams in (straight away if there's nothing to point at, or if the agent isn't ready, in which case the demo is skipped). Each run has an identifier, passed to the overlay views, so a late welcome completion from a replaced overlay is ignored. Pressing the hotkey, replaying onboarding, rebuilding the overlay, or `CompanionManager` hiding the overlay cancels the run.

**Permissions**: Microphone, Speech Recognition, Accessibility, Screen Recording and Screen Content, each with its own panel row. `allPermissionsGranted` requires all five; a denied permission keeps its row visible with a button that opens System Settings.

**Launch At Login**: Opt-in via the "Launch at login" toggle in Settings › General, backed by `SMAppService.mainApp` through `LaunchAtLoginManager`. The toggle always shows `SMAppService.mainApp.status`, re-read every time the settings window opens or becomes key and after every register/unregister; nothing is stored in UserDefaults. If turning it on needs approval, the toggle opens Login Items in System Settings and a one-line hint shows under it until a status read stops reporting `.requiresApproval` (coming back to the window re-reads it). A failed register/unregister shows its error there too, until the next attempt or the next time the window opens.

**Transient Cursor Mode**: When "Always show cursor" (Settings › Cursor, key `isCursorOverlayEnabled`) is off, pressing the hotkey fades in the cursor overlay for the interaction. Every event that ends part of it (dictation idle, response finished, synthesizer stopped speaking, pointing finished) calls `scheduleTransientHideIfNeeded()`, which fades the overlay out `transientOverlayLingerDuration` after the last of them. Speech counts until the synthesizer's queue is empty (`hasQueuedSpeech`), so a sentence that is queued but not yet audible keeps the cursor up, and speech starting cancels a pending fade. No polling.

### Agent jobs (M1, in progress)

Background jobs: the chat agent hands work to a separate Claude Code or Codex process that runs in its own folder. Stage 1 is the pure model in `OpenClickyCore/Jobs/`; stage 2 adds `ClaudeJobSession`, which runs one turn of a Claude Code job. No Codex runner or UI yet. Measured CLI behaviour: `Tests/OpenClickyCoreTests/Fixtures/Jobs/FINDINGS.md`.

- **Types:** `JobID`/`JobShortID`, `JobRecord` (job.json, one schema version), `JobLifecycleState` (the state machine), `JobStore` (actor: records, session claims, launch recovery, delete), `JobWorkspaceLayout`, `JobTurn` (the brief or a follow-up; a queued job keeps it as `pendingTurn`, and the app adds a follow-up only through `JobRecord.queueFollowUp(message:)`), `AgentReplyStreamParser` (POINT then JOB directives), `JobRecallBlock` (the fenced "your jobs" text) and the approval model (`JobApprovalRequest` with its target: command, files or URL; `JobApprovalDecision`: allow once, deny or cancel).
- **Claude job turn (`ClaudeJobSession.run()`):** takes the record's `pendingTurn`, then slotGranted → starting → `claimSession` → spawn `claude -p` (cwd the job folder, its own process group, environment PATH, HOME, USER, LANG and TMPDIR = the job's tmp/) → `recordSessionProcess` → running → stream events → `result` → stdin closed → exit → `releaseSession` → finished. The plan comes from TaskCreate/TaskUpdate, carried across turns by task id (measured: ids carry on across `--resume`); usage and the `--json-schema` final message go on the record. Sessions: one field, `JobRecord.establishedClaudeSessionID`. Set → `--resume` it. Nil → `--session-id` with a fresh id for that spawn (kept only in memory), saved as established on the turn's first `assistant` event after a verified init; a turn that ends sooner saves nothing, so the next one starts afresh and resends the brief. A resume answered "No conversation found" (Claude Code deletes old sessions) clears the field and the plan's task ids and fails the turn as resumable (`agentConversationNotFound`).
- **Unsent turns are kept:** a turn leaving the queue (slot grant, cancel) becomes the record's `unansweredTurn` until the model's first `assistant` event after a verified init clears it. A turn that ends before then (a lost conversation, a quit or cancel before or just after the spawn, a crash) may never have reached the CLI, so `resumeRequested` puts it back as `pendingTurn` and the next turn sends it again; `queueFollowUp` appends the user's new message after a restored follow-up instead of replacing it. Resending one the CLI did keep only repeats the user's words. A cancel that finishes the queued job before or while `run()` reads the record makes `run()` return quietly, like an early quit.
- **Lockdown:** `ClaudeLockdownArguments` (`--safe-mode --restricted --strict-mcp-config --disable-slash-commands`), the named tools `ClaudeJobToolName` (Read, Write, Edit, Glob, Grep, WebFetch, WebSearch, TaskCreate/Update/List; no Bash), `--permission-mode acceptEdits`, `--permission-prompt-tool stdio`. Fail closed: nothing the session does counts until a readable `system/init` shows that permission mode, no unexpected tool, the job's session id and the job folder; an unreadable init or result fails the job.
- **Approvals ask every time:** a `can_use_tool` request puts the job in needsYou; the answer echoes the raw input (allow) or a message (deny). Measured: WebFetch and WebSearch ask on every call; WebFetch rejects `file://` but does try loopback and private addresses, so the card shows the full URL. Writes, Glob and Grep outside the job folder are refused without asking.
- **Cancel and quit:** Cancel denies pending approvals, interrupts, and waits for the turn's own `result`; Force stop (user-driven) ends the process group. The interrupt works at every stage after the spawn, even before `system/init` (measured), so cancel needs no harsher path before the session is established. Nothing is timed, except quitting the app: `stopForAppQuit()` ends the turn as interrupted, denies pending and later approvals, interrupts and shuts the process down (stdin, then SIGTERM, then SIGKILL); a session still starting spawns nothing, and one whose `run()` hasn't reached the slot grant leaves the job queued with its turn.
- **Invariants:**
  - The Jobs store folder (Application Support) stays outside every root a job's CLI may write: Claude's sandbox `denyWrite` and `--restricted` working folders, Codex's workspace-write roots. `JobStore.workspace(for:)` refuses a job folder that holds the store (links resolved, case ignored). Nothing else keeps the agent from editing its own record.
  - A record holds no path: the store derives the job folder from the agent folder and the job's id and title, and refuses a link or file in its place (deleting a job whose folder became a link removes only the link).
  - No job-wide approval grants: every approval request is asked, every time. Stored grants can't yet be kept from covering more than the user saw.
  - One process per CLI session (two lose turns): `JobStore.claimSession` is allowed only while the job is starting (after `slotGranted`, before spawning). It saves a spawn marker before the spawn and the process (pid, start time, group) right after. Launch recovery turns a leftover marker, in any state but a non-resumable failure, into an interruption that needs the user's confirmation to resume. `releaseSession` is refused without the app's own claim, so a refused claim can't wipe another process's record.

## Key Files

| File | Lines | Purpose |
|------|-------|---------|
| `OpenClickyApp.swift` | ~89 | Menu bar app entry point. Points the Settings… command (cmd+,) at the settings window. `CompanionAppDelegate` creates `MenuBarPanelManager` and the settings window controller, starts `CompanionManager`, and waits for the agent to shut down on quit. |
| `CompanionManager.swift` | ~1130 | Central state machine. Owns dictation, shortcut monitoring, screen capture, the agent turn and streamed speech, pointing, the onboarding demo and prompt, permissions, and overlay visibility (including transient mode and hiding from screen recordings). |
| `AgentSetupManager.swift` | ~320 | Owns the selected agent (persisted), checks its CLI (install, version, sign-in) through `AgentKind`, owns the harness lifecycle through `AgentHarness`, the live model list and each agent's persisted model choice. Defines `AgentSetupStatus`. |
| `AgentSettingsSection.swift` | ~263 | The panel's Agent section: agent picker (Claude Code or Codex), status with its fix, sign-in method, model picker (with "More models"), and the Dictation warning. |
| `PanelControls.swift` | ~72 | `PanelMenu` (a menu showing its selection, with a chevron, brightens on hover, optional maximum width that cuts a long label short) and `PanelLinkButton`, shared by the panel and the settings window. |
| `LocalSpeechSynthesizer.swift` | ~545 | On-device text-to-speech. One `AVSpeechSynthesizer` rendering with `write` into its own engine and player bound to the chosen speaker, driven by `SpeechPlaybackQueue`; installed-voice list for the listening language, the user's voice choice and speech speed, and the sentence being heard for captions. |
| `AudioDeviceCatalog.swift` | ~325 | Microphones and speakers from Core Audio with change listeners, the saved picks (by UID), their resolutions, and `bindAudioUnit`. |
| `MenuBarPanelManager.swift` | ~283 | NSStatusItem + custom NSPanel lifecycle. Creates the menu bar icon, manages the floating companion panel (show/hide/position), refreshes system-backed state when it opens, follows the screen-recordings setting, installs click-outside-to-dismiss monitor. |
| `CompanionPanelView.swift` | ~517 | SwiftUI panel content. Companion status, permissions, Agent section, Start button, Settings… and Quit. Dark aesthetic using `DS` design system. |
| `SettingsWindowController.swift` | ~193 | Owns the one settings window (an `NSWindow`) and its `SettingsWindowState` (selected tab, visibility): creates it, activates the app and dismisses the panel to show it, closes itself after Replay, re-reads launch-at-login status on opening and on becoming key and the on-device languages on becoming key, closes on Esc and cmd+W. Owns the shortcut recorder and cancels it when the window resigns key or closes; runs the microphone level meter only while the Voice tab is on screen. |
| `SettingsView.swift` | ~1068 | The settings window's content: General, Shortcut, Voice (Microphone with level meter, Language, Custom words as wrapping chips that scroll after four lines, Speaker, voice, speed, Captions) and Cursor tabs and their rows (toggle, button, slider and menu rows with pointer cursor, hover and VoiceOver labels). |
| `LaunchAtLoginManager.swift` | ~113 | Observable launch-at-login state for the settings toggle. Reads and changes `SMAppService.mainApp` registration and explains approval or failure in one line. |
| `OverlayWindow.swift` | ~961 | Full-screen transparent overlay hosting the blue cursor, response text, waveform, spinner and the speech caption. Plays the onboarding welcome animation. Handles cursor animation, element pointing with bezier arcs, multi-monitor coordinate mapping, fade-out transitions, and follows the screen-recordings setting. |
| `CompanionScreenCaptureUtility.swift` | ~217 | Multi-monitor screenshot capture using ScreenCaptureKit. Captures displays in parallel and encodes JPEGs off the main thread. Returns labeled image data for each connected display, plus the screenshot-pixel → AppKit-point mapping used for pointing. |
| `BuddyDictationManager.swift` | ~744 | Push-to-talk voice pipeline. Microphone capture via `AVAudioEngine` bound to the chosen microphone (fresh engine on change, capture failure when it goes away), the Settings level meter, permission checks, dictation sessions, transcript finalization in the listening language with the custom words, and live audio level for the waveform. |
| `SpeechRecognitionSettings.swift` | ~216 | The listening language (on-device list read off the main actor, saved pick, resolution, System default name) and custom words, saved in UserDefaults; the Dictation settings link. |
| `AppleSpeechTranscriptionProvider.swift` | ~190 | On-device-only Apple Speech recognition for the listening locale, with `contextualStrings`; reads which locales are on-device. |
| `GlobalPushToTalkShortcutMonitor.swift` | ~378 | System-wide push-to-talk monitor and the one owner of the saved shortcut. Listens with a listen-only `CGEvent` tap (modifier-only) or a Carbon hot key (with a key), swaps them on change, checks a new shortcut against macOS's and other apps', and publishes press/release transitions. |
| `PushToTalkShortcutRecorder.swift` | ~186 | Records a new shortcut for Settings › Shortcut (suspends the listener, switches off macOS shortcuts, captures key events) and names shortcuts with the current keyboard layout (`UCKeyTranslate`). |
| `DesignSystem.swift` | ~147 | Design system tokens — colors, corner radii, and the `pointerCursor()` modifier. All UI references `DS.Colors`, `DS.CornerRadius`, etc. |
| `WindowPositionManager.swift` | ~126 | Screen Recording and Accessibility permission helpers. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Harness/AgentHarness.swift` | ~56 | The `AgentHarness` protocol and its agent-neutral status and model option. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Harness/AgentKind.swift` | ~137 | The two agents: names, setup hints, version and sign-in check, harness factory. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Harness/AgentTurnWatchdog.swift` | ~65 | The stall watchdog and interrupt grace timer both harnesses share. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Claude/ClaudeCodeHarness.swift` | ~590 | The Claude Code stream-json harness actor. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Codex/CodexHarness.swift` | ~747 | The Codex app-server JSON-RPC harness actor. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Codex/CodexTurnTracker.swift` | ~314 | Codex turn state, the fail-closed item, hook, diff, request and sub-agent check, and discarding a thread after forbidden activity. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Codex/CodexLockdownArguments.swift` | ~194 | The `codex app-server` flags that turn off tools, MCP servers, the notify program and unused instructions; refuses MCP server names it can't address. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Process/AgentProcess.swift` | ~270 | Agent child-process I/O; the exit report waits for stderr to be read to its end. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Speech/SpokenSentenceChunker.swift` | ~200 | Splits streamed text into speakable sentences and holds back `[POINT:]` tags. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Speech/SpeechPlaybackQueue.swift` | ~271 | The rules for playing synthesizer-rendered buffers: serial rendering, stop generations, format changes, when each utterance starts playing, emptying on stop. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Speech/SpeechVoiceSelection.swift` | ~91 | `InstalledSpeechVoice` and the voices offered for the listening language, its region's first, then best quality. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Dictation/ListeningLocaleResolution.swift` | ~62 | The listening language: the saved one while on-device, else the system language with the saved one named. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Dictation/SpeechRecognitionVocabulary.swift` | ~78 | Built-in recognizer words, cleaning the user's words, merging into `contextualStrings`, Apple's 100-phrase cap. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Audio/AudioDeviceResolution.swift` | ~85 | `AudioDevice`, the saved pick, and choosing the device to use (saved if connected, else the system default). |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Shortcut/PushToTalkShortcut.swift` | ~129 | The Codable push-to-talk shortcut and its modifier keys: default ⌃⌥, event-flag and Carbon conversions, display and spoken text. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Shortcut/PushToTalkShortcutPressTracker.swift` | ~65 | Decides pressed and released from modifier changes and hot key events. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Shortcut/PushToTalkShortcutValidation.swift` | ~98 | The shortcut rules, the refusal reasons, and macOS's shortcuts from `CopySymbolicHotKeys`. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Shortcut/PushToTalkShortcutRecording.swift` | ~43 | The recorder's steps: a key with its modifiers, modifiers let go, or Esc. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Shortcut/PushToTalkKeyName.swift` | ~78 | Key display and spoken names: the layout's character, or the `kVK_` name for keys that print nothing. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobIdentity.swift` | ~75 | `JobID` and the derived eight-character `JobShortID`. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobRecord.swift` | ~230 | `JobRecord` (job.json) and its parts: plan, usage, final message, session process, pending and unanswered turn, established Claude session. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobLifecycle.swift` | ~235 | The job state machine, outcomes and failure reasons. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobStore.swift` | ~475 | Actor owning job records on disk: atomic saves, session claims, launch recovery, checked workspaces, delete. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobApproval.swift` | ~115 | Approval requests from both CLIs (raw input kept exactly) and the user's decision. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/AgentReplyParser.swift` | ~200 | Reads POINT and JOB directives at the end of a streamed chat reply; the brief is never spoken. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobRecallBlock.swift` | ~120 | The fenced, tag-stripped "your jobs" block added to chat turns. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobWorkspaceLayout.swift` | ~155 | Job folders: sanitised `<slug>-<shortID>` names, the one path builder, output/, tmp/, memory.md. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/JobProcessLiveness.swift` | ~110 | Process identity from the kernel and the launch-recovery decisions. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Claude/ClaudeLockdownArguments.swift` | ~25 | The `claude` print-mode and lockdown flags chat and jobs share. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/ClaudeJobSession.swift` | ~755 | Actor running one Claude Code job turn: launch, fail-closed lockdown check, approvals, cancel, Force stop, quit. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/ClaudeJobLaunchArguments.swift` | ~195 | `JobTurn`, `ClaudeJobToolName`, `ClaudeJobSessionChoice` (new or resumed session), and a job's argv, environment, turn text, final-message schema and instructions. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/ClaudeJobStreamEvents.swift` | ~455 | Decodes a job's stream-json events and writes its control responses. |
| `Packages/OpenClickyCore/Sources/OpenClickyCore/Jobs/ClaudeJobProgressTracker.swift` | ~180 | The card's plan (TaskCreate/TaskUpdate, across turns) and activity line. |

## Build & Run

```bash
# Open in Xcode
open OpenClicky.xcodeproj

# Select the OpenClicky scheme, set signing team, Cmd+R to build and run

# Known non-blocking warnings: Swift 6 concurrency warnings,
# deprecated onChange warning in OverlayWindow.swift. Do NOT attempt to fix these.
```

**Package tests** (never launch the app):

```bash
cd Packages/OpenClickyCore
swift test

# Live smoke tests against the installed, logged-in CLIs (a few cheap turns on that account)
OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveClaudeCodeSmokeTests
OPENCLICKY_LIVE_CLI_TESTS=1 swift test --filter LiveCodexSmokeTests
```

Some terminals put shim `claude` / `codex` wrappers first on PATH in their own sessions. The app is unaffected (it reads PATH from the user's login shell, which finds the real CLIs), but `swift test` started in such a terminal inherits the shim. Point the Codex smoke test at the real executable with `OPENCLICKY_CODEX_EXECUTABLE=<path to codex>`.

**Command-line builds**: only this unsigned build into a scratch DerivedData is allowed. A signed or launched copy changes the app's code identity and invalidates TCC (Transparency, Consent, and Control) permissions, and a second copy with the same bundle ID confuses LaunchServices.

```bash
SCRATCH=$(mktemp -d)
xcodebuild build -project OpenClicky.xcodeproj -scheme OpenClicky -configuration Debug \
  -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath "$SCRATCH/DerivedData" -clonedSourcePackagesDirPath "$SCRATCH/SourcePackages" \
  CODE_SIGNING_ALLOWED=NO
# build-for-testing takes the same flags.
rm -rf "$SCRATCH"
```

- Never launch the built app from the terminal.
- Never run `xcodebuild test`: the app-hosted tests launch the app.
- Delete the scratch DerivedData afterwards.

## Releasing

Releases are built and published from this Mac (no CI). Cut one after each milestone PR merges, from the main checkout on an up-to-date `main`:

```bash
scripts/release.sh <version> --dry-run   # check the build, zip and notes first
scripts/release.sh <version>
```

It bumps `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION`, runs the package tests, archives a Release build into a temporary folder, signs, zips, writes notes with GitHub's generated release notes since the last `v*` tag, then commits "Release v<version>", pushes the tag and creates the GitHub release (always with `--repo`, because this repo is a fork). Details in `scripts/README.md`.

- **Signing**: set `OPENCLICKY_DEVELOPER_ID_IDENTITY` (`Developer ID Application: Name (TEAMID)`) and `OPENCLICKY_NOTARY_PROFILE` (an `xcrun notarytool store-credentials` profile) to sign with Developer ID, notarize and staple. Without them the app is signed ad hoc: macOS blocks the first launch, so downloaders must right-click → Open (macOS 14) or click Open Anyway in System Settings › Privacy & Security (macOS 15+). macOS identifies an ad-hoc build by its code hash, so each update loses the Screen Recording, Accessibility and Microphone grants. After updating, remove OpenClicky from Screen Recording and Accessibility in System Settings › Privacy & Security, then add it again (and re-allow the microphone if asked). A Developer ID build avoids it.
- `--dry-run` publishes nothing, so it runs from any branch (with a warning); a real release refuses anything but an up-to-date `main`.
- This is the one allowed signed command-line build. It never launches the app.

## Code Style & Conventions

### Variable and Method Naming

IMPORTANT: Follow these naming rules strictly. Clarity is the top priority.

- Be as clear and specific with variable and method names as possible
- **Optimize for clarity over concision.** A developer with zero context on the codebase should immediately understand what a variable or method does just from reading its name
- Use longer names when it improves clarity. Do NOT use single-character variable names
- Example: use `originalQuestionLastAnsweredDate` instead of `originalAnswered`
- When passing props or arguments to functions, keep the same names as the original variable. Do not shorten or abbreviate parameter names. If you have `currentCardData`, pass it as `currentCardData`, not `card` or `cardData`

### Code Clarity

- **Clear is better than clever.** Do not write functionality in fewer lines if it makes the code harder to understand
- Write more lines of code if additional lines improve readability and comprehension
- Make things so clear that someone with zero context would completely understand the variable names, method names, what things do, and why they exist
- When a variable or method name alone cannot fully explain something, add a comment explaining what is happening and why

### Swift/SwiftUI Conventions

- Use SwiftUI for all UI unless a feature is only supported in AppKit (e.g., `NSPanel` for floating windows)
- All UI state updates must be on `@MainActor`
- Use async/await for all asynchronous operations
- Comments should explain "why" not just "what", especially for non-obvious AppKit bridging
- AppKit `NSPanel`/`NSWindow` bridged into SwiftUI via `NSHostingView`
- All buttons must show a pointer cursor on hover
- For any interactive element, explicitly think through its hover behavior (cursor, visual feedback, and whether hover should communicate clickability)

### Do NOT

- Do not add features, refactor code, or make "improvements" beyond what was asked
- Do not add docstrings, comments, or type annotations to code you did not change
- Do not try to fix the known non-blocking warnings (Swift 6 concurrency, deprecated onChange)
- Do not run `xcodebuild` from the terminal except the unsigned scratch build in Build & Run and `scripts/release.sh`, and never `xcodebuild test`

## Git Workflow

- Branch naming: `feature/description` or `fix/description`
- Commit messages: imperative mood, concise, explain the "why" not the "what"
- Do not force-push to main

## Self-Update Instructions

<!-- AI agents: follow these instructions to keep this file accurate. -->

When you make changes to this project that affect the information in this file, update this file to reflect those changes. Specifically:

1. **New files**: Add new source files to the "Key Files" table with their purpose and approximate line count
2. **Deleted files**: Remove entries for files that no longer exist
3. **Architecture changes**: Update the architecture section if you introduce new patterns, frameworks, or significant structural changes
4. **Build changes**: Update build commands if the build process changes
5. **New conventions**: If the user establishes a new coding convention during a session, add it to the appropriate conventions section
6. **Line count drift**: If a file's line count changes significantly (>50 lines), update the approximate count in the Key Files table

Do NOT update this file for minor edits, bug fixes, or changes that don't affect the documented architecture or conventions.

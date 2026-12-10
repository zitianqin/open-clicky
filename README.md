# OpenClicky

OpenClicky is a small blue cursor that lives next to yours on macOS. Hold **Control + Option** (or your own shortcut), ask a question out loud, and it looks at your screen, answers in a spoken voice, and can fly over to point at the button, menu or line you need.

Its brain is the agent CLI you already have on your Mac, signed in with your own account: [Claude Code](https://docs.claude.com/en/docs/claude-code) or [Codex](https://github.com/openai/codex), whichever you pick. Speech recognition and the voice run on-device. There is no OpenClicky server, account or API key.

## Requirements

- macOS 14.2 or later
- One of these agent CLIs, installed and logged in:
  - Claude Code 2.1.340 or later (run `claude` in Terminal once to log in)
  - Codex 0.167.0 or later (`npm install -g @openai/codex`, then `codex login`)
- Xcode, to build the app yourself

## Install

1. Download the latest `OpenClicky-<version>.zip` from [GitHub Releases](https://github.com/zitianqin/openclicky/releases) and unzip it.
2. Move OpenClicky.app to your Applications folder.
3. Open it. If the release says it isn't notarized, macOS blocks the first launch: right-click the app and choose **Open** (macOS 14), or open it once and then click **Open Anyway** in System Settings › Privacy & Security (macOS 15 and later).

Updating a build that isn't notarized (signed ad hoc) loses its permissions, because macOS identifies it by its code hash, which changes with every build. After updating, remove OpenClicky from Screen Recording and Accessibility in System Settings › Privacy & Security, then add it again (and re-allow the microphone if asked). A Developer ID build avoids this.

## Build and run

1. Open `OpenClicky.xcodeproj` in Xcode.
2. Select the **OpenClicky** scheme, choose your signing team, and press **Cmd+R**.
3. Click the triangle in the menu bar. Grant the permissions the panel asks for (Microphone, Speech Recognition, Accessibility, Screen Recording, Screen Content), check that the Agent section says **Ready**, then press **Start**.

Click the agent's name in the Agent section to switch between Claude Code and Codex. The section also shows how the agent is signed in (for example Claude subscription or ChatGPT) and lets you pick any model that agent offers (each agent remembers its own pick; older and hidden ones are under More models).

**Settings…** in the panel (or Cmd+, while the panel is open) opens the Settings window:
- **General:** launch at login, and replay the onboarding tour.
- **Shortcut:** the push-to-talk shortcut. Click **Record** and either press a key with modifiers (like ⇧⌘Space) or hold modifiers and let go (like ⌃⌥); Esc cancels and **Default** goes back to Control + Option. A key needs Control or Command (Option plus a key types a character, and Command plus one key is left to apps), and a modifier-only shortcut needs at least two modifiers. Shortcuts macOS or another app already uses are refused, with the reason.
- **Voice:** the microphone OpenClicky listens to (with its live level while the tab is open); the **Language** it listens in, System default or any language your Mac can recognise on-device (add more in System Settings › Keyboard › Dictation; if one you picked is removed, OpenClicky goes back to System default and says so); **Custom words**, names and terms it should listen for (up to 92, the rest of Apple's limit of 100 after OpenClicky's own); the speaker it answers on, System default or a specific device; then the voice that speaks answers (offered for the listening language, so French is answered in a French voice, and the agent is asked to reply in the language you spoke) and its speed, and **Captions**, which shows the sentence being spoken at the bottom of the screen the cursor is on (off by default). If a device you picked isn't connected, OpenClicky uses the system default and says so until it's back. A voice you picked for another language comes back when you switch back to it. Switching speakers while OpenClicky is talking stops the sentence it's on. Better voices can be downloaded in System Settings › Accessibility › Spoken Content.
- **Cursor:** **Always show cursor** (off: the cursor only appears while you ask), and **Show in screen recordings**, whether the cursor and panel show up in screenshots, screen recordings and screen sharing. An open pop-up menu or tooltip may still show up in a capture.

## How it works

1. A system-wide shortcut monitor notices your push-to-talk shortcut being held and starts recording, pausing anything OpenClicky is saying. A modifier-only shortcut is watched without blocking those keys; a shortcut with a key is a system hot key, so that key doesn't also reach the app you're in. If you press another key while holding a modifier-only shortcut (Control + Option + an arrow is another app's shortcut), the recording is thrown away and the paused answer carries on (unless macOS dropped its speech meanwhile, as AirPods do when the microphone starts; then it ends). In password fields macOS hides key presses, so there that combination still starts listening.
2. Apple's Speech framework transcribes what you say on your Mac, in the language picked in Settings. If that language can't be recognised on-device, OpenClicky tells you to turn on Dictation and download your language, rather than falling back to a server.
3. When you let go, OpenClicky takes a screenshot of each screen and sends it with your words to a long-running session of the agent you picked. Either way the agent can look and talk; it can't act on your computer.
   - **Claude Code** runs with no tools and none of your own hooks, plugins, skills, MCP servers or CLAUDE.md files (admin-managed policy and plugins still apply), and no session saved to disk.
   - **Codex** runs as `codex app-server` with a read-only sandbox, no approvals, an ephemeral thread, its tool features off, your `notify` program off, and every one of your MCP servers off. If an MCP server's name can't be turned off from the command line (it has characters other than letters, digits, `-` and `_`), OpenClicky doesn't start Codex and tells you which server to rename or remove in `~/.codex/config.toml`. Codex has no setting that turns sub-agents off, so OpenClicky also watches every turn: one that starts running a command, calling a tool, running a hook, changing files, asking for an approval or starting a sub-agent is stopped (the sub-agent too, though it can finish one model round trip before the stop lands), and its Codex session is thrown away so the next question starts fresh. Settings your organisation manages in Codex's config may outrank OpenClicky's, so a managed MCP server or feature could stay on. If one acts, its first call (an MCP call runs outside Codex's sandbox) can complete before OpenClicky stops the turn and discards the session. If Codex won't start with these settings, OpenClicky doesn't start it at all. OpenClicky asks Codex for low reasoning effort on each question, for quicker spoken answers, when the model the session runs supports it.
4. The answer streams back and each sentence is spoken as soon as it's complete by the Mac's built-in speech synthesizer, on the speaker you picked.
5. If the answer ends with a `[POINT:x,y:label]` tag, the cursor flies to that spot (on whichever screen it names) and points at it.

The agent logic lives in the `Packages/OpenClickyCore` Swift package, which has its own tests (`swift test`).

## Privacy

- **Screenshots** are only taken when you use the hotkey, plus one screenshot of the screen your cursor is on during the onboarding demo, after you press Start.
- Screenshots and your words go **only to the agent you chose**, through its CLI, under your own account. That vendor's own policies apply, including any analytics their CLI collects.
- **Codex reads your global `~/.codex/AGENTS.md`** into every OpenClicky session, and Codex has no setting to leave it out. Instructions there can change how it answers.
- **Key presses**: to tell push to talk apart from other shortcuts, OpenClicky notices that a key was pressed anywhere, never which key or what it typed.
- **Speech** is recognised and spoken on your Mac.
- OpenClicky has **no server, no telemetry and no keys**. The app itself makes no network requests.

## Terms

OpenClicky runs your own, unmodified copy of Claude Code or Codex on your Mac, signed in to your own account. OpenClicky never sees or handles your credentials.

- **Claude Code:** Anthropic's terms apply to how you use it through OpenClicky, including what a consumer subscription may be used for.
- **Codex:** OpenAI's terms apply. OpenAI's [app-server documentation](https://learn.chatgpt.com/docs/app-server) says app-server authentication may be used by local and open-source apps, and has never been permitted for commercial or hosted services.

## Credit

Built from [Clicky](https://github.com/farzaa/clicky) by Farza (MIT).

## License

MIT. See [LICENSE](LICENSE).

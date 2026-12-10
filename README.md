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

Click the agent and model in the Agent section (for example "Claude Code · Sonnet") to switch between Claude Code and Codex or pick any model that agent offers (each agent remembers its own pick; older and hidden ones are under More models). The same menu is under the message box in the shelf. Changing the model keeps the conversation; switching agent starts a new one. The section also shows how the agent is signed in (for example Claude subscription or ChatGPT).

**Settings…** in the panel (or Cmd+, while the panel is open) opens the Settings window:
- **General:** launch at login, and replay the onboarding tour.
- **Shortcut:** the **Push to talk**, **Dictate** and **Open Message** shortcuts. Click **Record** and either press a key with modifiers (like ⇧⌘Space) or hold modifiers and let go (like ⌃⌥); Esc cancels. **Default** puts push to talk back on Control + Option; dictation and Open Message are off until you record a shortcut, and **Clear** turns them off again. A key needs Control or Command (Option plus a key types a character, and Command plus one key is left to apps), and a modifier-only shortcut needs at least two modifiers. Shortcuts macOS or another app already uses are refused, with the reason, and so are two shortcuts where holding one would also start the other (like ⌃⌥ and ⌃⌥⇧).
- **Voice:** the microphone OpenClicky listens to (with its live level while the tab is open); the **Language** it listens in, System default or any language your Mac can recognise on-device (add more in System Settings › Keyboard › Dictation; if one you picked is removed, OpenClicky goes back to System default and says so); **Custom words**, names and terms it should listen for (up to 92, the rest of Apple's limit of 100 after OpenClicky's own); the speaker it answers on, System default or a specific device; then the voice that speaks answers (offered for the listening language, so French is answered in a French voice, and the agent is asked to reply in the language you spoke) and its speed, and **Captions**, which shows the sentence being spoken at the bottom of the screen the cursor is on (off by default), and **Stay quiet during calls** (on by default; see below). If a device you picked isn't connected, OpenClicky uses the system default and says so until it's back. A voice you picked for another language comes back when you switch back to it. Switching speakers while OpenClicky is talking stops the sentence it's on. Better voices can be downloaded in System Settings › Accessibility › Spoken Content.
- **Cursor:** **Always show cursor** (off: the cursor only appears while you ask), and **Show in screen recordings**, whether the cursor and panel show up in screenshots, screen recordings and screen sharing. An open pop-up menu or tooltip may still show up in a capture.
- **Jobs:** **Autonomy** for new background jobs (see below), and **Job sounds** and **Speak job updates**.

## How it works

1. A system-wide shortcut monitor notices your push-to-talk shortcut being held and starts recording, pausing anything OpenClicky is saying. A modifier-only shortcut is watched without blocking those keys; a shortcut with a key is a system hot key, so that key doesn't also reach the app you're in. If you press another key while holding a modifier-only shortcut (Control + Option + an arrow is another app's shortcut), the recording is thrown away and the paused answer carries on (unless macOS dropped its speech meanwhile, as AirPods do when the microphone starts; then it ends). In password fields macOS hides key presses, so there that combination still starts listening.
2. Apple's Speech framework transcribes what you say on your Mac, in the language picked in Settings. If that language can't be recognised on-device, OpenClicky tells you to turn on Dictation and download your language, rather than falling back to a server.
3. When you let go, OpenClicky takes a screenshot of each screen and sends it with your words to a long-running session of the agent you picked. Either way the agent can look and talk; it can't act on your computer.
   - **Claude Code** runs with no tools and none of your own hooks, plugins, skills, MCP servers or CLAUDE.md files (admin-managed policy and plugins still apply), and no session saved to disk.
   - **Codex** runs as `codex app-server` with a read-only sandbox, no approvals, an ephemeral thread, its tool features off, your `notify` program off, and every one of your MCP servers off. If an MCP server's name can't be turned off from the command line (it has characters other than letters, digits, `-` and `_`), OpenClicky doesn't start Codex and tells you which server to rename or remove in `~/.codex/config.toml`. Codex has no setting that turns sub-agents off, so OpenClicky also watches every turn: one that starts running a command, calling a tool, running a hook, changing files, asking for an approval or starting a sub-agent is stopped (the sub-agent too, though it can finish one model round trip before the stop lands), and its Codex session is thrown away so the next question starts fresh. Settings your organisation manages in Codex's config may outrank OpenClicky's, so a managed MCP server or feature could stay on. If one acts, its first call (an MCP call runs outside Codex's sandbox) can complete before OpenClicky stops the turn and discards the session. If Codex won't start with these settings, OpenClicky doesn't start it at all. OpenClicky asks Codex for low reasoning effort on each question, for quicker spoken answers, when the model the session runs supports it.
4. The answer streams back and each sentence is spoken as soon as it's complete by the Mac's built-in speech synthesizer, on the speaker you picked.
5. If the answer ends with a `[POINT:x,y:label]` tag, the cursor flies to that spot (on whichever screen it names) and points at it. A `[NEXT:…]` tag after it holds two or three things you might say next, shown as buttons (never spoken). A `[JOB:…]` tag after those starts, continues or cancels a background job; nothing from that tag on is spoken.

### The shelf

On a Mac with a notch, OpenClicky lives in a black pill that hugs the notch: it widens a little to one side to show when it's listening, thinking or speaking (left), how many background jobs are working, or an amber dot when one needs you (right), and shows its edge when you point at it. After a spoken answer, the answer drops down from under the notch with its suggestions (during a call, when answers are shown rather than spoken, it stays in the caption instead); click one to ask it (it's sent exactly as written, with a fresh screenshot, and answered aloud). Click the pill (or the answer) to open the whole shelf: the conversation so far, the job cards, **Stop**, **Copy** on each answer and **New chat**, which makes the agent forget the conversation. Esc or a click anywhere else closes it; so does your next push to talk, for a dropped-down answer. A job that needs you opens it by itself, without taking your keyboard. On a Mac without a notch the shelf sits in the top-right corner, where it shows the job cards and the latest answer. The conversation is kept only in memory, and switching agent starts a new one. The shelf shows on every Space and over full-screen apps, and follows **Show in screen recordings**.

To type instead of talk, click the pill, click **Message** in the menu bar panel (the way back to the conversation on a Mac without a notch), or press your **Open Message** shortcut: the shelf opens with the cursor in the message box. Return sends, Shift-Return starts a new line, and Esc closes the shelf and keeps what you typed. Your app stays in front, menu bar and all. A typed question gets the same screenshots as a spoken one, so the cursor can still point, but its answer is shown, not spoken; click **Read aloud** under it to hear it. While an answer is coming in, **Send** becomes **Stop**, and pressing Return with a new message replaces it. Typed and spoken questions share one conversation. Under the message box, the agent and model menu switches either.

### Stay quiet during calls

While another app is recording from a microphone, OpenClicky treats it as a call: a FaceTime, Zoom or Meet call, a voice memo, or anything else capturing audio. Its own push to talk and dictation never count. During a call, answers (and spoken error messages) aren't spoken: each one shows as text at the bottom of the screen, even with Captions off, until you ask something else or click anywhere. A long answer scrolls by itself to keep its newest sentence in view. If OpenClicky's cursor can't be shown yet (setup isn't finished), answers are still spoken, so they aren't lost. If a call starts while OpenClicky is talking, it stops talking and shows the whole answer instead; it doesn't pick the answer back up after the call. An answer that started silently stays silent to its end. Push to talk and dictation still work during a call. The menu bar panel says which app is using the microphone ("Quiet while Zoom uses the microphone"). A web page's call shows as "a web page" in Safari. Turn it off in Settings › Voice.

### Dictate anywhere

Hold your dictation shortcut in any app, speak, and let go: what you said is typed into the field that had focus when you pressed, without asking the agent. Pressing it pauses anything OpenClicky is saying, so the microphone doesn't type its voice; once you've held it, that answer ends, and a tap lets it carry on. While you speak the cursor shows its waveform with a pen. A quick tap does nothing.

- **How it's typed:** OpenClicky puts the text on the clipboard and presses ⌘V for you (the V key your keyboard layout uses), once you've let go of every modifier key. It's one paste, so one Undo takes it out. A space is added after a word (but not next to Chinese, Japanese, Thai or other text written without spaces), and mid-sentence the recognizer's full stop is dropped, when the app says what comes before the cursor. Capitals are kept, since a name's can't be told from a sentence's.
- **Your clipboard:** once the app has read the paste (OpenClicky checks 0.4 s after pressing ⌘V), it puts back what was on your clipboard, unless something else changed the clipboard meanwhile. You can start the next dictation straight away; it puts your clipboard back the same way. A copied password (marked concealed by your password manager) is never put back, so it can't return after the password manager cleared it. Only plain clipboard contents come back: a file an app only promised to provide (as some apps do when you copy a photo or an attachment) isn't restored. On macOS 15.4 and later this needs OpenClicky allowed to always read the clipboard, in System Settings › Privacy & Security; otherwise what you said stays on the clipboard after the paste. Clipboard managers are asked not to save the text passing through, including when it's left on the clipboard.
- **When it can't paste:** if focus moved to another app or window or into a password field, nothing could take text, you pressed a key before the paste, or the app didn't take the paste in time, the text is left on the clipboard (replacing what was there) and the cursor says "Copied. Press ⌘V to paste".
- **Password fields** are refused: the cursor says "Can't dictate into password fields" and what was recorded is thrown away.
- **Secure input** (on while a password field has focus, in Terminal with Secure Keyboard Entry, and at a `sudo` password prompt) hides key presses from OpenClicky's keyboard watch, so a key you press after letting go may not hold the paste back. Dictation still goes ahead, unless the focused field is itself a password field; a terminal's password prompt isn't one, so don't dictate into it.

### Background jobs

With Claude Code as the agent, you can ask for bigger work to happen in the background ("put together a comparison of these three tents"). Claude says what it's starting, and a card in the shelf shows the job's plan as it works, then its summary and the files it wrote. Up to three jobs run at once; more wait their turn. Ask "how's the report going?" or "add a section on prices" and Claude answers from, or adds to, the jobs it knows about.

- **What a job can do:** read and write files in its own new folder, `~/OpenClicky Jobs/<job>`, search and fetch the web, and keep a plan. With Settings › Jobs › Autonomy on **Ask me each time** (the default), every web search and fetch asks you first on the card, every time (the card shows the full address, its host on its own line, and any hidden characters as visible codes). Allow once and Deny are click-only, so a stray Return can't approve anything. On **Deny and carry on**, nothing asks: the job has no web tools at all and carries on without the web, so it never waits for you. OpenClicky's assistant knows which jobs can't use the web and says so before starting one that would need it. A job keeps the setting it started with, follow-ups and Resume included. Either way the card lists what the job's last turn was refused (**Refused**), including anything it tried outside its folder.
- **Routine runs have a third setting, Search without asking:** web searches run without asking, but the job can't fetch or open pages, so only its search queries leave your Mac. A query can still carry anything the job has seen (its instructions, what it read), and a page it read could steer it to. It's never offered for jobs you start yourself, and Claude can't add work to such a run. A routine can also have a spending limit per turn; a run that reaches it stops and fails, and can go slightly over, since Claude Code checks the limit after each request. A run is normally one turn; Resume on its card starts another with a fresh limit.
- **What it can't do:** see your screen, run commands, or open, read or change your own files, repos, apps, mail or accounts. It sees only the brief Claude wrote for it.
- **It's a Claude Code session:** under your Claude account and usage limits, with the model picked for Claude Code in the panel. Run `claude --resume` in a job's folder to see its session.
- **Keep the Mac awake:** OpenClicky keeps it from idle-sleeping while a job runs, but closing the lid still sleeps it. Quitting OpenClicky stops running jobs; their cards offer Resume next time.
- **Updates:** when a job needs you, is done or fails, OpenClicky plays a short system sound and says one line ("“Tent comparison” is done." and the job's summary); a job starting or being cancelled plays only the sound. They wait while you're talking or an answer is playing (a routine's also wait while your displays are asleep or you've switched to another user, so its result isn't said to an empty room); they're shown instead of spoken during calls, and go to VoiceOver. Turn them off with **Job sounds** and **Speak job updates** in Settings › Jobs.
- **Routines:** a routine starts a new background job on a schedule (every day or every weekday at a time, or every few hours). Set them up in Settings › Routines: **New routine** asks for a title, the instructions, when it repeats, its autonomy (Deny and carry on, the default; Search without asking; or Ask me each time, which waits for you) and an optional limit per turn (whole cents). Each row shows the schedule, the last run (click it to see its card) and roughly what it cost, with a switch, **Run now**, **Edit** and **Delete**. **Routines only run while OpenClicky is open and the Mac is awake:** nothing runs while OpenClicky is quit or the Mac is asleep. A run that was due while it was asleep or quit runs once when it's back, if that's within half the routine's interval (12 hours for a daily one); older ones are skipped. A due run waits for a network connection. A run's card says **Routine ·** and its name, replaces the routine's previous card, and starts without a sound; its result is announced like any job's. A routine whose runs fail three times in a row pauses itself and says so. Routines run on Claude Code even while Codex is the chat agent.
- **Routines by voice:** ask Claude for something recurring, like "every weekday at 8, write me a summary of …" or "every 3 hours, tidy …", and it sets up a routine. Settings › Routines opens on it, showing what you asked for and the instructions Claude wrote. It doesn't run until you click **Turn on**, and it can't use the web until you change its autonomy there, because the instructions came from Claude and could have been nudged by a page it read. Say "pause my …" to pause one that's on; turning routines on, editing and deleting are done in Settings. If Claude can't tell when it should run (it understands every day or every weekday at a time, or every 1 to 24 hours), nothing is created. This needs Claude Code as the chat agent.
- **A morning briefing:** in Settings › Routines, click **Add morning briefing**. It's added switched off, set for weekdays at 8:00 with Search without asking. Click **Edit**, put your topics and city in the instructions (with no city it leaves the weather out), change the time if you like, and save; then switch it on. **Run now** tries it straight away.
- **Files it reports** can only be shown in Finder, never opened from the card, and only when they're inside the job's folder.
- **Web pages can steer Claude:** a job's result, which may repeat text from pages it read, is shown to Claude in later turns, so a page could talk it into adding to or cancelling another of your jobs. OpenClicky says the job's name out loud when it does, and the card shows what was added.
- Jobs are off while Codex is the agent (existing jobs keep their cards), and while another copy of OpenClicky is running.
- **Skills** (instructions a job can follow, such as turning meeting notes into action items) are off by default; turn them on in Settings › Skills. Every new job gets a copy of each skill that's on, under `skills/` in its folder, and reads it like any file; a skill can't run anything or allow anything on its own. Claude in the chat only learns the names of the skills that are on, so it knows when a job could use one. OpenClicky ships two skills from [Hermes Agent](https://github.com/NousResearch/hermes-agent) (MIT), unmodified; their licences are in `THIRD_PARTY_NOTICES.md` inside the app.
- **Your own skills:** in Settings › Skills, click **Open** next to Your skills folder (`~/Library/Application Support/OpenClicky/Skills`), add a folder named like the skill, and put a `SKILL.md` in it that starts with:
  ```
  ---
  name: my-skill
  description: What it does and when a job should use it, on one line.
  ---
  ```
  then the instructions. Come back to Settings and turn it on. A skill can't be used, and the tab says why, if: its `name` isn't lowercase letters, digits and dashes (up to 64) or doesn't match its folder; its description is missing, longer than 1024 characters, more than one line or has hidden characters; it declares `allowed-tools` or `hooks`; it contains a link (symlink) anywhere; or it's over 64 files, 2 MB, 4 folders deep, or a `SKILL.md` over 256 KB. Two skills with the same name (yours and a bundled one included) are both refused until one is renamed. Scripts in a skill never run: jobs have no shell.

The agent logic lives in the `Packages/OpenClickyCore` Swift package, which has its own tests (`swift test`).

## Privacy

- **Screenshots** are only taken when you use the push-to-talk hotkey (never for dictation), plus one screenshot of the screen your cursor is on during the onboarding demo, after you press Start.
- Screenshots and your words go **only to the agent you chose**, through its CLI, under your own account. A background job gets only the brief Claude wrote for it, which may quote what was on your screen. That vendor's own policies apply, including any analytics their CLI collects.
- **Codex reads your global `~/.codex/AGENTS.md`** into every OpenClicky session, and Codex has no setting to leave it out. Instructions there can change how it answers.
- **Key presses**: to tell push to talk apart from other shortcuts, and to hold back a dictation's paste once you start typing, OpenClicky notices that a key was pressed anywhere, never which key or what it typed.
- **Dictation** reads, with Accessibility, which app and window has focus, whether the field is a password field, and up to 16 characters before the cursor (to space and capitalise the text). None of it is stored or logged.
- **Speech** is recognised and spoken on your Mac.
- **Calls**: to stay quiet during calls, OpenClicky asks macOS which apps are recording from a microphone and looks up their names, including the parent processes of a helper that records for an app, to find which app it belongs to. It only learns that an app is recording, never any audio. App identifiers are written only to the private part of the system log.
- OpenClicky has **no server, no telemetry and no keys**. The app itself makes no network requests.

## Terms

OpenClicky runs your own, unmodified copy of Claude Code or Codex on your Mac, signed in to your own account. OpenClicky never sees or handles your credentials.

- **Claude Code:** Anthropic's terms apply to how you use it through OpenClicky, including what a consumer subscription may be used for.
- **Codex:** OpenAI's terms apply. OpenAI's [app-server documentation](https://learn.chatgpt.com/docs/app-server) says app-server authentication may be used by local and open-source apps, and has never been permitted for commercial or hosted services.

## Credit

Built from [Clicky](https://github.com/farzaa/clicky) by Farza (MIT).

Bundled skills from [Hermes Agent](https://github.com/NousResearch/hermes-agent) by Nous Research and its contributors (MIT). See `Packages/OpenClickyCore/Sources/OpenClickyCore/Resources/BundledSkills/THIRD_PARTY_NOTICES.md`.

## License

MIT. See [LICENSE](LICENSE).

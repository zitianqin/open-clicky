# OpenClicky

OpenClicky is a small blue cursor that lives next to yours on macOS. Hold **Control + Option**, ask a question out loud, and it looks at your screen, answers in a spoken voice, and can fly over to point at the button, menu or line you need.

Its brain is the agent CLI you already have on your Mac, signed in with your own account. Today that's [Claude Code](https://docs.claude.com/en/docs/claude-code); Codex support is coming. Speech recognition and the voice run on-device. There is no OpenClicky server, account or API key.

## Requirements

- macOS 14.2 or later
- Claude Code installed and logged in (run `claude` in Terminal once to log in)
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

The Agent section also shows how Claude Code is signed in, lets you pick any model your Claude Code offers, and lets you choose the voice. Better voices can be downloaded in System Settings › Accessibility › Spoken Content.

## How it works

1. A system-wide shortcut monitor notices Control + Option being held and starts recording.
2. Apple's Speech framework transcribes what you say on your Mac. If your language can't be recognised on-device, OpenClicky tells you to turn on Dictation and download your language, rather than falling back to a server.
3. When you let go, OpenClicky takes a screenshot of each screen and sends it with your words to a long-running Claude Code session started with no tools, none of your own hooks, plugins or CLAUDE.md files (admin-managed policy still applies), and no session saved to disk. Claude Code can look and talk; it can't act on your computer.
4. The answer streams back and each sentence is spoken as soon as it's complete, using the Mac's built-in speech synthesizer.
5. If the answer ends with a `[POINT:x,y:label]` tag, the cursor flies to that spot (on whichever screen it names) and points at it.

The agent logic lives in the `Packages/OpenClickyCore` Swift package, which has its own tests (`swift test`).

## Privacy

- **Screenshots** are only taken when you use the hotkey, plus one screenshot of the screen your cursor is on during the onboarding demo, after you press Start.
- Screenshots and your words go **only to the agent you chose**, through its CLI, under your own account. That vendor's own policies apply, including any analytics their CLI collects.
- **Speech** is recognised and spoken on your Mac.
- OpenClicky has **no server, no telemetry and no keys**. The app itself makes no network requests.

## Terms

OpenClicky runs your own, unmodified copy of Claude Code on your Mac, signed in to your own account. OpenClicky never sees or handles your credentials. Anthropic's terms apply to how you use Claude Code through it, including what a consumer subscription may be used for.

## Credit

Built from [Clicky](https://github.com/farzaa/clicky) by Farza (MIT).

## License

MIT. See [LICENSE](LICENSE).

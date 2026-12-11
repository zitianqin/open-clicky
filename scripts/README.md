# scripts

## release.sh

Builds, signs and publishes an OpenClicky release from this Mac. GitHub Actions isn't used.

```bash
scripts/release.sh 0.2.0 --dry-run   # build the zip and notes, publish nothing
scripts/release.sh 0.2.0             # release for real
```

Run it from the main checkout, on `main`, with a clean tree that matches `origin/main`. A real release refuses otherwise (a dry run only warns, so you can try it from a branch). It also refuses if the tag or release already exists, or if `gh` isn't logged in.

What it does, in order:

1. Sets `MARKETING_VERSION` to the version and `CURRENT_PROJECT_VERSION` to the previous release's build number + 1 (1 for the first release).
2. Checks load once and stops if the 1-minute load average is at or above 0.7 × the core count (retry later). Then runs `swift test` in `Packages/OpenClickyCore` (never the live CLI tests).
3. `xcodebuild archive`s a Release build into a temporary folder, and stops if the app lacks the bundled skills' `THIRD_PARTY_NOTICES.md` (inside `OpenClickyCore_OpenClickyCore.bundle`).
4. Signs inside-out: first the Mac apps helper (`Contents/MacOS/openclicky-mac-tools`) with its own entitlements (`OpenClickyMacTools/openclicky-mac-tools.entitlements`: Calendars and Contacts) and the browser bridge (`Contents/MacOS/openclicky-browser-bridge`) with none, both with the hardened runtime, then the app over them, keeping the app's entitlements. It stops unless each verifies (`codesign --verify --strict`), has the hardened runtime and is signed with exactly the expected entitlement keys, counted: the helper's read from its entitlements file with `plutil`, none for the bridge. Signs: with Developer ID, notarizes and staples if both `OPENCLICKY_DEVELOPER_ID_IDENTITY` (for example `Developer ID Application: Your Name (TEAMID)`) and `OPENCLICKY_NOTARY_PROFILE` (an `xcrun notarytool store-credentials` profile) are set; otherwise ad hoc, which means downloaders have to allow the app by hand the first time, and every update loses the Screen Recording, Accessibility and Microphone grants (macOS identifies an ad-hoc build by its code hash). After updating, remove OpenClicky from Screen Recording and Accessibility in System Settings › Privacy & Security, then add it again (and re-allow the microphone if asked).
5. Zips the app as `OpenClicky-<version>.zip` with a `.sha256`, and writes release notes: install steps, the minimum macOS read from the built app, a link to the README's Requirements at the tag, and GitHub's generated notes since the previous `v*` tag.
6. Commits "Release v<version>", tags it, pushes both, and creates the GitHub release on the repository `origin` points at. If the push is rejected (for example because `main` moved), it deletes the local tag and its own release commit so you can pull and rerun. If creating the release fails, it prints the commands to finish it.

The zip, checksum and notes stay in a temporary folder whose path is printed at the end. The build folder is deleted on exit, and the version change is undone if the script stops before committing.

`--dry-run` stops before step 6 and undoes the version change.

## vendor-hermes-skills.sh

Copies the [Hermes Agent](https://github.com/NousResearch/hermes-agent) skills that OpenClicky's background jobs can follow into the app, unmodified, and regenerates their licence notices.

```bash
scripts/vendor-hermes-skills.sh <full commit hash>
```

It fetches only `skills/` and `LICENSE` at that commit (git, into a temporary folder), checks every skill, prints `take` or `reject` with the reason for each, then replaces `Packages/OpenClickyCore/Sources/OpenClickyCore/Resources/BundledSkills/hermes/` with byte-for-byte copies of the skills it took, writes `hermes/source.json` (repository, commit, licence) and regenerates `BundledSkills/THIRD_PARTY_NOTICES.md` (each skill's upstream path and author, its own LICENSE word for word, and the Hermes Agent licence). The notices ship inside the app with the skills.

A skill is rejected when its frontmatter name isn't its folder name or its licence isn't MIT, it declares `allowed-tools` or `hooks`, it ships `scripts/`, a link, an executable or a hidden file, any of its Markdown has a shell code block, a code block with no language or a `~~~` fence, an inline shell command (`hermes skills install …` included), cron or git instructions, or names a Hermes tool a job has no counterpart for, or it is a port (adapted or ported from elsewhere) without its upstream licence file. `EXCLUDED_SKILL_NAMES` leaves out skills that pass but shouldn't ship, each with its reason (humanizer: it is based on and quotes Wikipedia, CC BY-SA 4.0). A grep that fails to read a file (exit 2) stops the run instead of counting as no match.

Afterwards, review the diff and run the package tests: `BundledSkillsLicenseTests` checks every bundled skill is usable, MIT and credited in the notices.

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
3. `xcodebuild archive`s a Release build into a temporary folder.
4. Signs: with Developer ID, notarizes and staples if both `OPENCLICKY_DEVELOPER_ID_IDENTITY` (for example `Developer ID Application: Your Name (TEAMID)`) and `OPENCLICKY_NOTARY_PROFILE` (an `xcrun notarytool store-credentials` profile) are set; otherwise ad hoc, which means downloaders have to allow the app by hand the first time, and every update loses the Screen Recording, Accessibility and Microphone grants (macOS identifies an ad-hoc build by its code hash). After updating, remove OpenClicky from Screen Recording and Accessibility in System Settings › Privacy & Security, then add it again (and re-allow the microphone if asked).
5. Zips the app as `OpenClicky-<version>.zip` with a `.sha256`, and writes release notes: install steps, the minimum macOS read from the built app, a link to the README's Requirements at the tag, and GitHub's generated notes since the previous `v*` tag.
6. Commits "Release v<version>", tags it, pushes both, and creates the GitHub release on the repository `origin` points at. If the push is rejected (for example because `main` moved), it deletes the local tag and its own release commit so you can pull and rerun. If creating the release fails, it prints the commands to finish it.

The zip, checksum and notes stay in a temporary folder whose path is printed at the end. The build folder is deleted on exit, and the version change is undone if the script stops before committing.

`--dry-run` stops before step 6 and undoes the version change.

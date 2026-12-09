# scripts

## release.sh

Builds, signs and publishes an OpenClicky release from this Mac. GitHub Actions isn't used.

```bash
scripts/release.sh 0.2.0 --dry-run   # build the zip and notes, publish nothing
scripts/release.sh 0.2.0             # release for real
```

Run it from the main checkout, on `main`, with a clean tree that matches `origin/main`. It refuses otherwise, or if the tag or release already exists, or if `gh` isn't logged in.

What it does, in order:

1. Sets `MARKETING_VERSION` to the version and `CURRENT_PROJECT_VERSION` to the previous release's build number + 1 (1 for the first release).
2. Runs `swift test` in `Packages/OpenClickyCore` (never the live CLI tests).
3. Waits while the 1-minute load is at or above the core count, then `xcodebuild archive`s a Release build into a temporary folder.
4. Signs: with Developer ID, notarizes and staples if both `OPENCLICKY_DEVELOPER_ID_IDENTITY` (for example `Developer ID Application: Your Name (TEAMID)`) and `OPENCLICKY_NOTARY_PROFILE` (an `xcrun notarytool store-credentials` profile) are set; otherwise ad hoc, which means downloaders have to allow the app by hand the first time.
5. Zips the app as `OpenClicky-<version>.zip` with a `.sha256`, and writes release notes from the PRs merged since the previous `v*` tag.
6. Commits "Release v<version>", tags it, pushes both, and creates the GitHub release on the repository `origin` points at.

The zip, checksum and notes stay in a temporary folder whose path is printed at the end. The build folder is deleted on exit, and the version change is undone if the script stops before committing.

`--dry-run` stops before step 6 and undoes the version change. `--allow-branch` (dry run only) skips the main checks so you can try the script from a branch.

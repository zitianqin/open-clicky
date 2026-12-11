# scripts

## release.sh

Builds, signs and publishes an OpenClicky release from this Mac. GitHub Actions isn't used.

```bash
OPENCLICKY_SIGNING_IDENTITY="OpenClicky Release Signing" scripts/release.sh 0.2.0 --dry-run   # build the zip, appcast and notes, publish nothing
OPENCLICKY_SIGNING_IDENTITY="OpenClicky Release Signing" scripts/release.sh 0.2.0             # release for real
```

Run it from the main checkout, on `main`, with a clean tree that matches `origin/main`. A real release refuses otherwise (a dry run only warns, so you can try it from a branch). It also refuses if the tag or release already exists, if `gh` isn't logged in, if the update-signing key below is missing or isn't the one in `OpenClicky/Info.plist`, if no signing identity is set (see Signing modes), or if `OPENCLICKY_SIGNING_IDENTITY` names no certificate in your Keychain.

### Update signing key

OpenClicky updates itself with [Sparkle](https://sparkle-project.org), run by the OpenClicky Updater app inside it, which reads the feed only if it is signed with OpenClicky's EdDSA key and installs an update only if its zip is. The private key lives only in the login Keychain of the Mac that releases (never in the repository); its public half is `SUPublicEDKey` in `OpenClicky/Info.plist`. Create it once:

```bash
# Sparkle's tools ship with the pinned Sparkle package; resolve it into a temporary folder.
sparkle_packages=$(mktemp -d)
xcodebuild -resolvePackageDependencies -project OpenClicky.xcodeproj -clonedSourcePackagesDirPath "$sparkle_packages"
"$sparkle_packages/artifacts/sparkle/Sparkle/bin/generate_keys"   # creates the key in your login Keychain and prints the public key
plutil -insert SUPublicEDKey -string "$("$sparkle_packages/artifacts/sparkle/Sparkle/bin/generate_keys" -p)" OpenClicky/Info.plist
rm -rf "$sparkle_packages"
```

Then commit the `Info.plist` change through a PR like any other. `generate_keys` keeps an existing key rather than replacing it; allow its Keychain prompts. Every app released since then trusts only this key, so **back it up** (`generate_keys -x <file>` exports it; keep the file somewhere safe, not in the repository) and, on another Mac, import it with `generate_keys -f <file>` instead of creating a new one. Sparkle installs an update when its EdDSA signature verifies against the running app's key, or its code signature matches the running app's designated requirement; with the EdDSA signature valid, a changed code signature is accepted as long as it's valid. So a certificate-signed release can replace an ad-hoc one, and a new certificate can replace a lost one, but a release signed with a different EdDSA key would only reach people whose code signature it also matches, and never anyone on an ad-hoc build.

What it does, in order:

1. Checks the repository, `gh` and that the tag is new. Then resolves the Swift packages, takes Sparkle's tools (`generate_keys`, `generate_appcast`, `sign_update`) from the pinned Sparkle package, and checks the update-signing key (`generate_keys -p`, which only reads it) is `OpenClicky/Info.plist`'s `SUPublicEDKey` and that `SUFeedURL` is this repository's `releases/latest/download/appcast.xml`. Then picks the signing mode (below), stopping if none is set.
2. Sets `MARKETING_VERSION` to the version and `CURRENT_PROJECT_VERSION` to the previous release's build number + 1 (1 for the first release), for the app and every embedded program.
3. Checks load once and stops if the 1-minute load average is at or above 0.7 × the core count (retry later). Then runs `swift test` in `Packages/OpenClickyCore` (never the live CLI tests).
4. `xcodebuild archive`s a Release build into a temporary folder.
5. Signs inside-out, as Sparkle's [code signing guide](https://sparkle-project.org/documentation/sandboxing/) lays out (never `--deep`): inside `Contents/Helpers/OpenClicky Updater.app`, Sparkle's `Installer.xpc`, `Downloader.xpc` (keeping its entitlements), `Autoupdate` and `Updater.app`, then `Sparkle.framework`, then the updater itself (with `OpenClickyUpdater/OpenClickyUpdater.entitlements`, plus library validation off as below); then the Mac apps helper (`Contents/MacOS/openclicky-mac-tools`) with its own entitlements (`OpenClickyMacTools/openclicky-mac-tools.entitlements`: Calendars and Contacts) and the browser bridge (`Contents/MacOS/openclicky-browser-bridge`) with none, then the app over it all, keeping the app's entitlements. Everything gets the hardened runtime. It stops unless each of these verifies (`codesign --verify --strict`) with the hardened runtime (with a Developer ID, also the release's team; with a certificate, a designated requirement naming that certificate's leaf hash), and the helper and bridge are signed with exactly the expected entitlement keys, counted: the helper's read from its entitlements file with `plutil`, none for the bridge. Library validation: only the updater loads Sparkle.framework, and library validation only loads frameworks from the loading app's own team, which an ad-hoc or self-made certificate doesn't have (measured for both). So builds not signed with a Developer ID sign the updater, and only the updater, with `com.apple.security.cs.disable-library-validation`; OpenClicky itself never has it, and must link nothing outside /System/Library and /usr/lib. The script stops otherwise. Then it checks the app has the bundled skills' `THIRD_PARTY_NOTICES.md` (inside `OpenClickyCore_OpenClickyCore.bundle`), this version and build, the Keychain key as its `SUPublicEDKey`, and `SUEnableAutomaticChecks`, `SURequireSignedFeed` and `SUVerifyUpdateBeforeExtraction` on.
6. Zips the app as `OpenClicky-<version>.zip` (`ditto --sequesterRsrc`, as Sparkle's publishing guide does) with a `.sha256`, and writes release notes: install steps, the minimum macOS read from the built app, a link to the README's Requirements at the tag, and GitHub's generated notes since the previous `v*` tag.
7. Writes `appcast.xml` with `generate_appcast` from a folder holding just this zip and GitHub's notes: one item, its version, minimum macOS and architectures read from the app in the zip, the zip's address in this release, the notes Sparkle's update alert shows, the zip's EdDSA signature, and the feed's own signature (all made with the Keychain key; `generate_appcast` caches what it unpacks in `~/Library/Caches/Sparkle_generate_appcast`). It stops unless the feed has one item for this build, points at this zip, its signature verifies against the zip, and the feed's own signature verifies over the whole feed (`sign_update --verify`; the app refuses an unsigned feed). Each release publishes its own `appcast.xml`, and apps read the latest release's (`releases/latest/download/appcast.xml`).
8. Commits "Release v<version>", tags it, pushes both, and creates the GitHub release on the repository `origin` points at, with the zip, its checksum and `appcast.xml`. If the push is rejected (for example because `main` moved), it deletes the local tag and its own release commit so you can pull and rerun. If creating the release fails, it prints the commands to finish it.

The zip, checksum, notes and appcast stay in a temporary folder whose path is printed at the end. The build folder is deleted on exit, and the version change is undone if the script stops before committing.

Only builds made by this script (the Release configuration, signed as above) can update themselves: a Debug build from Xcode never starts the updater, and its updater isn't signed to load Sparkle.

`--dry-run` stops before step 8 and undoes the version change. It still needs the update-signing key, since it writes the signed appcast.

### Signing modes

The script picks one from the environment, before it builds anything:

| Set | Mode | First launch | Updates keep permissions |
|---|---|---|---|
| `OPENCLICKY_DEVELOPER_ID_IDENTITY` (for example `Developer ID Application: Your Name (TEAMID)`) and `OPENCLICKY_NOTARY_PROFILE` (an `xcrun notarytool store-credentials` profile) | Developer ID: signed with a secure timestamp, notarized and stapled | Opens normally | Yes |
| `OPENCLICKY_SIGNING_IDENTITY`: a code-signing certificate's name or SHA-1, in your login Keychain | Certificate: signed with that certificate, `--timestamp=none` (Apple's timestamp service only serves Apple's certificates), not notarized | Blocked once: right-click › **Open** (macOS 14) or **Open Anyway** in System Settings › Privacy & Security (macOS 15+) | Yes |
| `--ad-hoc` (or none of the above, which stops the script) | Ad hoc (with a warning) | Blocked once, as above | **No**: every update loses Screen Recording, Accessibility, Microphone and the other grants |

Setting more than one of these is refused. The certificate must match exactly one Keychain identity (use its SHA-1 if two share a name), and the script signs by its SHA-1.

Why the certificate mode keeps permissions: macOS (and Sparkle's Apple code-signing check) recognises an app by its designated requirement. An ad-hoc build's is its own code hash, so every build is a stranger. A certificate-signed build's is `identifier "com.openclicky.OpenClicky" and certificate leaf = H"<the certificate's SHA-1>"`, the same for every release signed with that certificate. The certificate doesn't need to be trusted by macOS for this (`security find-identity` lists a self-made one as `CSSMERR_TP_NOT_TRUSTED`, and it still signs).

### Signing certificate

A self-made certificate costs nothing. Make one once, on the Mac that releases (any name works; this one is only an example):

```bash
# Make the private key readable only by you, in a folder deleted afterwards.
umask 077
certificate_folder=$(mktemp -d)
cat > "$certificate_folder/certificate.cnf" <<'CNF'
[req]
distinguished_name = subject
prompt = no
x509_extensions = codesigning
[subject]
CN = OpenClicky Release Signing
[codesigning]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
CNF
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -config "$certificate_folder/certificate.cnf" \
  -keyout "$certificate_folder/key.pem" -out "$certificate_folder/certificate.pem"
openssl pkcs12 -export -name "OpenClicky Release Signing" -inkey "$certificate_folder/key.pem" \
  -in "$certificate_folder/certificate.pem" -out "$certificate_folder/certificate.p12" -passout pass:import-only
# -T lets codesign use the key without asking each time.
security import "$certificate_folder/certificate.p12" -k ~/Library/Keychains/login.keychain-db \
  -P import-only -T /usr/bin/codesign
rm -rf "$certificate_folder"
security find-identity -p codesigning   # note the SHA-1 next to the name
```

Then release with `OPENCLICKY_SIGNING_IDENTITY="OpenClicky Release Signing" scripts/release.sh <version>` (or the SHA-1). The certificate lasts ten years (`-days 3650`); a codesign signature made with it stays valid after it expires, but releases after that need a new one.

**Back it up.** Open Keychain Access, find the certificate under My Certificates (with its private key), choose File › Export Items…, save it as a `.p12` with a strong password, and keep that file somewhere safe outside the repository. On another Mac, import it with `security import <file>.p12 -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign` (it asks for the password).

**If it's lost**, a new certificate gives the next release a different designated requirement: everyone who updates to it loses OpenClicky's permissions once (as with an ad-hoc update) and keeps them from then on. Sparkle still installs that update, because the EdDSA key vouches for it (see Update signing key), as long as the update-signing key isn't lost too.

## vendor-hermes-skills.sh

Copies the [Hermes Agent](https://github.com/NousResearch/hermes-agent) skills that OpenClicky's background jobs can follow into the app, unmodified, and regenerates their licence notices.

```bash
scripts/vendor-hermes-skills.sh <full commit hash>
```

It fetches only `skills/` and `LICENSE` at that commit (git, into a temporary folder), checks every skill, prints `take` or `reject` with the reason for each, then replaces `Packages/OpenClickyCore/Sources/OpenClickyCore/Resources/BundledSkills/hermes/` with byte-for-byte copies of the skills it took, writes `hermes/source.json` (repository, commit, licence) and regenerates `BundledSkills/THIRD_PARTY_NOTICES.md` (each skill's upstream path and author, its own LICENSE word for word, and the Hermes Agent licence). The notices ship inside the app with the skills.

A skill is rejected when its frontmatter name isn't its folder name or its licence isn't MIT, it declares `allowed-tools` or `hooks`, it ships `scripts/`, a link, an executable or a hidden file, any of its Markdown has a shell code block, a code block with no language or a `~~~` fence, an inline shell command (`hermes skills install …` included), cron or git instructions, or names a Hermes tool a job has no counterpart for, or it is a port (adapted or ported from elsewhere) without its upstream licence file. `EXCLUDED_SKILL_NAMES` leaves out skills that pass but shouldn't ship, each with its reason (humanizer: it is based on and quotes Wikipedia, CC BY-SA 4.0). A grep that fails to read a file (exit 2) stops the run instead of counting as no match.

Afterwards, review the diff and run the package tests: `BundledSkillsLicenseTests` checks every bundled skill is usable, MIT and credited in the notices.

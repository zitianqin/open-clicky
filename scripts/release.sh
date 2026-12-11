#!/usr/bin/env bash
# Builds, signs, packages and publishes an OpenClicky release from this Mac.
#
#   scripts/release.sh <version> [--dry-run] [--ad-hoc]
#
# See usage below and scripts/README.md.
set -euo pipefail

PROJECT_FILE="OpenClicky.xcodeproj/project.pbxproj"
SCHEME="OpenClicky"
APP_NAME="OpenClicky"
CORE_PACKAGE_DIR="Packages/OpenClickyCore"
# The Mac apps connector's helper, embedded in the app's Contents/MacOS, and the
# entitlements it is signed with (Calendars and Contacts, see the file).
MAC_TOOLS_HELPER_NAME="openclicky-mac-tools"
MAC_TOOLS_HELPER_ENTITLEMENTS="OpenClickyMacTools/openclicky-mac-tools.entitlements"
# The browser extension's native-messaging host, also in Contents/MacOS, signed with
# the hardened runtime and no entitlements (it reads nothing of the user's).
BROWSER_BRIDGE_NAME="openclicky-browser-bridge"
# Sparkle's settings (feed, update-signing public key) are in the app's Info.plist.
APP_INFO_PLIST="OpenClicky/Info.plist"
# The app that runs Sparkle for OpenClicky, with Sparkle.framework inside it.
# Must match UpdaterMessage.updaterPathInApp (Packages/OpenClickyCore,
# OpenClickyUpdaterMessages).
UPDATER_PATH_IN_APP="Contents/Helpers/OpenClicky Updater.app"
# The updater's entitlements. Without a Developer ID it is also signed with
# DISABLE_LIBRARY_VALIDATION_ENTITLEMENT, which nothing else may carry (see the
# signing mode).
UPDATER_ENTITLEMENTS="OpenClickyUpdater/OpenClickyUpdater.entitlements"
DISABLE_LIBRARY_VALIDATION_ENTITLEMENT="com.apple.security.cs.disable-library-validation"

# The 1-minute load average must stay below this fraction of the core count
# before the build starts, so a release never piles onto an already busy Mac.
MAX_LOAD_PER_CORE=0.7

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }
usage() {
  cat <<'USAGE'
usage: scripts/release.sh <version> [--dry-run] [--ad-hoc]

  <version>   plain semver, for example 0.2.0
  --dry-run   build the zip, appcast and release notes, but commit, tag and publish
              nothing. Allowed off main (with a warning); a real release must run on main.
  --ad-hoc    sign ad hoc. Without it, the script stops unless a signing certificate
              or a Developer ID is set, because everyone who updates to an ad-hoc
              build loses OpenClicky's permissions.

Needs the update-signing key in the login Keychain, and OPENCLICKY_SIGNING_IDENTITY
or the Developer ID variables (see scripts/README.md).
USAGE
}

version=""
dry_run=false
ad_hoc_requested=false
for argument in "$@"; do
  case "$argument" in
    --dry-run) dry_run=true ;;
    --ad-hoc) ad_hoc_requested=true ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option $argument" ;;
    *) [[ -z "$version" ]] || die "only one version allowed"; version="$argument" ;;
  esac
done
[[ -n "$version" ]] || { usage >&2; exit 1; }
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3, got '$version'"
tag="v$version"

cd "$(git rev-parse --show-toplevel)"

# --- Preconditions -----------------------------------------------------------

step "Checking the repository"
[[ -z "$(git status --porcelain)" ]] || die "working tree is dirty; commit or stash first"

if ! gh_auth_output=$(gh auth status 2>&1); then
  echo "$gh_auth_output" >&2
  die "gh is not logged in; run: gh auth login"
fi

# The release goes to whatever repository origin points at. Deriving it here (and
# passing --repo everywhere) matters because this repo is a fork: plain `gh` would
# otherwise default to the upstream parent.
release_repository=$(gh repo view "$(git remote get-url origin)" --json nameWithOwner --jq .nameWithOwner)
echo "Release repository: $release_repository"

git fetch --quiet --tags origin main
current_branch=$(git branch --show-current)
# A dry run publishes nothing, so it only warns; a real release must be on main.
branch_problem=""
if [[ "$current_branch" != "main" ]]; then
  branch_problem="releases are cut from main; you are on '$current_branch'"
elif [[ "$(git rev-parse HEAD)" != "$(git rev-parse origin/main)" ]]; then
  branch_problem="local main differs from origin/main; pull or push first"
fi
if [[ -n "$branch_problem" ]]; then
  $dry_run || die "$branch_problem"
  echo "warning: $branch_problem (continuing because this is a dry run)"
fi

git rev-parse --quiet --verify "refs/tags/$tag" >/dev/null && die "tag $tag already exists locally"
remote_tag=$(git ls-remote --tags origin "refs/tags/$tag")
[[ -z "$remote_tag" ]] || die "tag $tag already exists on origin"
gh release view "$tag" --repo "$release_repository" >/dev/null 2>&1 && die "a GitHub release $tag already exists"

previous_tag=$(git tag --list 'v*' --sort=-v:refname | head -n 1)
if [[ -n "$previous_tag" ]]; then
  highest=$(printf '%s\n%s\n' "${previous_tag#v}" "$version" | sort -V | tail -n 1)
  [[ "$highest" == "$version" ]] || die "$version is not newer than the latest release $previous_tag"
fi

# --- Version -------------------------------------------------------------------

# Build number: one more than the previous release's, or 1 for the first release.
if [[ -n "$previous_tag" ]]; then
  previous_build_number=$(git show "$previous_tag:$PROJECT_FILE" \
    | sed -n 's/.*CURRENT_PROJECT_VERSION = \([0-9]*\);.*/\1/p' | sort -n | tail -n 1)
  [[ -n "$previous_build_number" ]] || die "could not read CURRENT_PROJECT_VERSION at $previous_tag"
  build_number=$((previous_build_number + 1))
else
  build_number=1
fi

# Scratch space for everything the build writes. It is deleted on exit, and the
# version edit is undone unless it was committed (it always is undone in a dry run).
build_scratch=$(mktemp -d -t openclicky-release-build)
output_dir=$(mktemp -d -t "openclicky-$version")
cleanup() {
  rm -rf "$build_scratch"
  if $project_file_modified; then git checkout --quiet -- "$PROJECT_FILE"; fi
}
project_file_modified=false
trap cleanup EXIT

# --- Update signing ------------------------------------------------------------

step "Checking the update-signing key"
# Sparkle's tools come with the pinned Sparkle package, so they always match the
# framework the app ships with. Resolving now puts them in the scratch folder
# before anything is built; the archive below reuses the same folder.
source_packages_dir="$build_scratch/SourcePackages"
xcodebuild -resolvePackageDependencies -quiet -project OpenClicky.xcodeproj \
  -clonedSourcePackagesDirPath "$source_packages_dir"
sparkle_tools_dir="$source_packages_dir/artifacts/sparkle/Sparkle/bin"
for sparkle_tool in generate_keys generate_appcast sign_update; do
  [[ -x "$sparkle_tools_dir/$sparkle_tool" ]] || die "Sparkle's $sparkle_tool isn't at $sparkle_tools_dir"
done

# The private key lives only in the login Keychain, where generate_keys put it.
# -p only reads it; it never creates one.
if ! keychain_public_key=$("$sparkle_tools_dir/generate_keys" -p 2>&1); then
  echo "$keychain_public_key" >&2
  die "no update-signing key in your login Keychain. Create it once, as scripts/README.md (\"Update signing key\") explains, then rerun"
fi
info_plist_public_key=$(plutil -extract SUPublicEDKey raw "$APP_INFO_PLIST" 2>/dev/null || true)
if [[ -z "$info_plist_public_key" ]]; then
  die "$APP_INFO_PLIST has no SUPublicEDKey. Add your public key, commit it, then rerun:
  plutil -insert SUPublicEDKey -string '$keychain_public_key' $APP_INFO_PLIST"
fi
# A different key would ship an app that can't verify its own updates, and break
# updates for everyone on the release before.
[[ "$info_plist_public_key" == "$keychain_public_key" ]] \
  || die "$APP_INFO_PLIST's SUPublicEDKey ($info_plist_public_key) isn't the public half of the key in your Keychain ($keychain_public_key). Releases must keep the key apps already have; import that key with generate_keys -f rather than changing Info.plist."
expected_feed_url="https://github.com/$release_repository/releases/latest/download/appcast.xml"
info_plist_feed_url=$(plutil -extract SUFeedURL raw "$APP_INFO_PLIST" 2>/dev/null || true)
[[ "$info_plist_feed_url" == "$expected_feed_url" ]] \
  || die "$APP_INFO_PLIST's SUFeedURL is '$info_plist_feed_url', but this release's appcast will be at $expected_feed_url"
echo "Update-signing key: $keychain_public_key"

# --- Signing mode ----------------------------------------------------------------

# Chosen before anything slow, so a missing certificate stops the release at once.
#   developer-id: OPENCLICKY_DEVELOPER_ID_IDENTITY and OPENCLICKY_NOTARY_PROFILE;
#                 signed, notarized and stapled.
#   certificate:  OPENCLICKY_SIGNING_IDENTITY, a code-signing certificate in the
#                 login Keychain (its name or SHA-1), such as a self-made one. Not
#                 notarized, so the first launch needs Open Anyway, but every
#                 release has the same designated requirement (identifier and
#                 the certificate's leaf hash), so macOS keeps the permissions
#                 across updates.
#   ad-hoc:       only with --ad-hoc; every build is a new identity to macOS, so
#                 each update loses the permissions.
developer_id_identity="${OPENCLICKY_DEVELOPER_ID_IDENTITY:-}"
notary_profile="${OPENCLICKY_NOTARY_PROFILE:-}"
certificate_signing_identity="${OPENCLICKY_SIGNING_IDENTITY:-}"
# Without a Developer ID the archive is signed ad hoc, then re-signed
# inside-out below. Base entitlements (get-task-allow) are left out of a release.
# Library validation only loads frameworks signed by the loading app's own team,
# and neither an ad-hoc signature nor a self-made certificate has one, so the
# hardened runtime would refuse Sparkle.framework (measured for both: dyld
# "mapping process and mapped file (non-platform) have different Team IDs").
# So the updater, the one process that loads Sparkle, is signed with library
# validation off in those builds (in sign_app_inside_out). OpenClicky itself never does: it loads no framework, and
# a process with library validation off can be made to load a swapped-in one,
# which must not happen in the process holding Screen Recording and
# Accessibility. A Developer ID build keeps library validation everywhere.
archive_signing_settings_without_developer_id=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO)
if [[ -n "$developer_id_identity" && -n "$notary_profile" ]]; then
  [[ -z "$certificate_signing_identity" ]] && ! $ad_hoc_requested \
    || die "set one of the Developer ID variables, OPENCLICKY_SIGNING_IDENTITY or --ad-hoc"
  signing_mode="developer-id"
  # "Developer ID Application: Name (TEAMID)" carries its team ID in parentheses.
  team_id=$(sed -n 's/.*(\([A-Z0-9]*\))$/\1/p' <<<"$developer_id_identity")
  [[ -n "$team_id" ]] || die "OPENCLICKY_DEVELOPER_ID_IDENTITY should look like 'Developer ID Application: Name (TEAMID)'"
  signing_settings=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$developer_id_identity" "DEVELOPMENT_TEAM=$team_id")
elif [[ -n "$developer_id_identity" || -n "$notary_profile" ]]; then
  die "set both OPENCLICKY_DEVELOPER_ID_IDENTITY and OPENCLICKY_NOTARY_PROFILE, or neither"
elif [[ -n "$certificate_signing_identity" ]]; then
  ! $ad_hoc_requested || die "set OPENCLICKY_SIGNING_IDENTITY or --ad-hoc, not both"
  signing_mode="certificate"
  # The certificate's SHA-1 is the leaf hash every signature's designated
  # requirement must name. find-identity without -v also lists a self-made
  # certificate macOS doesn't trust (CSSMERR_TP_NOT_TRUSTED), which still signs.
  codesigning_identities=$(security find-identity -p codesigning)
  matching_certificate_hashes=$(awk -v wanted="$certificate_signing_identity" '
    $1 ~ /^[0-9]+\)$/ && ($2 == toupper(wanted) || index($0, "\"" wanted "\"") > 0) { print $2 }
  ' <<<"$codesigning_identities" | sort -u)
  [[ -n "$matching_certificate_hashes" ]] \
    || die "no code-signing certificate named or hashed '$certificate_signing_identity' in your Keychain (see scripts/README.md, \"Signing certificate\")"
  [[ "$(wc -l <<<"$matching_certificate_hashes" | tr -d ' ')" == 1 ]] \
    || die "more than one certificate matches '$certificate_signing_identity'; set OPENCLICKY_SIGNING_IDENTITY to its SHA-1"
  certificate_leaf_hash=$(tr '[:upper:]' '[:lower:]' <<<"$matching_certificate_hashes")
  # Sign by hash so a second certificate with the same name can't be picked.
  codesign_identity="$matching_certificate_hashes"
  signing_settings=("${archive_signing_settings_without_developer_id[@]}")
  echo "Signing certificate: $certificate_leaf_hash"
elif $ad_hoc_requested; then
  signing_mode="ad-hoc"
  codesign_identity="-"
  signing_settings=("${archive_signing_settings_without_developer_id[@]}")
  echo "warning: signing ad hoc; everyone who updates to this release loses OpenClicky's permissions"
else
  die "no signing identity. Set OPENCLICKY_SIGNING_IDENTITY to your signing certificate (scripts/README.md, \"Signing certificate\"), or the Developer ID variables. --ad-hoc signs ad hoc, which makes everyone who updates lose OpenClicky's permissions"
fi

step "Setting version $version (build $build_number)"
version_lines_before=$(grep -c 'MARKETING_VERSION = ' "$PROJECT_FILE")
build_lines_before=$(grep -c 'CURRENT_PROJECT_VERSION = ' "$PROJECT_FILE")
project_file_modified=true
sed -i '' \
  -e "s/MARKETING_VERSION = [^;]*;/MARKETING_VERSION = $version;/" \
  -e "s/CURRENT_PROJECT_VERSION = [^;]*;/CURRENT_PROJECT_VERSION = $build_number;/" \
  "$PROJECT_FILE"
[[ "$(grep -c "MARKETING_VERSION = $version;" "$PROJECT_FILE")" == "$version_lines_before" ]] \
  || die "not every MARKETING_VERSION in $PROJECT_FILE was updated"
[[ "$(grep -c "CURRENT_PROJECT_VERSION = $build_number;" "$PROJECT_FILE")" == "$build_lines_before" ]] \
  || die "not every CURRENT_PROJECT_VERSION in $PROJECT_FILE was updated"

# --- Quality gates ---------------------------------------------------------------

step "Checking load"
core_count=$(sysctl -n hw.ncpu)
load_average=$(sysctl -n vm.loadavg | awk '{print $2}')
load_limit=$(awk -v cores="$core_count" -v factor="$MAX_LOAD_PER_CORE" 'BEGIN { printf "%.1f", cores * factor }')
awk -v load="$load_average" -v limit="$load_limit" 'BEGIN { exit !(load < limit) }' \
  || die "load $load_average on $core_count cores (limit $load_limit); retry later"
echo "Load $load_average on $core_count cores (limit $load_limit)"

step "Running OpenClickyCore tests"
# Live CLI tests spend money on the logged-in account; a release never runs them.
(cd "$CORE_PACKAGE_DIR" && env -u OPENCLICKY_LIVE_CLI_TESTS swift test --scratch-path "$build_scratch/swiftpm")

step "Archiving ($signing_mode signing)"
archive_path="$build_scratch/$APP_NAME.xcarchive"
xcodebuild archive -quiet \
  -project OpenClicky.xcodeproj -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$archive_path" \
  -derivedDataPath "$build_scratch/DerivedData" \
  -clonedSourcePackagesDirPath "$source_packages_dir" \
  "${signing_settings[@]}"

# --- Signing -----------------------------------------------------------------------

# Fails unless the code at the path verifies and is signed with the hardened
# runtime; with a Developer ID, by the release's team (library validation only
# loads Sparkle.framework when its team is the updater's); with a certificate,
# with a designated requirement naming that certificate's leaf.
verify_nested_signature() {
  local signed_code_path="$1" description="$2"
  codesign --verify --strict --verbose=2 "$signed_code_path"
  # Read into a variable first: `grep -q` stops reading early, and under
  # pipefail codesign's SIGPIPE would fail the check.
  local signature_details
  signature_details=$(codesign -d --verbose=2 "$signed_code_path" 2>&1)
  grep -q 'flags=.*runtime' <<<"$signature_details" \
    || die "$description isn't signed with the hardened runtime"
  if [[ "$signing_mode" == "developer-id" ]]; then
    grep -qx "TeamIdentifier=$team_id" <<<"$signature_details" \
      || die "$description isn't signed by team $team_id"
  elif [[ "$signing_mode" == "certificate" ]]; then
    # The designated requirement is what macOS (permissions) and Sparkle match
    # an update against; it must name the certificate, not this build's hash.
    local designated_requirement
    designated_requirement=$(codesign -d -r- "$signed_code_path" 2>&1)
    grep -q "certificate leaf = H\"$certificate_leaf_hash\"" <<<"$designated_requirement" \
      || die "$description's designated requirement doesn't name certificate $certificate_leaf_hash: $designated_requirement"
  fi
}

# Signs the app inside-out, as Sparkle's documentation lays out
# (sparkle-project.org/documentation/sandboxing, "Code Signing"; never --deep):
# in the updater, Sparkle's XPC services, Autoupdate and Updater.app, then
# Sparkle.framework, then the updater with its entitlements file (plus library
# validation off without a Developer ID); then each embedded executable (the Mac
# apps helper with its own entitlements, the browser bridge with none); then the
# app over all of it, keeping its entitlements. The updater and the app keep
# their identifier and runtime flags (and, for Developer ID, their requirements; an
# ad-hoc archive's would pin this build's hash, so a certificate signature
# writes its own). Everything gets the hardened runtime. Xcode already signed it
# all while archiving or exporting; this makes the nested signatures explicit (a
# helper signed without its entitlements would make its Calendars or Contacts
# writes fail silently, spike R5; the broker accepts a bridge or helper only by
# the code directory hash of the copy in the app) and reseals the app around
# them, as notarization requires.
sign_app_inside_out() {
  local signed_app_path="$1" signing_identity="$2" timestamp_option="$3"
  local app_metadata_to_keep="identifier,entitlements,flags,runtime"
  if [[ "$signing_mode" == "developer-id" ]]; then
    app_metadata_to_keep+=",requirements"
  fi
  local sign_options=(--force --sign "$signing_identity" "$timestamp_option" --options runtime)

  local updater_path="$signed_app_path/$UPDATER_PATH_IN_APP"
  [[ -d "$updater_path" ]] || die "the app has no updater at $updater_path"
  local sparkle_framework_path="$updater_path/Contents/Frameworks/Sparkle.framework"
  local sparkle_version_path="$sparkle_framework_path/Versions/B"
  [[ -d "$sparkle_version_path" ]] || die "the app has no Sparkle.framework at $sparkle_framework_path"
  local sparkle_helper_paths=(
    "$sparkle_version_path/XPCServices/Installer.xpc"
    "$sparkle_version_path/XPCServices/Downloader.xpc"
    "$sparkle_version_path/Autoupdate"
    "$sparkle_version_path/Updater.app"
  )
  local sparkle_helper_path
  for sparkle_helper_path in "${sparkle_helper_paths[@]}"; do
    [[ -e "$sparkle_helper_path" ]] || die "Sparkle.framework has no ${sparkle_helper_path#"$sparkle_version_path/"}"
  done
  codesign "${sign_options[@]}" "$sparkle_version_path/XPCServices/Installer.xpc"
  # The downloader keeps the entitlements Sparkle gave it (network client).
  codesign "${sign_options[@]}" --preserve-metadata=entitlements "$sparkle_version_path/XPCServices/Downloader.xpc"
  codesign "${sign_options[@]}" "$sparkle_version_path/Autoupdate"
  codesign "${sign_options[@]}" "$sparkle_version_path/Updater.app"
  codesign "${sign_options[@]}" "$sparkle_framework_path"
  local updater_signing_entitlements="$build_scratch/updater-signing.entitlements"
  cp "$UPDATER_ENTITLEMENTS" "$updater_signing_entitlements"
  if [[ "$signing_mode" != "developer-id" ]]; then
    # PlistBuddy, since plutil reads the dots in the key as a key path.
    /usr/libexec/PlistBuddy -c "Add :$DISABLE_LIBRARY_VALIDATION_ENTITLEMENT bool true" "$updater_signing_entitlements"
  fi
  codesign "${sign_options[@]}" --entitlements "$updater_signing_entitlements" \
    --preserve-metadata="${app_metadata_to_keep/,entitlements/}" "$updater_path"

  local helper_path="$signed_app_path/Contents/MacOS/$MAC_TOOLS_HELPER_NAME"
  local bridge_path="$signed_app_path/Contents/MacOS/$BROWSER_BRIDGE_NAME"
  [[ -f "$helper_path" ]] || die "the app has no Mac apps helper at $helper_path"
  [[ -f "$bridge_path" ]] || die "the app has no browser bridge at $bridge_path"
  codesign "${sign_options[@]}" \
    --entitlements "$MAC_TOOLS_HELPER_ENTITLEMENTS" --preserve-metadata=identifier "$helper_path"
  codesign "${sign_options[@]}" --preserve-metadata=identifier "$bridge_path"
  codesign "${sign_options[@]}" \
    --preserve-metadata="$app_metadata_to_keep" "$signed_app_path"

  # Check what was signed rather than trusting the commands.
  for sparkle_helper_path in "${sparkle_helper_paths[@]}"; do
    verify_nested_signature "$sparkle_helper_path" "Sparkle's ${sparkle_helper_path#"$sparkle_version_path/"}"
  done
  verify_nested_signature "$sparkle_framework_path" "Sparkle.framework"
  verify_nested_signature "$updater_path" "the updater"
  verify_nested_signature "$signed_app_path" "the app"
  # The helper's expected keys are read from its entitlements file, so the check follows
  # the file; the bridge has none.
  local helper_entitlement_keys=()
  local entitlement_key
  while IFS= read -r entitlement_key; do
    helper_entitlement_keys+=("$entitlement_key")
  done < <(top_level_plist_keys "$MAC_TOOLS_HELPER_ENTITLEMENTS")
  [[ ${#helper_entitlement_keys[@]} -gt 0 ]] || die "no entitlements read from $MAC_TOOLS_HELPER_ENTITLEMENTS"
  verify_nested_executable "$helper_path" "${helper_entitlement_keys[@]}"
  verify_nested_executable "$bridge_path"
  # Library validation is off only in the updater, and only without a
  # Developer ID (see the signing mode).
  local updater_entitlements app_entitlements
  updater_entitlements=$(codesign -d --entitlements - --xml "$updater_path" 2>/dev/null)
  app_entitlements=$(codesign -d --entitlements - --xml "$signed_app_path" 2>/dev/null)
  if grep -q "$DISABLE_LIBRARY_VALIDATION_ENTITLEMENT" <<<"$app_entitlements"; then
    die "the app is signed with $DISABLE_LIBRARY_VALIDATION_ENTITLEMENT; only the updater may be"
  fi
  if [[ "$signing_mode" != "developer-id" ]]; then
    grep -q "$DISABLE_LIBRARY_VALIDATION_ENTITLEMENT" <<<"$updater_entitlements" \
      || die "the $signing_mode updater isn't signed with $DISABLE_LIBRARY_VALIDATION_ENTITLEMENT, so it couldn't load Sparkle"
  elif grep -q "$DISABLE_LIBRARY_VALIDATION_ENTITLEMENT" <<<"$updater_entitlements"; then
    die "the Developer ID updater is signed with $DISABLE_LIBRARY_VALIDATION_ENTITLEMENT; it should keep library validation"
  fi
  # With library validation on, OpenClicky could only load a framework of its
  # own team, so it must load nothing but the system's.
  local app_executable_libraries
  # otool heads each architecture's list with a line ending in ":".
  app_executable_libraries=$(otool -L "$signed_app_path/Contents/MacOS/$APP_NAME" | awk '!/:$/ {print $1}')
  if grep -v -e '^/System/Library/' -e '^/usr/lib/' <<<"$app_executable_libraries"; then
    die "the app loads a library that isn't the system's (listed above)"
  fi
}

# Prints the top-level keys of the property list at $1 ("-" for standard input), one per
# line, for the expected and the signed entitlements alike. plutil reads any
# plist format and writes XML with each top-level key on its own line, one tab in.
top_level_plist_keys() {
  plutil -convert xml1 -o - "$1" | sed -n $'s/^\t<key>\\(.*\\)<\\/key>$/\\1/p'
}

# Stops unless the executable at $1 passes verify_nested_signature and is signed
# with exactly the entitlement keys given after it (none when none are given).
verify_nested_executable() {
  local executable_path="$1"
  shift
  local executable_name
  executable_name=$(basename "$executable_path")
  verify_nested_signature "$executable_path" "$executable_name"
  local signed_entitlements signed_entitlement_keys=""
  signed_entitlements=$(codesign -d --entitlements - --xml "$executable_path" 2>/dev/null)
  # No entitlements prints nothing, which plutil can't read: no keys.
  if [[ -n "$signed_entitlements" ]]; then
    signed_entitlement_keys=$(top_level_plist_keys - <<<"$signed_entitlements")
  fi
  local entitlement_key
  for entitlement_key in "$@"; do
    grep -qxF "$entitlement_key" <<<"$signed_entitlement_keys" || die "$executable_name isn't signed with $entitlement_key"
  done
  local signed_entitlement_count=0
  [[ -z "$signed_entitlement_keys" ]] || signed_entitlement_count=$(wc -l <<<"$signed_entitlement_keys" | tr -d ' ')
  [[ "$signed_entitlement_count" -eq "$#" ]] \
    || die "$executable_name is signed with $signed_entitlement_count entitlements, expected $#"
}

zip_name="$APP_NAME-$version.zip"
zip_path="$output_dir/$zip_name"

if [[ "$signing_mode" == "developer-id" ]]; then
  step "Exporting with Developer ID"
  export_options="$build_scratch/ExportOptions.plist"
  plutil -create xml1 "$export_options"
  plutil -insert method -string developer-id "$export_options"
  plutil -insert signingStyle -string manual "$export_options"
  plutil -insert signingCertificate -string "$developer_id_identity" "$export_options"
  plutil -insert teamID -string "$team_id" "$export_options"
  xcodebuild -exportArchive -quiet -archivePath "$archive_path" \
    -exportOptionsPlist "$export_options" -exportPath "$build_scratch/export"
  app_path="$build_scratch/export/$APP_NAME.app"

  step "Signing Sparkle, the updater, the Mac apps helper and the browser bridge, then the app"
  sign_app_inside_out "$app_path" "$developer_id_identity" --timestamp

  step "Notarizing"
  ditto -c -k --sequesterRsrc --keepParent "$app_path" "$build_scratch/notarize.zip"
  if ! notary_result=$(xcrun notarytool submit "$build_scratch/notarize.zip" \
    --keychain-profile "$notary_profile" --wait --output-format json); then
    echo "$notary_result" >&2
    die "notarytool submit failed"
  fi
  echo "$notary_result"
  notary_status=$(plutil -extract status raw - <<<"$notary_result")
  notary_submission_id=$(plutil -extract id raw - <<<"$notary_result")
  [[ "$notary_status" == "Accepted" ]] \
    || die "notarization finished with status '$notary_status'; see: xcrun notarytool log $notary_submission_id --keychain-profile $notary_profile"
  xcrun stapler staple "$app_path"
  spctl --assess --type execute --verbose=2 "$app_path"
else
  app_path="$archive_path/Products/Applications/$APP_NAME.app"
  # No secure timestamp: Apple's timestamp service only serves its own
  # certificates. Not notarized either, for the same reason.
  step "Signing Sparkle, the updater, the Mac apps helper and the browser bridge, then the app ($signing_mode)"
  sign_app_inside_out "$app_path" "$codesign_identity" --timestamp=none
fi

[[ -d "$app_path" ]] || die "no app at $app_path"
# The bundled skills' licences must ship with them (MIT asks for the notice in all copies).
bundled_skills_notices_path="$app_path/Contents/Resources/OpenClickyCore_OpenClickyCore.bundle/Contents/Resources/BundledSkills/THIRD_PARTY_NOTICES.md"
[[ -f "$bundled_skills_notices_path" ]] || die "the app has no bundled skills notices at $bundled_skills_notices_path"
codesign --verify --deep --strict --verbose=2 "$app_path"
built_version=$(plutil -extract CFBundleShortVersionString raw "$app_path/Contents/Info.plist")
built_build_number=$(plutil -extract CFBundleVersion raw "$app_path/Contents/Info.plist")
[[ "$built_version" == "$version" && "$built_build_number" == "$build_number" ]] \
  || die "built app is $built_version ($built_build_number), expected $version ($build_number)"
minimum_macos_version=$(plutil -extract LSMinimumSystemVersion raw "$app_path/Contents/Info.plist")
built_public_key=$(plutil -extract SUPublicEDKey raw "$app_path/Contents/Info.plist" 2>/dev/null || true)
[[ "$built_public_key" == "$keychain_public_key" ]] \
  || die "the built app's SUPublicEDKey is '$built_public_key', expected $keychain_public_key"
# Releases check daily, and Sparkle only accepts a signed feed and verifies
# the zip before unpacking it.
for sparkle_setting in SUEnableAutomaticChecks SURequireSignedFeed SUVerifyUpdateBeforeExtraction; do
  sparkle_setting_value=$(plutil -extract "$sparkle_setting" raw "$app_path/Contents/Info.plist" 2>/dev/null || true)
  [[ "$sparkle_setting_value" == "true" || "$sparkle_setting_value" == "YES" ]] \
    || die "the built app's $sparkle_setting is '$sparkle_setting_value', expected on"
done

# --- Package -------------------------------------------------------------------------

step "Packaging"
# --sequesterRsrc as Sparkle's publishing guide does, so the framework's links
# and signatures survive.
ditto -c -k --sequesterRsrc --keepParent "$app_path" "$zip_path"
(cd "$output_dir" && shasum -a 256 "$zip_name" > "$zip_name.sha256")
zip_sha256=$(cut -d ' ' -f 1 "$zip_path.sha256")

# --- Release notes -----------------------------------------------------------------

step "Writing release notes"
# GitHub's generated notes (the same as the "Generate release notes" button). They
# list the PRs since previous_tag_name, or every PR for the first release, and work
# before the tag exists because target_commitish says where it will point.
generate_notes_arguments=(-f tag_name="$tag" -f target_commitish=main)
if [[ -n "$previous_tag" ]]; then
  generate_notes_arguments+=(-f previous_tag_name="$previous_tag")
fi
generated_notes=$(gh api "repos/$release_repository/releases/generate-notes" \
  "${generate_notes_arguments[@]}" --jq .body)

not_notarized_note="This build isn't notarized by Apple, so macOS blocks the first launch. On macOS 14, right-click OpenClicky in Applications and choose **Open**. On macOS 15 or later, open it once, then go to System Settings › Privacy & Security and click **Open Anyway**."
regrant_permissions_note="remove OpenClicky from Screen Recording and Accessibility in System Settings › Privacy & Security, then add it again (and re-allow the microphone if asked)"
if [[ "$signing_mode" == "certificate" ]]; then
  first_open_note="$not_notarized_note You only do this once: later updates keep OpenClicky's permissions."
  update_note="
**Updating** from a build signed ad hoc (or with a different certificate) loses OpenClicky's permissions once: $regrant_permissions_note. Updates after that keep them.
"
elif [[ "$signing_mode" == "ad-hoc" ]]; then
  first_open_note="$not_notarized_note"
  update_note="
**Updating:** an ad-hoc build's identity to macOS is its code hash, so each update, including one OpenClicky installs itself, loses the Screen Recording, Accessibility and Microphone permissions. After updating, $regrant_permissions_note.
"
else
  first_open_note="The app is signed with a Developer ID and notarized by Apple."
  update_note=""
fi

notes_path="$output_dir/release-notes.md"
cat > "$notes_path" <<NOTES
## Install

1. Download \`$zip_name\` below and unzip it.
2. Move OpenClicky.app to your Applications folder.
3. Open it. $first_open_note
$update_note
Requires macOS $minimum_macos_version or later and a supported agent CLI installed and logged in. See the [requirements](https://github.com/$release_repository/blob/$tag/README.md#requirements).

SHA-256 of \`$zip_name\`: \`$zip_sha256\`

$generated_notes
NOTES

# --- Appcast ---------------------------------------------------------------------------

step "Writing the appcast"
# generate_appcast reads the version, minimum macOS and architectures from the
# app in the zip, signs the zip with the Keychain's EdDSA key (only when the
# app's SUPublicEDKey matches it, as checked above) and embeds GitHub's notes,
# which Sparkle's update alert shows. It works on a folder of its own holding
# just this zip and its notes, so no older release can end up in the feed. Each
# release publishes its own appcast.xml, and apps read the latest release's.
appcast_input_dir="$build_scratch/appcast-input"
mkdir "$appcast_input_dir"
cp "$zip_path" "$appcast_input_dir/"
printf '%s\n' "$generated_notes" > "$appcast_input_dir/${zip_name%.zip}.md"
appcast_path="$output_dir/appcast.xml"
"$sparkle_tools_dir/generate_appcast" \
  --download-url-prefix "https://github.com/$release_repository/releases/download/$tag/" \
  --embed-release-notes \
  --link "https://github.com/$release_repository" \
  -o "$appcast_path" "$appcast_input_dir"
# Check the feed rather than trusting the tool: one item, this version, this
# zip's address, and a signature that verifies against this zip.
[[ "$(grep -c '<item>' "$appcast_path")" == 1 ]] || die "the appcast should have exactly one item"
grep -q "<sparkle:version>$build_number</sparkle:version>" "$appcast_path" \
  || die "the appcast doesn't name build $build_number"
grep -q "url=\"https://github.com/$release_repository/releases/download/$tag/$zip_name\"" "$appcast_path" \
  || die "the appcast doesn't point at $zip_name in release $tag"
zip_ed_signature=$(sed -n 's/.*sparkle:edSignature="\([^"]*\)".*/\1/p' "$appcast_path")
[[ -n "$zip_ed_signature" ]] || die "the appcast has no EdDSA signature for the zip"
"$sparkle_tools_dir/sign_update" --verify "$zip_path" "$zip_ed_signature" \
  || die "the appcast's EdDSA signature doesn't verify against $zip_name"
# The app requires a signed feed (SURequireSignedFeed). Given just an appcast,
# sign_update checks the signature generate_appcast embedded in it, and that it
# covers everything before it.
"$sparkle_tools_dir/sign_update" --verify "$appcast_path" \
  || die "the appcast's own EdDSA signature doesn't verify"

# --- Publish -------------------------------------------------------------------------

if $dry_run; then
  step "Dry run finished: nothing committed, tagged or published"
  echo "Version:   $version (build $build_number), $signing_mode signing"
  echo "Zip:       $zip_path ($(du -h "$zip_path" | cut -f 1 | tr -d ' '))"
  echo "SHA-256:   $zip_path.sha256"
  echo "Notes:     $notes_path"
  echo "Appcast:   $appcast_path"
  exit 0
fi

step "Committing and tagging $tag"
# The version can already be committed (0.1.0 was set by hand before the first
# release). Then there is nothing to commit and the tag goes on HEAD.
release_commit_made=false
# Recorded so a rejected push can drop exactly the release commit, even if
# origin/main was fetched and moved while the build ran.
head_before_release_commit=$(git rev-parse HEAD)
if git diff --quiet -- "$PROJECT_FILE"; then
  echo "Version and build number already set; tagging HEAD"
else
  git commit --quiet -m "Release $tag" -- "$PROJECT_FILE"
  release_commit_made=true
fi
project_file_modified=false
git tag -a "$tag" -m "OpenClicky $version"

# Prints how to finish a release whose tag is already on origin, whether no
# release exists yet or a partial/draft one was left behind.
print_release_recovery() {
  cat >&2 <<RECOVERY
error: $1.
If no release exists yet (gh release view $tag --repo $release_repository), create it:
  gh release create $tag --repo $release_repository --title 'OpenClicky $version' --notes-file $notes_path $zip_path $zip_path.sha256 $appcast_path
If a partial or draft release was left behind, finish it:
  gh release upload $tag --clobber --repo $release_repository $zip_path $zip_path.sha256 $appcast_path
  gh release edit $tag --draft=false --repo $release_repository
RECOVERY
}

step "Publishing"
if ! git push --atomic origin main "$tag"; then
  # A non-zero exit doesn't always mean rejected: the push can land and the
  # connection drop before git sees the result. If the tag reached origin,
  # keep everything and finish the release instead of undoing it.
  if git ls-remote --exit-code --tags origin "refs/tags/$tag" >/dev/null 2>&1; then
    print_release_recovery "git push reported an error, but tag $tag is on origin"
    exit 1
  fi
  # Undo the local tag and release commit so a rerun starts clean.
  git tag -d "$tag" >/dev/null
  undone="the local tag"
  if $release_commit_made; then
    git reset --quiet --keep "$head_before_release_commit" \
      || die "push rejected; deleted the local tag, but couldn't drop the release commit (git reset --keep $head_before_release_commit failed, likely uncommitted changes to $PROJECT_FILE)"
    undone="the local tag and release commit"
  fi
  die "push rejected (for example because origin/main moved); undid $undone; pull and rerun"
fi
if ! gh release create "$tag" --repo "$release_repository" --title "OpenClicky $version" \
  --notes-file "$notes_path" "$zip_path" "$zip_path.sha256" "$appcast_path"; then
  print_release_recovery "tag $tag is pushed but creating the GitHub release failed"
  exit 1
fi

echo
echo "Released $tag: https://github.com/$release_repository/releases/tag/$tag"
if [[ "$signing_mode" != "developer-id" ]]; then
  echo "Not notarized ($signing_mode): downloaders must allow the app the first time (see the release notes)."
fi

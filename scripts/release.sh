#!/usr/bin/env bash
# Builds, signs, packages and publishes an OpenClicky release from this Mac.
#
#   scripts/release.sh <version> [--dry-run] [--allow-branch]
#
# <version> is plain semver (0.1.0). --dry-run builds the zip and release notes
# but makes no commit or tag and publishes nothing. --allow-branch (dry-run only)
# skips the "on main and in sync with origin/main" checks so the script can be
# tested from a feature branch. See scripts/README.md.
set -euo pipefail

PROJECT_FILE="OpenClicky.xcodeproj/project.pbxproj"
SCHEME="OpenClicky"
APP_NAME="OpenClicky"
CORE_PACKAGE_DIR="Packages/OpenClickyCore"

die() { echo "error: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

version=""
dry_run=false
allow_branch=false
for argument in "$@"; do
  case "$argument" in
    --dry-run) dry_run=true ;;
    --allow-branch) allow_branch=true ;;
    -h|--help) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) die "unknown option $argument" ;;
    *) [[ -z "$version" ]] || die "only one version allowed"; version="$argument" ;;
  esac
done
[[ -n "$version" ]] || die "usage: scripts/release.sh <version> [--dry-run] [--allow-branch]"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "version must look like 1.2.3, got '$version'"
if $allow_branch && ! $dry_run; then die "--allow-branch only works with --dry-run"; fi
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
if ! $allow_branch; then
  [[ "$current_branch" == "main" ]] || die "releases are cut from main; you are on '$current_branch'"
  [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] \
    || die "local main differs from origin/main; pull or push first"
else
  echo "Dry run on branch '$current_branch' (--allow-branch): skipping main checks"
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

# Build number: one more than the previous release's, or (first release) the number
# of v* tags + 1.
if [[ -n "$previous_tag" ]]; then
  previous_build_number=$(git show "$previous_tag:$PROJECT_FILE" \
    | sed -n 's/.*CURRENT_PROJECT_VERSION = \([0-9]*\);.*/\1/p' | sort -n | tail -n 1)
  [[ -n "$previous_build_number" ]] || die "could not read CURRENT_PROJECT_VERSION at $previous_tag"
  build_number=$((previous_build_number + 1))
else
  build_number=$(( $(git tag --list 'v*' | wc -l) + 1 ))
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

step "Running OpenClickyCore tests"
# Live CLI tests spend money on the logged-in account; a release never runs them.
(cd "$CORE_PACKAGE_DIR" && env -u OPENCLICKY_LIVE_CLI_TESTS swift test --scratch-path "$build_scratch/swiftpm")

wait_for_low_load() {
  local core_count load_average attempt
  core_count=$(sysctl -n hw.ncpu)
  for attempt in 1 2 3 4 5 6 7 8 9 10; do
    load_average=$(sysctl -n vm.loadavg | awk '{print $2}')
    if awk -v load="$load_average" -v cores="$core_count" 'BEGIN { exit !(load < cores) }'; then
      return 0
    fi
    echo "1-minute load is $load_average on $core_count cores; waiting 60s ($attempt/10)"
    sleep 60
  done
  die "load stayed at or above $core_count for 10 minutes; try again later"
}
wait_for_low_load

developer_id_identity="${OPENCLICKY_DEVELOPER_ID_IDENTITY:-}"
notary_profile="${OPENCLICKY_NOTARY_PROFILE:-}"
if [[ -n "$developer_id_identity" && -n "$notary_profile" ]]; then
  signing_mode="developer-id"
  # "Developer ID Application: Name (TEAMID)" carries its team ID in parentheses.
  team_id=$(sed -n 's/.*(\([A-Z0-9]*\))$/\1/p' <<<"$developer_id_identity")
  [[ -n "$team_id" ]] || die "OPENCLICKY_DEVELOPER_ID_IDENTITY should look like 'Developer ID Application: Name (TEAMID)'"
  signing_settings=(CODE_SIGN_STYLE=Manual "CODE_SIGN_IDENTITY=$developer_id_identity" "DEVELOPMENT_TEAM=$team_id")
elif [[ -n "$developer_id_identity" || -n "$notary_profile" ]]; then
  die "set both OPENCLICKY_DEVELOPER_ID_IDENTITY and OPENCLICKY_NOTARY_PROFILE, or neither"
else
  signing_mode="ad-hoc"
  # "Sign to Run Locally": Xcode signs ad hoc with the project's entitlements and
  # hardened runtime. Base entitlements (get-task-allow) are left out of a release.
  signing_settings=(CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- DEVELOPMENT_TEAM= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO)
fi

step "Archiving ($signing_mode signing)"
archive_path="$build_scratch/$APP_NAME.xcarchive"
xcodebuild archive -quiet \
  -project OpenClicky.xcodeproj -scheme "$SCHEME" -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$archive_path" \
  -derivedDataPath "$build_scratch/DerivedData" \
  -clonedSourcePackagesDirPath "$build_scratch/SourcePackages" \
  "${signing_settings[@]}"

# --- Signing -----------------------------------------------------------------------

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

  step "Notarizing"
  ditto -c -k --keepParent "$app_path" "$build_scratch/notarize.zip"
  if ! notary_result=$(xcrun notarytool submit "$build_scratch/notarize.zip" \
    --keychain-profile "$notary_profile" --wait --output-format json); then
    echo "$notary_result" >&2
    die "notarytool submit failed"
  fi
  echo "$notary_result"
  notary_status=$(plutil -extract status raw - <<<"$notary_result")
  [[ "$notary_status" == "Accepted" ]] \
    || die "notarization finished with status '$notary_status'; see: xcrun notarytool log <id> --keychain-profile $notary_profile"
  xcrun stapler staple "$app_path"
  spctl --assess --type execute --verbose=2 "$app_path"
else
  app_path="$archive_path/Products/Applications/$APP_NAME.app"
fi

[[ -d "$app_path" ]] || die "no app at $app_path"
codesign --verify --deep --strict --verbose=2 "$app_path"
built_version=$(plutil -extract CFBundleShortVersionString raw "$app_path/Contents/Info.plist")
built_build_number=$(plutil -extract CFBundleVersion raw "$app_path/Contents/Info.plist")
[[ "$built_version" == "$version" && "$built_build_number" == "$build_number" ]] \
  || die "built app is $built_version ($built_build_number), expected $version ($build_number)"

# --- Package -------------------------------------------------------------------------

step "Packaging"
ditto -c -k --keepParent "$app_path" "$zip_path"
(cd "$output_dir" && shasum -a 256 "$zip_name" > "$zip_name.sha256")
zip_sha256=$(cut -d ' ' -f 1 "$zip_path.sha256")

# --- Release notes -----------------------------------------------------------------

step "Writing release notes"
# PRs merged after the previous release's commit, or every merged PR for the first release.
merged_since_arguments=()
if [[ -n "$previous_tag" ]]; then
  merged_since_arguments=(--search "merged:>$(git log -1 --format=%cI "$previous_tag")")
fi
merged_pull_requests=$(gh pr list --repo "$release_repository" --state merged --base main \
  ${merged_since_arguments[@]+"${merged_since_arguments[@]}"} --limit 500 --json number,title \
  --jq 'sort_by(.number) | .[] | "- \(.title) (#\(.number))"')
[[ -n "$merged_pull_requests" ]] || merged_pull_requests="- No pull requests merged since $previous_tag."

if [[ "$signing_mode" == "ad-hoc" ]]; then
  first_open_note="This build isn't notarized by Apple, so macOS blocks the first launch. On macOS 14, right-click OpenClicky in Applications and choose **Open**. On macOS 15 or later, open it once, then go to System Settings › Privacy & Security and click **Open Anyway**."
else
  first_open_note="The app is signed with a Developer ID and notarized by Apple."
fi

notes_path="$output_dir/release-notes.md"
cat > "$notes_path" <<NOTES
## Install

1. Download \`$zip_name\` below and unzip it.
2. Move OpenClicky.app to your Applications folder.
3. Open it. $first_open_note

Requires macOS 14.2 or later and Claude Code installed and logged in (run \`claude\` in Terminal once to log in).

SHA-256 of \`$zip_name\`: \`$zip_sha256\`

## Changes

$merged_pull_requests
NOTES

# --- Publish -------------------------------------------------------------------------

if $dry_run; then
  step "Dry run finished: nothing committed, tagged or published"
  echo "Version:   $version (build $build_number), $signing_mode signing"
  echo "Zip:       $zip_path ($(du -h "$zip_path" | cut -f 1 | tr -d ' '))"
  echo "SHA-256:   $zip_path.sha256"
  echo "Notes:     $notes_path"
  exit 0
fi

step "Committing and tagging $tag"
if git diff --quiet -- "$PROJECT_FILE"; then
  echo "Version and build number already set; tagging HEAD"
else
  git commit --quiet -m "Release $tag" -- "$PROJECT_FILE"
fi
project_file_modified=false
git tag -a "$tag" -m "OpenClicky $version"

step "Publishing"
git push --atomic origin main "$tag"
gh release create "$tag" --repo "$release_repository" --title "OpenClicky $version" \
  --notes-file "$notes_path" "$zip_path" "$zip_path.sha256" \
  || die "tag $tag is pushed but the release failed; rerun: gh release create $tag --repo $release_repository --title 'OpenClicky $version' --notes-file $notes_path $zip_path $zip_path.sha256"

echo
echo "Released $tag: https://github.com/$release_repository/releases/tag/$tag"
if [[ "$signing_mode" == "ad-hoc" ]]; then
  echo "Ad-hoc signed: downloaders must allow the app the first time (see the release notes)."
fi

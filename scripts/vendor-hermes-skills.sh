#!/usr/bin/env bash
# Copies the Hermes Agent skills that background jobs can follow into OpenClicky,
# unmodified, and regenerates the third-party notices that ship inside the app.
#
#   scripts/vendor-hermes-skills.sh <commit>
#
# See scripts/README.md. Needs git and network access to GitHub.
set -euo pipefail

HERMES_REPOSITORY_URL="https://github.com/NousResearch/hermes-agent"
HERMES_DISPLAY_NAME="Hermes Agent"
# Where the package keeps bundled skills (a resource of OpenClickyCore, so the app gets
# them inside its bundle). Everything under the provider folder is replaced on each run.
BUNDLED_SKILLS_DIR="Packages/OpenClickyCore/Sources/OpenClickyCore/Resources/BundledSkills"
PROVIDER_FOLDER_NAME="hermes"
NOTICES_FILE_NAME="THIRD_PARTY_NOTICES.md"
SOURCE_FILE_NAME="source.json"
# The only licence OpenClicky takes skills under: the notices file reproduces it, and
# the package's licence test checks every bundled skill's frontmatter says so.
REQUIRED_LICENSE="MIT"

# Skills that pass every rule below but are still left out, each with its reason.
EXCLUDED_SKILL_NAMES=("claude-design" "humanizer")
excluded_skill_reason() {
  case "$1" in
    claude-design) echo "reproduces the behaviour of a proprietary product's design tool; its provenance can't be checked" ;;
    humanizer) echo "based on and quoting Wikipedia's \"Signs of AI writing\" (CC BY-SA 4.0), whose share-alike terms may bind it beyond what the MIT notice covers" ;;
  esac
}

# Shell commands a skill might tell the reader to run in inline code, for example
# `hermes skills install …`. A job has no shell, so such a step would only mislead it.
INLINE_SHELL_COMMAND_PATTERN='`(hermes|bash|sh|zsh|sudo|cd|ls|cat|cp|mv|rm|mkdir|chmod|grep|find|curl|wget|brew|apt|apt-get|pip|pip3|python|python3|node|npm|npx|uv|make|docker|open|osascript)[[:space:]][^`]*`'

die() { echo "error: $*" >&2; exit 1; }

# `grep -q` that stops the run on a read error (exit 2) instead of taking it as no match,
# which would let a skill pass a rule that was never checked. Called inside the
# `$(rejection_reason …)` substitution, whose failure stops the run under `set -e`.
matches() {
  local grep_status=0
  grep -q "$@" || grep_status=$?
  [[ $grep_status -le 1 ]] || die "grep failed with status $grep_status"
  return "$grep_status"
}

# Succeeds when a Markdown file opens a code fence without a language (so it may be
# shell) or uses a ~~~ fence. Closing ``` lines are told apart from opening ones by
# tracking whether a fence is open.
has_untagged_or_tilde_fence() {
  awk '
    /^[[:space:]]*~~~/ { found = 1; exit }
    /^[[:space:]]*```/ {
      if (in_fence) { in_fence = 0; next }
      in_fence = 1
      language = $0
      sub(/^[[:space:]]*```/, "", language)
      gsub(/[[:space:]]/, "", language)
      if (language == "") { found = 1; exit }
    }
    END { exit found ? 0 : 1 }
  ' "$1"
}
usage() {
  cat <<'USAGE'
usage: scripts/vendor-hermes-skills.sh <commit>

  <commit>   the full 40-character hermes-agent commit to copy skills from
USAGE
}

[[ $# -eq 1 ]] || { usage >&2; exit 1; }
[[ "$1" == "-h" || "$1" == "--help" ]] && { usage; exit 0; }
commit="$1"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "commit must be a full 40-character hash, got '$commit'"

cd "$(git rev-parse --show-toplevel)"

work_dir=$(mktemp -d)
trap 'rm -rf "$work_dir"' EXIT
checkout_dir="$work_dir/hermes-agent"

echo "==> Fetching $HERMES_REPOSITORY_URL at $commit"
git init -q "$checkout_dir"
git -C "$checkout_dir" remote add origin "$HERMES_REPOSITORY_URL.git"
# Only the skills and the licence: the rest of the repository is large and unused.
git -C "$checkout_dir" fetch -q --depth 1 --filter=blob:none origin "$commit"
git -C "$checkout_dir" sparse-checkout set --no-cone '/skills/' '/LICENSE'
git -C "$checkout_dir" -c advice.detachedHead=false checkout -q FETCH_HEAD
[[ "$(git -C "$checkout_dir" rev-parse HEAD)" == "$commit" ]] || die "the fetched commit isn't $commit"
upstream_license_file="$checkout_dir/LICENSE"
[[ -f "$upstream_license_file" ]] || die "hermes-agent has no LICENSE at $commit"
head -n 1 "$upstream_license_file" | grep -qx "$REQUIRED_LICENSE License" || die "hermes-agent's LICENSE isn't the $REQUIRED_LICENSE licence at $commit"

# Prints the frontmatter of a SKILL.md: the lines between the opening `---` and the next.
frontmatter() {
  awk 'NR == 1 { if ($0 != "---") exit; next } $0 == "---" { exit } { print }' "$1"
}

# Prints a file as it is, then a line break if it doesn't end with one, so a code fence
# after it starts on its own line.
print_verbatim() {
  cat "$1"
  [[ -z "$(tail -c 1 "$1")" ]] || echo
}

# A skill's own licence file, if it ships one.
own_license_file() {
  local skill_dir="$1" candidate
  for candidate in LICENSE LICENSE.md LICENSE.txt; do
    [[ -f "$skill_dir/$candidate" ]] && { echo "$skill_dir/$candidate"; return 0; }
  done
  return 0
}

# Prints why a skill can't be bundled, or nothing when it can. A job has Read, Write,
# Edit, Glob, Grep, WebFetch, WebSearch and a plan, and no shell; a skill that needs
# more would only mislead it.
rejection_reason() {
  local skill_dir="$1" skill_name skill_file skill_frontmatter
  skill_name=$(basename "$skill_dir")
  skill_file="$skill_dir/SKILL.md"
  skill_frontmatter=$(frontmatter "$skill_file")

  matches -xE "name:[[:space:]]*\"?$skill_name\"?[[:space:]]*" <<<"$skill_frontmatter" \
    || { echo "its frontmatter name isn't its folder name"; return; }
  matches -xE "license:[[:space:]]*\"?$REQUIRED_LICENSE\"?[[:space:]]*" <<<"$skill_frontmatter" \
    || { echo "its frontmatter licence isn't $REQUIRED_LICENSE"; return; }
  # Both would grant powers if Claude Code ever loaded the skill itself; OpenClicky's
  # skill library refuses them too (SkillManifest).
  matches -E '^(allowed-tools|hooks):' <<<"$skill_frontmatter" \
    && { echo "it declares allowed-tools or hooks"; return; }
  [[ -e "$skill_dir/scripts" ]] && { echo "it ships scripts/"; return; }
  [[ -n "$(find "$skill_dir" ! -type f ! -type d -print -quit)" ]] && { echo "it holds a link or special file"; return; }
  [[ -n "$(find "$skill_dir" -type f -perm +111 -print -quit)" ]] && { echo "it holds an executable file"; return; }
  [[ -n "$(find "$skill_dir" -mindepth 1 -name '.*' -print -quit)" ]] && { echo "it holds a hidden file, which OpenClicky's library skips"; return; }

  local text_files=()
  while IFS= read -r -d '' text_file; do text_files+=("$text_file"); done < <(find "$skill_dir" -type f -name '*.md' -print0)
  matches -iE '^[[:space:]]*```(bash|sh|shell|zsh|fish|console|terminal)([[:space:]]|$)' "${text_files[@]}" \
    && { echo "it has shell instructions"; return; }
  for text_file in "${text_files[@]}"; do
    has_untagged_or_tilde_fence "$text_file" && { echo "it has a code fence with no language or a ~~~ fence, which may hold shell"; return; }
  done
  matches -E "$INLINE_SHELL_COMMAND_PATTERN" "${text_files[@]}" \
    && { echo "it tells the reader to run a shell command"; return; }
  matches -iwE 'cron|cronjob|crontab' "${text_files[@]}" \
    && { echo "it relies on cron"; return; }
  matches -E '(^|[^[:alnum:]_-])git (clone|commit|push|pull|checkout|fetch|log|diff|status|add|rebase|merge|reset|branch|stash|init|worktree)([^[:alnum:]_-]|$)|`git`' "${text_files[@]}" \
    && { echo "it has git instructions"; return; }
  # Hermes Agent tools a job has no counterpart for. File and web tools (`read_file`,
  # `web_extract`) map onto Read and WebFetch, so they don't count.
  matches -wE 'terminal|execute_code|browser_[a-z_]+|send_message|delegate_task|himalaya|vision_analyze|image_generate|text_to_speech' "${text_files[@]}" \
    && { echo "it needs a Hermes Agent tool jobs don't have"; return; }
  # A port carries its upstream author's copyright, which hermes-agent's own licence
  # doesn't cover: take it only with the upstream licence file beside it.
  if matches -iE 'adapted from|ported from|ported by|port of' "${text_files[@]}" && [[ -z "$(own_license_file "$skill_dir")" ]]; then
    echo "it is a port without its upstream licence file"
    return
  fi
  for excluded_skill_name in "${EXCLUDED_SKILL_NAMES[@]}"; do
    [[ "$skill_name" == "$excluded_skill_name" ]] && { echo "excluded: $(excluded_skill_reason "$skill_name")"; return; }
  done
  return 0
}

echo "==> Checking every skill"
accepted_skill_dirs=()
while IFS= read -r skill_file; do
  skill_dir=$(dirname "$skill_file")
  reason=$(rejection_reason "$skill_dir")
  relative_skill_dir=${skill_dir#"$checkout_dir"/}
  if [[ -z "$reason" ]]; then
    echo "  take    $relative_skill_dir"
    accepted_skill_dirs+=("$skill_dir")
  else
    echo "  reject  $relative_skill_dir: $reason"
  fi
done < <(find "$checkout_dir/skills" -mindepth 2 -maxdepth 3 -name SKILL.md | LC_ALL=C sort)
[[ ${#accepted_skill_dirs[@]} -gt 0 ]] || die "no skill passed the rules"

echo "==> Copying ${#accepted_skill_dirs[@]} skills into $BUNDLED_SKILLS_DIR/$PROVIDER_FOLDER_NAME"
provider_dir="$BUNDLED_SKILLS_DIR/$PROVIDER_FOLDER_NAME"
rm -rf "$provider_dir"
mkdir -p "$provider_dir"
for skill_dir in "${accepted_skill_dirs[@]}"; do
  skill_name=$(basename "$skill_dir")
  [[ ! -e "$provider_dir/$skill_name" ]] || die "two skills are named $skill_name"
  # Byte-for-byte: the notices say every bundled file is unmodified.
  cp -R "$skill_dir" "$provider_dir/$skill_name"
done
cat > "$provider_dir/$SOURCE_FILE_NAME" <<JSON
{
  "commit" : "$commit",
  "displayName" : "$HERMES_DISPLAY_NAME",
  "license" : "$REQUIRED_LICENSE",
  "repositoryURL" : "$HERMES_REPOSITORY_URL"
}
JSON

echo "==> Writing $BUNDLED_SKILLS_DIR/$NOTICES_FILE_NAME"
notices_file="$BUNDLED_SKILLS_DIR/$NOTICES_FILE_NAME"
{
  echo "# Third-party notices"
  echo
  echo "OpenClicky bundles the skills below for its background jobs. They are off until you turn them on. Each file is an unmodified copy of the upstream file."
  echo
  echo "## $HERMES_DISPLAY_NAME"
  echo
  echo "From $HERMES_REPOSITORY_URL at commit \`$commit\`, under the $REQUIRED_LICENSE licence reproduced at the end of this section."
  for skill_dir in "${accepted_skill_dirs[@]}"; do
    skill_name=$(basename "$skill_dir")
    skill_author=$(frontmatter "$skill_dir/SKILL.md" | sed -n 's/^author:[[:space:]]*//p' | head -n 1)
    echo
    echo "### $skill_name"
    echo
    echo "- Upstream: \`${skill_dir#"$checkout_dir"/}\`"
    echo "- Author: ${skill_author:-not stated}"
    license_file=$(own_license_file "$skill_dir")
    if [[ -n "$license_file" ]]; then
      echo "- Licence: $REQUIRED_LICENSE, under its own licence file (reproduced below and shipped beside the skill as \`$(basename "$license_file")\`) and $HERMES_DISPLAY_NAME's."
      echo
      echo '```text'
      print_verbatim "$license_file"
      echo '```'
    else
      echo "- Licence: $REQUIRED_LICENSE, $HERMES_DISPLAY_NAME's (below)."
    fi
  done
  echo
  echo "### $HERMES_DISPLAY_NAME licence"
  echo
  echo "The fork notice at its end is about $HERMES_DISPLAY_NAME's Google OAuth client. OpenClicky takes no Google skills and no OAuth client from $HERMES_DISPLAY_NAME."
  echo
  echo '```text'
  print_verbatim "$upstream_license_file"
  echo '```'
} > "$notices_file"

echo
echo "Done. Review the diff, then run the package tests (they check every bundled skill and its notice)."

#!/bin/bash
# Public-CLI regression tests for destructive Git recovery records.
#
# Every case invokes git_wrapper.sh as a user would. Fixture Git commands use
# /usr/bin/git so the test exercises the wrapper boundary rather than itself.
set -u

# Do not let a caller's repository/config environment or inherited index leak
# into the isolated fixtures. The wrapper still receives the required AI
# markers below, but every Git process starts from a clean repository context.
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 \
  GIT_CONFIG_KEY_1 GIT_CONFIG_VALUE_1 GIT_CONFIG_KEY_2 GIT_CONFIG_VALUE_2 \
  GIT_CONFIG_PARAMETERS GIT_CONFIG \
  GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR || true

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WRAPPER="${AI_TRASH_TEST_GIT_WRAPPER:-$SCRIPT_DIR/git_wrapper.sh}"
if [[ "$#" -ne 0 && ( "$#" -ne 2 || "${1:-}" != --case ) ]]; then
  printf 'Usage: bash test-git-recovery.sh [--case NAME]\n' >&2
  exit 2
fi
CASE_FILTER="${2:-}"
WORK="$(mktemp -d "${TMPDIR:-/private/tmp}/git-recovery.XXXXXX")" || exit 1
CLEANUP_WORK_CMD="$(printf '/bin/rm -rf -- %q' "$WORK")"
FAILURES=0
CASES=0
CASE_REPO=""
CASE_HOME=""
CASE_TRASH=""

cleanup() {
  if [[ -n "$CASE_TRASH" && -d "$CASE_TRASH" ]]; then
    /bin/chmod u+rwx "$CASE_TRASH" 2>/dev/null || true
  fi
  eval "$CLEANUP_WORK_CMD"
  /bin/rm -f -- "/tmp/.ai-trash-detect-$$"
}
trap cleanup EXIT

fail() {
  printf '  FAIL: %s\n' "$*" >&2
  return 1
}

remove_owned_path() {
  local path_cmd
  path_cmd="$(printf '/bin/rm -rf -- %q' "$1")"
  eval "$path_cmd"
}

git_real() {
  HOME="$CASE_HOME" XDG_CONFIG_HOME="$CASE_HOME/.config" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null \
    /usr/bin/git -C "$CASE_REPO" "$@"
}

run_wrapper() {
  HOME="$CASE_HOME" XDG_CONFIG_HOME="$CASE_HOME/.config" \
    GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null \
    TERM_PROGRAM=cursor CLAUDECODE=1 GIT_PROTECTION=true \
    APP_SANDBOX_CONTAINER_ID= HOMEBREW_BREW_FILE= HOMEBREW_LIBRARY= \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    "$WRAPPER" -C "$CASE_REPO" "$@"
}

prepare_fixture() {
  local name="$1"
  mkdir -p "$WORK/$name"
  CASE_HOME="$(mkdir -p "$WORK/$name/home" && cd "$WORK/$name/home" && pwd -P)"
  CASE_REPO="$(mkdir -p "$WORK/$name/repo" && cd "$WORK/$name/repo" && pwd -P)"
  mkdir -p "$CASE_HOME/.config"
  /usr/bin/git init -q "$CASE_REPO"
  mkdir -p "$CASE_REPO/.git/hooks-empty"
  git_real config user.email recovery-test@example.invalid
  git_real config user.name recovery-test
  git_real config core.hooksPath "$CASE_REPO/.git/hooks-empty"
  git_real symbolic-ref HEAD refs/heads/main
  printf 'initial\n' > "$CASE_REPO/file.txt"
  git_real add file.txt
  git_real commit -q -m initial -- file.txt
  if [[ "$(uname -s)" == Darwin ]]; then
    CASE_TRASH="$CASE_HOME/.Trash"
  else
    CASE_TRASH="$CASE_HOME/.local/share/Trash/ai-trash"
  fi
  mkdir -p "$CASE_TRASH"
}

make_branch() {
  local branch="$1" marker="$2"
  git_real checkout -q -b "$branch"
  printf '%s\n' "$marker" > "$CASE_REPO/file.txt"
  git_real add file.txt
  git_real commit -q -m "branch $branch" -- file.txt
  git_real checkout -q main
}

record_for_branch() {
  local branch="$1" record
  while IFS= read -r record; do
    if /usr/bin/grep -Fqx "Branch: $branch" "$record" 2>/dev/null; then
      printf '%s\n' "$record"
      return 0
    fi
  done < <(/usr/bin/find "$CASE_TRASH" -type f -name 'git-branch-D-*' -print 2>/dev/null)
  return 1
}

recovery_records() {
  /usr/bin/find "$CASE_TRASH" -type f -name 'git-branch-D-*' -print 2>/dev/null
}

assert_record() {
  local record="$1" branch="$2" sha="$3" expected_ref
  expected_ref="${4:-refs/heads/$branch}"
  local recovery_line recovery_command repo
  if ! /usr/bin/grep -Fqx "Branch: $branch" "$record"; then
    fail "record preserves branch '$branch'"
    return 1
  fi
  if ! /usr/bin/grep -Fqx "SHA: $sha" "$record"; then
    fail "record preserves SHA for '$branch'"
    return 1
  fi
  if ! /usr/bin/grep -Fqx "Ref: $expected_ref" "$record"; then
    fail "record preserves ref '$expected_ref'"
    return 1
  fi
  repo="$(git_real rev-parse --show-toplevel)"
  if ! /usr/bin/grep -Fqx "Repo: $repo" "$record"; then
    fail "record preserves repository"
    return 1
  fi
  recovery_line="$(/usr/bin/grep -m 1 '^Recovery: ' "$record" || true)"
  if [[ -z "$recovery_line" ]]; then
    fail "record contains a recovery command"
    return 1
  fi
  recovery_command="${recovery_line#Recovery: }"
  printf '#!/bin/bash\nset -e\ncd %q\n%s\n' "$CASE_REPO" "$recovery_command" > "$CASE_HOME/recover.sh"
  printf 'sentinel-intact\n' > "$CASE_REPO/sentinel"
  if ! (cd "$CASE_REPO" && HOME="$CASE_HOME" XDG_CONFIG_HOME="$CASE_HOME/.config" GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_SYSTEM=/dev/null GIT_CONFIG_GLOBAL=/dev/null PATH=/usr/bin:/bin /bin/bash "$CASE_HOME/recover.sh"); then
    fail "recovery command executes for '$branch'"
    return 1
  fi
  if [[ "$(cat "$CASE_REPO/sentinel")" != 'sentinel-intact' ]]; then
    fail "recovery command does not execute metacharacter suffixes"
    return 1
  fi
  if [[ "$(git_real rev-parse "$expected_ref")" != "$sha" ]]; then
    fail "recovery command restores '$expected_ref' at recorded SHA"
    return 1
  fi
}

case_ordinary_branch() (
  set -euo pipefail
  prepare_fixture ordinary
  make_branch ordinary-branch ordinary
  local sha record
  sha="$(git_real rev-parse refs/heads/ordinary-branch)"
  run_wrapper branch -D ordinary-branch
  record="$(record_for_branch ordinary-branch)" || fail "ordinary branch recovery record exists"
  assert_record "$record" ordinary-branch "$sha"
  [[ "$(git_real rev-parse refs/heads/ordinary-branch)" == "$sha" ]] || fail "ordinary branch recreates from record SHA"
)

case_slash_branch() (
  set -euo pipefail
  prepare_fixture slash
  make_branch scratch-archive/agent-old slash
  local sha record nested
  sha="$(git_real rev-parse refs/heads/scratch-archive/agent-old)"
  run_wrapper branch -D scratch-archive/agent-old
  record="$(record_for_branch scratch-archive/agent-old)" || fail "slash branch recovery record exists"
  assert_record "$record" scratch-archive/agent-old "$sha"
  nested="$(/usr/bin/find "$CASE_TRASH" -mindepth 2 -type f -name 'git-branch-D-*' -print -quit)"
  [[ -z "$nested" ]] || fail "slash branch record is not written under unintended nested path"
)

case_colliding_names() (
  set -euo pipefail
  prepare_fixture collisions
  make_branch team/topic topic
  make_branch team_topic underscore
  local topic_sha underscore_sha records count
  topic_sha="$(git_real rev-parse refs/heads/team/topic)"
  underscore_sha="$(git_real rev-parse refs/heads/team_topic)"
  run_wrapper branch -D team/topic team_topic
  records="$(recovery_records)"
  count="$(printf '%s\n' "$records" | /usr/bin/grep -c . || true)"
  [[ "$count" -eq 2 ]] || fail "colliding names produce two recovery records (got $count)"
  assert_record "$(record_for_branch team/topic)" team/topic "$topic_sha"
  assert_record "$(record_for_branch team_topic)" team_topic "$underscore_sha"
)

case_long_branch() (
  set -euo pipefail
  prepare_fixture long
  local branch component
  printf -v component '%0130d' 0
  component=${component//0/a}
  branch="$component/$component/agent-old"
  make_branch "$branch" long
  local sha record basename
  sha="$(git_real rev-parse "refs/heads/$branch")"
  run_wrapper branch -D "$branch"
  record="$(record_for_branch "$branch")" || fail "long slash branch recovery record exists"
  assert_record "$record" "$branch" "$sha"
  basename="${record##*/}"
  [[ "${#basename}" -le 255 ]] || fail "recovery basename fits the filesystem component limit"
  case "$basename" in
    *[!a-zA-Z0-9._-]*) fail "recovery basename contains only safe filename characters" ;;
  esac
)

case_force_delete_forms() (
  set -euo pipefail
  prepare_fixture force-forms
  make_branch combined-force combined
  make_branch split-force split
  make_branch long-force long
  make_branch operand-force operand
  local combined_sha split_sha long_sha operand_sha
  combined_sha="$(git_real rev-parse refs/heads/combined-force)"
  split_sha="$(git_real rev-parse refs/heads/split-force)"
  long_sha="$(git_real rev-parse refs/heads/long-force)"
  operand_sha="$(git_real rev-parse refs/heads/operand-force)"
  run_wrapper branch -Df combined-force
  run_wrapper branch -d -f split-force
  run_wrapper branch --delete --force long-force
  run_wrapper branch operand-force -D
  assert_record "$(record_for_branch combined-force)" combined-force "$combined_sha"
  assert_record "$(record_for_branch split-force)" split-force "$split_sha"
  assert_record "$(record_for_branch long-force)" long-force "$long_sha"
  assert_record "$(record_for_branch operand-force)" operand-force "$operand_sha"
)

case_remote_tracking_branch() (
  set -euo pipefail
  prepare_fixture remote-tracking
  local sha record
  sha="$(git_real rev-parse refs/heads/main)"
  git_real update-ref refs/remotes/origin/topic "$sha"
  run_wrapper branch -r -D origin/topic
  record="$(record_for_branch origin/topic)" || fail "remote-tracking recovery record exists"
  if git_real show-ref --verify --quiet refs/remotes/origin/topic; then
    fail "remote-tracking ref is deleted before recovery"
    return 1
  fi
  assert_record "$record" origin/topic "$sha" refs/remotes/origin/topic
  [[ "$(git_real rev-parse refs/remotes/origin/topic)" == "$sha" ]] || fail "remote-tracking ref recovers at recorded SHA"
)

case_metachar_branch() (
  set -euo pipefail
  prepare_fixture metachar
  local branch='topic;>sentinel;' sha record
  make_branch "$branch" metachar
  sha="$(git_real rev-parse "refs/heads/$branch")"
  run_wrapper branch -D "$branch"
  record="$(record_for_branch "$branch")" || fail "metacharacter branch recovery record exists"
  assert_record "$record" "$branch" "$sha"
  [[ "$(git_real rev-parse "refs/heads/$branch")" == "$sha" ]] || fail "metacharacter branch recovers at recorded SHA"
)

poison_trash() {
  remove_owned_path "$CASE_TRASH"
  printf 'poison\n' > "$CASE_TRASH"
}

case_poison_single() (
  set -euo pipefail
  prepare_fixture poison-single
  make_branch protected-branch protected
  poison_trash
  local before err
  before="$(git_real rev-parse refs/heads/protected-branch)"
  err="$CASE_HOME/error.log"
  if run_wrapper branch -D protected-branch >"$CASE_HOME/output.log" 2>"$err"; then
    fail "branch deletion refuses when recovery storage is unavailable"
  fi
  [[ "$(git_real rev-parse refs/heads/protected-branch)" == "$before" ]] || fail "poisoned recovery leaves branch ref intact"
  /usr/bin/grep -Eiq 'trash|recover|save|write' "$err" || fail "poisoned recovery reports storage failure"
)

case_poison_batch() (
  set -euo pipefail
  prepare_fixture poison-batch
  make_branch ordinary-batch ordinary
  make_branch scratch-archive/agent-batch slash
  poison_trash
  local ordinary_before slash_before
  ordinary_before="$(git_real rev-parse refs/heads/ordinary-batch)"
  slash_before="$(git_real rev-parse refs/heads/scratch-archive/agent-batch)"
  if run_wrapper branch -D ordinary-batch scratch-archive/agent-batch >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "batch branch deletion refuses when recovery storage is unavailable"
  fi
  [[ "$(git_real rev-parse refs/heads/ordinary-batch)" == "$ordinary_before" ]] || fail "poisoned batch preserves ordinary branch"
  [[ "$(git_real rev-parse refs/heads/scratch-archive/agent-batch)" == "$slash_before" ]] || fail "poisoned batch preserves slash branch"
)

case_poison_existing_dir() (
  set -euo pipefail
  prepare_fixture poison-existing-dir
  make_branch permission-protected protected
  local before
  before="$(git_real rev-parse refs/heads/permission-protected)"
  trap '/bin/chmod u+rwx "$CASE_TRASH" 2>/dev/null || true' EXIT
  /bin/chmod 0500 "$CASE_TRASH"
  if run_wrapper branch -D permission-protected >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "branch deletion refuses when record destination cannot be opened"
    return 1
  fi
  [[ "$(git_real rev-parse refs/heads/permission-protected)" == "$before" ]] || fail "permission-denied recovery preserves branch ref"
  /usr/bin/grep -Eiq 'trash|recover|save|write|permission|denied' "$CASE_HOME/error.log" || fail "permission-denied recovery reports storage failure"
)

case_branch_tag_ambiguity() (
  set -euo pipefail
  prepare_fixture ambiguity
  make_branch ambiguous branch
  local branch_sha tag_sha record
  branch_sha="$(git_real rev-parse refs/heads/ambiguous)"
  printf 'tag target\n' > "$CASE_REPO/file.txt"
  git_real add file.txt
  git_real commit -q -m 'tag target' -- file.txt
  tag_sha="$(git_real rev-parse HEAD)"
  git_real tag ambiguous "$tag_sha"
  [[ "$branch_sha" != "$tag_sha" ]] || fail "branch and tag ambiguity fixture has distinct tips"
  run_wrapper branch -D ambiguous
  record="$(record_for_branch ambiguous)" || fail "ambiguous branch recovery record exists"
  assert_record "$record" ambiguous "$branch_sha"
)

case_invalid_branch() (
  set -euo pipefail
  prepare_fixture invalid
  make_branch survivor survivor
  local before
  before="$(git_real rev-parse refs/heads/survivor)"
  if run_wrapper branch -D missing-branch >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "missing branch deletion returns nonzero"
  fi
  [[ "$(git_real rev-parse refs/heads/survivor)" == "$before" ]] || fail "invalid deletion leaves survivor unchanged"
  if run_wrapper branch -D survivor missing-branch >"$CASE_HOME/batch-output.log" 2>"$CASE_HOME/batch-error.log"; then
    fail "batch with missing branch returns nonzero"
  fi
  [[ "$(git_real rev-parse refs/heads/survivor)" == "$before" ]] || fail "batch with missing branch leaves survivor unchanged"
  if run_wrapper branch -D >"$CASE_HOME/empty-output.log" 2>"$CASE_HOME/empty-error.log"; then
    fail "empty branch deletion returns nonzero"
  fi
  [[ "$(git_real rev-parse refs/heads/survivor)" == "$before" ]] || fail "empty deletion leaves survivor unchanged"
)

case_stash_drop_poison() (
  set -euo pipefail
  prepare_fixture stash-drop
  printf 'stash content\n' > "$CASE_REPO/file.txt"
  git_real stash push -q -m drop-stash
  local before
  before="$(git_real stash list)"
  poison_trash
  if run_wrapper stash drop >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "stash drop refuses when recovery storage is unavailable"
  fi
  [[ "$(git_real stash list)" == "$before" ]] || fail "poisoned stash drop preserves stash ref"
)

case_stash_clear_poison() (
  set -euo pipefail
  prepare_fixture stash-clear
  printf 'stash one\n' > "$CASE_REPO/file.txt"
  git_real stash push -q -m stash-one
  printf 'stash two\n' > "$CASE_REPO/file.txt"
  git_real stash push -q -m stash-two
  local before
  before="$(git_real stash list)"
  poison_trash
  if run_wrapper stash clear >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "stash clear refuses when recovery storage is unavailable"
  fi
  [[ "$(git_real stash list)" == "$before" ]] || fail "poisoned stash clear preserves stash refs"
)

case_reset_poison() (
  set -euo pipefail
  prepare_fixture reset
  printf 'reset target\n' > "$CASE_REPO/file.txt"
  local before
  before="$(cat "$CASE_REPO/file.txt")"
  poison_trash
  if run_wrapper reset --hard >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "reset --hard refuses when recovery storage is unavailable"
  fi
  [[ "$(cat "$CASE_REPO/file.txt")" == "$before" ]] || fail "poisoned reset preserves working-tree bytes"
)

# clean, checkout and restore destroy file contents that only a snapshot saves.
# $1 is how the trash is broken: poison (a file in its place) or readonly.
snapshot_poison_case() {
  local breakage="$1" subcommand
  prepare_fixture "snapshot-$breakage"
  printf 'unsaved edit\n' > "$CASE_REPO/file.txt"
  printf 'untracked\n' > "$CASE_REPO/untracked.txt"
  if [[ "$breakage" == readonly ]]; then
    trap '/bin/chmod u+rwx "$CASE_TRASH" 2>/dev/null || true' EXIT
    /bin/chmod 0500 "$CASE_TRASH"
  else
    poison_trash
  fi
  for subcommand in "clean -f" "checkout -- file.txt" "restore file.txt"; do
    # shellcheck disable=SC2086 # the words are separate git arguments
    if run_wrapper $subcommand >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
      fail "git $subcommand refuses when the trash is unusable ($breakage)"
    fi
    [[ "$(cat "$CASE_REPO/file.txt")" == 'unsaved edit' ]] || fail "git $subcommand keeps the unsaved edit"
    [[ -f "$CASE_REPO/untracked.txt" ]] || fail "git $subcommand keeps the untracked file"
    /usr/bin/grep -q 'refusing git' "$CASE_HOME/error.log" || fail "git $subcommand says it was refused"
  done
}

case_snapshot_poison() (
  set -euo pipefail
  snapshot_poison_case poison
)

case_snapshot_readonly() (
  set -euo pipefail
  snapshot_poison_case readonly
)

# Every file git is about to destroy must reach the trash, whatever its name and
# wherever the command runs. Git quotes unusual names and prints clean's paths
# relative to the current folder, so each of these was once lost for good.
case_snapshot_names() (
  set -euo pipefail
  prepare_fixture snapshot-names
  local i subcommand
  local -a names=('plain.txt' $'caf\303\251.txt' 'two words.txt' "it's \"quoted\".txt" $'tab\there.txt' $'line\nbreak.txt' 'back\slash.txt')
  saved() { /usr/bin/find "$CASE_TRASH" -type f -exec /usr/bin/grep -lx "$1" {} + 2>/dev/null | /usr/bin/grep -q .; }

  mkdir -p "$CASE_REPO/sub/folder"
  # A tracked file, or git exits 1 for being asked to remove its own folder.
  printf 'tracked\n' > "$CASE_REPO/sub/tracked.txt"
  git_real add sub/tracked.txt
  git_real commit -q -m sub
  for i in "${!names[@]}"; do printf 'clean %s\n' "$i" > "$CASE_REPO/sub/${names[i]}"; done
  printf 'in folder\n' > "$CASE_REPO/sub/folder/inner.txt"
  run_wrapper -C sub clean -fd >/dev/null 2>&1 || fail "clean from a subfolder runs"
  [[ ! -e "$CASE_REPO/sub/plain.txt" ]] || fail "clean from a subfolder removes the file"
  for i in "${!names[@]}"; do saved "clean $i" || fail "clean from a subfolder saves ${names[i]}"; done
  [[ -f "$CASE_TRASH/folder/inner.txt" ]] || fail "a cleaned folder keeps its name in the trash"

  printf 'quiet\n' > "$CASE_REPO/quiet.txt"
  run_wrapper clean -fq >/dev/null 2>&1 || fail "clean -fq runs"
  saved quiet || fail "clean -fq saves the file"

  git_real config clean.requireForce false
  printf 'no force\n' > "$CASE_REPO/noforce.txt"
  run_wrapper clean >/dev/null 2>&1 || fail "clean without -f runs when git allows it"
  saved 'no force' || fail "clean without -f saves the file when git allows it"

  for i in "${!names[@]}"; do printf 'base\n' > "$CASE_REPO/${names[i]}"; done
  git_real add -A
  git_real commit -q -m names
  for subcommand in checkout restore; do
    for i in "${!names[@]}"; do printf '%s %s\n' "$subcommand" "$i" > "$CASE_REPO/${names[i]}"; done
    run_wrapper "$subcommand" . >/dev/null 2>&1 || fail "$subcommand runs"
    for i in "${!names[@]}"; do saved "$subcommand $i" || fail "$subcommand saves ${names[i]}"; done
  done
)

case_force_push_poison() (
  set -euo pipefail
  prepare_fixture force-push
  local remote before
  remote="$WORK/force-push/remote.git"
  /usr/bin/git init -q --bare "$remote"
  git_real remote add origin "$remote"
  git_real push -q origin main
  before="$(/usr/bin/git --git-dir "$remote" rev-parse refs/heads/main)"
  printf 'force push target\n' > "$CASE_REPO/file.txt"
  git_real add file.txt
  git_real commit -q -m 'force push target' -- file.txt
  poison_trash
  if run_wrapper push --force origin main >"$CASE_HOME/output.log" 2>"$CASE_HOME/error.log"; then
    fail "force push refuses when recovery storage is unavailable"
  fi
  [[ "$(/usr/bin/git --git-dir "$remote" rev-parse refs/heads/main)" == "$before" ]] || fail "poisoned force push preserves remote ref"
)

run_case() {
  local name="$1"; shift
  local output_file="$WORK/case-$name.log" rc=0
  if [[ -n "$CASE_FILTER" && "$name" != "$CASE_FILTER" ]]; then
    return 0
  fi
  CASES=$((CASES + 1))
  if [[ -n "$CASE_FILTER" ]]; then
    # A simple command preserves each case's errexit behavior. Putting this
    # call in an if/assignment condition would suppress its early assertions.
    "$@" >"$output_file" 2>&1
  else
    printf 'RUN: %s\n' "$name"
    /usr/bin/perl -e 'alarm 300; exec @ARGV or die "exec: $!"' \
      /bin/bash "$SCRIPT_DIR/test-git-recovery.sh" --case "$name" \
      >"$output_file" 2>&1
  fi
  rc=$?
  if [[ "$rc" -eq 0 ]]; then
    printf 'PASS: %s\n' "$name"
  else
    FAILURES=$((FAILURES + 1))
    output="$(/bin/cat "$output_file")"
    printf 'FAIL: %s (exit %s)\n%s\n' "$name" "$rc" "$output" >&2
  fi
}

run_case ordinary-branch case_ordinary_branch
run_case slash-branch case_slash_branch
run_case colliding-branch-names case_colliding_names
run_case long-slash-branch case_long_branch
run_case force-delete-forms case_force_delete_forms
run_case remote-tracking-branch case_remote_tracking_branch
run_case metacharacter-branch case_metachar_branch
run_case poisoned-single-branch case_poison_single
run_case poisoned-batch-branches case_poison_batch
run_case poisoned-existing-trash-dir case_poison_existing_dir
run_case branch-tag-ambiguity case_branch_tag_ambiguity
run_case invalid-branch case_invalid_branch
run_case poisoned-stash-drop case_stash_drop_poison
run_case poisoned-stash-clear case_stash_clear_poison
run_case poisoned-reset-hard case_reset_poison
run_case poisoned-force-push case_force_push_poison
run_case poisoned-file-snapshot case_snapshot_poison
run_case readonly-file-snapshot case_snapshot_readonly
run_case every-file-name-snapshot case_snapshot_names

if [[ "$FAILURES" -gt 0 ]]; then
  printf '%s failure(s)\n' "$FAILURES" >&2
  exit 1
fi
if [[ "$CASES" -eq 0 ]]; then
  printf 'Unknown Git recovery case: %s\n' "$CASE_FILTER" >&2
  exit 2
fi
printf 'All %s Git recovery contract cases passed\n' "$CASES"

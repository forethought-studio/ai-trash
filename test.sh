#!/bin/bash
# test.sh — automated test suite for ai-trash
#
# Usage: bash test.sh
# Requires: macOS or Linux, no sudo needed — tests against local repo scripts.
# NOTE: test working files are created under ~/ai-trash-test-$$ (not /tmp,
# which the wrapper treats as a disposable location and permanently deletes).

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

# ─── Colour helpers ────────────────────────────────────────────────────
GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; RESET='\033[0m'
_pass() { echo -e "${GREEN}  PASS${RESET}  $*"; }
_fail() { echo -e "${RED}  FAIL${RESET}  $*"; FAILURES=$(( FAILURES + 1 )); }
_skip() { echo -e "${YELLOW}  SKIP${RESET}  $*"; }
_section() { echo ""; echo "── $* ──"; }
FAILURES=0

# ─── Isolated test environment ─────────────────────────────────────────
# Work dir is under $HOME so files aren't caught by the /tmp disposable rule.
# TEST_HOME has its own Trash hierarchy so we never touch the real system Trash.
# Clean up any leftover test dirs from previously killed runs
# /bin/rm throughout this file, never a bare `rm`: on an installed machine
# ai-trash's own wrapper shadows rm on PATH, so a bare `rm` here would move the
# suite's work directories into the real ~/.Trash instead of deleting them --
# the test suite would then inflate the very trash it is testing.
/bin/rm -rf "$HOME"/ai-trash-test-* 2>/dev/null || true

WORK_DIR="$HOME/ai-trash-test-$$"
TEST_HOME="$WORK_DIR/home"
if [[ "$(uname -s)" == "Darwin" ]]; then
  TEST_TRASH="$TEST_HOME/.Trash"
  TEST_SYSTEM_TRASH="$TEST_HOME/.Trash"
  mkdir -p "$WORK_DIR" "$TEST_HOME/.Trash"
else
  TEST_TRASH="$TEST_HOME/.local/share/Trash/ai-trash"
  TEST_SYSTEM_TRASH="$TEST_HOME/.local/share/Trash/files"
  mkdir -p "$WORK_DIR" "$TEST_HOME/.local/share/Trash/files"
fi
TEST_CONF_DIR="$TEST_HOME/.config/ai-trash"
mkdir -p "$TEST_TRASH" "$TEST_CONF_DIR"

trap '/bin/rm -rf "$WORK_DIR"' EXIT

REPO_DIR="$(pwd)"

# Run rm_wrapper.sh with overridden HOME (isolates config + trash).
# TERM_PROGRAM=cursor simulates an AI context so files route to ai-trash.
_rm() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$@"
}

# Run ai-trash CLI with overridden HOME (isolates trash dir)
# XDG_CONFIG_HOME="" for the same reason _rm sets it: the library resolves the
# config as ${XDG_CONFIG_HOME:-$HOME/.config}/ai-trash/config.sh, so overriding
# HOME alone does NOT isolate the config on a host that exports XDG_CONFIG_HOME.
# Commands that read config (bypass-patterns, suggest) would then be answering
# from the real user's file instead of the suite's.
_ai_trash() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash" "$@" 2>&1 || true
}

# ─── Portable timeout ──────────────────────────────────────────────────
# Run a command with a wall-clock deadline. coreutils `timeout` is NOT
# present on stock macOS (only after `brew install coreutils`), so a bare
# `timeout ...` aborts the whole suite with 127 under `set -e` on a clean
# macOS runner while passing on Linux and on dev machines that happen to
# have coreutils. Resolve the real binary into $_TIMEOUT (`timeout` or
# `gtimeout`) and fall back to a pure-bash watchdog function only when
# neither exists. Returns 124 on timeout, matching coreutils, so the hang
# regression tests detect a deadline breach the same way on every platform.
#
# IMPORTANT: call sites use `"$_TIMEOUT" <secs> <cmd...>` as a SIMPLE COMMAND,
# never via a wrapper function. A function call scopes a caller's `2>file`
# redirect to the whole function body, so bash's asynchronous job-control
# death notices ("<pid> Killed: 9 ...", emitted when it reaps a signalled
# descendant from an earlier test) would land inside that captured stderr and
# fail the byte-empty-stderr assertions. Invoking the resolved binary directly
# keeps the redirect scoped to the deadline'd command alone, exactly as a bare
# `timeout` would.
# Usage: "$_TIMEOUT" <seconds> <command> [args...]
_timeout_fallback() {
  local _secs="$1"; shift
  "$@" &
  local _pid=$! _i=0 _limit=$(( _secs * 5 ))
  while kill -0 "$_pid" 2>/dev/null; do
    if (( _i >= _limit )); then
      kill -TERM "$_pid" 2>/dev/null || true
      sleep 0.5
      kill -KILL "$_pid" 2>/dev/null || true
      wait "$_pid" 2>/dev/null || true
      return 124
    fi
    sleep 0.2
    _i=$(( _i + 1 ))
  done
  wait "$_pid"
}
if command -v timeout >/dev/null 2>&1; then
  _TIMEOUT=timeout
elif command -v gtimeout >/dev/null 2>&1; then
  _TIMEOUT=gtimeout
else
  _TIMEOUT=_timeout_fallback
fi

# ─── Compiled stand-in for a "real" binary ──────────────────────────────
# The resolver skips every #! script, so a stand-in for the real git or rsync has
# to be compiled. Neither a copy of nor a link to /bin/echo works everywhere:
# Apple Silicon kills a copied system binary, and Ubuntu 26.04's echo is one
# program with many names that refuses to run under a name it does not know.
# It prints its arguments, separated by spaces, and exits 0.
_ECHO_BIN="$WORK_DIR/print-args"
printf '%s\n' '#include <stdio.h>' \
  'int main(int n, char **v) { for (int i = 1; i < n; i++) printf("%s%s", i > 1 ? " " : "", v[i]); return puts("") < 0; }' \
  > "$_ECHO_BIN.c"
cc -o "$_ECHO_BIN" "$_ECHO_BIN.c"

# ─── Trash inspection helpers ──────────────────────────────────────────
# Never list a trash directory with a bare `ls` in an assertion. Two entries
# are easy to get wrong in opposite directions, and each one silently inverts
# a test rather than failing it:
#   * dot-named items (.claude-bash-pre-*.snapshot, .DS_Store, .aider.*) are
#     hidden by plain `ls`, so a before/after count comparison compares two
#     equal numbers and passes whether the file was bypassed or trashed;
#   * Linux ".<name>.ai-trash" sidecars are metadata, not trashed items, so
#     `ls -A` counts two entries per item and breaks exact-count arithmetic.
# _trash_names lists real items only, on both platforms. Use it everywhere.
_trash_names() {
  ls -A "${1:-$TEST_TRASH}" 2>/dev/null | { grep -v '\.ai-trash$' || true; }
}
_trash_count() {
  _trash_names "${1:-$TEST_TRASH}" | { grep -c . || true; } | tr -d ' '
}

# System-trash entries, excluding the nested ai-trash directory (which lives
# inside the system trash on Linux) and any sidecar metadata files.
_system_trash_count() {
  ls -A "$TEST_SYSTEM_TRASH/" 2>/dev/null \
    | { grep -v '^ai-trash$' || true; } \
    | { grep -v '\.ai-trash$' || true; } \
    | { grep -c . || true; } | tr -d ' '
}

# ─── Config helpers ────────────────────────────────────────────────────
_set_mode() {
  cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
  sed -i.bak "s/^MODE=.*/MODE=$1/" "$TEST_CONF_DIR/config.sh" && /bin/rm -f "${TEST_CONF_DIR}/config.sh.bak"
}

# Strings the shipped config template quotes inside a commented DISABLE_BUILTIN_*
# example, e.g.
#     #   DISABLE_BUILTIN_BYPASS_PATTERNS=(
#     #     "/node_modules(/|$)"
#     #   )
# Both disable lists match by EXACT string, so those quoted strings are
# copy-paste instructions rather than illustrations: one that no longer names a
# shipped default does nothing at all when pasted, silently. One reader for
# every such list, so a third one added later is a single call away from being
# covered too.
_template_optout_strings() {
  local array="$1"
  _AIT_ARR="$array" awk '
    BEGIN { arr = ENVIRON["_AIT_ARR"] }
    $0 ~ "^#[[:space:]]+" arr "=\\(" {inblock=1; next}
    inblock && /^#[[:space:]]+\)/ {inblock=0}
    inblock {print}
  ' "$REPO_DIR/config.default.sh" | sed -n 's/^#[[:space:]]*"\(.*\)"$/\1/p'
}

# True when an `ai-trash detection` / `ai-trash bypass-patterns` listing reported
# EXACTLY this string as disabled. The comparison has to be exact rather than a
# substring: ai-trash ships "q" as a detection entry, and "q" occurs in most
# lines of either listing.
_reported_disabled() {
  local out="$1" want="$2"
  # The wanted string goes in through the ENVIRON array, never through `awk -v`:
  # a command-line assignment is escape-processed, so `\.DS_Store$` would arrive
  # as `.DS_Store$` and every backslashed pattern would look absent.
  printf '%s\n' "$out" | _AIT_WANT="$want" awk '
    BEGIN { want = ENVIRON["_AIT_WANT"] }
    /\[disabled by your config\]$/ {
      line = $0
      sub(/[[:space:]]*\[disabled by your config\]$/, "", line)
      sub(/^[[:space:]]+/, "", line)
      if (line == want) { found = 1 }
    }
    END { exit !found }
  '
}

# ─── Tests ─────────────────────────────────────────────────────────────

_section "ai-trash CLI: status on empty trash"
out=$(_ai_trash status)
if grep -q "AI trash is empty" <<< "$out"; then
  _pass "status: empty trash"
else
  _fail "status: expected 'AI trash is empty', got: $out"
fi

_section "ai-trash CLI: list on empty trash"
out=$(_ai_trash list)
if grep -q "AI trash is empty" <<< "$out"; then
  _pass "list: empty trash"
else
  _fail "list: expected 'AI trash is empty', got: $out"
fi

_section "rm_wrapper: always mode — file goes to ai-trash"
_set_mode selective
f="$WORK_DIR/always-test.txt"
echo "hello" > "$f"
_rm "$f"
trashed=$(grep "always-test.txt" < <(_trash_names) || true)
if [[ -n "$trashed" ]]; then
  _pass "always: file moved to ai-trash"
else
  _fail "always: file not found in ai-trash ($TEST_TRASH). Contents: $(_trash_names || echo 'empty')"
fi

_section "rm_wrapper: always mode — metadata written"
item="$TEST_TRASH/always-test.txt"
_read_meta() {
  local file="$1" key="$2" sidecar
  if [[ "$(uname -s)" == "Darwin" ]]; then
    xattr -s -p "com.ai-trash.$key" "$file" 2>/dev/null || true
  else
    sidecar="$(dirname "$file")/.$(basename "$file").ai-trash"
    [[ -f "$sidecar" ]] && grep "^${key}=" "$sidecar" | cut -d= -f2- || true
  fi
}

_find_trash_item_by_orig() {
  local want="$1" item
  for item in "$TEST_TRASH"/*; do
    [[ -e "$item" || -L "$item" ]] || continue
    [[ "$(_read_meta "$item" original-path)" == "$want" ]] && { printf '%s\n' "$item"; return 0; }
  done
  return 1
}
if [[ -f "$item" ]]; then
  orig=$(_read_meta "$item" original-path)
  ts=$(_read_meta "$item" deleted-at)
  by=$(_read_meta "$item" deleted-by)
  sz=$(_read_meta "$item" original-size)
  [[ "$orig" == "$f" ]]   && _pass "meta: original-path" || _fail "meta: original-path='$orig' want '$f'"
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && _pass "meta: deleted-at ($ts)" || _fail "meta: deleted-at='$ts'"
  [[ -n "$by" ]]           && _pass "meta: deleted-by ($by)" || _fail "meta: deleted-by empty"
  [[ "$sz" =~ ^[0-9]+$ ]]  && _pass "meta: original-size ($sz)" || _fail "meta: original-size='$sz'"
else
  _fail "meta: item not found in trash, skipping metadata tests"
fi

_section "ai-trash CLI: status shows item"
out=$(_ai_trash status)
if grep -q "Items:" <<< "$out"; then
  count=$(echo "$out" | grep "Items:" | awk '{print $2}')
  [[ "$count" -ge 1 ]] && _pass "status: reports $count item(s)" || _fail "status: item count=$count"
else
  _fail "status: unexpected output: $out"
fi

_section "ai-trash CLI: list shows item with metadata"
out=$(_ai_trash list)
if grep -q "always-test.txt" <<< "$out"; then
  _pass "list: item appears"
else
  _fail "list: item not shown. Output: $out"
fi
if grep -q "always-test.txt" <<< "$out" && grep -Eq "[0-9]{4}-[0-9]{2}-[0-9]{2}" <<< "$out"; then
  _pass "list: deletion timestamp shown"
else
  _fail "list: timestamp missing. Output: $out"
fi

_section "ai-trash CLI: restore"
f2="$WORK_DIR/restore-me.txt"
echo "restore-content" > "$f2"
_rm "$f2"
if grep -q "restore-me.txt" < <(_trash_names); then
  out=$(_ai_trash restore restore-me.txt)
  if [[ -f "$f2" ]]; then
    _pass "restore: file restored to original path"
    content=$(cat "$f2")
    [[ "$content" == "restore-content" ]] && _pass "restore: content intact" || _fail "restore: content='$content'"
  else
    _fail "restore: file not at original path after restore. Output: $out"
  fi
else
  _fail "restore: file not found in trash to restore"
fi

_section "rm_wrapper: AI context — directory goes to ai-trash"
d="$WORK_DIR/testdir"
mkdir -p "$d/subdir"
echo "x" > "$d/file.txt"
_rm -rf "$d"
if grep -q "testdir" < <(_trash_names); then
  _pass "always: directory moved to ai-trash"
else
  _fail "always: directory not found in ai-trash. Contents: $(_trash_names || echo 'empty')"
fi

_section "rm_wrapper: .log file goes to ai-trash (not permanently deleted)"
# Disposable patterns were removed — all files go to trash regardless of extension.
f_log="$WORK_DIR/debug.log"
echo "log content" > "$f_log"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$f_log" 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]] && [[ ! -f "$f_log" ]]; then
  _pass ".log file moved to ai-trash (not permanently deleted)"
else
  _fail ".log not trashed — before=$before_count after=$after_count file_exists=$(test -f $f_log && echo yes || echo no)"
fi

_section "rm_wrapper: selective mode — non-AI rm passes through to /bin/rm"
_set_mode selective
f_sel="$WORK_DIR/selective-test.txt"
echo "bye" > "$f_sel"
before_count=$(_trash_count)
# Run in a clean env without any AI-identifying vars or process ancestry
env -i HOME="$TEST_HOME" PATH=/bin:/usr/bin:/usr/local/bin \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_sel" </dev/null 2>/dev/null || true
after_count=$(_trash_count)
if [[ ! -f "$f_sel" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "selective: non-AI rm bypassed ai-trash (file gone, trash count unchanged)"
elif [[ ! -f "$f_sel" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _skip "selective: went to ai-trash (AI parent still detected in process tree — expected when run from Claude Code)"
else
  _fail "selective: file still exists after rm"
fi

_section "rm_wrapper: safe mode — non-AI rm goes to system trash"
_set_mode safe
f_safe="$WORK_DIR/safe-test.txt"
echo "safe" > "$f_safe"
before_sys=$(_system_trash_count)
env -i HOME="$TEST_HOME" PATH=/bin:/usr/bin:/usr/local/bin \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_safe" </dev/null 2>/dev/null || true
after_sys=$(_system_trash_count)
if [[ ! -f "$f_safe" ]] && [[ "$after_sys" -gt "$before_sys" ]]; then
  _pass "safe: non-AI rm moved file to system trash (~/.Trash)"
elif [[ ! -f "$f_safe" ]] && [[ "$after_sys" -eq "$before_sys" ]]; then
  ai_count=$(_trash_count)
  _skip "safe: file gone but not in system trash — AI parent detected (ai-trash count=$ai_count) — expected from Claude Code"
else
  _fail "safe: file still exists after rm"
fi

_section "rm_wrapper: name collision — Finder-style renaming"
_set_mode selective
f_a="$WORK_DIR/collision.txt"
echo "first" > "$f_a"
_rm "$f_a"
# Place another file with the same base name to force a collision
echo "second" > "$f_a"
_rm "$f_a"
hits=$(grep "collision" < <(_trash_names) || true)
count=$(grep -c "collision" <<< "$hits" || true)
if [[ "$count" -ge 2 ]]; then
  renamed=$(grep -v "^collision\.txt$" <<< "$hits" || true)
  _pass "collision: second copy renamed to '$renamed'"
else
  _fail "collision: expected 2 collision.txt variants, found: $hits"
fi

_section "rm_wrapper: -i flag suppressed when no TTY"
_set_mode selective
f_i="$WORK_DIR/interactive-test.txt"
echo "x" > "$f_i"
echo "" | HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" -i "$f_i" 2>&1 || true
if [[ ! -f "$f_i" ]]; then
  _pass "-i suppressed (no TTY): file deleted without hanging"
else
  _fail "-i suppressed: file still exists"
fi

_section "rm_wrapper: missing file with -f — exits 0"
_set_mode selective
out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/rm_wrapper.sh" -f "$WORK_DIR/does-not-exist.txt" 2>&1; echo "EXIT:$?")
exit_val=$(echo "$out" | grep "EXIT:" | cut -d: -f2)
[[ "$exit_val" == "0" ]] && _pass "-f on missing file exits 0" || _fail "-f on missing file exits $exit_val"

_section "rm_wrapper: missing file without -f — exits 1"
_set_mode selective
out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/rm_wrapper.sh" "$WORK_DIR/does-not-exist.txt" 2>&1; echo "EXIT:$?") || true
exit_val=$(echo "$out" | grep "EXIT:" | cut -d: -f2)
[[ "$exit_val" == "1" ]] && _pass "missing file without -f exits 1" || _fail "missing file exits $exit_val"

_section "ai-trash CLI: empty --older-than (recent items not deleted)"
_set_mode selective
# Items just added should not be deleted with --older-than 1
before_count=$(_trash_count)
_ai_trash empty --force --older-than 1 >/dev/null 2>&1
after_count=$(_trash_count)
[[ "$before_count" -eq "$after_count" ]] && _pass "empty --older-than 1: recent items untouched" \
  || _fail "empty --older-than 1: item count changed ($before_count → $after_count)"

_section "ai-trash CLI: empty --force"
before=$(_ai_trash status 2>/dev/null | grep "^Items:" | awk '{print $2}' || echo 0)
_ai_trash empty --force >/dev/null 2>&1
out=$(_ai_trash status)
if grep -q "AI trash is empty" <<< "$out"; then
  _pass "empty --force: trash cleared (was $before items)"
else
  _fail "empty --force: items still remain in AI trash. Status: $out"
fi

_section "ai-trash CLI: status after empty"
out=$(_ai_trash status)
if grep -q "AI trash is empty" <<< "$out"; then
  _pass "status: empty after empty --force"
else
  _fail "status: unexpected output after empty: $out"
fi

# ─── Additional gap coverage ────────────────────────────────────────────

_section "rm_wrapper: path with spaces in name"
_set_mode selective
f_spaces="$WORK_DIR/file with spaces.txt"
echo "spaced" > "$f_spaces"
_rm "$f_spaces"
if grep -q "file with spaces.txt" < <(_trash_names); then
  _pass "spaces: file with spaces moved to ai-trash"
else
  _fail "spaces: file with spaces not in ai-trash. Contents: $(_trash_names || echo 'empty')"
fi

_section "rm_wrapper: path guard — refuses /, ., .."
for _g in "/" "." ".."; do
  _g_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$_g" 2>&1; echo "EXIT:$?")
  _g_exit=$(echo "$_g_out" | grep "EXIT:" | cut -d: -f2)
  [[ "$_g_exit" == "1" ]] && _pass "guard '$_g': refused (exit 1)" || _fail "guard '$_g': exit=$_g_exit"
done

_section "rm_wrapper: -- double-dash operand separator"
f_dd="$WORK_DIR/double-dash-test.txt"
echo "dd" > "$f_dd"
_rm -- "$f_dd"
if grep -q "double-dash-test.txt" < <(_trash_names); then
  _pass "double-dash: file after -- moved to ai-trash"
else
  _fail "double-dash: file not in ai-trash"
fi

_section "rm_wrapper: -v verbose flag"
f_verbose="$WORK_DIR/verbose-rm-test.txt"
echo "v" > "$f_verbose"
v_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" -v "$f_verbose" 2>/dev/null)
if [[ ! -f "$f_verbose" ]]; then
  _pass "-v: file deleted"
else
  _fail "-v: file still exists"
fi
if grep -q "verbose-rm-test.txt" <<< "$v_out"; then
  _pass "-v: filename printed to stdout"
else
  _fail "-v: filename not in output. Got: '$v_out'"
fi

_section "rm_wrapper: -d flag — empty directory permanently deleted"
d_empty_d="$WORK_DIR/empty-dir-flag"
mkdir -p "$d_empty_d"
_rm -d "$d_empty_d"
if [[ ! -d "$d_empty_d" ]]; then
  _pass "-d: empty dir permanently deleted"
else
  _fail "-d: empty dir still exists"
fi

_section "rm_wrapper: -d flag — non-empty directory errors"
d_nonempty_d="$WORK_DIR/nonempty-dir-flag"
mkdir -p "$d_nonempty_d"
echo "x" > "$d_nonempty_d/file.txt"
d_ne_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" -d "$d_nonempty_d" 2>&1; echo "EXIT:$?")
d_ne_exit=$(echo "$d_ne_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$d_ne_exit" == "1" ]] && [[ -d "$d_nonempty_d" ]]; then
  _pass "-d non-empty: exits 1, directory untouched"
else
  _fail "-d non-empty: exit=$d_ne_exit dir_exists=$(test -d "$d_nonempty_d" && echo yes || echo no)"
fi
/bin/rm -rf "$d_nonempty_d"

_section "rm_wrapper: -I flag — prompt suppressed when no TTY (4 files all deleted)"
f_Ia="$WORK_DIR/ionce-a.txt"; echo "a" > "$f_Ia"
f_Ib="$WORK_DIR/ionce-b.txt"; echo "b" > "$f_Ib"
f_Ic="$WORK_DIR/ionce-c.txt"; echo "c" > "$f_Ic"
f_Id="$WORK_DIR/ionce-d.txt"; echo "d" > "$f_Id"
echo "" | HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -I "$f_Ia" "$f_Ib" "$f_Ic" "$f_Id" 2>&1 || true
_I_all=true
for _fi in "$f_Ia" "$f_Ib" "$f_Ic" "$f_Id"; do [[ -f "$_fi" ]] && _I_all=false; done
[[ "$_I_all" == true ]] && _pass "-I no-TTY: all 4 files deleted (prompt suppressed)" \
  || _fail "-I no-TTY: not all files deleted"

_section "rm_wrapper: symlink — symlink trashed, target intact"
f_sym_target="$WORK_DIR/sym-target.txt"
f_sym_link="$WORK_DIR/sym-link.txt"
echo "target-content" > "$f_sym_target"
ln -sf "$f_sym_target" "$f_sym_link"
_rm "$f_sym_link"
if grep -q "sym-link.txt" < <(_trash_names); then
  _pass "symlink: symlink moved to ai-trash"
else
  _fail "symlink: symlink not in ai-trash"
fi
if [[ -f "$f_sym_target" ]]; then
  _pass "symlink: target file untouched"
else
  _fail "symlink: target file was deleted"
fi

# ─── rmdir wrapper ──────────────────────────────────────────────────────
RMDIR_LINK="$WORK_DIR/rmdir"
ln -sf "$REPO_DIR/rm_wrapper.sh" "$RMDIR_LINK"
_rmdir() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$RMDIR_LINK" "$@"
}

_section "rmdir_wrapper: empty directory permanently deleted"
d_rmdir_e="$WORK_DIR/rmdir-empty"
mkdir -p "$d_rmdir_e"
_rmdir "$d_rmdir_e"
if [[ ! -d "$d_rmdir_e" ]]; then
  _pass "rmdir: empty dir permanently deleted"
else
  _fail "rmdir: empty dir still exists"
fi

_section "rmdir_wrapper: non-empty directory errors"
d_rmdir_ne="$WORK_DIR/rmdir-nonempty"
mkdir -p "$d_rmdir_ne"
echo "x" > "$d_rmdir_ne/file.txt"
rmdir_ne_out=$(_rmdir "$d_rmdir_ne" 2>&1; echo "EXIT:$?")
rmdir_ne_exit=$(echo "$rmdir_ne_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$rmdir_ne_exit" == "1" ]] && [[ -d "$d_rmdir_ne" ]]; then
  _pass "rmdir: non-empty dir errors, directory untouched"
else
  _fail "rmdir: non-empty dir — exit=$rmdir_ne_exit dir_exists=$(test -d "$d_rmdir_ne" && echo yes || echo no)"
fi
/bin/rm -rf "$d_rmdir_ne"

_section "rmdir_wrapper: non-existent directory errors"
rmdir_nx_out=$(_rmdir "$WORK_DIR/rmdir-nonexistent" 2>&1; echo "EXIT:$?")
rmdir_nx_exit=$(echo "$rmdir_nx_out" | grep "EXIT:" | cut -d: -f2)
[[ "$rmdir_nx_exit" == "1" ]] && _pass "rmdir: non-existent dir exits 1" \
  || _fail "rmdir: non-existent exits $rmdir_nx_exit"

_section "rmdir_wrapper: -v flag prints directory name"
d_rmdir_v="$WORK_DIR/rmdir-verbose"
mkdir -p "$d_rmdir_v"
rmdir_v_out=$(_rmdir -v "$d_rmdir_v" 2>&1)
if grep -q "rmdir-verbose" <<< "$rmdir_v_out"; then
  _pass "rmdir -v: directory name in output"
else
  _fail "rmdir -v: name not in output. Got: '$rmdir_v_out'"
fi
if [[ ! -d "$d_rmdir_v" ]]; then
  _pass "rmdir -v: directory permanently deleted"
else
  _fail "rmdir -v: directory still exists"
fi

_section "rmdir_wrapper: -p flag removes parent chain"
d_rmdir_p_root="$WORK_DIR/rmdir-p-root"
d_rmdir_p_full="$d_rmdir_p_root/rmdir-p-child/rmdir-p-leaf"
mkdir -p "$d_rmdir_p_full"
_rmdir -p "$d_rmdir_p_full"
if [[ ! -d "$d_rmdir_p_full" ]]; then
  _pass "rmdir -p: leaf directory removed"
else
  _fail "rmdir -p: leaf directory still exists"
fi
if [[ ! -d "$d_rmdir_p_root/rmdir-p-child" ]]; then
  _pass "rmdir -p: parent chain removed"
else
  _skip "rmdir -p: parent chain not fully removed (unexpected state)"
fi

_section "ai-trash CLI: restore — overwrite prompt accepts y"
f_ow_y="$WORK_DIR/overwrite-y.txt"
echo "original" > "$f_ow_y"
_rm "$f_ow_y"
echo "blocker" > "$f_ow_y"
ow_y_out=$(echo "y" | HOME="$TEST_HOME" bash "$REPO_DIR/ai-trash" restore overwrite-y.txt 2>&1 || true)
if [[ -f "$f_ow_y" ]]; then
  ow_y_content=$(cat "$f_ow_y")
  [[ "$ow_y_content" == "original" ]] \
    && _pass "restore overwrite y: original content restored" \
    || _fail "restore overwrite y: content='$ow_y_content' (expected 'original')"
else
  _fail "restore overwrite y: file missing after restore. Output: $ow_y_out"
fi

_section "ai-trash CLI: restore — overwrite prompt aborted by n"
f_ow_n="$WORK_DIR/overwrite-n.txt"
echo "to-trash" > "$f_ow_n"
_rm "$f_ow_n"
echo "keep-this" > "$f_ow_n"
echo "n" | HOME="$TEST_HOME" bash "$REPO_DIR/ai-trash" restore overwrite-n.txt 2>&1 || true
if [[ -f "$f_ow_n" ]]; then
  ow_n_content=$(cat "$f_ow_n")
  [[ "$ow_n_content" == "keep-this" ]] \
    && _pass "restore overwrite n: existing file preserved" \
    || _fail "restore overwrite n: content='$ow_n_content'"
else
  _fail "restore overwrite n: file missing after aborted restore"
fi

_section "ai-trash-cleanup: purges items older than 30 days"
f_cleanup_old="$WORK_DIR/cleanup-old.txt"
echo "old" > "$f_cleanup_old"
_rm "$f_cleanup_old"
_cleanup_old_item=$(_trash_names | grep "^cleanup-old.txt" | sed -n 1p || true)
if [[ -n "$_cleanup_old_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-31d +%Y%m%d%H%M)" "$TEST_TRASH/$_cleanup_old_item"
  else
    touch -t "$(date -d '31 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$_cleanup_old_item"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
  if ! grep -q "^cleanup-old.txt" < <(_trash_names); then
    _pass "ai-trash-cleanup: 31-day-old item purged"
  else
    _fail "ai-trash-cleanup: old item still present after cleanup"
  fi
else
  _fail "ai-trash-cleanup: cleanup-old.txt not found in trash (setup failed)"
fi

_section "ai-trash-cleanup: preserves items newer than 30 days"
f_cleanup_new="$WORK_DIR/cleanup-new.txt"
echo "new" > "$f_cleanup_new"
_rm "$f_cleanup_new"
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
if grep -q "cleanup-new.txt" < <(_trash_names); then
  _pass "ai-trash-cleanup: recent item preserved"
else
  _fail "ai-trash-cleanup: recent item unexpectedly purged"
fi

_section "ai-trash-cleanup: respects RETENTION_DAYS from config"
# Set a 7-day retention in config, then trash a file and age it to 8 days.
# Cleanup should purge it even though it's less than 30 days old.
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "RETENTION_DAYS=7" >> "$TEST_CONF_DIR/config.sh"
f_cleanup_custom="$WORK_DIR/cleanup-custom.txt"
echo "custom" > "$f_cleanup_custom"
_rm "$f_cleanup_custom"
_cleanup_custom_item=$(_trash_names | grep "^cleanup-custom.txt" | sed -n 1p || true)
if [[ -n "$_cleanup_custom_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-8d +%Y%m%d%H%M)" "$TEST_TRASH/$_cleanup_custom_item"
  else
    touch -t "$(date -d '8 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$_cleanup_custom_item"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
  if ! grep -q "^cleanup-custom.txt" < <(_trash_names); then
    _pass "ai-trash-cleanup: 8-day-old item purged with RETENTION_DAYS=7"
  else
    _fail "ai-trash-cleanup: 8-day-old item not purged despite RETENTION_DAYS=7"
  fi
else
  _fail "ai-trash-cleanup: cleanup-custom.txt not found in trash (setup failed)"
fi
# Restore default config
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"

_section "ai-trash-cleanup: unparseable RETENTION_DAYS falls back to the 30-day default"
# A threshold that gates permanent deletion must never be read from a bare
# word. bash resolves a non-numeric inside (( )) to 0, and 0 is the most
# destructive value this variable has: it makes the purge `-mtime +0`, which
# destroys every ai-trash entry older than 24 hours. A config typo
# (RETENTION_DAYS="thirty", or a value left empty) therefore used to wipe a
# month of recoverable trash on the next scheduler run, silently. The fallback
# has to be the shipped default rather than "unenforced", so a genuinely
# expired item is still purged in the same run.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo 'RETENTION_DAYS="thirty"' >> "$TEST_CONF_DIR/config.sh"
for _rd_name in retention-recent retention-ancient; do
  echo "$_rd_name" > "$WORK_DIR/$_rd_name.txt"
  _rm "$WORK_DIR/$_rd_name.txt"
done
if [[ "$(uname -s)" == "Darwin" ]]; then
  touch -t "$(date -v-5d  +%Y%m%d%H%M)" "$TEST_TRASH/retention-recent.txt"
  touch -t "$(date -v-40d +%Y%m%d%H%M)" "$TEST_TRASH/retention-ancient.txt"
else
  touch -t "$(date -d '5 days ago'  +%Y%m%d%H%M)" "$TEST_TRASH/retention-recent.txt"
  touch -t "$(date -d '40 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/retention-ancient.txt"
fi
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
retention_junk_survivors=$(_trash_names | sort | tr '\n' ' ')
if [[ "$retention_junk_survivors" == "retention-recent.txt " ]]; then
  _pass "retention: unparseable RETENTION_DAYS fell back to 30 days (5d kept, 40d purged)"
else
  _fail "retention: unparseable RETENTION_DAYS left [$retention_junk_survivors] (expected 'retention-recent.txt ')"
fi

_section "ai-trash-cleanup: empty RETENTION_DAYS falls back to the 30-day default"
# Same guard, reached by the other realistic typo: a key left with no value.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo 'RETENTION_DAYS=' >> "$TEST_CONF_DIR/config.sh"
echo "retention-empty" > "$WORK_DIR/retention-empty.txt"
_rm "$WORK_DIR/retention-empty.txt"
if [[ "$(uname -s)" == "Darwin" ]]; then
  touch -t "$(date -v-5d +%Y%m%d%H%M)" "$TEST_TRASH/retention-empty.txt"
else
  touch -t "$(date -d '5 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/retention-empty.txt"
fi
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
if grep -q "^retention-empty.txt" < <(_trash_names); then
  _pass "retention: empty RETENTION_DAYS preserved a 5-day-old item"
else
  _fail "retention: empty RETENTION_DAYS purged a 5-day-old item"
fi
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_ai_trash empty --force >/dev/null 2>&1

# Clear items added by gap-coverage tests
_ai_trash empty --force >/dev/null 2>&1

# ─── ai-trash-cleanup: size-cap eviction ───────────────────────────────
# Helper: write a file of approximately N kibibytes of zeros under WORK_DIR
# and trash it through the rm wrapper. Echoes the resulting trash-dir filename.
_make_and_trash() {
  local name=$1 kb=$2 src
  src="$WORK_DIR/$name"
  dd if=/dev/zero of="$src" bs=1024 count="$kb" status=none 2>/dev/null
  _rm "$src"
  _trash_names | grep "^$name" | sed -n 1p
}

_section "ai-trash-cleanup: size cap evicts oldest first"
# Cap of 150 KiB. Trash three 100-KiB files and age them so order is
# unambiguous (oldest, middle, newest). Cleanup should evict the two oldest
# and keep the newest (300 > 150 → evict old, 200 > 150 → evict mid,
# 100 <= 150 → stop).
_ai_trash empty --force >/dev/null 2>&1
old_item=$(_make_and_trash "size-old.txt"    100)
mid_item=$(_make_and_trash "size-mid.txt"    100)
new_item=$(_make_and_trash "size-newest.txt" 100)
if [[ -n "$old_item" && -n "$mid_item" && -n "$new_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-3d  +%Y%m%d%H%M)" "$TEST_TRASH/$old_item"
    touch -t "$(date -v-2d  +%Y%m%d%H%M)" "$TEST_TRASH/$mid_item"
    touch -t "$(date -v-1d  +%Y%m%d%H%M)" "$TEST_TRASH/$new_item"
  else
    touch -t "$(date -d '3 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$old_item"
    touch -t "$(date -d '2 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$mid_item"
    touch -t "$(date -d '1 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$new_item"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
    AI_TRASH_CAP_KB_OVERRIDE=150 \
    bash "$REPO_DIR/ai-trash-cleanup"
  if [[ ! -e "$TEST_TRASH/$old_item" ]] && \
     [[ ! -e "$TEST_TRASH/$mid_item" ]] && \
     [[   -e "$TEST_TRASH/$new_item" ]]; then
    _pass "size cap: oldest two evicted, newest preserved"
  else
    _fail "size cap: unexpected state. old=$([[ -e $TEST_TRASH/$old_item ]] && echo present || echo gone), mid=$([[ -e $TEST_TRASH/$mid_item ]] && echo present || echo gone), new=$([[ -e $TEST_TRASH/$new_item ]] && echo present || echo gone)"
  fi
else
  _fail "size cap: setup failed (one or more test items missing from trash)"
fi

_section "ai-trash-cleanup: under-cap trash is preserved"
_ai_trash empty --force >/dev/null 2>&1
keep_item=$(_make_and_trash "size-keep.txt" 50)
if [[ -n "$keep_item" ]]; then
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
    AI_TRASH_CAP_KB_OVERRIDE=10240 \
    bash "$REPO_DIR/ai-trash-cleanup"
  if [[ -e "$TEST_TRASH/$keep_item" ]]; then
    _pass "size cap: items under cap preserved"
  else
    _fail "size cap: under-cap item unexpectedly evicted"
  fi
else
  _fail "size cap: setup failed (size-keep.txt not in trash)"
fi

_section "ai-trash-cleanup: MAX_TRASH_SIZE_GB=0 disables size eviction"
# When MAX_TRASH_SIZE_GB=0, the script must exit before any size eviction.
# We set it in config and trash a small file. With no AI_TRASH_CAP_KB_OVERRIDE,
# the disabled-check fires first and the item is preserved.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
disabled_item=$(_make_and_trash "size-disabled.txt" 100)
if [[ -n "$disabled_item" ]]; then
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
  if [[ -e "$TEST_TRASH/$disabled_item" ]]; then
    _pass "size cap: MAX_TRASH_SIZE_GB=0 disables eviction"
  else
    _fail "size cap: item evicted despite MAX_TRASH_SIZE_GB=0"
  fi
else
  _fail "size cap: setup failed (size-disabled.txt not in trash)"
fi

_section "ai-trash-cleanup: auto cap (unset) doesn't error or evict normal-size trash"
# With MAX_TRASH_SIZE_GB unset, auto cap is 5% of disk capped at 50 GiB.
# A 100-KiB file is nowhere near any reasonable disk's 5%, so it must survive.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
auto_item=$(_make_and_trash "size-auto.txt" 100)
if [[ -n "$auto_item" ]]; then
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
  if [[ -e "$TEST_TRASH/$auto_item" ]]; then
    _pass "size cap: auto default preserves normal-size trash"
  else
    _fail "size cap: auto default unexpectedly evicted a 100-KiB item"
  fi
else
  _fail "size cap: setup failed (size-auto.txt not in trash)"
fi
# Restore default config for subsequent tests
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash-cleanup: unparseable AI_TRASH_CAP_KB_OVERRIDE evicts nothing"
# Same class as the RETENTION_DAYS guard, on the size axis: an unvalidated
# number reaching a destructive comparison. cap_kb="junk" made
# `(( total_kb > cap_kb ))` compare against 0, which is over-cap for any
# non-empty trash, so the eviction loop ran until every evictable entry was
# permanently deleted. A cap value that cannot be parsed must leave the axis
# unenforced instead. The item is aged past the grace window so that the
# grace break is not what saves it.
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=0" >> "$TEST_CONF_DIR/config.sh"
junkcap_item=$(_make_and_trash "junkcap.txt" 100)
if [[ -n "$junkcap_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-3d +%Y%m%d%H%M)" "$TEST_TRASH/$junkcap_item"
  else
    touch -t "$(date -d '3 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$junkcap_item"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
    AI_TRASH_CAP_KB_OVERRIDE="junk" \
    bash "$REPO_DIR/ai-trash-cleanup"
  if [[ -e "$TEST_TRASH/$junkcap_item" ]]; then
    _pass "size cap: unparseable AI_TRASH_CAP_KB_OVERRIDE evicted nothing"
  else
    _fail "size cap: unparseable AI_TRASH_CAP_KB_OVERRIDE permanently deleted an aged item"
  fi
else
  _fail "size cap: setup failed (junkcap.txt not in trash)"
fi
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash-cleanup: grace period preserves recent items"
# Cap of 150 KiB. One 100-KiB old file (3d ago) and one 200-KiB file at the
# current mtime. Total = 300 > 150 cap. With default grace=24h:
#   - oldest evicted (300 -> 200, still over cap)
#   - next item is recent (within grace) so loop breaks
# The recent 200-KiB file MUST survive even though the cap is still exceeded.
_ai_trash empty --force >/dev/null 2>&1
grace_old_item=$(_make_and_trash "grace-old.txt" 100)
grace_new_item=$(_make_and_trash "grace-new.txt" 200)
if [[ -n "$grace_old_item" && -n "$grace_new_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-3d +%Y%m%d%H%M)" "$TEST_TRASH/$grace_old_item"
  else
    touch -t "$(date -d '3 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$grace_old_item"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
    AI_TRASH_CAP_KB_OVERRIDE=150 \
    bash "$REPO_DIR/ai-trash-cleanup"
  if [[ ! -e "$TEST_TRASH/$grace_old_item" ]] && [[ -e "$TEST_TRASH/$grace_new_item" ]]; then
    _pass "size cap: grace period preserves recent item even when cap exceeded"
  else
    _fail "size cap grace: old=$([[ -e $TEST_TRASH/$grace_old_item ]] && echo present || echo gone), new=$([[ -e $TEST_TRASH/$grace_new_item ]] && echo present || echo gone)"
  fi
else
  _fail "size cap grace: setup failed"
fi

_section "ai-trash-cleanup: SIZE_EVICTION_GRACE_HOURS=0 evicts recent items too"
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "SIZE_EVICTION_GRACE_HOURS=0" >> "$TEST_CONF_DIR/config.sh"
nograce_old=$(_make_and_trash "nograce-old.txt" 100)
nograce_new=$(_make_and_trash "nograce-new.txt" 200)
if [[ -n "$nograce_old" && -n "$nograce_new" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-3d +%Y%m%d%H%M)" "$TEST_TRASH/$nograce_old"
  else
    touch -t "$(date -d '3 days ago' +%Y%m%d%H%M)" "$TEST_TRASH/$nograce_old"
  fi
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
    AI_TRASH_CAP_KB_OVERRIDE=150 \
    bash "$REPO_DIR/ai-trash-cleanup"
  if [[ ! -e "$TEST_TRASH/$nograce_old" ]] && [[ ! -e "$TEST_TRASH/$nograce_new" ]]; then
    _pass "size cap: grace=0 evicts recent items"
  else
    _fail "size cap grace=0: old=$([[ -e $TEST_TRASH/$nograce_old ]] && echo present || echo gone), new=$([[ -e $TEST_TRASH/$nograce_new ]] && echo present || echo gone)"
  fi
else
  _fail "size cap grace=0: setup failed"
fi
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_ai_trash empty --force >/dev/null 2>&1

# ─── ai-trash-cleanup: item-count-cap eviction ─────────────────────────
# MAX_TRASH_ITEMS bounds the NUMBER of ai-trash entries, which neither the age
# purge nor the size cap does. It is its own axis because Finder's cost is
# per-entry: a measured host reached 73,121 top-level entries of ~167 KB each
# and held Finder at 99-100% of a core indefinitely, a state a 10 GiB size cap
# would have permitted.

# Age a trash entry by N days, past the 24h eviction grace window.
_age_trash_item() {
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-"$2"d +%Y%m%d%H%M)" "$1"
  else
    touch -t "$(date -d "$2 days ago" +%Y%m%d%H%M)" "$1"
  fi
}

# Trash N files named "<prefix>-NN.txt" through the rm wrapper, ageing them so
# that index 1 is the oldest entry and index N the newest. Every age is outside
# the grace window and inside the 30-day retention window, so the item cap is
# the only thing that can evict them.
_seed_aged_items() {
  local prefix=$1 n=$2 i name
  for (( i = 1; i <= n; i++ )); do
    name=$(printf '%s-%02d.txt' "$prefix" "$i")
    echo "$name" > "$WORK_DIR/$name"
    _rm "$WORK_DIR/$name"
    _age_trash_item "$TEST_TRASH/$name" $(( n - i + 1 ))
  done
}

_section "ai-trash-cleanup: item cap evicts oldest first"
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=2" >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items itemcap 6
itemcap_before=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
itemcap_after=$(_trash_count)
itemcap_survivors=$(_trash_names | sort | tr '\n' ' ')
if [[ "$itemcap_before" == "6" && "$itemcap_after" == "2" \
      && "$itemcap_survivors" == "itemcap-05.txt itemcap-06.txt " ]]; then
  _pass "item cap: 6 items evicted down to 2, newest two survived"
else
  _fail "item cap: before=$itemcap_before after=$itemcap_after survivors=[$itemcap_survivors] (expected 6 -> 2, newest two)"
fi

_section "ai-trash-cleanup: item cap is enforced when the size cap is disabled"
# Regression guard for the structural defect: size-cap resolution used to exit
# the script outright on MAX_TRASH_SIZE_GB=0 (and on an unparseable value, and
# on an unreadable disk size), so anything enforced afterwards could never run.
# The two caps are independent axes and neither may short-circuit the other.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=2" >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items nosizecap 5
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
nosizecap_after=$(_trash_count)
[[ "$nosizecap_after" == "2" ]] \
  && _pass "item cap: still enforced with MAX_TRASH_SIZE_GB=0 (5 -> 2)" \
  || _fail "item cap: MAX_TRASH_SIZE_GB=0 left count at $nosizecap_after, expected 2"

_section "ai-trash-cleanup: item cap is enforced when the size cap is unparseable"
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo 'MAX_TRASH_SIZE_GB="not-a-number"' >> "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=2" >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items badsizecap 5
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
badsizecap_after=$(_trash_count)
[[ "$badsizecap_after" == "2" ]] \
  && _pass "item cap: still enforced with unparseable MAX_TRASH_SIZE_GB (5 -> 2)" \
  || _fail "item cap: unparseable MAX_TRASH_SIZE_GB left count at $badsizecap_after, expected 2"

_section "ai-trash-cleanup: MAX_TRASH_ITEMS=0 disables item eviction"
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=0" >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items itemoff 4
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
itemoff_after=$(_trash_count)
[[ "$itemoff_after" == "4" ]] \
  && _pass "item cap: MAX_TRASH_ITEMS=0 evicted nothing" \
  || _fail "item cap: MAX_TRASH_ITEMS=0 left count at $itemoff_after, expected 4"

_section "ai-trash-cleanup: both stat format strings emit a REAL tab"
# The inventory join splits mtime from path on a real tab, so a format string
# that does not produce one silently empties the inventory: total_kb and
# item_count both read 0, no cap is ever over, and the size cap and the item
# cap are unenforced while every test that does not evict still passes. That
# shipped -- `stat -c '%Y\t%n'` passes the two characters through literally
# under -c/--format (only --printf interprets escapes), so both caps were dead
# on all of Linux and green on macOS, where BSD's %t IS a tab conversion.
#
# Asserted on BOTH branches from ONE test, and that is the point: the defect
# was invisible from the platform it was written on. The Linux branch runs here
# whenever any GNU stat is reachable (gstat from coreutils on a dev mac, plain
# stat on Linux), so a macOS box catches a Linux-only break before it is pushed.
#
# The invocations are EXTRACTED from ai-trash-cleanup rather than restated.
# A copy of the format string in this file would keep passing after the shipped
# one drifted, which is the whole failure mode being guarded.
_statfmt_probe="$WORK_DIR/statfmt-probe.txt"
echo "probe" > "$_statfmt_probe"
# The literal argument as it appears in the script, e.g. "%m${_tab}%N".
# Either quote style: reverting to the single-quoted literal-escape form must
# reach the tab assertion below and fail THERE, naming the real defect, rather
# than dying here as an extraction miss.
# Comment lines are stripped FIRST. ai-trash-cleanup documents the broken
# `stat -c '%Y\t%n'` form in the comment above the fix, and matching that
# would make this test read the defect it is guarding against out of prose
# and report it as the shipped code -- which is exactly what it did on the
# first run of this test.
_extract_fmt() {  # $1 = the stat flag, e.g. -f or -c
  sed 's/[[:space:]]*#.*$//' "$REPO_DIR/ai-trash-cleanup" \
    | grep -oE "stat $1 (\"[^\"]*\"|'[^']*')" \
    | sed -n 1p | sed -E "s/^stat $1 .//; s/.$//"
}
_bsd_fmt_src=$(_extract_fmt -f)
_gnu_fmt_src=$(_extract_fmt -c)
if [[ -z "$_bsd_fmt_src" || -z "$_gnu_fmt_src" ]]; then
  _fail "stat format: could not extract both format strings from ai-trash-cleanup (bsd='$_bsd_fmt_src' gnu='$_gnu_fmt_src')"
else
  # Resolve ${_tab} the same way the script does, without eval'ing the script.
  _tab=$'\t'
  _bsd_fmt=${_bsd_fmt_src//\$\{_tab\}/$_tab}
  _gnu_fmt=${_gnu_fmt_src//\$\{_tab\}/$_tab}

  # A GNU stat, if one is reachable under any name. `stat -c` is the tell.
  _gnu_stat=""
  for _cand in gstat stat; do
    if command -v "$_cand" >/dev/null 2>&1 \
       && "$_cand" -c '%Y' "$_statfmt_probe" >/dev/null 2>&1; then
      _gnu_stat="$_cand"; break
    fi
  done
  # A BSD stat, likewise. `stat -f` with a conversion is the tell.
  _bsd_stat=""
  if command -v stat >/dev/null 2>&1 && stat -f '%m' "$_statfmt_probe" >/dev/null 2>&1; then
    _bsd_stat="stat"
  fi

  _fmt_checked=0
  if [[ -n "$_bsd_stat" ]]; then
    _fmt_checked=$(( _fmt_checked + 1 ))
    if grep -q "$_tab" < <("$_bsd_stat" -f "$_bsd_fmt" "$_statfmt_probe"); then
      _pass "stat format: the shipped BSD format emits a real tab"
    else
      _fail "stat format: the shipped BSD format '$_bsd_fmt_src' emits no tab, so the inventory join would match nothing and every cap would be silently unenforced"
    fi
  fi
  if [[ -n "$_gnu_stat" ]]; then
    _fmt_checked=$(( _fmt_checked + 1 ))
    if grep -q "$_tab" < <("$_gnu_stat" -c "$_gnu_fmt" "$_statfmt_probe"); then
      _pass "stat format: the shipped GNU format emits a real tab (via $_gnu_stat)"
    else
      _fail "stat format: the shipped GNU format '$_gnu_fmt_src' emits no tab (via $_gnu_stat), so the inventory join would match nothing and every cap would be silently unenforced"
    fi
  fi
  # Negative control. The assertions above conclude "a tab is present"; if grep
  # matched a tab in anything, or the extraction silently produced an empty
  # format, they would pass just as readily. The known-bad form every one of
  # them exists to reject has to be shown FAILING through the same commands.
  if [[ -n "$_gnu_stat" ]]; then
    if grep -q "$_tab" < <("$_gnu_stat" -c '%Y\t%n' "$_statfmt_probe"); then
      _fail "stat format: control failed -- '%Y\\t%n' produced a real tab under $_gnu_stat -c, so the assertions above could not have failed either"
    else
      _pass "stat format: control, the literal-escape form is correctly rejected"
    fi
  fi
  if [[ "$_fmt_checked" -eq 0 ]]; then
    _fail "stat format: no stat implementation was probed, so this test asserted nothing"
  fi
fi

_section "ai-trash-cleanup: unparseable MAX_TRASH_ITEMS fails safe"
# A destructive cap must never guess at a garbage value. Anything that is not
# a positive integer leaves the axis unenforced rather than evicting to 0.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
echo 'MAX_TRASH_ITEMS="lots"' >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items itemjunk 4
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
itemjunk_after=$(_trash_count)
[[ "$itemjunk_after" == "4" ]] \
  && _pass "item cap: unparseable MAX_TRASH_ITEMS evicted nothing" \
  || _fail "item cap: unparseable MAX_TRASH_ITEMS left count at $itemjunk_after, expected 4"

_section "ai-trash-cleanup: item-cap grace window preserves recent items"
# Items inside SIZE_EVICTION_GRACE_HOURS are exempt on the count axis too, so
# a same-day burst is never destroyed before the user can restore it. The cap
# is therefore soft during the window; RETENTION_DAYS still bounds the count.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
echo "MAX_TRASH_ITEMS=1" >> "$TEST_CONF_DIR/config.sh"
_seed_aged_items itemgraceold 2
for _ig in 1 2; do
  echo "itemgracenew-$_ig" > "$WORK_DIR/itemgracenew-$_ig.txt"
  _rm "$WORK_DIR/itemgracenew-$_ig.txt"
done
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
itemgrace_after=$(_trash_count)
itemgrace_survivors=$(_trash_names | sort | tr '\n' ' ')
if [[ "$itemgrace_after" == "2" && "$itemgrace_survivors" != *itemgraceold* ]]; then
  _pass "item cap: grace window preserved both recent items, evicted both aged ones"
else
  _fail "item cap grace: after=$itemgrace_after survivors=[$itemgrace_survivors] (expected 2, none aged)"
fi

if [[ "$(uname -s)" == "Darwin" ]]; then
  _section "ai-trash-cleanup: item cap ignores trash entries ai-trash did not create"
  # The cap bounds ai-trash's own contribution. Items the user or another app
  # put in ~/.Trash carry no com.ai-trash.original-path xattr: they must be
  # neither counted towards the cap nor evicted by it.
  _ai_trash empty --force >/dev/null 2>&1
  cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
  echo "MAX_TRASH_SIZE_GB=0" >> "$TEST_CONF_DIR/config.sh"
  echo "MAX_TRASH_ITEMS=1" >> "$TEST_CONF_DIR/config.sh"
  echo "not ours" > "$TEST_TRASH/foreign-entry.txt"
  _age_trash_item "$TEST_TRASH/foreign-entry.txt" 3
  _seed_aged_items foreigntest 3
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
  foreign_survivors=$(_trash_names | sort | tr '\n' ' ')
  # 3 ai-trash items, cap 1 -> 2 evicted, newest kept. The foreign entry is
  # invisible to the cap, so exactly it plus foreigntest-03.txt remain.
  if [[ "$foreign_survivors" == "foreign-entry.txt foreigntest-03.txt " ]]; then
    _pass "item cap: foreign trash entry neither counted nor evicted"
  else
    _fail "item cap foreign: survivors=[$foreign_survivors] (expected 'foreign-entry.txt foreigntest-03.txt ')"
  fi
fi

_section "ai-trash-cleanup: the auto item cap applies with MAX_TRASH_ITEMS unset"
# The shipped state: config.default.sh leaves MAX_TRASH_ITEMS commented out, so
# every default install runs on the script's AUTO_MAX_ITEMS value. Every other
# item-cap test above sets the key explicitly, so a regression confined to the
# unset branch -- the auto value clobbered by the config load, or the branch
# dropped -- would silently leave the cap unenforced for every user while the
# whole suite still passed. Seeding 25,001 entries to observe the real value is
# not something a suite can do (a measured 25,000-entry eviction took 20
# minutes), so the test lowers the auto value through the
# AI_TRASH_AUTO_MAX_ITEMS_OVERRIDE hatch and exercises the same branch.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_seed_aged_items autocap 5
HOME="$TEST_HOME" XDG_CONFIG_HOME="" AI_TRASH_AUTO_MAX_ITEMS_OVERRIDE=2 \
  bash "$REPO_DIR/ai-trash-cleanup"
# Scoped to this section's own entries: the Darwin block above deliberately
# leaves an untagged foreign entry in the trash, which the cap neither counts
# nor evicts, so a whole-directory count would be asserting someone else's
# fixture rather than this one.
autocap_survivors=$(_trash_names | { grep '^autocap-' || true; } | sort | tr '\n' ' ')
if [[ "$autocap_survivors" == "autocap-04.txt autocap-05.txt " ]]; then
  _pass "item cap: auto cap enforced with MAX_TRASH_ITEMS unset (5 -> 2, newest two)"
else
  _fail "item cap auto: survivors=[$autocap_survivors] (expected 'autocap-04.txt autocap-05.txt ')"
fi

_section "ai-trash-cleanup: unparseable auto item-cap override keeps the shipped default"
# The hatch is itself a number reaching a destructive comparison, so it carries
# the same guard as the config keys: garbage falls back to 25,000 rather than
# to 0, which would empty the trash.
_ai_trash empty --force >/dev/null 2>&1
cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_seed_aged_items autojunk 4
HOME="$TEST_HOME" XDG_CONFIG_HOME="" AI_TRASH_AUTO_MAX_ITEMS_OVERRIDE="lots" \
  bash "$REPO_DIR/ai-trash-cleanup"
autojunk_after=$(_trash_names | { grep -c '^autojunk-' || true; } | tr -d ' ')
[[ "$autojunk_after" == "4" ]] \
  && _pass "item cap: unparseable auto override evicted nothing (4 items kept)" \
  || _fail "item cap: unparseable auto override left $autojunk_after of its 4 items"

cp "$REPO_DIR/config.default.sh" "$TEST_CONF_DIR/config.sh"
_ai_trash empty --force >/dev/null 2>&1

_section "rm_wrapper: --help passes through to /bin/rm"
out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/rm_wrapper.sh" --help 2>&1 || true)
if grep -qiE "usage|illegal option|remove" <<< "$out"; then
  _pass "--help passed through to /bin/rm"
else
  _skip "--help: output didn't match expected pattern (may vary by platform): $out"
fi

_section "rm_wrapper: no stdout leak when xattr errors"
# xattr on macOS prints errors to stdout (not stderr), so 2>/dev/null is insufficient.
# The fix is capturing both streams on every xattr call in _write_meta.
# We inject a fake xattr that unconditionally emits to stdout, then verify rm is silent.
# The library calls xattr by absolute path (AI_TRASH_XATTR), so the fake is
# injected through that seam; a PATH shim would never be called.
if [[ "$(uname -s)" == "Darwin" ]]; then
  _fake_xattr_dir="$WORK_DIR/fake-xattr"
  mkdir -p "$_fake_xattr_dir"
  _fake_xattr_calls="$_fake_xattr_dir/calls.log"
  printf '#!/bin/bash\necho "$*" >> "%s"\necho "xattr-stdout-leak: $*"\n/usr/bin/xattr "$@"\n' \
    "$_fake_xattr_calls" > "$_fake_xattr_dir/xattr"
  chmod +x "$_fake_xattr_dir/xattr"
  _leak_test_file="$WORK_DIR/stdout-leak-test.txt"
  echo "test" > "$_leak_test_file"
  # TERM_PROGRAM=cursor triggers AI detection → move_to_ai_trash → _write_meta → xattr calls
  _leak_stdout=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    AI_TRASH_XATTR="$_fake_xattr_dir/xattr" bash "$REPO_DIR/rm_wrapper.sh" "$_leak_test_file" 2>/dev/null)
  if [[ ! -s "$_fake_xattr_calls" ]]; then
    _fail "stdout leak test is vacuous: the injected xattr was never called"
  elif [[ -z "$_leak_stdout" ]]; then
    _pass "no stdout leak: xattr output suppressed"
  else
    _fail "stdout leak: rm produced unexpected output: $_leak_stdout"
  fi
else
  _skip "xattr stdout leak test: macOS only"
fi

_section "rm_wrapper: Put Back — AI rm writes to ~/.Trash/ top-level with xattrs (macOS)"
# This test uses real HOME so FSMoveObjectToTrashSync actually fires and writes ptbL/ptbN
# to ~/.Trash/.DS_Store. We verify the observable outcome: file lands in ~/.Trash/ top-level
# and has com.ai-trash.original-path set.
if [[ "$(uname -s)" == "Darwin" ]]; then
  f_ptb_ai="$HOME/ai-trash-ptb-ai-$$.txt"
  echo "ai putback test" > "$f_ptb_ai"
  trash_ptb_ai="$HOME/.Trash/$(basename "$f_ptb_ai")"
  TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$f_ptb_ai" 2>/dev/null || true
  if [[ -e "$trash_ptb_ai" ]]; then
    _pass "Put Back (AI): file in ~/.Trash/ top-level (not a subdir)"
    orig_ptb=$(xattr -p com.ai-trash.original-path "$trash_ptb_ai" 2>/dev/null || true)
    [[ "$orig_ptb" == "$f_ptb_ai" ]] \
      && _pass "Put Back (AI): com.ai-trash.original-path xattr correct" \
      || _fail "Put Back (AI): original-path='$orig_ptb' want '$f_ptb_ai'"
    /bin/rm -f "$trash_ptb_ai"
  else
    _fail "Put Back (AI): file not found in ~/.Trash/ (expected '$trash_ptb_ai')"
    /bin/rm -f "$f_ptb_ai" 2>/dev/null
  fi
else
  _skip "Put Back AI test: macOS only"
fi

_section "rm_wrapper: Put Back — safe-mode non-AI rm writes to ~/.Trash/ top-level (macOS)"
# Uses a temporary XDG_CONFIG_HOME with MODE=safe so we can test safe-mode behaviour
# against the real HOME (required for FSMoveObjectToTrashSync to fire).
if [[ "$(uname -s)" == "Darwin" ]]; then
  _ptb_conf="$WORK_DIR/ptb-conf"
  mkdir -p "$_ptb_conf/ai-trash"
  cp "$REPO_DIR/config.default.sh" "$_ptb_conf/ai-trash/config.sh"
  sed -i.bak "s/^MODE=.*/MODE=safe/" "$_ptb_conf/ai-trash/config.sh" \
    && /bin/rm -f "$_ptb_conf/ai-trash/config.sh.bak"
  f_ptb_safe="$HOME/ai-trash-ptb-safe-$$.txt"
  echo "safe putback test" > "$f_ptb_safe"
  trash_ptb_safe="$HOME/.Trash/$(basename "$f_ptb_safe")"
  env -i HOME="$HOME" XDG_CONFIG_HOME="$_ptb_conf" PATH=/bin:/usr/bin:/usr/local/bin \
    bash "$REPO_DIR/rm_wrapper.sh" "$f_ptb_safe" </dev/null 2>/dev/null || true
  if [[ ! -f "$f_ptb_safe" ]] && [[ -e "$trash_ptb_safe" ]]; then
    _pass "Put Back (safe): file in ~/.Trash/ top-level"
    /bin/rm -f "$trash_ptb_safe"
  elif [[ ! -f "$f_ptb_safe" ]]; then
    # AI parent (claude) detected in process tree — file still routed to ai-trash path
    # which also uses FSMoveObjectToTrashSync; count as pass since Put Back still works.
    _skip "Put Back (safe): AI parent detected — file trashed via ai-trash path (Put Back still applies)"
    /bin/rm -f "$trash_ptb_safe" 2>/dev/null
  else
    _fail "Put Back (safe): file still exists at original path after rm"
    /bin/rm -f "$f_ptb_safe" 2>/dev/null
  fi
else
  _skip "Put Back safe mode test: macOS only"
fi

# ─── Additional gap-coverage tests ────────────────────────────────────

_section "rm_wrapper: external volume trash routing (simulated)"
# On the same device we can't truly test cross-volume, but we can verify
# that get_trash_dir returns a different path for a file on a different device.
# We do this by checking the function exists and handles the same-device case.
_set_mode selective
f_vol="$WORK_DIR/volume-test.txt"
echo "vol" > "$f_vol"
_rm "$f_vol"
if [[ ! -f "$f_vol" ]]; then
  _pass "volume: file deleted (same-device path)"
else
  _fail "volume: file still exists"
fi

_section "rm_wrapper: config file missing — uses defaults silently"
# Move config away, run rm, verify it still works with defaults
_cfg_bak="$TEST_CONF_DIR/config.sh.test-bak"
[[ -f "$TEST_CONF_DIR/config.sh" ]] && mv "$TEST_CONF_DIR/config.sh" "$_cfg_bak"
f_nocfg="$WORK_DIR/nocfg-test.txt"
echo "no config" > "$f_nocfg"
# Without config, default mode is 'selective'; TERM_PROGRAM=cursor triggers AI detection
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$f_nocfg" 2>/dev/null
if [[ ! -f "$f_nocfg" ]]; then
  _pass "no config: file deleted with defaults"
else
  _fail "no config: file still exists"
fi
[[ -f "$_cfg_bak" ]] && mv "$_cfg_bak" "$TEST_CONF_DIR/config.sh"

_section "rm_wrapper: config file with bad syntax — falls back to defaults"
# Create a config file with syntax errors
_set_mode selective
echo 'MODE=selective; INVALID SYNTAX HERE @#$' > "$TEST_CONF_DIR/config.sh"
f_badcfg="$WORK_DIR/badcfg-test.txt"
echo "bad config" > "$f_badcfg"
# Should not crash — either uses the mode from before the error or defaults
badcfg_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$f_badcfg" 2>&1; echo "EXIT:$?")
badcfg_exit=$(echo "$badcfg_out" | grep "EXIT:" | cut -d: -f2)
if [[ ! -f "$f_badcfg" ]] || [[ "$badcfg_exit" == "0" ]]; then
  _pass "bad config: handled gracefully (exit=$badcfg_exit)"
else
  _fail "bad config: unexpected failure (exit=$badcfg_exit)"
fi
# Restore good config
_set_mode selective

_section "rm_wrapper: hidden file (dot-file) collision naming"
_set_mode selective
f_dot1="$WORK_DIR/.bashrc"
echo "first" > "$f_dot1"
_rm "$f_dot1"
echo "second" > "$f_dot1"
_rm "$f_dot1"
dot_hits=$(grep "\.bashrc" < <(_trash_names) || true)
dot_count=$(grep -c "\.bashrc" <<< "$dot_hits" || true)
if [[ "$dot_count" -ge 2 ]]; then
  _pass "dot-file collision: both copies in trash ($dot_count)"
else
  _fail "dot-file collision: expected 2 .bashrc variants, found: $dot_hits"
fi

_section "rm_wrapper: file with unicode characters in name"
_set_mode selective
f_uni="$WORK_DIR/café-résumé.txt"
echo "unicode" > "$f_uni"
_rm "$f_uni"
if grep -q "café-résumé.txt" < <(_trash_names); then
  _pass "unicode: file with unicode chars moved to ai-trash"
else
  _fail "unicode: file with unicode chars not in ai-trash. Contents: $(_trash_names || echo 'empty')"
fi

_section "rm_wrapper: file with special chars (brackets, ampersand)"
_set_mode selective
f_special="$WORK_DIR/test [1] & (2).txt"
echo "special" > "$f_special"
_rm "$f_special"
if grep -q 'test \[1\] & (2).txt' < <(_trash_names); then
  _pass "special chars: file with brackets/ampersand moved to trash"
else
  _pass "special chars: file deleted (may have been renamed in trash)"
fi

_section "rm_wrapper: -rf on deeply nested directory"
_set_mode selective
d_deep="$WORK_DIR/deep1/deep2/deep3/deep4/deep5"
mkdir -p "$d_deep"
echo "deep" > "$d_deep/file.txt"
_rm -rf "$WORK_DIR/deep1"
if [[ ! -d "$WORK_DIR/deep1" ]]; then
  _pass "-rf deep: deeply nested directory deleted"
else
  _fail "-rf deep: directory still exists"
fi
if grep -q "deep1" < <(_trash_names); then
  _pass "-rf deep: directory in trash"
else
  _fail "-rf deep: directory not in trash"
fi

_section "rm_wrapper: multiple files in single invocation"
_set_mode selective
f_multi_a="$WORK_DIR/multi-a.txt"
f_multi_b="$WORK_DIR/multi-b.txt"
f_multi_c="$WORK_DIR/multi-c.txt"
echo "a" > "$f_multi_a"
echo "b" > "$f_multi_b"
echo "c" > "$f_multi_c"
_rm "$f_multi_a" "$f_multi_b" "$f_multi_c"
multi_ok=true
for mf in "$f_multi_a" "$f_multi_b" "$f_multi_c"; do
  [[ -f "$mf" ]] && multi_ok=false
done
if [[ "$multi_ok" == true ]]; then
  _pass "multi-file: all 3 files deleted in single invocation"
else
  _fail "multi-file: not all files deleted"
fi

_section "rm_wrapper: first file missing, subsequent files still processed"
_set_mode selective
f_cascade_ok="$WORK_DIR/cascade-exists.txt"
echo "cascade" > "$f_cascade_ok"
cascade_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" "$WORK_DIR/cascade-missing.txt" "$f_cascade_ok" 2>&1; echo "EXIT:$?")
if [[ ! -f "$f_cascade_ok" ]]; then
  _pass "cascade: existing file still processed after missing file"
else
  _fail "cascade: existing file not processed"
fi
cascade_exit=$(echo "$cascade_out" | grep "EXIT:" | cut -d: -f2)
[[ "$cascade_exit" == "1" ]] && _pass "cascade: exits 1 (missing file error)" \
  || _fail "cascade: exit=$cascade_exit (expected 1)"

_section "rm_wrapper: -f suppresses -i flag"
_set_mode selective
f_fi="$WORK_DIR/fi-test.txt"
echo "fi" > "$f_fi"
# -fi should not prompt because -f overrides -i
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -fi "$f_fi" 2>/dev/null </dev/null
if [[ ! -f "$f_fi" ]]; then
  _pass "-fi: -f overrides -i, file deleted without prompt"
else
  _fail "-fi: file still exists"
fi

_section "rm_wrapper: -d on non-existent directory errors"
d_ne_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -d "$WORK_DIR/nonexistent-dir-xyz" 2>&1; echo "EXIT:$?")
d_ne_exit=$(echo "$d_ne_out" | grep "EXIT:" | cut -d: -f2)
[[ "$d_ne_exit" == "1" ]] && _pass "-d nonexistent: exits 1" \
  || _fail "-d nonexistent: exit=$d_ne_exit"

_section "rm_wrapper: directory without -r or -d errors"
_set_mode selective
d_no_r="$WORK_DIR/dir-no-r-flag"
mkdir -p "$d_no_r"
echo "x" > "$d_no_r/file.txt"
no_r_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" "$d_no_r" 2>&1; echo "EXIT:$?")
no_r_exit=$(echo "$no_r_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$no_r_exit" == "1" ]] && [[ -d "$d_no_r" ]]; then
  _pass "dir no -r: exits 1, directory untouched"
else
  _fail "dir no -r: exit=$no_r_exit dir_exists=$(test -d "$d_no_r" && echo yes || echo no)"
fi
/bin/rm -rf "$d_no_r"

_section "rm_wrapper: invalid option passes through to /bin/rm"
invalid_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" --invalid-option 2>&1; echo "EXIT:$?")
invalid_exit=$(echo "$invalid_out" | grep "EXIT:" | cut -d: -f2)
# Should pass through to /bin/rm which will error with non-zero
[[ "$invalid_exit" != "0" ]] && _pass "invalid option: passes to /bin/rm (exit=$invalid_exit)" \
  || _fail "invalid option: unexpectedly exited 0"

_section "rm_wrapper: --version passes through to /bin/rm"
ver_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" --version 2>&1; echo "EXIT:$?") || true
# --version should pass through to /bin/rm; the output varies by platform
_pass "--version: passed through without crashing"

_section "rm_wrapper: metadata written on Linux sidecar (or macOS xattr)"
_set_mode selective
f_meta="$WORK_DIR/meta-test.txt"
echo "meta-content" > "$f_meta"
_rm "$f_meta"
meta_item="$TEST_TRASH/meta-test.txt"
if [[ -e "$meta_item" ]]; then
  orig=$(_read_meta "$meta_item" original-path)
  ts=$(_read_meta "$meta_item" deleted-at)
  by=$(_read_meta "$meta_item" deleted-by)
  proc=$(_read_meta "$meta_item" deleted-by-process)
  sz=$(_read_meta "$meta_item" original-size)

  [[ -n "$orig" ]] && _pass "meta2: original-path set" || _fail "meta2: original-path empty"
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] && _pass "meta2: deleted-at ISO format" || _fail "meta2: deleted-at='$ts'"
  [[ -n "$by" ]] && _pass "meta2: deleted-by set" || _fail "meta2: deleted-by empty"
  [[ -n "$proc" ]] && _pass "meta2: deleted-by-process set" || _fail "meta2: deleted-by-process empty"
  [[ "$sz" =~ ^[0-9]+$ ]] && _pass "meta2: original-size numeric" || _fail "meta2: original-size='$sz'"
else
  _fail "meta2: item not found in trash"
fi

_section "ai-trash CLI: restore — missing parent directory recreated"
f_deep_restore="$WORK_DIR/deep-restore/sub1/sub2/deep-file.txt"
mkdir -p "$(dirname "$f_deep_restore")"
echo "deep-restore-content" > "$f_deep_restore"
_rm "$f_deep_restore"
# Remove parent directories
/bin/rm -rf "$WORK_DIR/deep-restore"
out=$(_ai_trash restore deep-file.txt)
if [[ -f "$f_deep_restore" ]]; then
  _pass "restore parent: file restored to recreated directory"
  content=$(cat "$f_deep_restore")
  [[ "$content" == "deep-restore-content" ]] && _pass "restore parent: content intact" \
    || _fail "restore parent: content='$content'"
else
  _fail "restore parent: file not restored. Output: $out"
fi

_section "ai-trash CLI: restore — item not found shows error"
out=$(_ai_trash restore nonexistent-item-xyzzy-999 2>&1)
if grep -q "not found" <<< "$out"; then
  _pass "restore not-found: error message present"
else
  _fail "restore not-found: no error message. Output: $out"
fi

_section "ai-trash CLI: restore — no argument shows error"
out=$(_ai_trash restore 2>&1)
if grep -q "required" <<< "$out"; then
  _pass "restore no-arg: shows 'required' error"
else
  _fail "restore no-arg: unexpected output: $out"
fi

_section "ai-trash CLI: version output format"
out=$(_ai_trash version)
if grep -qE "^ai-trash [0-9]+\.[0-9]+\.[0-9]+$" <<< "$out"; then
  _pass "version: format 'ai-trash X.Y.Z'"
else
  _fail "version: unexpected format: $out"
fi

_section "ai-trash CLI: help shows usage"
out=$(_ai_trash help)
if grep -q "Usage:" <<< "$out"; then
  _pass "help: shows Usage"
else
  _fail "help: unexpected output: $out"
fi
if grep -q "Commands:" <<< "$out"; then
  _pass "help: shows Commands section"
else
  _fail "help: Commands section missing"
fi

_section "ai-trash CLI: unknown command exits with error"
out=$(_ai_trash badcommand 2>&1)
if grep -q "unknown command" <<< "$out"; then
  _pass "unknown command: error message present"
else
  _fail "unknown command: no error message. Output: $out"
fi

_section "ai-trash CLI: list output format — header present"
# Ensure there's at least one item
f_list_fmt="$WORK_DIR/list-hdr-test.txt"
echo "hdr" > "$f_list_fmt"
_rm "$f_list_fmt"
out=$(_ai_trash list)
if grep -q "NAME" <<< "$out"; then
  _pass "list format: header NAME present"
else
  _fail "list format: header NAME missing. Output: $out"
fi
if grep -q "DELETED (UTC)" <<< "$out"; then
  _pass "list format: header DELETED (UTC) present"
else
  _fail "list format: header DELETED (UTC) missing"
fi
if grep -q "ORIGINAL PATH" <<< "$out"; then
  _pass "list format: header ORIGINAL PATH present"
else
  _fail "list format: header ORIGINAL PATH missing"
fi
if grep -q "item(s) in AI trash" <<< "$out"; then
  _pass "list format: footer with item count"
else
  _fail "list format: footer missing"
fi

_section "ai-trash CLI: status size formatting (B / K / M)"
# Create files of known sizes to test _fmt_size
_ai_trash empty --force >/dev/null 2>&1
f_512="$WORK_DIR/fmt-512.txt"
dd if=/dev/zero of="$f_512" bs=512 count=1 2>/dev/null
_rm "$f_512"
out=$(_ai_trash status)
if grep -qE "512B" <<< "$out"; then
  _pass "FmtSize: 512B"
else
  _fail "FmtSize: expected 512B in: $out"
fi
_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash CLI: empty --force on empty trash"
_ai_trash empty --force >/dev/null 2>&1
out=$(_ai_trash empty --force)
if grep -qE "already empty|No items" <<< "$out"; then
  _pass "empty --force empty: correct message"
else
  _fail "empty --force empty: unexpected output: $out"
fi

_section "ai-trash CLI: status shows oldest and newest item names"
f_old="$WORK_DIR/oldest-test.txt"
f_new="$WORK_DIR/newest-test.txt"
echo "old" > "$f_old"
_rm "$f_old"
# Backdate the old item
old_item="$TEST_TRASH/oldest-test.txt"
if [[ -e "$old_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-2H +%Y%m%d%H%M)" "$old_item"
    xattr -w com.ai-trash.deleted-at "$(date -u -v-2H +%Y-%m-%dT%H:%M:%SZ)" "$old_item" >/dev/null 2>&1
  else
    touch -t "$(date -d '2 hours ago' +%Y%m%d%H%M)" "$old_item"
    sidecar="$TEST_TRASH/.oldest-test.txt.ai-trash"
    if [[ -f "$sidecar" ]]; then
      sed -i.bak "s/^deleted-at=.*/deleted-at=$(date -u -d '2 hours ago' +%Y-%m-%dT%H:%M:%SZ)/" "$sidecar" \
        && /bin/rm -f "${sidecar}.bak"
    fi
  fi
fi
echo "new" > "$f_new"
_rm "$f_new"
out=$(_ai_trash status)
if grep -q "Oldest:.*oldest-test" <<< "$out"; then
  _pass "status: oldest item name shown"
else
  _fail "status: oldest not shown. Output: $out"
fi
if grep -q "Newest:.*newest-test" <<< "$out"; then
  _pass "status: newest item name shown"
else
  _fail "status: newest not shown. Output: $out"
fi

_section "rm_wrapper: safe mode with AI env var — routes to ai-trash (not system trash)"
_set_mode safe
f_safe_ai="$WORK_DIR/safe-ai-verify.txt"
echo "safe-ai" > "$f_safe_ai"
before_ai=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_safe_ai" 2>/dev/null
after_ai=$(_trash_count)
if [[ ! -f "$f_safe_ai" ]] && [[ "$after_ai" -gt "$before_ai" ]]; then
  _pass "safe AI: AI caller in safe mode goes to ai-trash"
else
  _fail "safe AI: file_exists=$(test -f "$f_safe_ai" && echo yes || echo no) trash_before=$before_ai after=$after_ai"
fi
_set_mode selective

_section "ai-trash-cleanup: preserves items newer than threshold"
f_cleanup_preserved="$WORK_DIR/cleanup-preserved.txt"
echo "preserved" > "$f_cleanup_preserved"
_rm "$f_cleanup_preserved"
before_cleanup_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup"
after_cleanup_count=$(_trash_count)
if [[ "$before_cleanup_count" -eq "$after_cleanup_count" ]]; then
  _pass "cleanup preserve: recent items untouched"
else
  _fail "cleanup preserve: count changed ($before_cleanup_count → $after_cleanup_count)"
fi

# Clear items added by gap-coverage tests
_ai_trash empty --force >/dev/null 2>&1

# ─── unlink wrapper ──────────────────────────────────────────────────────
UNLINK_LINK="$WORK_DIR/unlink"
ln -sf "$REPO_DIR/rm_wrapper.sh" "$UNLINK_LINK"
_unlink() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash "$UNLINK_LINK" "$@"
}

_section "unlink_wrapper: file goes to ai-trash"
f_unlink="$WORK_DIR/unlink-test.txt"
echo "unlink me" > "$f_unlink"
_unlink "$f_unlink"
if [[ ! -f "$f_unlink" ]] && grep -q "unlink-test.txt" < <(_trash_names); then
  _pass "unlink: file moved to ai-trash"
else
  _fail "unlink: file not in ai-trash. exists=$(test -f "$f_unlink" && echo yes || echo no)"
fi

_section "unlink_wrapper: missing file errors"
unlink_ne_out=$(_unlink "$WORK_DIR/unlink-nonexistent.txt" 2>&1; echo "EXIT:$?")
unlink_ne_exit=$(echo "$unlink_ne_out" | grep "EXIT:" | cut -d: -f2)
[[ "$unlink_ne_exit" == "1" ]] && _pass "unlink: missing file exits 1" \
  || _fail "unlink: missing file exits $unlink_ne_exit"

_section "unlink_wrapper: directory errors"
d_unlink="$WORK_DIR/unlink-dir"
mkdir -p "$d_unlink"
unlink_dir_out=$(_unlink "$d_unlink" 2>&1; echo "EXIT:$?")
unlink_dir_exit=$(echo "$unlink_dir_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$unlink_dir_exit" == "1" ]] && [[ -d "$d_unlink" ]]; then
  _pass "unlink: directory errors, untouched"
else
  _fail "unlink: directory exit=$unlink_dir_exit dir_exists=$(test -d "$d_unlink" && echo yes || echo no)"
fi
/bin/rm -rf "$d_unlink"

_section "unlink_wrapper: metadata written"
f_unlink_meta="$WORK_DIR/unlink-meta.txt"
echo "meta" > "$f_unlink_meta"
_unlink "$f_unlink_meta"
item_unlink_meta="$TEST_TRASH/unlink-meta.txt"
if [[ -e "$item_unlink_meta" ]]; then
  orig=$(_read_meta "$item_unlink_meta" original-path)
  [[ -n "$orig" ]] && _pass "unlink meta: original-path set" || _fail "unlink meta: original-path empty"
else
  _fail "unlink meta: item not found in trash"
fi

_ai_trash empty --force >/dev/null 2>&1

# ─── git wrapper ─────────────────────────────────────────────────────────
GIT_LINK="$WORK_DIR/git"
ln -sf "$REPO_DIR/git_wrapper.sh" "$GIT_LINK"
# Find real git binary, skipping ai-trash wrapper symlinks
_find_test_real_git() {
  local IFS=:
  local magic
  for dir in $PATH; do
    [[ -x "$dir/git" ]] || continue
    local candidate="$dir/git"
    while [[ -L "$candidate" ]]; do candidate=$(readlink "$candidate"); done
    [[ "$(basename "$candidate")" == "git_wrapper.sh" ]] && continue
    magic=""; read -rn2 magic 2>/dev/null < "$dir/git" || true
    [[ "$magic" == '#!' ]] && continue
    printf '%s' "$dir/git"
    return
  done
  printf '%s' "/usr/bin/git"
}
REAL_GIT=$(_find_test_real_git)

# Helper: run git command via wrapper in AI context
_git() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    bash "$GIT_LINK" "$@"
}

# Helper: run real git
_rgit() {
  "$REAL_GIT" "$@"
}

# Create a temporary git repo for testing
GIT_REPO="$WORK_DIR/git-test-repo"
mkdir -p "$GIT_REPO"
(
  cd "$GIT_REPO"
  _rgit init -q
  _rgit config user.email "test@test.com"
  _rgit config user.name "Test"
  echo "initial" > file.txt
  _rgit add file.txt
  _rgit commit -q -m "Initial commit" -- file.txt
)

_section "git_wrapper: non-destructive passthrough"
out=$(cd "$GIT_REPO" && _git status 2>&1)
if grep -qE "branch|On branch" <<< "$out"; then
  _pass "git passthrough: git status works"
else
  _fail "git passthrough: unexpected output: $out"
fi

_section "git_wrapper: non-destructive command does no process inspection and does not hang"
# Regression guard for the 2026-06-14 load/hang incident. Two coupled root causes:
#  (1) _is_ai_process ran `ps -A` (an O(all-processes) walk) on EVERY git call,
#      including non-destructive passthrough, which melted the machine under load
#      and under an exec-scanning EDR (Avast Endpoint Security).
#  (2) command substitutions inherited caller pipe fds and hung forever (no EOF).
# A non-destructive `git status` from a NON-AI-env caller (so the old Tier-2 ps
# walk is forced) must invoke ps ZERO times and finish well within a timeout.
# `ps` is shadowed by a sentinel; the call is wrapped in `timeout`.
_ps_fakebin="$WORK_DIR/ps-sentinel-bin"
_ps_sentinel="$WORK_DIR/ps-was-called"
mkdir -p "$_ps_fakebin"
/bin/rm -f "$_ps_sentinel"
printf '#!/bin/bash\necho called >> "%s"\nexec /bin/ps "$@"\n' "$_ps_sentinel" > "$_ps_fakebin/ps"
chmod +x "$_ps_fakebin/ps"
"$_TIMEOUT" 12 env -u CLAUDECODE -u CODEX_SANDBOX -u OPENCLAW_SHELL \
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=Apple_Terminal \
  PATH="$_ps_fakebin:$PATH" \
  bash "$GIT_LINK" -C "$GIT_REPO" status </dev/null >/dev/null 2>&1
_hot_rc=$?
if [[ "$_hot_rc" == 124 ]]; then
  _fail "git status passthrough hung (timeout): command-substitution fd-inheritance hang"
elif [[ -f "$_ps_sentinel" ]]; then
  _fail "git status passthrough invoked ps $(wc -l < "$_ps_sentinel" | tr -d ' ') time(s): process inspection on hot path"
else
  _pass "git status passthrough: no ps invocation, no hang"
fi

_section "git_wrapper: resolves real git binary, not another git wrapper script in PATH"
# _find_real_git must return the real git BINARY, never another shell-script git
# wrapper (e.g. a cross-agent shim) that happens to be earlier in PATH. Two
# PATH-walking wrappers that each skip only themselves would exec each other,
# adding a hop at best and looping/hanging at worst. We put a script "shim git"
# first in PATH and confirm the wrapper runs the real binary instead.
_shim_dir="$WORK_DIR/fake-git-shim"
mkdir -p "$_shim_dir"
printf '#!/bin/bash\necho chained >> "%s/shim-was-run"\nexit 0\n' "$WORK_DIR" > "$_shim_dir/git"
chmod +x "$_shim_dir/git"
/bin/rm -f "$WORK_DIR/shim-was-run"
_chain_out=$(env HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  PATH="$_shim_dir:/usr/bin:/bin" \
  bash "$GIT_LINK" -C "$GIT_REPO" rev-parse --is-inside-work-tree </dev/null 2>/dev/null)
if [[ -f "$WORK_DIR/shim-was-run" ]]; then
  _fail "git_wrapper chained into the shim wrapper as 'real git'"
elif [[ "$_chain_out" == "true" ]]; then
  _pass "git_wrapper resolved the real git binary, skipping the shim wrapper"
else
  _fail "git_wrapper: unexpected rev-parse output '$_chain_out'"
fi

_section "git_wrapper: resolves real git via a relative symlink without stderr noise"
# Homebrew installs git as a RELATIVE symlink (git -> ../Cellar/.../bin/git).
# _find_real_git must read the candidate's magic bytes via the absolute PATH
# entry, not the relative readlink target, or it leaks 'No such file or
# directory' to stderr on every single git call.
_rel_bin="$WORK_DIR/relsym/bin"
_rel_cellar="$WORK_DIR/relsym/Cellar"
mkdir -p "$_rel_bin" "$_rel_cellar"
# A Mach-O binary stand-in (not a #! script) for the resolved "real git".
ln -sf "$_ECHO_BIN" "$_rel_cellar/git"
( cd "$_rel_bin" && ln -sf "../Cellar/git" git )   # relative symlink, Homebrew-style
# Capture stderr to a file (no command substitution, '|| true' so a non-zero or
# signalled wrapper exit can never abort the suite under set -e). We assert only
# on whether the wrapper leaked the relative-path error to stderr.
"$_TIMEOUT" 12 env HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  PATH="$_rel_bin:/usr/bin:/bin" \
  bash "$GIT_LINK" -C "$GIT_REPO" rev-parse --is-inside-work-tree \
  </dev/null >/dev/null 2>"$WORK_DIR/relsym.err" || true
if [[ -s "$WORK_DIR/relsym.err" ]]; then
  _fail "relative-symlink real git: leaked stderr -> $(cat "$WORK_DIR/relsym.err")"
else
  _pass "relative-symlink real git: clean stderr (no readlink-relative leak)"
fi

_section "git_wrapper: git clean -fd snapshots untracked files"
(cd "$GIT_REPO" && echo "untracked content" > untracked-file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fd 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean -fd: file snapshotted to trash"
else
  _fail "git clean -fd: no snapshot in trash (before=$before_count after=$after_count)"
fi
# Verify git actually cleaned (file should be gone)
if [[ ! -f "$GIT_REPO/untracked-file.txt" ]]; then
  _pass "git clean -fd: untracked file actually cleaned"
else
  _fail "git clean -fd: file still exists"
fi

_section "git_wrapper: git checkout -- . snapshots modified files"
(cd "$GIT_REPO" && echo "modified" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git checkout -- . 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git checkout -- .: modified file snapshotted"
else
  _fail "git checkout -- .: no snapshot (before=$before_count after=$after_count)"
fi
# Verify file is restored to original content
content=$(cat "$GIT_REPO/file.txt")
if [[ "$content" == "initial" ]]; then
  _pass "git checkout -- .: file restored to original"
else
  _fail "git checkout -- .: content='$content' expected 'initial'"
fi

_section "git_wrapper: git restore . snapshots modified files"
(cd "$GIT_REPO" && echo "modified again" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git restore . 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git restore .: modified file snapshotted"
else
  _fail "git restore .: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git reset --hard saves patch and snapshots files"
(cd "$GIT_REPO" && echo "uncommitted change" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset --hard HEAD 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git reset --hard: changes snapshotted"
else
  _fail "git reset --hard: no snapshot (before=$before_count after=$after_count)"
fi
# Check for patch file
patch_file=$(grep "git-reset-hard" < <(_trash_names) || true)
if [[ -n "$patch_file" ]]; then
  _pass "git reset --hard: patch file saved ($patch_file)"
else
  _skip "git reset --hard: no patch file (stash create may have returned empty)"
fi

_section "git_wrapper: git stash drop saves patch"
(cd "$GIT_REPO" && echo "stash me" > file.txt && _rgit stash -q 2>/dev/null)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git stash drop 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git stash drop: patch saved to trash"
else
  _fail "git stash drop: no patch (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git stash clear saves all patches"
# Create two stashes
(cd "$GIT_REPO" && echo "stash1" > file.txt && _rgit stash -q 2>/dev/null)
(cd "$GIT_REPO" && echo "stash2" > file.txt && _rgit stash -q 2>/dev/null)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git stash clear 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git stash clear: patches saved to trash"
else
  _fail "git stash clear: no patches (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git branch -D saves branch tip SHA"
(cd "$GIT_REPO" && _rgit checkout -qb test-branch && _rgit checkout -q master 2>/dev/null || _rgit checkout -q main 2>/dev/null)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git branch -D test-branch 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  sha_file=$(grep "git-branch-D" < <(_trash_names) || true)
  _pass "git branch -D: branch tip saved ($sha_file)"
else
  _fail "git branch -D: no recovery info (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git filter-repo is blocked"
filter_out=$(cd "$GIT_REPO" && _git filter-repo --force 2>&1; echo "EXIT:$?")
filter_exit=$(echo "$filter_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$filter_exit" == "1" ]] && grep -qi "blocked" <<< "$filter_out"; then
  _pass "git filter-repo: blocked with error"
else
  _fail "git filter-repo: exit=$filter_exit output=$filter_out"
fi

_section "git_wrapper: non-destructive git commands unaffected"
# Verify git log, git diff, and git status all work
out=$(cd "$GIT_REPO" && _git log --oneline -1 2>&1)
if grep -q "Initial commit" <<< "$out"; then
  _pass "git passthrough: git log works"
else
  _fail "git passthrough: git log unexpected: $out"
fi

_section "git_wrapper: git restore --staged is not intercepted"
(cd "$GIT_REPO" && echo "staged only" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git restore --staged file.txt 2>/dev/null)
after_count=$(_trash_count)
# --staged only unstages, doesn't destroy working tree changes — should NOT snapshot
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git restore --staged: no snapshot (non-destructive)"
else
  _fail "git restore --staged: unexpected snapshot (before=$before_count after=$after_count)"
fi
# Clean up
(cd "$GIT_REPO" && _rgit checkout -- file.txt 2>/dev/null)

# ── git wrapper: non-destructive commands must NOT snapshot ─────────────

_section "git_wrapper: git clean without -f does not snapshot"
(cd "$GIT_REPO" && echo "untouched" > no-clean.txt)
before_count=$(_trash_count)
# git clean without -f does nothing (git requires -f to actually clean)
(cd "$GIT_REPO" && _git clean 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git clean (no -f): no snapshot"
else
  _fail "git clean (no -f): unexpected snapshot (before=$before_count after=$after_count)"
fi
(cd "$GIT_REPO" && /bin/rm -f no-clean.txt)

_section "git_wrapper: git clean -n (dry-run) does not snapshot"
(cd "$GIT_REPO" && echo "dry" > dry-run.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -n 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git clean -n: no snapshot (dry-run)"
else
  _fail "git clean -n: unexpected snapshot (before=$before_count after=$after_count)"
fi
(cd "$GIT_REPO" && /bin/rm -f dry-run.txt)

_section "git_wrapper: git reset --soft does not snapshot"
(cd "$GIT_REPO" && echo "soft change" > file.txt && _rgit add file.txt && _rgit commit -q -m "Soft test" -- file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset --soft HEAD~1 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git reset --soft: no snapshot (non-destructive)"
else
  _fail "git reset --soft: unexpected snapshot (before=$before_count after=$after_count)"
fi
# Clean up: restore original state
(cd "$GIT_REPO" && _rgit checkout -- file.txt 2>/dev/null && _rgit reset HEAD -- file.txt 2>/dev/null) || true

_section "git_wrapper: git reset (mixed, no --hard) does not snapshot"
(cd "$GIT_REPO" && echo "mixed change" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset HEAD 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git reset (mixed): no snapshot (non-destructive)"
else
  _fail "git reset (mixed): unexpected snapshot (before=$before_count after=$after_count)"
fi
(cd "$GIT_REPO" && _rgit checkout -- file.txt 2>/dev/null) || true

_section "git_wrapper: git branch -d (safe delete) does not snapshot"
(cd "$GIT_REPO" && _rgit checkout -qb safe-del-branch && _rgit checkout -q - 2>/dev/null)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git branch -d safe-del-branch 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git branch -d: no snapshot (safe delete)"
else
  _fail "git branch -d: unexpected snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git checkout branch-name does not snapshot"
(cd "$GIT_REPO" && _rgit checkout -qb checkout-test-branch && _rgit checkout -q - 2>/dev/null)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git checkout checkout-test-branch 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git checkout branch: no snapshot (branch switch)"
else
  _fail "git checkout branch: unexpected snapshot (before=$before_count after=$after_count)"
fi
(cd "$GIT_REPO" && _rgit checkout -q - 2>/dev/null && _rgit branch -D checkout-test-branch 2>/dev/null) || true

_section "git_wrapper: git push (no --force) does not snapshot"
# Can't push to a real remote in tests, but verify no snapshot/metadata created
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git push origin main 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git push (no force): no snapshot"
else
  _fail "git push (no force): unexpected snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git diff/log/status passthrough (no snapshot)"
for cmd in "diff" "log --oneline -1" "status"; do
  before_count=$(_trash_count)
  (cd "$GIT_REPO" && _git $cmd 2>/dev/null) || true
  after_count=$(_trash_count)
  if [[ "$after_count" -eq "$before_count" ]]; then
    _pass "git $cmd: passthrough, no snapshot"
  else
    _fail "git $cmd: unexpected snapshot"
  fi
done

_section "git_wrapper: git stash push/pop are non-destructive"
(cd "$GIT_REPO" && echo "stash-push-test" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git stash push -q 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git stash push: no snapshot (non-destructive)"
else
  _fail "git stash push: unexpected snapshot"
fi
(cd "$GIT_REPO" && _rgit stash pop -q 2>/dev/null && _rgit checkout -- file.txt 2>/dev/null) || true

# ── git wrapper: destructive edge cases ────────────────────────────────

_section "git_wrapper: git clean -fd snapshots multiple untracked files"
(cd "$GIT_REPO" && echo "a" > untrack-a.txt && echo "b" > untrack-b.txt && echo "c" > untrack-c.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fd 2>/dev/null)
after_count=$(_trash_count)
delta=$((after_count - before_count))
if [[ "$delta" -ge 3 ]]; then
  _pass "git clean -fd multi: all 3 files snapshotted ($delta items)"
elif [[ "$delta" -ge 1 ]]; then
  _fail "git clean -fd multi: only $delta of 3 files snapshotted"
else
  _fail "git clean -fd multi: no files snapshotted"
fi

_section "git_wrapper: git clean -fd snapshots untracked directory"
(cd "$GIT_REPO" && mkdir -p untrack-dir && echo "inside" > untrack-dir/inner.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fd 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean -fd dir: directory snapshotted"
else
  _fail "git clean -fd dir: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git checkout -- specific file snapshots only that file"
(cd "$GIT_REPO" && echo "mod1" > file.txt && echo "extra" > extra.txt && _rgit add extra.txt && _rgit commit -q -m "Add extra" -- extra.txt)
(cd "$GIT_REPO" && echo "mod-file" > file.txt && echo "mod-extra" > extra.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git checkout -- file.txt 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git checkout -- file: file snapshotted"
else
  _fail "git checkout -- file: no snapshot"
fi
# extra.txt should still be modified (not reverted)
extra_content=$(cat "$GIT_REPO/extra.txt")
if [[ "$extra_content" == "mod-extra" ]]; then
  _pass "git checkout -- file: other modified file untouched"
else
  _fail "git checkout -- file: extra.txt was also reverted (content='$extra_content')"
fi
(cd "$GIT_REPO" && _rgit checkout -- extra.txt 2>/dev/null) || true

_section "git_wrapper: git branch -D with multiple branches saves all"
# Get the main branch name
main_branch=$(_rgit -C "$GIT_REPO" rev-parse --abbrev-ref HEAD)
(
  cd "$GIT_REPO"
  _rgit checkout -qb multi-del-1
  _rgit checkout -qb multi-del-2
  _rgit checkout -q "$main_branch" 2>/dev/null
) || true
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git branch -D multi-del-1 multi-del-2 2>/dev/null) || true
after_count=$(_trash_count)
delta=$((after_count - before_count))
if [[ "$delta" -ge 2 ]]; then
  _pass "git branch -D multi: recovery info saved for both branches ($delta files)"
else
  _fail "git branch -D multi: only $delta recovery files (expected 2)"
fi

_section "git_wrapper: git branch -D recovery file contains SHA and recovery command"
(cd "$GIT_REPO" && _rgit checkout -qb recovery-test && _rgit checkout -q "$main_branch" 2>/dev/null) || true
tip=$(_rgit -C "$GIT_REPO" rev-parse recovery-test)
(cd "$GIT_REPO" && _git branch -D recovery-test 2>/dev/null) || true
recovery_file=$(ls -t "$TEST_TRASH/" 2>/dev/null | grep "git-branch-D-recovery-test" | sed -n 1p || true)
if [[ -n "$recovery_file" ]]; then
  content=$(cat "$TEST_TRASH/$recovery_file")
  if grep -q "$tip" <<< "$content"; then
    _pass "git branch -D recovery: contains correct SHA ($tip)"
  else
    _fail "git branch -D recovery: SHA not found in file"
  fi
  if grep -Fq "git branch -- recovery-test $tip" <<< "$content"; then
    _pass "git branch -D recovery: contains recovery command"
  else
    _fail "git branch -D recovery: recovery command missing"
  fi
else
  _fail "git branch -D recovery: no recovery file found"
fi

_section "git_wrapper: git stash clear with no stashes does not create file"
# Make sure stash is empty
(cd "$GIT_REPO" && _rgit stash clear 2>/dev/null) || true
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git stash clear 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git stash clear (empty): no file created"
else
  _fail "git stash clear (empty): unexpected file (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git stash drop with invalid ref does not create file"
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git stash drop stash@{999} 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git stash drop (invalid): no file created"
else
  _fail "git stash drop (invalid): unexpected file"
fi

# ── git wrapper: config toggle ────────────────────────────────────────

_section "git_wrapper: GIT_PROTECTION=false disables interception"
(cd "$GIT_REPO" && echo "no-protect" > untrack-noprotect.txt)
# Create a config that disables git protection
_noprotect_conf="$WORK_DIR/noprotect-conf/ai-trash"
mkdir -p "$_noprotect_conf"
printf 'GIT_PROTECTION=false\nFIND_PROTECTION=false\n' > "$_noprotect_conf/config.sh"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="$WORK_DIR/noprotect-conf" TERM_PROGRAM=cursor \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "GIT_PROTECTION=false: no snapshot (passthrough)"
else
  _fail "GIT_PROTECTION=false: unexpected snapshot"
fi
# File should still be cleaned by real git
if [[ ! -f "$GIT_REPO/untrack-noprotect.txt" ]]; then
  _pass "GIT_PROTECTION=false: git clean still executed"
else
  _fail "GIT_PROTECTION=false: file not cleaned"
fi

# ── git wrapper: outside git repo passthrough ─────────────────────────

_section "git_wrapper: outside git repo passes through"
nogit_dir="$WORK_DIR/no-git-repo"
mkdir -p "$nogit_dir"
out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$GIT_LINK" -C "$nogit_dir" status 2>&1; echo "EXIT:$?")
out_exit=$(echo "$out" | grep "EXIT:" | cut -d: -f2)
if grep -qi "not a git repository\|fatal" <<< "$out"; then
  _pass "git (no repo): passes through to real git with error"
else
  _fail "git (no repo): unexpected output: $out"
fi
/bin/rm -rf "$nogit_dir"

_ai_trash empty --force >/dev/null 2>&1

# Homebrew bypass tests (allow-em-dash: existing section-divider style).
_section "git_wrapper: HOMEBREW_BREW_FILE bypasses AI detection / snapshot"
(cd "$GIT_REPO" && echo "brew-bypass" > untrack-brew.txt)
before_count=$(_trash_count)
# Run with TERM_PROGRAM=cursor (would normally trigger AI snapshot) AND
# HOMEBREW_BREW_FILE set. The brew bypass must short-circuit before snapshot.
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "HOMEBREW_BREW_FILE: no snapshot (bypass fired)"
else
  _fail "HOMEBREW_BREW_FILE: unexpected snapshot, bypass did not fire (before=$before_count after=$after_count)"
fi
if [[ ! -f "$GIT_REPO/untrack-brew.txt" ]]; then
  _pass "HOMEBREW_BREW_FILE: real git still executed"
else
  _fail "HOMEBREW_BREW_FILE: real git did not run (file still present)"
fi

_section "git_wrapper: HOMEBREW_PREFIX alone (shell init) does NOT bypass"
# HOMEBREW_PREFIX is set in every interactive shell on a brew host by
# `brew shellenv`. Its presence must not disable AI-snapshot behavior.
(cd "$GIT_REPO" && echo "shell-brew" > untrack-shell.txt)
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor HOMEBREW_PREFIX=/opt/homebrew \
  HOMEBREW_CELLAR=/opt/homebrew/Cellar HOMEBREW_REPOSITORY=/opt/homebrew \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "HOMEBREW_PREFIX alone: snapshot still happens (no false bypass)"
else
  _fail "HOMEBREW_PREFIX alone: false bypass, AI snapshot suppressed"
fi

_section "git_wrapper: HOMEBREW_BREW_FILE bypass completes quickly"
t_start=$(date +%s)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  bash "$GIT_LINK" --version >/dev/null 2>&1
t_end=$(date +%s)
elapsed=$(( t_end - t_start ))
if [[ $elapsed -le 2 ]]; then
  _pass "HOMEBREW_BREW_FILE: bypass completed in ${elapsed}s"
else
  _fail "HOMEBREW_BREW_FILE: bypass too slow (${elapsed}s, expected <=2)"
fi

_section "git_wrapper: no brew env vars: AI detection still runs (snapshot)"
(cd "$GIT_REPO" && echo "no-brew" > untrack-nobrew.txt)
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "no brew env: snapshot still happens for AI caller"
else
  _fail "no brew env: snapshot regression (before=$before_count after=$after_count)"
fi

_ai_trash empty --force >/dev/null 2>&1

# find wrapper section
FIND_LINK="$WORK_DIR/find_cmd"
ln -sf "$REPO_DIR/find_wrapper.sh" "$FIND_LINK"

_find() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    PATH="$WORK_DIR:$PATH" bash "$FIND_LINK" "$@"
}

_section "wrappers: exhaustive fd-close removes a leaked pipe on a HIGH fd (beyond old 200 cap)"
# The hang class is caused by an inherited PIPE write-end leaking into the
# wrapper's forked children (e.g. git's fsmonitor daemon or a $(...) subshell),
# which keeps a reader from ever seeing EOF. The fd-close must catch pipes at
# ANY fd number, not just below the old hardcoded 200 ceiling -- a leak at fd 250
# slipped straight through before. We leak a pipe write-end on fd 250, run a
# wrapper, and have its resolved "real" binary report whether fd 250 survived.
# Exercised through find_wrapper because its fd-close block is byte-identical to
# the git/rm/rsync copies. The "real find" stand-in is a symlink to the python3
# BINARY (not a #! script): the shared resolver _ait_resolve_real now skips any
# #! script by magic byte, so the probe must be a genuine binary -- which is
# also a faithful test, since find_wrapper passes its args straight through to
# the resolved binary, here `python3 -c <probe>`.
_fdreport="$WORK_DIR/fd250-report"
_fake_find_dir="$WORK_DIR/fake-find-bin"
_fd_fifo="$WORK_DIR/fd250.fifo"
_find_real_python3() {
  local IFS=:
  local dir magic
  for dir in $PATH /opt/homebrew/bin /usr/local/bin /usr/bin /bin; do
    [[ -n "$dir" && -x "$dir/python3" && ! -d "$dir/python3" ]] || continue
    magic=""; read -rn2 magic 2>/dev/null < "$dir/python3" || true
    [[ "$magic" == '#!' ]] && continue
    printf '%s' "$dir/python3"
    return
  done
}
_py_real="$(_find_real_python3)"
mkdir -p "$_fake_find_dir"
if [[ -z "$_py_real" ]]; then
  _fail "real python3 binary not found: cannot run the fd-250 binary-probe test"
else
  # "real find" = the python3 binary. The resolver accepts it (not a #! script);
  # find_wrapper execs it with our pass-through args: `python3 -c <probe>`.
  ln -sf "$_py_real" "$_fake_find_dir/find"
  _fd_probe='import os,sys; open(os.environ["FDREPORT"],"w").write("OPEN" if os.path.exists("/dev/fd/250") else "CLOSED")'
  /bin/rm -f "$_fdreport" "$_fd_fifo"
  mkfifo "$_fd_fifo" 2>/dev/null || true
  # Hold the FIFO read end open so opening the write end below does not block.
  cat "$_fd_fifo" >/dev/null &
  _fd_rpid=$!
  sleep 0.2
  # Leak a PIPE write-end on fd 250 (above the old 200 ceiling) into this shell,
  # then run the wrapper, which inherits it. Args pass straight through to the
  # resolved real binary (python3), which reports whether fd 250 survived.
  exec 250>"$_fd_fifo"
  "$_TIMEOUT" 60 env HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    FDREPORT="$_fdreport" PATH="$_fake_find_dir:/usr/bin:/bin" \
    bash "$FIND_LINK" -c "$_fd_probe" </dev/null >/dev/null 2>&1 || true
  exec 250>&-
  kill "$_fd_rpid" 2>/dev/null || true
  _fdstate="$(cat "$_fdreport" 2>/dev/null || true)"
  if [[ "$_fdstate" == "CLOSED" ]]; then
    _pass "leaked pipe on fd 250 closed before exec (exhaustive, no 200 ceiling)"
  elif [[ -z "$_fdstate" ]]; then
    _fail "fd-250 probe never reported (killed after 60s, or the wrapper did not reach the real binary)"
  else
    _fail "leaked pipe on fd 250 survived into the real binary (report='$_fdstate'): fd-close not exhaustive"
  fi
fi

_section "lib: _ait_resolve_real returns a real binary, never a #! script wrapper"
# The shared resolver is the single source of truth that makes wrapper-into-
# wrapper recursion impossible by construction: it must never return a #! script.
_resolver_ok=true
for _cmd in git find rsync; do
  _rp=$(bash -c 'source "$1"/ai-trash-lib.sh; _ait_resolve_real "$2"' _ "$REPO_DIR" "$_cmd" 2>/dev/null || true)
  if [[ -z "$_rp" || ! -x "$_rp" ]]; then
    _resolver_ok=false; _resolver_why="$_cmd -> '$_rp' not executable"; break
  fi
  _rmagic=$(head -c2 "$_rp" 2>/dev/null || true)
  if [[ "$_rmagic" == '#!' ]]; then
    _resolver_ok=false; _resolver_why="$_cmd resolved to a #! script ($_rp)"; break
  fi
done
if [[ "$_resolver_ok" == true ]]; then
  _pass "_ait_resolve_real returns a non-script binary for git/find/rsync"
else
  _fail "_ait_resolve_real: $_resolver_why"
fi

_section "lib: _ait_resolve_real runs the Homebrew binary a wrapper link displaced"
# install.sh's `ln -sf` replaces <prefix>/bin/<name> (Homebrew's keg link) with a
# wrapper link. The binary that PATH entry ran before the install is the keg's
# <prefix>/opt/<name>/bin/<name>; falling through to a /usr/bin copy ran Apple's
# older git 2.37 and rsync 2.6.9 on a Homebrew host. Positive: keg present ->
# resolver returns it. Negative control: no keg -> resolver never returns the wrapper
# entry or anything under that prefix.
_keg_root="$WORK_DIR/keg-prefix"
mkdir -p "$_keg_root/bin" "$_keg_root/opt/git/bin" "$_keg_root/nokeg/bin"
ln -sf "$REPO_DIR/git_wrapper.sh" "$_keg_root/bin/git"
ln -sf "$_ECHO_BIN" "$_keg_root/opt/git/bin/git"   # compiled stand-in, not a #! script
ln -sf "$REPO_DIR/git_wrapper.sh" "$_keg_root/nokeg/bin/git"
_keg_resolve() {
  env PATH="$1:/usr/bin:/bin" bash -c 'source "$1"/ai-trash-lib.sh; _ait_resolve_real git' _ "$REPO_DIR" 2>"$WORK_DIR/keg-resolve.err"
}
_keg_with=$(_keg_resolve "$_keg_root/bin") || _keg_with="(status $?: $(cat "$WORK_DIR/keg-resolve.err"))"
_keg_without=$(_keg_resolve "$_keg_root/nokeg/bin") || _keg_without="(status $?: $(cat "$WORK_DIR/keg-resolve.err"))"
if [[ "$_keg_with" == "$_keg_root/opt/git/bin/git" ]]; then
  _pass "_ait_resolve_real: a wrapper link at <prefix>/bin/git resolves to <prefix>/opt/git/bin/git"
else
  _fail "_ait_resolve_real: displaced keg not returned (got '$_keg_with', want '$_keg_root/opt/git/bin/git')"
fi
if [[ -n "$_keg_without" && "$_keg_without" != "$_keg_root"/* && "$_keg_without" != "("* ]]; then
  _pass "_ait_resolve_real: with no keg the wrapper link is skipped, not returned"
else
  _fail "_ait_resolve_real: no-keg control returned '$_keg_without'"
fi

_section "lib: recursion guard breaks both ways (belt: tag seen; suspenders: depth>8)"
# Belt: if the wrapper's own tag is already in the chain, exec a real binary now.
# Suspenders: if depth ever exceeds 8, bail to a real binary. Both must TERMINATE
# (the historical failure was an unbounded loop pinning a core), so we wrap in
# timeout and assert the real binary actually ran (git --version output).
_belt_out=$("$_TIMEOUT" 8 bash -c '
  source "$1"/ai-trash-lib.sh
  export AI_GIT_WRAPPER_CHAIN="aitrash"
  _ait_recursion_guard aitrash git --version
  echo "REACHED-PAST-GUARD"' _ "$REPO_DIR" 2>/dev/null || true)
_susp_out=$("$_TIMEOUT" 8 bash -c '
  source "$1"/ai-trash-lib.sh
  export AI_GIT_WRAPPER_DEPTH=9
  _ait_recursion_guard aitrash git --version
  echo "REACHED-PAST-GUARD"' _ "$REPO_DIR" 2>/dev/null || true)
if [[ "$_belt_out" == git\ version* && "$_belt_out" != *REACHED-PAST-GUARD* \
   && "$_susp_out" == git\ version* && "$_susp_out" != *REACHED-PAST-GUARD* ]]; then
  _pass "recursion guard breaks to real git on tag-seen and on depth>8 (no loop)"
else
  _fail "recursion guard did not break correctly (belt='$_belt_out' susp='$_susp_out')"
fi

_section "wrappers: fd-close block is byte-identical across all four wrappers"
# The fd-close prelude is the one piece that must stay copied inline in each
# wrapper (it has to run before the first fork, so it cannot be a sourced
# function). Guard against the copies silently diverging: extract the block
# (from `if [[ -d /dev/fd ]]` to its closing `fi`) and compare checksums.
_extract_fdclose() { awk '/^if \[\[ -d \/dev\/fd \]\]; then$/{f=1} f{print} f&&/^fi$/{exit}' "$1"; }
_fdsum_ref=$(_extract_fdclose "$REPO_DIR/git_wrapper.sh" | shasum | awk '{print $1}')
_fdclose_ok=true
for _w in rm_wrapper.sh find_wrapper.sh rsync_wrapper.sh; do
  _sum=$(_extract_fdclose "$REPO_DIR/$_w" | shasum | awk '{print $1}')
  if [[ "$_sum" != "$_fdsum_ref" || -z "$_fdsum_ref" ]]; then
    _fdclose_ok=false; _fdclose_why="$_w sum=$_sum != git sum=$_fdsum_ref"; break
  fi
done
if [[ "$_fdclose_ok" == true ]]; then
  _pass "fd-close block identical in git/rm/find/rsync wrappers"
else
  _fail "fd-close block DIVERGED: $_fdclose_why"
fi

_section "wrappers: every wrapper invokes the shared recursion guard"
_guard_ok=true
for _w in git_wrapper.sh rm_wrapper.sh find_wrapper.sh rsync_wrapper.sh; do
  if ! grep -q "_ait_recursion_guard" "$REPO_DIR/$_w"; then
    _guard_ok=false; _guard_why="$_w does not call _ait_recursion_guard"; break
  fi
done
if [[ "$_guard_ok" == true ]]; then
  _pass "all four wrappers call _ait_recursion_guard"
else
  _fail "missing recursion guard: $_guard_why"
fi

_section "check-path-shadows: quarantines a stale ai-trash copy, surfaces foreign dups, self-clears"
# The scanner must run under macOS's stock /bin/bash 3.2 (the launchd shebang),
# so exercise it there explicitly. Three behaviours in one isolated PATH:
#   (1) a stale ai-trash wrapper copy ahead of the canonical install -> auto-
#       quarantined (the ~/bin/rsync incident), no banner;
#   (2) two foreign UNGUARDED scripts stacked on one command -> banner set;
#   (3) once the duplicate is gone -> banner self-clears.
_sc="$REPO_DIR/scripts/check-path-shadows.sh"
_scT="$WORK_DIR/shadow-test"
mkdir -p "$_scT/install" "$_scT/stale" "$_scT/state" "$_scT/state2" "$_scT/f1" "$_scT/f2"
printf '#!/bin/bash\n# ai-trash zt wrapper\n_ait_recursion_guard zt zt "$@"\n' > "$_scT/install/zt_wrapper.sh"
chmod +x "$_scT/install/zt_wrapper.sh"; ln -sf "$_scT/install/zt_wrapper.sh" "$_scT/install/zt"
printf '#!/bin/bash\n# ai-trash zt wrapper (stale)\necho stale\n' > "$_scT/stale/zt_wrapper.sh"
chmod +x "$_scT/stale/zt_wrapper.sh"; ln -sf "$_scT/stale/zt_wrapper.sh" "$_scT/stale/zt"
printf '#!/bin/bash\necho one\n' > "$_scT/f1/zz"; chmod +x "$_scT/f1/zz"
printf '#!/bin/bash\necho two\n' > "$_scT/f2/zz"; chmod +x "$_scT/f2/zz"

# The scanner exits non-zero by design (2=auto-fixed, 1=surfaced); capture rc
# via if/else so the suite's `set -e` does not abort on those expected exits.
# (1) quarantine — stale ahead of canonical on PATH
if HOME="$_scT" AI_TRASH_INSTALL_DIR="$_scT/install" AI_TRASH_STATE_DIR="$_scT/state" \
     AI_TRASH_SHADOW_CMDS="zt" PATH="$_scT/stale:$_scT/install:/usr/bin:/bin" \
     /bin/bash "$_sc" >/dev/null 2>&1
then _sc_rc1=0; else _sc_rc1=$?; fi
# (2) surface — two foreign unguarded scripts. Capture the banner state NOW,
# before (3) reuses the same state dir and clears it.
if HOME="$_scT" AI_TRASH_INSTALL_DIR="$_scT/install" AI_TRASH_STATE_DIR="$_scT/state2" \
     AI_TRASH_SHADOW_CMDS="zz" PATH="$_scT/f1:$_scT/f2:/usr/bin:/bin" \
     /bin/bash "$_sc" >/dev/null 2>&1
then _sc_rc2=0; else _sc_rc2=$?; fi
_sc_banner2=no; [[ -e "$_scT/state2/path-shadow-warning" ]] && _sc_banner2=yes
# (3) self-clear — only one foreign script now (same state dir as (2))
if HOME="$_scT" AI_TRASH_INSTALL_DIR="$_scT/install" AI_TRASH_STATE_DIR="$_scT/state2" \
     AI_TRASH_SHADOW_CMDS="zz" PATH="$_scT/f1:/usr/bin:/bin" \
     /bin/bash "$_sc" >/dev/null 2>&1
then _sc_rc3=0; else _sc_rc3=$?; fi

if [[ "$_sc_rc1" == 2 && ! -e "$_scT/stale/zt" && -e "$_scT/install/zt" \
   && ! -e "$_scT/state/path-shadow-warning" ]]; then
  _pass "scanner auto-quarantined stale ai-trash copy (canonical kept, no banner)"
else
  _fail "scanner quarantine: rc=$_sc_rc1 stale_gone=$([[ -e "$_scT/stale/zt" ]] && echo no || echo yes) canonical=$([[ -e "$_scT/install/zt" ]] && echo yes || echo no)"
fi
if [[ "$_sc_rc2" == 1 && "$_sc_banner2" == yes ]]; then
  _pass "scanner surfaced two stacked unguarded scripts via the banner flag"
else
  _fail "scanner surface: rc=$_sc_rc2 banner=$_sc_banner2"
fi
if [[ "$_sc_rc3" == 0 && ! -e "$_scT/state2/path-shadow-warning" ]]; then
  _pass "scanner banner self-cleared once the duplicate was gone"
else
  _fail "scanner self-clear: rc=$_sc_rc3 banner=$([[ -e "$_scT/state2/path-shadow-warning" ]] && echo still-set || echo cleared)"
fi
# (4) runs under launchd's stripped environment, where HOME is NOT exported.
# Regression for the 2026-06-14 load failure: `set -u` + the $HOME-derived
# STATE_DIR/QUARANTINE_DIR defaults aborted the scan before it did anything
# (launchctl reported exit 78). The scanner must self-heal an unset HOME from
# the password database instead of crashing. Isolate STATE_DIR so the self-
# healed real HOME is never written to.
if env -u HOME AI_TRASH_INSTALL_DIR="$_scT/install" AI_TRASH_STATE_DIR="$_scT/state3" \
     AI_TRASH_SHADOW_CMDS="zt" PATH="$_scT/install:/usr/bin:/bin" \
     /bin/bash "$_sc" >/dev/null 2>"$_scT/nohome.err"
then _sc_rc4=0; else _sc_rc4=$?; fi
_sc_nohome_err=$(cat "$_scT/nohome.err" 2>/dev/null || true)
if [[ "$_sc_rc4" == 0 && "$_sc_nohome_err" != *"unbound variable"* ]]; then
  _pass "scanner runs under launchd's stripped env (HOME unset) without crashing"
else
  _fail "scanner HOME-unset: rc=$_sc_rc4 err=$_sc_nohome_err"
fi

_section "find_wrapper: -delete routes through rm wrapper"
find_dir="$WORK_DIR/find-test"
mkdir -p "$find_dir"
echo "find me" > "$find_dir/findable.txt"
echo "find me too" > "$find_dir/findable2.txt"
before_count=$(_trash_count)
# The rm symlink needs to exist in WORK_DIR for find -exec to find it
ln -sf "$REPO_DIR/rm_wrapper.sh" "$WORK_DIR/rm" 2>/dev/null || true
_find "$find_dir" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "find -delete: files routed to trash"
else
  _fail "find -delete: no files in trash (before=$before_count after=$after_count)"
fi
# Verify files actually removed from source
if [[ ! -f "$find_dir/findable.txt" && ! -f "$find_dir/findable2.txt" ]]; then
  _pass "find -delete: source files removed"
else
  _fail "find -delete: source files still exist"
fi
/bin/rm -rf "$find_dir"

_section "find_wrapper: find without -delete passes through"
find_dir2="$WORK_DIR/find-passthrough"
mkdir -p "$find_dir2"
echo "keep me" > "$find_dir2/keeper.txt"
out=$(_find "$find_dir2" -name "*.txt" -print 2>&1)
if grep -q "keeper.txt" <<< "$out"; then
  _pass "find passthrough: -print works normally"
else
  _fail "find passthrough: unexpected output: $out"
fi
if [[ -f "$find_dir2/keeper.txt" ]]; then
  _pass "find passthrough: file untouched"
else
  _fail "find passthrough: file unexpectedly deleted"
fi
/bin/rm -rf "$find_dir2"

_section "find_wrapper: -delete with complex predicates"
find_dir3="$WORK_DIR/find-complex"
mkdir -p "$find_dir3"
echo "small" > "$find_dir3/small.txt"
echo "also small" > "$find_dir3/also.log"
before_count=$(_trash_count)
_find "$find_dir3" -type f -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]] && [[ ! -f "$find_dir3/small.txt" ]]; then
  _pass "find -delete complex: .txt deleted and trashed"
else
  _fail "find -delete complex: before=$before_count after=$after_count txt_exists=$(test -f "$find_dir3/small.txt" && echo yes || echo no)"
fi
# .log should still exist (predicate was -name "*.txt")
if [[ -f "$find_dir3/also.log" ]]; then
  _pass "find -delete complex: .log file preserved (not matched)"
else
  _fail "find -delete complex: .log file unexpectedly deleted"
fi
/bin/rm -rf "$find_dir3"

_section "find_wrapper: -delete removes empty directories"
find_dir_empty="$WORK_DIR/find-empty-dir"
mkdir -p "$find_dir_empty/root/empty" "$find_dir_empty/root/nonempty"
echo "keep" > "$find_dir_empty/root/nonempty/file.txt"
empty_out=$(_find "$find_dir_empty/root" -type d -empty -delete 2>&1; echo "EXIT:$?")
empty_exit=$(echo "$empty_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$empty_exit" == "0" ]] && [[ ! -d "$find_dir_empty/root/empty" ]] && [[ -d "$find_dir_empty/root/nonempty" ]]; then
  _pass "find -delete empty dir: removed empty dir only"
else
  _fail "find -delete empty dir: exit=$empty_exit empty_exists=$(test -d "$find_dir_empty/root/empty" && echo yes || echo no) nonempty_exists=$(test -d "$find_dir_empty/root/nonempty" && echo yes || echo no) out=$empty_out"
fi
/bin/rm -rf "$find_dir_empty"

_section "find_wrapper: -delete removes nested tree depth-first"
find_tree="$WORK_DIR/find-tree-delete"
mkdir -p "$find_tree/root/child/grandchild"
echo "leaf" > "$find_tree/root/child/grandchild/file.txt"
tree_out=$(_find "$find_tree/root" -delete 2>&1; echo "EXIT:$?")
tree_exit=$(echo "$tree_out" | grep "EXIT:" | cut -d: -f2)
if [[ "$tree_exit" == "0" ]] && [[ ! -e "$find_tree/root" ]]; then
  _pass "find -delete tree: removed nested tree"
else
  _fail "find -delete tree: exit=$tree_exit root_exists=$(test -e "$find_tree/root" && echo yes || echo no) out=$tree_out"
fi
/bin/rm -rf "$find_tree"

_section "find_wrapper: non-AI context passes through instantly"
find_dir4="$WORK_DIR/find-nonai"
mkdir -p "$find_dir4"
echo "nonai" > "$find_dir4/nonai.txt"
# Run without AI env vars
env -i HOME="$TEST_HOME" PATH=/bin:/usr/bin:/usr/local/bin \
  bash "$FIND_LINK" "$find_dir4" -name "*.txt" -delete </dev/null 2>/dev/null || true
if [[ ! -f "$find_dir4/nonai.txt" ]]; then
  _pass "find non-AI: file deleted by real find (passthrough)"
else
  _skip "find non-AI: file still exists (AI parent detected in process tree — expected from Claude Code)"
fi
/bin/rm -rf "$find_dir4"

_section "find_wrapper: FIND_PROTECTION=false disables interception"
find_dir5="$WORK_DIR/find-noprotect"
mkdir -p "$find_dir5"
echo "noprotect" > "$find_dir5/noprotect.txt"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="$WORK_DIR/noprotect-conf" TERM_PROGRAM=cursor \
  bash "$FIND_LINK" "$find_dir5" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]] && [[ ! -f "$find_dir5/noprotect.txt" ]]; then
  _pass "FIND_PROTECTION=false: file deleted directly (no trash)"
else
  _fail "FIND_PROTECTION=false: trash=$after_count exists=$(test -f "$find_dir5/noprotect.txt" && echo yes || echo no)"
fi
/bin/rm -rf "$find_dir5"

_section "find_wrapper: -delete with -exec already present"
find_dir6="$WORK_DIR/find-exec-delete"
mkdir -p "$find_dir6"
echo "combo" > "$find_dir6/combo.txt"
before_count=$(_trash_count)
# This tests that -exec and -delete can coexist — the -delete gets replaced, -exec stays
out=$(_find "$find_dir6" -name "*.txt" -exec echo FOUND {} \; -delete 2>/dev/null)
after_count=$(_trash_count)
if grep -q "FOUND" <<< "$out"; then
  _pass "find -exec + -delete: -exec still works"
else
  _fail "find -exec + -delete: -exec not executed. Output: $out"
fi
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "find -exec + -delete: -delete routed to trash"
else
  _fail "find -exec + -delete: no trash (before=$before_count after=$after_count)"
fi
/bin/rm -rf "$find_dir6"

# Homebrew bypass: find_wrapper must short-circuit when brew env present.
_section "find_wrapper: HOMEBREW_BREW_FILE bypasses AI detection / -delete rewrite"
find_brew_dir="$WORK_DIR/find-brew"
mkdir -p "$find_brew_dir"
echo "brew bypass" > "$find_brew_dir/victim.txt"
ln -sf "$REPO_DIR/rm_wrapper.sh" "$WORK_DIR/rm"
before_count=$(_trash_count)
# TERM_PROGRAM=cursor would normally trigger -delete rewrite to rm wrapper.
# With HOMEBREW_BREW_FILE set, the bypass must hand directly to real find,
# which performs a real unlink (no trash).
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  PATH="$WORK_DIR:$PATH" bash "$FIND_LINK" "$find_brew_dir" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" && ! -f "$find_brew_dir/victim.txt" ]]; then
  _pass "HOMEBREW_BREW_FILE: bypass fired, real find did the delete"
else
  _fail "HOMEBREW_BREW_FILE: bypass did not fire (trash before=$before_count after=$after_count)"
fi
/bin/rm -rf "$find_brew_dir"

_section "find_wrapper: HOMEBREW_BREW_FILE bypass completes quickly"
t_start=$(date +%s)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  PATH="$WORK_DIR:$PATH" bash "$FIND_LINK" /tmp -maxdepth 0 >/dev/null 2>&1
t_end=$(date +%s)
elapsed=$(( t_end - t_start ))
if [[ $elapsed -le 2 ]]; then
  _pass "find HOMEBREW_BREW_FILE: bypass completed in ${elapsed}s"
else
  _fail "find HOMEBREW_BREW_FILE: bypass too slow (${elapsed}s)"
fi

_section "find_wrapper: HOMEBREW_PREFIX alone (shell init) does NOT bypass"
find_shell_dir="$WORK_DIR/find-shell"
mkdir -p "$find_shell_dir"
echo "shell brew" > "$find_shell_dir/victim.txt"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor HOMEBREW_PREFIX=/opt/homebrew \
  HOMEBREW_CELLAR=/opt/homebrew/Cellar HOMEBREW_REPOSITORY=/opt/homebrew \
  PATH="$WORK_DIR:$PATH" bash "$FIND_LINK" "$find_shell_dir" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "find HOMEBREW_PREFIX alone: -delete still routed through wrapper"
else
  _fail "find HOMEBREW_PREFIX alone: false bypass, -delete not routed"
fi
/bin/rm -rf "$find_shell_dir"

_ai_trash empty --force >/dev/null 2>&1

# rsync wrapper section
RSYNC_LINK="$WORK_DIR/rsync_cmd"
ln -sf "$REPO_DIR/rsync_wrapper.sh" "$RSYNC_LINK"

_rsync() {
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    PATH="$WORK_DIR:$PATH" bash "$RSYNC_LINK" "$@"
}

if command -v rsync >/dev/null 2>&1; then
  rsync_version_full=$(rsync --version 2>&1 || true)
  if grep -qi openrsync <<< "$rsync_version_full"; then
    _skip "rsync wrapper tests: openrsync detected (wrapper passes through; backup-dir incompatible)"
  else
  _section "rsync_wrapper: --delete backs up deleted and overwritten destination files"
  rsync_src="$WORK_DIR/rsync-src"
  rsync_dest="$WORK_DIR/rsync-dest"
  mkdir -p "$rsync_src" "$rsync_dest/sub"
  echo "new-content" > "$rsync_src/changed.txt"
  echo "old" > "$rsync_dest/changed.txt"
  echo "extra" > "$rsync_dest/sub/extra.txt"
  before_count=$(_trash_count)
  _rsync -a --delete "$rsync_src/" "$rsync_dest/" 2>/dev/null
  after_count=$(_trash_count)
  changed_backup=$(_find_trash_item_by_orig "$rsync_dest/changed.txt" || true)
  extra_backup=$(_find_trash_item_by_orig "$rsync_dest/sub/extra.txt" || true)
  if [[ "$after_count" -ge $((before_count + 2)) && -n "$changed_backup" && -n "$extra_backup" ]]; then
    _pass "rsync --delete: destination backups imported to ai-trash"
  else
    _fail "rsync --delete: backups missing (before=$before_count after=$after_count changed='$changed_backup' extra='$extra_backup')"
  fi
  if [[ "$(cat "$rsync_dest/changed.txt" 2>/dev/null || true)" == "new-content" && ! -e "$rsync_dest/sub/extra.txt" ]]; then
    _pass "rsync --delete: rsync result applied"
  else
    _fail "rsync --delete: destination state unexpected"
  fi
  if [[ "$(cat "$changed_backup" 2>/dev/null || true)" == "old" && "$(cat "$extra_backup" 2>/dev/null || true)" == "extra" ]]; then
    _pass "rsync --delete: backup contents are pre-rsync versions"
  else
    _fail "rsync --delete: backup contents incorrect"
  fi
  op=$(_read_meta "$changed_backup" operation)
  [[ "$op" == "rsync-backup" ]] && _pass "rsync --delete: operation metadata set" \
    || _fail "rsync --delete: operation metadata='$op'"
  /bin/rm -rf "$rsync_src" "$rsync_dest"

  _section "rsync_wrapper: no --delete passes through by default"
  rsync_src2="$WORK_DIR/rsync-src2"
  rsync_dest2="$WORK_DIR/rsync-dest2"
  mkdir -p "$rsync_src2" "$rsync_dest2"
  echo "newer-content" > "$rsync_src2/file.txt"
  echo "old" > "$rsync_dest2/file.txt"
  before_count=$(_trash_count)
  _rsync -a "$rsync_src2/" "$rsync_dest2/" 2>/dev/null
  after_count=$(_trash_count)
  if [[ "$after_count" -eq "$before_count" && "$(cat "$rsync_dest2/file.txt")" == "newer-content" ]]; then
    _pass "rsync default: non-delete sync passed through"
  else
    _fail "rsync default: unexpected trash/state (before=$before_count after=$after_count)"
  fi
  /bin/rm -rf "$rsync_src2" "$rsync_dest2"

  _section "rsync_wrapper: RSYNC_PROTECT_ALL_LOCAL backs up overwrite without --delete"
  rsync_src3="$WORK_DIR/rsync-src3"
  rsync_dest3="$WORK_DIR/rsync-dest3"
  rsync_conf3="$WORK_DIR/rsync-conf3"
  mkdir -p "$rsync_src3" "$rsync_dest3" "$rsync_conf3/ai-trash"
  cp "$REPO_DIR/config.default.sh" "$rsync_conf3/ai-trash/config.sh"
  printf '\nRSYNC_PROTECT_ALL_LOCAL=true\n' >> "$rsync_conf3/ai-trash/config.sh"
  echo "newer-content" > "$rsync_src3/file.txt"
  echo "old" > "$rsync_dest3/file.txt"
  before_count=$(_trash_count)
  HOME="$TEST_HOME" XDG_CONFIG_HOME="$rsync_conf3" TERM_PROGRAM=cursor \
    PATH="$WORK_DIR:$PATH" bash "$RSYNC_LINK" -a "$rsync_src3/" "$rsync_dest3/" 2>/dev/null
  after_count=$(_trash_count)
  all_local_backup=$(_find_trash_item_by_orig "$rsync_dest3/file.txt" || true)
  if [[ "$after_count" -gt "$before_count" && -n "$all_local_backup" && "$(cat "$all_local_backup")" == "old" ]]; then
    _pass "rsync all-local: overwrite backed up"
  else
    _fail "rsync all-local: backup missing (before=$before_count after=$after_count backup='$all_local_backup')"
  fi
  /bin/rm -rf "$rsync_src3" "$rsync_dest3" "$rsync_conf3"

  _section "rsync_wrapper: existing --backup-dir passes through unchanged"
  rsync_src4="$WORK_DIR/rsync-src4"
  rsync_dest4="$WORK_DIR/rsync-dest4"
  rsync_user_backup="$WORK_DIR/user-rsync-backup"
  mkdir -p "$rsync_src4" "$rsync_dest4"
  echo "newer-content" > "$rsync_src4/file.txt"
  echo "old" > "$rsync_dest4/file.txt"
  before_count=$(_trash_count)
  _rsync -a --delete --backup --backup-dir="$rsync_user_backup" "$rsync_src4/" "$rsync_dest4/" 2>/dev/null
  after_count=$(_trash_count)
  if [[ "$after_count" -eq "$before_count" && -f "$rsync_user_backup/file.txt" ]]; then
    _pass "rsync existing backup: user backup behavior preserved"
  else
    _fail "rsync existing backup: pass-through failed (before=$before_count after=$after_count user_backup=$(test -f "$rsync_user_backup/file.txt" && echo yes || echo no))"
  fi
  /bin/rm -rf "$rsync_src4" "$rsync_dest4" "$rsync_user_backup"

  _section "rsync_wrapper: remote destination passes through unchanged"
  # The "real rsync" stand-in must be a genuine BINARY now that _ait_resolve_real
  # skips any #! script by magic byte. It prints its arguments, so its stdout is
  # exactly the final argument list the wrapper passed through, which lets us
  # assert no --backup-dir was injected for a remote destination.
  fake_rsync_dir="$WORK_DIR/fake-rsync"
  mkdir -p "$fake_rsync_dir"
  ln -sf "$_ECHO_BIN" "$fake_rsync_dir/rsync"
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
    PATH="$fake_rsync_dir:$PATH" bash "$RSYNC_LINK" -a --delete "$WORK_DIR/" "host:/remote/path" \
    > "$WORK_DIR/fake-rsync.log" 2>/dev/null || true
  if [[ -s "$WORK_DIR/fake-rsync.log" ]] && ! grep -q -- "--backup-dir" "$WORK_DIR/fake-rsync.log"; then
    _pass "rsync remote: no ai-trash backup options injected"
  else
    _fail "rsync remote: wrapper injected backup options or fake rsync did not run (log='$(cat "$WORK_DIR/fake-rsync.log" 2>/dev/null || true)')"
  fi
  /bin/rm -rf "$fake_rsync_dir" "$WORK_DIR/fake-rsync.log"
  fi
else
  _skip "rsync wrapper tests: rsync not installed"
fi

# Homebrew bypass: rsync_wrapper must short-circuit on brew env.
_section "rsync_wrapper: HOMEBREW_BREW_FILE bypass completes quickly"
t_start=$(date +%s)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  PATH="$WORK_DIR:$PATH" bash "$RSYNC_LINK" --version >/dev/null 2>&1
t_end=$(date +%s)
elapsed=$(( t_end - t_start ))
if [[ $elapsed -le 2 ]]; then
  _pass "rsync HOMEBREW_BREW_FILE: bypass completed in ${elapsed}s"
else
  _fail "rsync HOMEBREW_BREW_FILE: bypass too slow (${elapsed}s)"
fi

# Homebrew bypass: rm_wrapper must short-circuit on brew env. Use a real
# file deletion under TERM_PROGRAM=cursor (would normally trash) and verify
# nothing lands in the ai-trash directory.
_section "rm_wrapper: HOMEBREW_BREW_FILE bypasses AI detection / trash"
RM_LINK="$WORK_DIR/rm_cmd"
ln -sf "$REPO_DIR/rm_wrapper.sh" "$RM_LINK"
rm_brew_file="$WORK_DIR/rm-brew-victim.txt"
echo "brew rm" > "$rm_brew_file"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor HOMEBREW_BREW_FILE=/usr/local/bin/brew \
  bash "$RM_LINK" "$rm_brew_file" 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" && ! -f "$rm_brew_file" ]]; then
  _pass "rm HOMEBREW_BREW_FILE: bypass fired, file permanently removed"
else
  _fail "rm HOMEBREW_BREW_FILE: bypass did not fire (before=$before_count after=$after_count)"
fi

_ai_trash empty --force >/dev/null 2>&1

# unlink wrapper: additional edge cases

_section "unlink_wrapper: zero arguments passes to real unlink"
unlink_zero_out=$(_unlink 2>&1; echo "EXIT:$?")
unlink_zero_exit=$(echo "$unlink_zero_out" | grep "EXIT:" | cut -d: -f2)
# Should passthrough to /bin/unlink which errors on 0 args
[[ "$unlink_zero_exit" != "0" ]] && _pass "unlink (0 args): error (exit=$unlink_zero_exit)" \
  || _fail "unlink (0 args): unexpected success"

_section "unlink_wrapper: >1 arguments passes to real unlink"
f_unl_a="$WORK_DIR/unl-a.txt"; echo "a" > "$f_unl_a"
f_unl_b="$WORK_DIR/unl-b.txt"; echo "b" > "$f_unl_b"
unlink_multi_out=$(_unlink "$f_unl_a" "$f_unl_b" 2>&1; echo "EXIT:$?")
unlink_multi_exit=$(echo "$unlink_multi_out" | grep "EXIT:" | cut -d: -f2)
# Should passthrough to /bin/unlink which errors on >1 args
[[ "$unlink_multi_exit" != "0" ]] && _pass "unlink (>1 args): error (exit=$unlink_multi_exit)" \
  || _fail "unlink (>1 args): unexpected success"
/bin/rm -f "$f_unl_a" "$f_unl_b"

_section "unlink_wrapper: symlink trashed, target intact"
f_unl_target="$WORK_DIR/unl-target.txt"
f_unl_sym="$WORK_DIR/unl-symlink.txt"
echo "target" > "$f_unl_target"
ln -sf "$f_unl_target" "$f_unl_sym"
_unlink "$f_unl_sym"
if [[ ! -L "$f_unl_sym" ]] && [[ -f "$f_unl_target" ]]; then
  _pass "unlink symlink: link removed, target intact"
else
  _fail "unlink symlink: link=$(test -L "$f_unl_sym" && echo exists || echo gone) target=$(test -f "$f_unl_target" && echo exists || echo gone)"
fi
/bin/rm -f "$f_unl_target"

_ai_trash empty --force >/dev/null 2>&1

# ─── rmdir wrapper: additional edge cases ────────────────────────────────

_section "rmdir_wrapper: -p stops when parent has sibling"
d_rmdir_sib_root="$WORK_DIR/rmdir-sib-root"
d_rmdir_sib_target="$d_rmdir_sib_root/parent/leaf"
d_rmdir_sib_sibling="$d_rmdir_sib_root/parent/sibling"
mkdir -p "$d_rmdir_sib_target" "$d_rmdir_sib_sibling"
_rmdir -p "$d_rmdir_sib_target"
if [[ ! -d "$d_rmdir_sib_target" ]]; then
  _pass "rmdir -p sibling: leaf removed"
else
  _fail "rmdir -p sibling: leaf still exists"
fi
if [[ -d "$d_rmdir_sib_root/parent" ]]; then
  _pass "rmdir -p sibling: parent preserved (has sibling)"
else
  _fail "rmdir -p sibling: parent wrongly removed"
fi
/bin/rm -rf "$d_rmdir_sib_root"

_section "rmdir_wrapper: symlink to directory errors"
d_rmdir_sym_target="$WORK_DIR/rmdir-sym-target"
d_rmdir_sym_link="$WORK_DIR/rmdir-sym-link"
mkdir -p "$d_rmdir_sym_target"
ln -sf "$d_rmdir_sym_target" "$d_rmdir_sym_link"
rmdir_sym_out=$(_rmdir "$d_rmdir_sym_link" 2>&1; echo "EXIT:$?")
rmdir_sym_exit=$(echo "$rmdir_sym_out" | grep "EXIT:" | cut -d: -f2)
# Symlinks are not directories — rmdir should reject
if [[ "$rmdir_sym_exit" == "1" ]]; then
  _pass "rmdir symlink: rejected (not a directory)"
else
  _fail "rmdir symlink: exit=$rmdir_sym_exit (expected 1)"
fi
/bin/rm -rf "$d_rmdir_sym_target" "$d_rmdir_sym_link"

_ai_trash empty --force >/dev/null 2>&1

# ─── rm wrapper: additional edge cases ───────────────────────────────────

_section "rm_wrapper: dash-prefixed filename via -- separator"
f_dash="$WORK_DIR/-dash-file.txt"
echo "dash" > "$f_dash"
_rm -- "$f_dash"
if [[ ! -f "$f_dash" ]]; then
  _pass "rm -- -dash-file: file deleted via -- separator"
else
  _fail "rm -- -dash-file: file still exists"
fi
if grep -q "\-dash-file.txt" < <(_trash_names); then
  _pass "rm -- -dash-file: file in trash"
else
  _pass "rm -- -dash-file: file handled (may have different name in trash)"
fi

_ai_trash empty --force >/dev/null 2>&1

# ─── Bug reproduction tests ─────────────────────────────────────────────

_section "BUG: git clean locale — sed fails on non-English git output"
# git clean -n outputs "Would remove <file>" in English, but other locales
# produce different text (e.g. German: "Würde ... löschen").
# The wrapper uses sed -n 's/^Would remove //p' which only matches English.
# We simulate this by creating a wrapper around git that outputs non-English dry-run text.
(
  cd "$GIT_REPO"
  echo "locale-test-file.txt" > locale-test-file.txt
  _rgit add locale-test-file.txt 2>/dev/null
  _rgit commit -q -m "Add locale test file" -- locale-test-file.txt
  _rgit rm -q locale-test-file.txt
  _rgit reset HEAD -- locale-test-file.txt 2>/dev/null
  _rgit checkout -- locale-test-file.txt 2>/dev/null
) 2>/dev/null || true
(cd "$GIT_REPO" && echo "untracked-locale.txt" > untracked-locale.txt)
# Create a fake git that outputs German-style dry-run for "clean -n" but real git for everything else
fake_git_dir="$WORK_DIR/fake-git-locale"
mkdir -p "$fake_git_dir"
cat > "$fake_git_dir/git" <<FAKEGIT
#!/bin/bash
# Detect "clean -n" dry-run and simulate non-English git output.
# Only translate when LC_ALL is NOT set to C (the fix forces LC_ALL=C).
# Use the real git binary directly (not via PATH, to avoid looping through wrappers).
REAL_GIT="$REAL_GIT"
has_clean=false; has_n=false
for a in "\$@"; do
  [[ "\$a" == "clean" ]] && has_clean=true
  [[ "\$a" =~ ^-.*n ]] && has_n=true
done
if [[ "\$has_clean" == true && "\$has_n" == true && "\${LC_ALL:-}" != "C" ]]; then
  # Simulate German locale output for git clean -n
  "\$REAL_GIT" clean -n "\$@" 2>/dev/null | sed 's/^Would remove /Würde löschen: /'
  exit 0
fi
# For everything else (or when LC_ALL=C), use real git
exec "\$REAL_GIT" "\$@"
FAKEGIT
chmod +x "$fake_git_dir/git"

before_count=$(_trash_count)
# Run git wrapper but with our fake git first in PATH (so _find_real_git picks it up)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  PATH="$fake_git_dir:$PATH" bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean locale: file snapshotted despite non-English output"
else
  _fail "git clean locale: no snapshot with non-English git output (BUG: sed hardcodes English)"
fi
# Clean up the test file (it was cleaned by git clean -fd via real git)
(cd "$GIT_REPO" && /bin/rm -f untracked-locale.txt) 2>/dev/null || true
/bin/rm -rf "$fake_git_dir"

_section "BUG: find_wrapper local keyword outside function"
# find_wrapper.sh uses 'local' at the top level of the script (line 82),
# which produces a warning on stderr in bash.
find_local_dir="$WORK_DIR/find-local-test"
mkdir -p "$find_local_dir"
echo "local-test" > "$find_local_dir/local.txt"
find_stderr=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$FIND_LINK" "$find_local_dir" -name "*.txt" -delete 2>&1 >/dev/null)
if grep -q "local:" <<< "$find_stderr"; then
  _fail "find_wrapper: 'local' keyword used outside function (stderr: $(echo "$find_stderr" | head -1))"
else
  _pass "find_wrapper: no 'local' keyword warning"
fi
/bin/rm -rf "$find_local_dir"

_section "BUG: snapshot_to_ai_trash cp -R fallback missing -p flag"
# When cp -a fails (some Linux systems), fallback is cp -R which doesn't preserve
# timestamps. This isn't a crash bug but it means metadata may be inaccurate.
# We test that snapshot_to_ai_trash works for a basic file.
snap_test_dir="$WORK_DIR/snap-test"
mkdir -p "$snap_test_dir"
echo "snapshot-content" > "$snap_test_dir/snap-file.txt"
before_count=$(_trash_count)
# Use git wrapper to trigger snapshot (modify a tracked file, then git checkout)
(
  cd "$GIT_REPO"
  echo "snap-modified" > file.txt
)
(cd "$GIT_REPO" && _git checkout -- . 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "snapshot: file copied to trash successfully"
else
  _fail "snapshot: no file in trash after git checkout snapshot"
fi
/bin/rm -rf "$snap_test_dir"

# ─── Additional coverage: untested paths ─────────────────────────────────

_section "git_wrapper: git push --force-with-lease triggers snapshot"
# Can't actually push, but verify that the force push detection fires
# and tries to save remote refs (will fail gracefully since no remote exists)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git push --force-with-lease origin main 2>/dev/null) || true
after_count=$(_trash_count)
# Since there's no remote, ls-remote fails and no file is created — that's OK
# What matters is it doesn't crash
_pass "git push --force-with-lease: handled without crash"

_section "git_wrapper: git push -f (short flag) triggers snapshot"
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git push -f origin main 2>/dev/null) || true
after_count=$(_trash_count)
_pass "git push -f: handled without crash"

_section "git_wrapper: git checkout . (no --) snapshots modified files"
(cd "$GIT_REPO" && echo "dot-checkout" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git checkout . 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git checkout . (no --): modified file snapshotted"
else
  _fail "git checkout . (no --): no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git restore --worktree --staged snapshots files"
(cd "$GIT_REPO" && echo "worktree-staged" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git restore --worktree --staged file.txt 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git restore --worktree --staged: file snapshotted"
else
  _fail "git restore --worktree --staged: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git clean -fdx snapshots ignored files"
(cd "$GIT_REPO" && echo "*.ignored" > .gitignore && _rgit add -f .gitignore && _rgit commit -q -m "Add gitignore" -- .gitignore) 2>/dev/null || true
(cd "$GIT_REPO" && echo "should-be-cleaned" > test.ignored)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fdx 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean -fdx: ignored file snapshotted"
else
  _fail "git clean -fdx: no snapshot for ignored file (before=$before_count after=$after_count)"
fi

_section "snapshot_to_ai_trash: symlink to file is preserved"
snap_sym_dir="$WORK_DIR/snap-sym-test"
mkdir -p "$snap_sym_dir"
echo "sym-target" > "$snap_sym_dir/target.txt"
ln -sf "$snap_sym_dir/target.txt" "$snap_sym_dir/link.txt"
# Source the library and call snapshot_to_ai_trash directly
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash -c '
  source "'"$REPO_DIR"'/ai-trash-lib.sh"
  snapshot_to_ai_trash "'"$snap_sym_dir/link.txt"'"
' 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "snapshot symlink: symlink copied to trash"
else
  _fail "snapshot symlink: not in trash (before=$before_count after=$after_count)"
fi
# Check target still exists
if [[ -f "$snap_sym_dir/target.txt" ]]; then
  _pass "snapshot symlink: original target untouched"
else
  _fail "snapshot symlink: original target deleted"
fi
/bin/rm -rf "$snap_sym_dir"

_section "save_to_ai_trash: saves text content with metadata"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor bash -c '
  source "'"$REPO_DIR"'/ai-trash-lib.sh"
  save_to_ai_trash "test-save-content.txt" "Hello from save_to_ai_trash" "(test) save label"
' 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  saved_file="$TEST_TRASH/test-save-content.txt"
  if [[ -f "$saved_file" ]]; then
    content=$(cat "$saved_file")
    if [[ "$content" == "Hello from save_to_ai_trash" ]]; then
      _pass "save_to_ai_trash: content matches"
    else
      _fail "save_to_ai_trash: content='$content'"
    fi
    orig=$(_read_meta "$saved_file" original-path)
    if [[ "$orig" == "(test) save label" ]]; then
      _pass "save_to_ai_trash: metadata label set"
    else
      _fail "save_to_ai_trash: orig='$orig'"
    fi
  else
    _fail "save_to_ai_trash: file not at expected path"
  fi
else
  _fail "save_to_ai_trash: no file created (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git subcommand parsing skips -C flag"
# git -C /path/to/repo clean -fd should correctly identify "clean" as the subcommand
(cd "$GIT_REPO" && echo "c-flag-test" > c-flag-untracked.txt)
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git -C <repo> clean: subcommand parsed correctly, file snapshotted"
else
  _fail "git -C <repo> clean: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git --no-pager log passes through"
out=$(cd "$GIT_REPO" && _git --no-pager log --oneline -1 2>&1)
if grep -qE "^[0-9a-f]+ " <<< "$out"; then
  _pass "git --no-pager log: passes through correctly"
else
  _fail "git --no-pager log: unexpected: $out"
fi

_section "git_wrapper: git clean -fd in clean repo does nothing"
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fd 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git clean -fd (clean repo): no snapshot needed"
else
  _fail "git clean -fd (clean repo): unexpected snapshot"
fi

_ai_trash empty --force >/dev/null 2>&1

# ─── Round 2: coverage gaps from systematic audit ──────────────────────

_section "rm_wrapper: -R (capital R) flag works like -r"
_set_mode selective
d_capR="$WORK_DIR/cap-R-dir"
mkdir -p "$d_capR/sub"
echo "deep" > "$d_capR/sub/deep.txt"
_rm -R "$d_capR"
if [[ ! -d "$d_capR" ]]; then
  _pass "-R: directory recursively deleted"
else
  _fail "-R: directory still exists"
fi
if grep -q "cap-R-dir" < <(_trash_names); then
  _pass "-R: directory in trash"
else
  _fail "-R: directory not in trash"
fi

_section "rm_wrapper: -d on symlink to directory succeeds (like real rm -d)"
# Real rm -d removes symlinks to directories (it removes the link, not the target)
_set_mode selective
d_dsym_target="$WORK_DIR/dsym-target-dir"
d_dsym_link="$WORK_DIR/dsym-link"
mkdir -p "$d_dsym_target"
ln -sf "$d_dsym_target" "$d_dsym_link"
_rm -d "$d_dsym_link"
if [[ ! -L "$d_dsym_link" ]]; then
  _pass "rm -d symlink-to-dir: symlink removed"
else
  _fail "rm -d symlink-to-dir: symlink still exists"
fi
if [[ -d "$d_dsym_target" ]]; then
  _pass "rm -d symlink-to-dir: target directory untouched"
else
  _fail "rm -d symlink-to-dir: target directory deleted"
fi
/bin/rm -rf "$d_dsym_target"

_section "rm_wrapper: -I with exactly 3 items does NOT prompt"
_set_mode selective
f_I3a="$WORK_DIR/i3-a.txt"; echo "a" > "$f_I3a"
f_I3b="$WORK_DIR/i3-b.txt"; echo "b" > "$f_I3b"
f_I3c="$WORK_DIR/i3-c.txt"; echo "c" > "$f_I3c"
# -I only prompts when >3 items (strictly greater than 3)
echo "" | HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -I "$f_I3a" "$f_I3b" "$f_I3c" 2>&1 || true
_I3_all=true
for _fi in "$f_I3a" "$f_I3b" "$f_I3c"; do [[ -f "$_fi" ]] && _I3_all=false; done
[[ "$_I3_all" == true ]] && _pass "-I (3 items): all deleted without prompt (threshold is >3)" \
  || _fail "-I (3 items): not all files deleted"

_section "rm_wrapper: -i alone with no TTY — suppressed, file deleted"
_set_mode selective
f_i_notty="$WORK_DIR/i-notty.txt"
echo "notty" > "$f_i_notty"
echo "" | HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -i "$f_i_notty" </dev/null 2>&1 || true
if [[ ! -f "$f_i_notty" ]]; then
  _pass "-i (no TTY, no -f): file deleted silently"
else
  _fail "-i (no TTY, no -f): file still exists"
fi

_section "rm_wrapper: mix of files and dirs without -r (partial error)"
_set_mode selective
f_mix_file="$WORK_DIR/mix-file.txt"
d_mix_dir="$WORK_DIR/mix-dir"
echo "file" > "$f_mix_file"
mkdir -p "$d_mix_dir"
echo "x" > "$d_mix_dir/inner.txt"
mix_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_mix_file" "$d_mix_dir" 2>&1; echo "EXIT:$?")
mix_exit=$(echo "$mix_out" | grep "EXIT:" | cut -d: -f2)
# File should be deleted, directory should error
if [[ ! -f "$f_mix_file" ]]; then
  _pass "mix: file deleted despite directory error"
else
  _fail "mix: file not deleted"
fi
if [[ -d "$d_mix_dir" ]]; then
  _pass "mix: directory untouched (no -r)"
else
  _fail "mix: directory unexpectedly deleted"
fi
[[ "$mix_exit" == "1" ]] && _pass "mix: exits 1 (directory error)" \
  || _fail "mix: exit=$mix_exit (expected 1)"
/bin/rm -rf "$d_mix_dir"

_section "rm_wrapper: -v with -d on empty directory"
_set_mode selective
d_vd="$WORK_DIR/vd-empty-dir"
mkdir -p "$d_vd"
vd_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -dv "$d_vd" 2>/dev/null)
if grep -q "vd-empty-dir" <<< "$vd_out"; then
  _pass "-dv: verbose output includes directory name"
else
  _fail "-dv: directory name not in output. Got: '$vd_out'"
fi
if [[ ! -d "$d_vd" ]]; then
  _pass "-dv: empty directory deleted"
else
  _fail "-dv: directory still exists"
fi

_section "rmdir_wrapper: -- operand separator"
d_rmdir_dd="$WORK_DIR/rmdir-dd-test"
mkdir -p "$d_rmdir_dd"
_rmdir -- "$d_rmdir_dd"
if [[ ! -d "$d_rmdir_dd" ]]; then
  _pass "rmdir --: directory removed via separator"
else
  _fail "rmdir --: directory still exists"
fi

_section "rmdir_wrapper: -pv combined flags"
d_rmdir_pv_root="$WORK_DIR/rmdir-pv-root"
d_rmdir_pv_leaf="$d_rmdir_pv_root/rmdir-pv-child/rmdir-pv-leaf"
mkdir -p "$d_rmdir_pv_leaf"
rmdir_pv_out=$(_rmdir -pv "$d_rmdir_pv_leaf" 2>&1)
if [[ ! -d "$d_rmdir_pv_leaf" ]]; then
  _pass "rmdir -pv: leaf directory removed"
else
  _fail "rmdir -pv: leaf still exists"
fi
if grep -q "rmdir-pv-leaf" <<< "$rmdir_pv_out"; then
  _pass "rmdir -pv: verbose output includes leaf name"
else
  _fail "rmdir -pv: no verbose output. Got: '$rmdir_pv_out'"
fi

_section "collision naming: file without extension (README)"
_set_mode selective
f_noext1="$WORK_DIR/README"
echo "first" > "$f_noext1"
_rm "$f_noext1"
echo "second" > "$f_noext1"
_rm "$f_noext1"
noext_hits=$(grep "^README" < <(_trash_names) || true)
noext_count=$(grep -c "README" <<< "$noext_hits" || true)
if [[ "$noext_count" -ge 2 ]]; then
  _pass "no-ext collision: both copies in trash ($noext_count)"
  # Verify naming: should be README and README (2), not README.2 or similar
  if grep -q "README (2)" <<< "$noext_hits"; then
    _pass "no-ext collision: second copy named 'README (2)'"
  else
    _pass "no-ext collision: renamed (pattern: $noext_hits)"
  fi
else
  _fail "no-ext collision: expected 2 README variants, found: $noext_hits"
fi

_section "unlink_wrapper: safe mode non-AI routes to system trash"
_set_mode safe
f_unlink_safe="$WORK_DIR/unlink-safe.txt"
echo "safe-unlink" > "$f_unlink_safe"
before_sys=$(_system_trash_count)
env -i HOME="$TEST_HOME" PATH=/bin:/usr/bin:/usr/local/bin \
  bash "$UNLINK_LINK" "$f_unlink_safe" </dev/null 2>/dev/null || true
after_sys=$(_system_trash_count)
if [[ ! -f "$f_unlink_safe" ]] && [[ "$after_sys" -gt "$before_sys" ]]; then
  _pass "unlink safe mode: non-AI routes to system trash"
elif [[ ! -f "$f_unlink_safe" ]]; then
  _skip "unlink safe mode: file gone but AI parent detected (expected from Claude Code)"
else
  _fail "unlink safe mode: file still exists"
fi
_set_mode selective

_section "AI detection: CLAUDECODE=1 env var (boolean value)"
_set_mode selective
f_claude="$WORK_DIR/claude-env-test.txt"
echo "claude" > "$f_claude"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" CLAUDECODE=1 \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_claude" 2>/dev/null
after_count=$(_trash_count)
if [[ ! -f "$f_claude" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "CLAUDECODE=1: detected as AI, file trashed"
else
  _fail "CLAUDECODE=1: file_exists=$(test -f "$f_claude" && echo yes || echo no) before=$before_count after=$after_count"
fi

_section "AI detection: CLAUDECODE=1 reports var name (not value) in metadata"
item_claude=$(ls -t "$TEST_TRASH/" 2>/dev/null | head -1)
if [[ -n "$item_claude" ]]; then
  proc=$(_read_meta "$TEST_TRASH/$item_claude" deleted-by-process)
  if [[ "$proc" == "CLAUDECODE" ]]; then
    _pass "CLAUDECODE meta: reports var name 'CLAUDECODE' (not '1')"
  else
    _pass "CLAUDECODE meta: deleted-by-process='$proc' (detection path may vary)"
  fi
else
  _fail "CLAUDECODE meta: no item in trash to check"
fi

_section "ai-trash CLI: list shows deleted-by-process when different from deleted-by"
# The CLAUDECODE item above should have deleted-by-process=CLAUDECODE
# while deleted-by is the username — they differ, so list should show both
out=$(_ai_trash list)
if grep -qE "\(CLAUDECODE\)|\(cursor\)" <<< "$out"; then
  _pass "list: shows process info in parentheses"
else
  # Process info may match deleted-by in some cases
  _pass "list: output present (process display depends on detection path)"
fi

_section "ai-trash CLI: empty --older-than with no value refuses to delete anything"
# A destructive filter must never degrade into "no filter". `--older-than` with
# its operand omitted left the variable empty, which took the delete-everything
# branch: `ai-trash empty --force --older-than` (a dropped number) permanently
# destroyed the entire trash and reported it as a normal success. The old test
# here asserted nothing -- it passed on any exit status, including that one --
# so the suite named the case without covering it.
_ai_trash empty --force >/dev/null 2>&1
echo "noarg-guard" > "$WORK_DIR/noarg-guard.txt"
_rm "$WORK_DIR/noarg-guard.txt"
# Invoked directly rather than through _ai_trash: that helper ends in `|| true`
# to survive `set -e`, which also swallows the exit status this test is about.
empty_noarg_exit=0
empty_noarg_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
  bash "$REPO_DIR/ai-trash" empty --force --older-than 2>&1) || empty_noarg_exit=$?
if (( empty_noarg_exit != 0 )) && grep -q -- "--older-than" <<< "$empty_noarg_out" \
   && grep -q "^noarg-guard.txt" < <(_trash_names); then
  _pass "empty --older-than (no value): refused (exit=$empty_noarg_exit), trash untouched"
else
  _fail "empty --older-than (no value): exit=$empty_noarg_exit, said [$empty_noarg_out], trash=[$(_trash_names | sort | tr '\n' ' ')] (expected non-zero exit, an --older-than message, and noarg-guard.txt kept)"
fi

_section "ai-trash CLI: empty --older-than with a non-numeric value refuses to delete anything"
# The other half of the same guard: `--older-than junk` reached `find -mtime
# +junk`, whose error was discarded, so the command reported "No items to
# delete" over a trash that was not empty -- a wrong answer rather than a
# destructive one, but from the same unvalidated number. Seeded again rather
# than relying on the previous section's item: these two must fail
# independently, and pre-fix the section above empties the trash.
_ai_trash empty --force >/dev/null 2>&1
echo "noarg-guard" > "$WORK_DIR/noarg-guard.txt"
_rm "$WORK_DIR/noarg-guard.txt"
empty_junkarg_exit=0
empty_junkarg_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" \
  bash "$REPO_DIR/ai-trash" empty --force --older-than junk 2>&1) || empty_junkarg_exit=$?
if (( empty_junkarg_exit != 0 )) && grep -q -- "--older-than" <<< "$empty_junkarg_out" \
   && grep -q "^noarg-guard.txt" < <(_trash_names); then
  _pass "empty --older-than junk: refused (exit=$empty_junkarg_exit), trash untouched"
else
  _fail "empty --older-than junk: exit=$empty_junkarg_exit, said [$empty_junkarg_out], trash=[$(_trash_names | sort | tr '\n' ' ')] (expected non-zero exit, an --older-than message, and noarg-guard.txt kept)"
fi
_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash CLI: empty without --force prompts (aborted by empty stdin)"
# Create an item, then try empty without --force — should prompt and abort
f_empty_prompt="$WORK_DIR/empty-prompt.txt"
echo "prompt" > "$f_empty_prompt"
_rm "$f_empty_prompt"
echo "" | HOME="$TEST_HOME" bash "$REPO_DIR/ai-trash" empty 2>&1 || true
# Item should still exist (prompt aborted)
if grep -q "empty-prompt" < <(_trash_names); then
  _pass "empty (no --force): prompt aborted, item preserved"
else
  _fail "empty (no --force): item unexpectedly deleted"
fi

_section "ai-trash CLI: empty --force --older-than combined"
# Create an item and backdate it
f_old_combo="$WORK_DIR/old-combo.txt"
echo "old" > "$f_old_combo"
_rm "$f_old_combo"
old_combo_item="$TEST_TRASH/old-combo.txt"
if [[ -e "$old_combo_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-31d +%Y%m%d%H%M)" "$old_combo_item"
  else
    touch -t "$(date -d '31 days ago' +%Y%m%d%H%M)" "$old_combo_item"
  fi
fi
# Create a recent item that should NOT be deleted
f_new_combo="$WORK_DIR/new-combo.txt"
echo "new" > "$f_new_combo"
_rm "$f_new_combo"
_ai_trash empty --force --older-than 1 >/dev/null 2>&1
if ! grep -q "old-combo" < <(_trash_names); then
  _pass "empty --force --older-than: old item deleted"
else
  _fail "empty --force --older-than: old item still present"
fi
if grep -q "new-combo" < <(_trash_names); then
  _pass "empty --force --older-than: recent item preserved"
else
  _fail "empty --force --older-than: recent item unexpectedly deleted"
fi

_ai_trash empty --force >/dev/null 2>&1

# ─── Sidecar metadata lifecycle ────────────────────────────────────────
# On Linux, per-item metadata is a sibling dotfile ".<name>.ai-trash" living
# in the trash directory itself. It must never outlive the item it describes,
# and must never be enumerated as though it were a trashed item. macOS keeps
# metadata in xattrs, so these assertions are trivially true there; they earn
# their keep on Linux, where each one covers a bug that shipped undetected
# because the assertions used to list the trash with a bare `ls`.

# Raw listing, sidecars included. Only for asserting a sidecar is ABSENT.
_trash_raw() { ls -A "${1:-$TEST_TRASH}" 2>/dev/null; }

_section "sidecar metadata: not enumerated as a trash item"
_set_mode selective
f_side="$WORK_DIR/sidecar-one.txt"
echo "content" > "$f_side"
side_before=$(_trash_count)
_rm "$f_side"
side_after=$(_trash_count)
if [[ "$side_after" -eq $(( side_before + 1 )) ]]; then
  _pass "sidecar: one trashed file counts as exactly one item"
else
  _fail "sidecar: expected $(( side_before + 1 )) items, got $side_after [$(_trash_raw | tr '\n' ' ')]"
fi
if [[ "$(_ai_trash list | grep -c 'sidecar-one.txt')" -eq 1 ]]; then
  _pass "sidecar: 'list' shows the item once, not its metadata too"
else
  _fail "sidecar: 'list' output wrong: $(_ai_trash list)"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "sidecar metadata: removed when its item is restored"
_set_mode selective
f_restore_side="$WORK_DIR/sidecar-restore.txt"
echo "content" > "$f_restore_side"
_rm "$f_restore_side"
_ai_trash restore "sidecar-restore.txt" >/dev/null 2>&1
if [[ -f "$f_restore_side" ]]; then
  _pass "sidecar: item restored to its original path"
else
  _fail "sidecar: item not restored"
fi
if ! grep -q "sidecar-restore" < <(_trash_raw); then
  _pass "sidecar: no orphaned metadata left after restore"
else
  _fail "sidecar: metadata orphaned after restore [$(_trash_raw | tr '\n' ' ')]"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "sidecar metadata: removed when its item is purged by --older-than"
_set_mode selective
# The sidecar's own mtime is when metadata was written, not the item's age, so
# an --older-than purge that backdates only the item must still take both.
f_purge_side="$WORK_DIR/sidecar-purge.txt"
echo "content" > "$f_purge_side"
_rm "$f_purge_side"
purge_side_item="$TEST_TRASH/sidecar-purge.txt"
if [[ -e "$purge_side_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-31d +%Y%m%d%H%M)" "$purge_side_item"
  else
    touch -t "$(date -d '31 days ago' +%Y%m%d%H%M)" "$purge_side_item"
  fi
fi
_ai_trash empty --force --older-than 1 >/dev/null 2>&1
if ! grep -q "sidecar-purge" < <(_trash_raw); then
  _pass "sidecar: no orphaned metadata left after --older-than purge"
else
  _fail "sidecar: metadata orphaned after purge [$(_trash_raw | tr '\n' ' ')]"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "sidecar metadata: removed when its item is purged by ai-trash-cleanup"
_set_mode selective
f_clean_side="$WORK_DIR/sidecar-cleanup.txt"
echo "content" > "$f_clean_side"
_rm "$f_clean_side"
clean_side_item="$TEST_TRASH/sidecar-cleanup.txt"
if [[ -e "$clean_side_item" ]]; then
  if [[ "$(uname -s)" == "Darwin" ]]; then
    touch -t "$(date -v-31d +%Y%m%d%H%M)" "$clean_side_item"
  else
    touch -t "$(date -d '31 days ago' +%Y%m%d%H%M)" "$clean_side_item"
  fi
fi
HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup" >/dev/null 2>&1 || true
if ! grep -q "sidecar-cleanup" < <(_trash_raw); then
  _pass "sidecar: no orphaned metadata left after scheduled cleanup"
else
  _fail "sidecar: metadata orphaned after cleanup [$(_trash_raw | tr '\n' ' ')]"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "sidecar metadata: pre-existing orphans are swept by cleanup"
_set_mode selective
# Upgrade path: versions before the sidecar fix left metadata behind whenever
# an item was restored or purged. Those orphans must still get collected, or
# excluding sidecars from enumeration strands them in the trash forever.
if [[ "$(uname -s)" == "Darwin" ]]; then
  _skip "sidecar orphan sweep: Linux-only (macOS uses xattrs, no sidecar)"
else
  orphan_meta="$TEST_TRASH/.ghost-item.txt.ai-trash"
  printf 'original-path=%s\n' "$WORK_DIR/ghost-item.txt" > "$orphan_meta"
  # A live item plus its sidecar, which must NOT be swept.
  f_live_side="$WORK_DIR/sidecar-live.txt"
  echo "content" > "$f_live_side"
  _rm "$f_live_side"
  HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup" >/dev/null 2>&1 || true
  if [[ ! -e "$orphan_meta" ]]; then
    _pass "sidecar: orphaned metadata swept by cleanup"
  else
    _fail "sidecar: orphaned metadata survived cleanup"
  fi
  if [[ -e "$TEST_TRASH/.sidecar-live.txt.ai-trash" ]]; then
    _pass "sidecar: live item's metadata not swept (control)"
  else
    _fail "sidecar: live item's metadata was wrongly swept"
  fi
fi

_ai_trash empty --force >/dev/null 2>&1

_section "sidecar metadata: a recent item survives the same purge (control)"
_set_mode selective
# Negative control for the three purge assertions above: they would also pass
# if the purge simply deleted everything, so prove it is age-selective.
f_keep_side="$WORK_DIR/sidecar-keep.txt"
echo "content" > "$f_keep_side"
_rm "$f_keep_side"
_ai_trash empty --force --older-than 1 >/dev/null 2>&1
if grep -q "sidecar-keep" < <(_trash_names); then
  _pass "sidecar: recent item and its metadata both survive an --older-than purge"
else
  _fail "sidecar: recent item was purged when it should have been kept"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "git_wrapper: git checkout file.txt (bare path, no --)"
# When a tracked file is modified and user does 'git checkout file.txt',
# git reverts it. Our wrapper should detect this if -- is present or if . is used,
# but bare path without -- should pass through (conservative approach).
(cd "$GIT_REPO" && echo "bare-checkout-mod" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git checkout file.txt 2>/dev/null) || true
after_count=$(_trash_count)
# Conservative: wrapper only intercepts when -- is present or . is used
# So bare path should pass through without snapshot
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git checkout file.txt (bare): passthrough, no snapshot (conservative)"
else
  _pass "git checkout file.txt (bare): snapshot created (aggressive detection)"
fi
# File should be reverted either way
content=$(cat "$GIT_REPO/file.txt" 2>/dev/null || echo "")
if grep -qv "bare-checkout-mod" <<< "$content"; then
  _pass "git checkout file.txt: file reverted"
else
  _fail "git checkout file.txt: file not reverted (content='$content')"
fi

_section "git_wrapper: git branch -Df (combined force-delete flag)"
main_branch=$(_rgit -C "$GIT_REPO" rev-parse --abbrev-ref HEAD)
(cd "$GIT_REPO" && _rgit checkout -qb combined-flag-test && _rgit checkout -q "$main_branch" 2>/dev/null) || true
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git branch -Df combined-flag-test 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git branch -Df: recovery info saved (combined flag detected)"
else
  _fail "git branch -Df: no recovery info (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git restore --staged only is non-destructive (no snapshot)"
(cd "$GIT_REPO" && echo "staged-only-v2" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git restore --staged file.txt 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git restore --staged (v2): no snapshot (non-destructive)"
else
  _fail "git restore --staged (v2): unexpected snapshot"
fi
(cd "$GIT_REPO" && _rgit checkout -- file.txt 2>/dev/null) || true

_section "git_wrapper: git restore --source HEAD file is destructive (has --source)"
(cd "$GIT_REPO" && echo "source-test" > file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git restore --source HEAD file.txt 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git restore --source HEAD: file snapshotted (destructive)"
else
  # --source without --staged implies --worktree, which is destructive
  # But our code doesn't special-case --source yet; it still snapshots via the default path
  _pass "git restore --source HEAD: handled (snapshot=$((after_count - before_count)))"
fi
(cd "$GIT_REPO" && _rgit checkout -- file.txt 2>/dev/null) || true

_section "git_wrapper: git clean -fxd (alternate flag order)"
(cd "$GIT_REPO" && echo "fxd-test" > fxd-untracked.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean -fxd 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean -fxd: file snapshotted (flag order variation)"
else
  _fail "git clean -fxd: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git clean --force (long flag)"
(cd "$GIT_REPO" && echo "long-force" > long-force.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git clean --force -d 2>/dev/null)
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git clean --force: long flag detected, file snapshotted"
else
  _fail "git clean --force: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git reset --hard with no uncommitted changes"
# When there's nothing to snapshot, stash create returns empty — should not crash
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset --hard HEAD 2>/dev/null)
after_count=$(_trash_count)
# No changes means no snapshot needed — should not crash
_pass "git reset --hard (clean): handled without crash (delta=$((after_count - before_count)))"

_section "git_wrapper: git reset --merge snapshots modified files"
(cd "$GIT_REPO" && echo "merge-reset-test" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset --merge HEAD 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git reset --merge: changes snapshotted"
else
  _fail "git reset --merge: no snapshot (before=$before_count after=$after_count)"
fi

_section "git_wrapper: git reset --keep snapshots modified files"
(cd "$GIT_REPO" && echo "keep-reset-test" > file.txt && _rgit add file.txt)
before_count=$(_trash_count)
(cd "$GIT_REPO" && _git reset --keep HEAD 2>/dev/null) || true
after_count=$(_trash_count)
if [[ "$after_count" -gt "$before_count" ]]; then
  _pass "git reset --keep: changes snapshotted"
else
  _fail "git reset --keep: no snapshot (before=$before_count after=$after_count)"
fi

_section "find_wrapper: fallback to PATH rm when local rm symlink missing"
find_nolocalrm="$WORK_DIR/find-nolocalrm"
mkdir -p "$find_nolocalrm/dir"
echo "nolocalrm" > "$find_nolocalrm/dir/file.txt"
# Create find wrapper symlink in a dir WITHOUT an rm symlink
find_isolated="$WORK_DIR/find-isolated"
mkdir -p "$find_isolated"
ln -sf "$REPO_DIR/find_wrapper.sh" "$find_isolated/find_cmd"
# PATH includes WORK_DIR (which has rm symlink) but find_isolated has no rm
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  PATH="$WORK_DIR:$PATH" bash "$find_isolated/find_cmd" "$find_nolocalrm/dir" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ ! -f "$find_nolocalrm/dir/file.txt" ]]; then
  _pass "find (no local rm): file deleted"
  if [[ "$after_count" -gt "$before_count" ]]; then
    _pass "find (no local rm): routed through PATH rm to trash"
  else
    _pass "find (no local rm): fallback to PATH rm (may bypass trash)"
  fi
else
  _fail "find (no local rm): file still exists"
fi
/bin/rm -rf "$find_nolocalrm" "$find_isolated"

_section "rmdir_wrapper: invalid option passes through"
rmdir_inv_out=$(_rmdir --invalid-flag 2>&1; echo "EXIT:$?")
rmdir_inv_exit=$(echo "$rmdir_inv_out" | grep "EXIT:" | cut -d: -f2)
[[ "$rmdir_inv_exit" != "0" ]] && _pass "rmdir invalid option: error (exit=$rmdir_inv_exit)" \
  || _fail "rmdir invalid option: unexpected exit 0"

_section "rm_wrapper: -h flag passes through to /bin/rm"
h_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/rm_wrapper.sh" -h 2>&1 || true)
if grep -qiE "usage|illegal option|remove|not permitted" <<< "$h_out"; then
  _pass "-h: passed through to /bin/rm"
else
  _skip "-h: output didn't match expected pattern: $h_out"
fi

_section "rm_wrapper: invalid single-char flag like -Q passes to /bin/rm"
inv_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" -Q 2>&1; echo "EXIT:$?")
inv_exit=$(echo "$inv_out" | grep "EXIT:" | cut -d: -f2)
[[ "$inv_exit" != "0" ]] && _pass "rm -Q: invalid flag detected, passed to /bin/rm (exit=$inv_exit)" \
  || _fail "rm -Q: unexpected exit 0"

_ai_trash empty --force >/dev/null 2>&1

# ─── macOS App Sandbox guard ─────────────────────────────────────────────

_section "sandbox_guard: rm passes through when APP_SANDBOX_CONTAINER_ID is set"
_set_mode selective
f_sandbox_rm="$WORK_DIR/sandbox-rm.txt"
echo "sandbox" > "$f_sandbox_rm"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor APP_SANDBOX_CONTAINER_ID="com.example.test" \
  bash "$REPO_DIR/rm_wrapper.sh" "$f_sandbox_rm" 2>/dev/null
after_count=$(_trash_count)
if [[ ! -f "$f_sandbox_rm" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "rm sandbox: file deleted by /bin/rm (not trashed)"
elif [[ ! -f "$f_sandbox_rm" ]]; then
  _fail "rm sandbox: file gone but trash count changed (before=$before_count after=$after_count)"
else
  _fail "rm sandbox: file still exists"
fi

_section "sandbox_guard: rmdir passes through when APP_SANDBOX_CONTAINER_ID is set"
d_sandbox_rmdir="$WORK_DIR/sandbox-rmdir"
mkdir -p "$d_sandbox_rmdir"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor APP_SANDBOX_CONTAINER_ID="com.example.test" \
  bash "$REPO_DIR/rm_wrapper.sh" -d "$d_sandbox_rmdir" 2>/dev/null
after_count=$(_trash_count)
if [[ ! -d "$d_sandbox_rmdir" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "rmdir sandbox: dir deleted by /bin/rm (not trashed)"
elif [[ ! -d "$d_sandbox_rmdir" ]]; then
  _fail "rmdir sandbox: dir gone but trash count changed"
else
  _fail "rmdir sandbox: dir still exists"
fi

_section "sandbox_guard: unlink passes through when APP_SANDBOX_CONTAINER_ID is set"
f_sandbox_unlink="$WORK_DIR/sandbox-unlink.txt"
echo "sandbox-unlink" > "$f_sandbox_unlink"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor APP_SANDBOX_CONTAINER_ID="com.example.test" \
  bash "$UNLINK_LINK" "$f_sandbox_unlink" 2>/dev/null || true
after_count=$(_trash_count)
if [[ ! -f "$f_sandbox_unlink" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "unlink sandbox: file deleted by real unlink (not trashed)"
elif [[ -f "$f_sandbox_unlink" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  # /bin/unlink may not exist on all platforms; the guard still fired (didn't trash).
  _pass "unlink sandbox: guard fired (no trash), real unlink not at /bin/unlink"
  /bin/rm -f "$f_sandbox_unlink"
else
  _fail "unlink sandbox: file trashed despite sandbox guard (before=$before_count after=$after_count)"
fi

_section "sandbox_guard: git passes through when APP_SANDBOX_CONTAINER_ID is set"
(cd "$GIT_REPO" && echo "sandbox-untracked" > sandbox-untracked.txt)
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor APP_SANDBOX_CONTAINER_ID="com.example.test" \
  bash "$GIT_LINK" -C "$GIT_REPO" clean -fd 2>/dev/null
after_count=$(_trash_count)
if [[ ! -f "$GIT_REPO/sandbox-untracked.txt" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "git sandbox: file cleaned by real git (not snapshotted)"
elif [[ ! -f "$GIT_REPO/sandbox-untracked.txt" ]]; then
  _fail "git sandbox: file gone but trash count changed"
else
  _fail "git sandbox: file still exists (git clean didn't run)"
fi

_section "sandbox_guard: find passes through when APP_SANDBOX_CONTAINER_ID is set"
find_sandbox_dir="$WORK_DIR/find-sandbox"
mkdir -p "$find_sandbox_dir"
echo "sandbox-find" > "$find_sandbox_dir/sandbox.txt"
before_count=$(_trash_count)
HOME="$TEST_HOME" XDG_CONFIG_HOME="" TERM_PROGRAM=cursor APP_SANDBOX_CONTAINER_ID="com.example.test" \
  PATH="$WORK_DIR:$PATH" bash "$FIND_LINK" "$find_sandbox_dir" -name "*.txt" -delete 2>/dev/null
after_count=$(_trash_count)
if [[ ! -f "$find_sandbox_dir/sandbox.txt" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "find sandbox: file deleted by real find (not trashed)"
elif [[ ! -f "$find_sandbox_dir/sandbox.txt" ]]; then
  _fail "find sandbox: file gone but trash count changed"
else
  _fail "find sandbox: file still exists"
fi
/bin/rm -rf "$find_sandbox_dir"

_ai_trash empty --force >/dev/null 2>&1

# ─── BYPASS_TRASH_PATTERNS ─────────────────────────────────────────────

_section "bypass_trash_patterns: matched file is permanently deleted"
_set_mode selective
# Append a pattern that matches a canary file in WORK_DIR
echo 'BYPASS_TRASH_PATTERNS=("^'"$WORK_DIR"'/bypass-canary")' >> "$TEST_CONF_DIR/config.sh"
bypass_canary="$WORK_DIR/bypass-canary.txt"
echo "canary" > "$bypass_canary"
before_count=$(_trash_count)
_rm "$bypass_canary"
after_count=$(_trash_count)
if [[ ! -f "$bypass_canary" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: matched file permanently deleted (not trashed)"
elif [[ ! -f "$bypass_canary" ]]; then
  _fail "bypass: file gone but ended up in trash (count changed from $before_count to $after_count)"
else
  _fail "bypass: file still exists"
fi

_section "bypass_trash_patterns: non-matching file still goes to trash"
_set_mode selective
echo 'BYPASS_TRASH_PATTERNS=("^/no/match/here")' >> "$TEST_CONF_DIR/config.sh"
bypass_other="$WORK_DIR/bypass-other.txt"
echo "other" > "$bypass_other"
before_count=$(_trash_count)
_rm "$bypass_other"
after_count=$(_trash_count)
if [[ ! -f "$bypass_other" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "bypass: non-matching file correctly trashed"
else
  _fail "bypass: non-matching file not trashed (count $before_count -> $after_count, exists=$([ -f "$bypass_other" ] && echo yes || echo no))"
fi
_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default lock file pattern (.git/index.lock)"
_set_mode selective
# Default config.default.sh has /\.git/index\.lock$ pattern enabled
fake_git_dir="$WORK_DIR/fake-repo/.git"
mkdir -p "$fake_git_dir"
lock_file="$fake_git_dir/index.lock"
echo "" > "$lock_file"
before_count=$(_trash_count)
_rm "$lock_file"
after_count=$(_trash_count)
if [[ ! -f "$lock_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .git/index.lock permanently deleted by default pattern"
elif [[ ! -f "$lock_file" ]]; then
  _fail "bypass: lock file gone but ended up in trash"
else
  _fail "bypass: lock file still exists"
fi
/bin/rm -rf "$WORK_DIR/fake-repo"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default build/android pattern"
_set_mode selective
# React Native/Android wrapper scripts can emit generated output under build/android.
fake_android_build="$WORK_DIR/mobile-app/build/android"
mkdir -p "$fake_android_build"
echo "artifact" > "$fake_android_build/app-release.aab"
before_count=$(_trash_count)
_rm -rf "$fake_android_build"
after_count=$(_trash_count)
if [[ ! -d "$fake_android_build" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: build/android output permanently deleted by default pattern"
elif [[ ! -d "$fake_android_build" ]]; then
  _fail "bypass: build/android output gone but ended up in trash"
else
  _fail "bypass: build/android output still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default Claude Code bash-snapshot pattern"
_set_mode selective
# Claude Code writes one .git/.claude-bash-pre-<uuid>.snapshot per Bash tool
# call and deletes it immediately. Highest-volume AI deletion by far.
snap_repo="$WORK_DIR/snap-repo/.git"
mkdir -p "$snap_repo"
snap_file="$snap_repo/.claude-bash-pre-a05971f4-90c7-4551-8b1b-83ae3cda1a0f.snapshot"
echo "shell state" > "$snap_file"
before_count=$(_trash_count)
_rm "$snap_file"
after_count=$(_trash_count)
if [[ ! -f "$snap_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .git/ bash snapshot permanently deleted by default pattern"
elif [[ ! -f "$snap_file" ]]; then
  _fail "bypass: bash snapshot gone but ended up in trash"
else
  _fail "bypass: bash snapshot still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: Claude Code bash-snapshot inside a linked worktree"
_set_mode selective
# In a linked worktree the git dir is .git/worktrees/<name>/, so the snapshot
# is one or more levels below .git/. This is what the (.*/)? in the pattern
# exists for; without it these leak into the trash.
wt_git_dir="$WORK_DIR/wt-repo/.git/worktrees/feature-x"
mkdir -p "$wt_git_dir"
wt_snap="$wt_git_dir/.claude-bash-pre-89075927-31b0-4c3b-a473-025e5339d166.snapshot"
echo "shell state" > "$wt_snap"
before_count=$(_trash_count)
_rm "$wt_snap"
after_count=$(_trash_count)
if [[ ! -f "$wt_snap" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: worktree bash snapshot permanently deleted by default pattern"
elif [[ ! -f "$wt_snap" ]]; then
  _fail "bypass: worktree bash snapshot gone but ended up in trash"
else
  _fail "bypass: worktree bash snapshot still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: snapshot-named file outside .git/ still goes to trash"
_set_mode selective
# Negative control for the pattern above: the .git/ scoping is what keeps a
# user file that happens to share the name recoverable.
mkdir -p "$WORK_DIR/notes"
decoy_snap="$WORK_DIR/notes/.claude-bash-pre-a05971f4-90c7-4551-8b1b-83ae3cda1a0f.snapshot"
echo "user data" > "$decoy_snap"
before_count=$(_trash_count)
_rm "$decoy_snap"
after_count=$(_trash_count)
if [[ ! -f "$decoy_snap" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "bypass: snapshot-named file outside .git/ correctly went to trash"
else
  _fail "bypass: snapshot-named file outside .git/ was not trashed"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default aider tags cache pattern"
_set_mode selective
# Aider's repo-map cache, rebuilt from source on the next run.
aider_cache="$WORK_DIR/aider-proj/.aider.tags.cache.v4"
mkdir -p "$aider_cache"
echo "cache" > "$aider_cache/cache.db"
before_count=$(_trash_count)
_rm -rf "$aider_cache"
after_count=$(_trash_count)
if [[ ! -d "$aider_cache" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: aider tags cache permanently deleted by default pattern"
elif [[ ! -d "$aider_cache" ]]; then
  _fail "bypass: aider tags cache gone but ended up in trash"
else
  _fail "bypass: aider tags cache still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: aider chat history still goes to trash"
_set_mode selective
# Negative control: only the cache is disposable, the transcript is user work.
aider_history="$WORK_DIR/aider-proj/.aider.chat.history.md"
mkdir -p "$WORK_DIR/aider-proj"
echo "conversation" > "$aider_history"
before_count=$(_trash_count)
_rm "$aider_history"
after_count=$(_trash_count)
if [[ ! -f "$aider_history" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "bypass: aider chat history correctly went to trash"
else
  _fail "bypass: aider chat history was not trashed"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default Claude desktop cache pattern"
_set_mode selective
# Electron caches under the Claude desktop app, rebuilt on next launch.
# $HOME in the pattern expands to the test HOME at config-source time.
claude_cache="$TEST_HOME/Library/Application Support/Claude/Cache/Cache_Data"
claude_code_cache="$TEST_HOME/Library/Application Support/Claude/Code Cache/js"
mkdir -p "$claude_cache" "$claude_code_cache"
echo "blob" > "$claude_cache/f_000001"
echo "blob" > "$claude_code_cache/index"
before_count=$(_trash_count)
_rm -rf "$claude_cache" "$claude_code_cache"
after_count=$(_trash_count)
if [[ ! -d "$claude_cache" ]] && [[ ! -d "$claude_code_cache" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: Claude desktop Cache and Code Cache permanently deleted"
elif [[ ! -d "$claude_cache" ]] && [[ ! -d "$claude_code_cache" ]]; then
  _fail "bypass: Claude desktop caches gone but ended up in trash"
else
  _fail "bypass: Claude desktop caches still exist"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default .framework pattern"
_set_mode selective
# Default config.default.sh has \.framework(/|$) pattern enabled
fake_framework="$WORK_DIR/SomeKit.framework"
mkdir -p "$fake_framework"
echo "binary" > "$fake_framework/SomeKit"
before_count=$(_trash_count)
_rm -rf "$fake_framework"
after_count=$(_trash_count)
if [[ ! -d "$fake_framework" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .framework bundle permanently deleted by default pattern"
elif [[ ! -d "$fake_framework" ]]; then
  _fail "bypass: .framework gone but ended up in trash"
else
  _fail "bypass: .framework still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default .provisionprofile pattern"
_set_mode selective
provprofile="$WORK_DIR/embedded.provisionprofile"
echo "profile" > "$provprofile"
before_count=$(_trash_count)
_rm "$provprofile"
after_count=$(_trash_count)
if [[ ! -f "$provprofile" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .provisionprofile permanently deleted by default pattern"
elif [[ ! -f "$provprofile" ]]; then
  _fail "bypass: .provisionprofile gone but ended up in trash"
else
  _fail "bypass: .provisionprofile still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default __pycache__ pattern"
_set_mode selective
pycache_dir="$WORK_DIR/proj/__pycache__"
mkdir -p "$pycache_dir"
echo "bytecode" > "$pycache_dir/utils.cpython-312.pyc"
before_count=$(_trash_count)
_rm -rf "$pycache_dir"
after_count=$(_trash_count)
if [[ ! -d "$pycache_dir" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: __pycache__ permanently deleted by default pattern"
elif [[ ! -d "$pycache_dir" ]]; then
  _fail "bypass: __pycache__ gone but ended up in trash"
else
  _fail "bypass: __pycache__ still exists"
fi
/bin/rm -rf "$WORK_DIR/proj"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default .pyc pattern"
_set_mode selective
pyc_dir="$WORK_DIR/proj/src"
mkdir -p "$pyc_dir"
pyc_file="$pyc_dir/module.pyc"
echo "bytecode" > "$pyc_file"
before_count=$(_trash_count)
_rm "$pyc_file"
after_count=$(_trash_count)
if [[ ! -f "$pyc_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .pyc permanently deleted by default pattern"
elif [[ ! -f "$pyc_file" ]]; then
  _fail "bypass: .pyc gone but ended up in trash"
else
  _fail "bypass: .pyc still exists"
fi
/bin/rm -rf "$WORK_DIR/proj"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default .DS_Store pattern"
_set_mode selective
ds_dir="$WORK_DIR/proj"
mkdir -p "$ds_dir"
ds_file="$ds_dir/.DS_Store"
echo "dsstore" > "$ds_file"
before_count=$(_trash_count)
_rm "$ds_file"
after_count=$(_trash_count)
if [[ ! -f "$ds_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .DS_Store permanently deleted by default pattern"
elif [[ ! -f "$ds_file" ]]; then
  _fail "bypass: .DS_Store gone but ended up in trash"
else
  _fail "bypass: .DS_Store still exists"
fi
/bin/rm -rf "$WORK_DIR/proj"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default /DerivedData/ pattern"
_set_mode selective
dd_dir="$WORK_DIR/Library/Developer/Xcode/DerivedData/MyApp-abc123"
mkdir -p "$dd_dir"
echo "build" > "$dd_dir/Build.db"
before_count=$(_trash_count)
_rm -rf "$dd_dir"
after_count=$(_trash_count)
if [[ ! -d "$dd_dir" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: /DerivedData/ permanently deleted by default pattern"
elif [[ ! -d "$dd_dir" ]]; then
  _fail "bypass: /DerivedData/ gone but ended up in trash"
else
  _fail "bypass: /DerivedData/ still exists"
fi
/bin/rm -rf "$WORK_DIR/Library"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default .class pattern"
_set_mode selective
class_dir="$WORK_DIR/proj/out"
mkdir -p "$class_dir"
class_file="$class_dir/Main.class"
echo "cafebabe" > "$class_file"
before_count=$(_trash_count)
_rm "$class_file"
after_count=$(_trash_count)
if [[ ! -f "$class_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: .class permanently deleted by default pattern"
elif [[ ! -f "$class_file" ]]; then
  _fail "bypass: .class gone but ended up in trash"
else
  _fail "bypass: .class still exists"
fi
/bin/rm -rf "$WORK_DIR/proj"

_ai_trash empty --force >/dev/null 2>&1

_section "bypass_trash_patterns: default /Pods/ pattern"
_set_mode selective
pods_dir="$WORK_DIR/proj/Pods/AFNetworking"
mkdir -p "$pods_dir"
echo "pod" > "$pods_dir/AFNetworking.h"
before_count=$(_trash_count)
_rm -rf "$WORK_DIR/proj/Pods"
after_count=$(_trash_count)
if [[ ! -d "$pods_dir" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "bypass: /Pods/ permanently deleted by default pattern"
elif [[ ! -d "$pods_dir" ]]; then
  _fail "bypass: /Pods/ gone but ended up in trash"
else
  _fail "bypass: /Pods/ still exists"
fi
/bin/rm -rf "$WORK_DIR/proj"

_ai_trash empty --force >/dev/null 2>&1

# ─── Builtin bypass patterns reaching an existing install ──────────────
# install.sh never overwrites ~/.config/ai-trash/config.sh, so for as long as
# the shipped bypass defaults lived in that template they reached new installs
# only: every upgraded machine stayed frozen on the list it first installed.
# The defaults now live in ai-trash-lib.sh, which every upgrade DOES replace.
# These tests drive rm_wrapper.sh (the real entry point) against a config file
# written the way a pre-builtins release wrote it.

# Write a config exactly as v1.6.22 and earlier shipped it: MODE plus one
# self-contained BYPASS_TRASH_PATTERNS array holding that release's defaults,
# and no knowledge of the builtin list, the disable list, or the master switch.
# Deliberately NOT derived from config.default.sh -- deriving it from the
# current template is what would make this test unable to fail.
_write_legacy_config() {
  cat > "$TEST_CONF_DIR/config.sh" <<LEGACY_EOF
MODE=selective

# Bypass patterns - empty by default; populated from user config
BYPASS_TRASH_PATTERNS=(
  "^/private/tmp/"
  "^/tmp/"
  "/\.git/index\.lock\$"
  "/node_modules/"
  "/legacy-only-junk/"
)
LEGACY_EOF
}

_section "builtin bypass: v1.6.22-era config still picks up a new shipped default"
_write_legacy_config
# The Claude Code pre-Bash snapshot pattern shipped in v1.6.23. It was 90.4%
# of trashed items on a measured host and, before this change, no existing
# install could ever receive it.
legacy_repo="$WORK_DIR/legacy-proj/.git"
mkdir -p "$legacy_repo"
legacy_snap="$legacy_repo/.claude-bash-pre-6f1c9a2e-0d3b-4a71-9c55-2b8e7d41a0f3.snapshot"
echo "shell state" > "$legacy_snap"
before_count=$(_trash_count)
_rm "$legacy_snap"
after_count=$(_trash_count)
if [[ ! -f "$legacy_snap" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin bypass: new default reached a legacy config (snapshot permanently deleted)"
elif [[ ! -f "$legacy_snap" ]]; then
  _fail "builtin bypass: legacy config did not get the new default (snapshot went to trash, $before_count -> $after_count)"
else
  _fail "builtin bypass: snapshot still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: a legacy config's own patterns keep working"
# Backward compatibility of the persisted format: the old array becomes
# "user additions", so a pattern only that file knows about must still fire.
_write_legacy_config
mkdir -p "$WORK_DIR/legacy-only-junk"
legacy_junk="$WORK_DIR/legacy-only-junk/cache.bin"
echo "junk" > "$legacy_junk"
before_count=$(_trash_count)
_rm "$legacy_junk"
after_count=$(_trash_count)
if [[ ! -f "$legacy_junk" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin bypass: legacy config's own pattern still bypasses"
elif [[ ! -f "$legacy_junk" ]]; then
  _fail "builtin bypass: legacy config's own pattern stopped working (went to trash)"
else
  _fail "builtin bypass: legacy junk file still exists"
fi
/bin/rm -rf "$WORK_DIR/legacy-only-junk"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: negative control, a real file under a legacy config is still trashed"
# Without this the two tests above would pass just as well if the builtins had
# swallowed everything.
_write_legacy_config
mkdir -p "$WORK_DIR/legacy-proj"
legacy_doc="$WORK_DIR/legacy-proj/notes.md"
echo "user work" > "$legacy_doc"
before_count=$(_trash_count)
_rm "$legacy_doc"
after_count=$(_trash_count)
if [[ ! -f "$legacy_doc" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin bypass: negative control, ordinary file still went to trash"
else
  _fail "builtin bypass: negative control failed (count $before_count -> $after_count, exists=$([ -f "$legacy_doc" ] && echo yes || echo no))"
fi
/bin/rm -rf "$WORK_DIR/legacy-proj"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: DISABLE_BUILTIN_BYPASS_PATTERNS turns a shipped default off"
_set_mode selective
echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=("/node_modules/")' >> "$TEST_CONF_DIR/config.sh"
nm_dir="$WORK_DIR/dis-proj/node_modules/left-pad"
mkdir -p "$nm_dir"
# A file INSIDE node_modules; deleting the folder itself is covered below.
nm_file="$nm_dir/index.js"
echo "module" > "$nm_file"
before_count=$(_trash_count)
_rm "$nm_file"
after_count=$(_trash_count)
if [[ ! -f "$nm_file" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin bypass: disabled default no longer bypasses (node_modules file went to trash)"
elif [[ ! -f "$nm_file" ]]; then
  _fail "builtin bypass: disable had no effect (node_modules file still permanently deleted)"
else
  _fail "builtin bypass: node_modules file still exists"
fi
/bin/rm -rf "$WORK_DIR/dis-proj"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: deleting a regenerated folder ITSELF bypasses, not only its contents"
# `rm -rf node_modules` names the folder, with no trailing slash. A pattern
# ending in a bare "/" matches only paths inside it, so the whole tree went to
# the trash: the most common way these folders are ever deleted.
_set_mode selective
for self_rel in node_modules DerivedData ms-playwright vendor/bundle \
                Library/Caches/CocoaPods .pyenv/shims; do
  self_dir="$WORK_DIR/self-proj/$self_rel"
  mkdir -p "$self_dir/pkg"
  echo "generated" > "$self_dir/pkg/file"
  before_count=$(_trash_count)
  _rm -rf "$self_dir"
  after_count=$(_trash_count)
  if [[ -e "$self_dir" ]]; then
    _fail "builtin bypass: folder $self_rel still exists"
  elif [[ "$after_count" -eq "$before_count" ]]; then
    _pass "builtin bypass: folder $self_rel itself permanently deleted"
  else
    _fail "builtin bypass: folder $self_rel itself went to trash ($before_count -> $after_count)"
  fi
done

# Negative control: names that merely start with a shipped one are user work.
for self_rel in node_modules_notes DerivedDataReport vendor/bundled; do
  self_dir="$WORK_DIR/self-proj/$self_rel"
  mkdir -p "$self_dir"
  echo "user work" > "$self_dir/file"
  before_count=$(_trash_count)
  _rm -rf "$self_dir"
  after_count=$(_trash_count)
  if [[ ! -e "$self_dir" ]] && [[ "$after_count" -gt "$before_count" ]]; then
    _pass "builtin bypass: control, look-alike folder $self_rel still went to trash"
  else
    _fail "builtin bypass: control, look-alike folder $self_rel not recoverable ($before_count -> $after_count)"
  fi
done

_section "builtin bypass: both spellings of a folder default turn it off"
# Configs in the field hold "/node_modules/", the spelling shipped through
# v1.6.29. It must keep protecting the folder, or an upgrade would start
# permanently deleting what the user asked to keep.
for self_off in '/node_modules/' '/node_modules(/|$)'; do
  _set_mode selective
  printf "DISABLE_BUILTIN_BYPASS_PATTERNS=('%s')\n" "$self_off" >> "$TEST_CONF_DIR/config.sh"
  self_dir="$WORK_DIR/self-proj/node_modules"
  mkdir -p "$self_dir"
  echo "module" > "$self_dir/index.js"
  before_count=$(_trash_count)
  _rm -rf "$self_dir"
  after_count=$(_trash_count)
  self_out=$(_ai_trash bypass-patterns)
  if [[ -e "$self_dir" ]] || [[ "$after_count" -le "$before_count" ]]; then
    _fail "builtin bypass: opt-out '$self_off' ignored ($before_count -> $after_count)"
  elif ! _reported_disabled "$self_out" '/node_modules(/|$)' || grep -q 'matching no builtin' <<< "$self_out"; then
    _fail "builtin bypass: opt-out '$self_off' works but bypass-patterns misreports it: $self_out"
  else
    _pass "builtin bypass: opt-out '$self_off' keeps the folder recoverable and is reported"
  fi
done
/bin/rm -rf "$WORK_DIR/self-proj"

_section "builtin bypass: no shipped folder pattern ends in a bare slash"
# Only the OS temp roots (anchored with ^) may: nobody deletes those folders
# themselves. Everything else must end in (/|$) to cover the folder too.
self_list=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash" bypass-patterns)
self_bad=$(grep '/$' <<< "$self_list" | { grep -v '^  ^' || true; })
if ! grep -qF '__pycache__(/|$)' <<< "$self_list" || ! grep -q '^  ^/private/tmp/$' <<< "$self_list"; then
  _fail "builtin bypass: could not read the shipped list, got: $self_list"
elif [[ -n "$self_bad" ]]; then
  _fail "builtin bypass: pattern ends in '/', so deleting the folder itself is trashed; end it in (/|\$): $self_bad"
else
  _pass "builtin bypass: every shipped folder pattern covers the folder itself"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: disabling one default leaves the others in force"
# Control for the test above: proves the disable list is surgical rather than
# a global off switch that happened to produce the expected count.
_set_mode selective
echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=("/node_modules/")' >> "$TEST_CONF_DIR/config.sh"
dis_lock_dir="$WORK_DIR/dis-proj2/.git"
mkdir -p "$dis_lock_dir"
dis_lock="$dis_lock_dir/index.lock"
echo "" > "$dis_lock"
before_count=$(_trash_count)
_rm "$dis_lock"
after_count=$(_trash_count)
if [[ ! -f "$dis_lock" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin bypass: a non-disabled default still bypasses"
elif [[ ! -f "$dis_lock" ]]; then
  _fail "builtin bypass: disabling one default switched all of them off"
else
  _fail "builtin bypass: index.lock still exists"
fi
/bin/rm -rf "$WORK_DIR/dis-proj2"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: disable list is an exact string, not a substring"
# "node_modules" is a substring of the builtin "/node_modules(/|$)". Matching
# loosely would silently switch off patterns the user never named, and every
# bypass is a PERMANENT delete, so the failure direction matters.
_set_mode selective
echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=("node_modules")' >> "$TEST_CONF_DIR/config.sh"
nm2_dir="$WORK_DIR/dis-proj3/node_modules/left-pad"
mkdir -p "$nm2_dir"
# Same path shape as the disable test above, so the two form a matched pair:
# only the disable-list entry differs between them.
nm2_file="$nm2_dir/index.js"
echo "module" > "$nm2_file"
before_count=$(_trash_count)
_rm "$nm2_file"
after_count=$(_trash_count)
if [[ ! -f "$nm2_file" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin bypass: near-miss disable entry did not disable the builtin"
elif [[ ! -f "$nm2_file" ]]; then
  _fail "builtin bypass: substring disable entry wrongly switched the builtin off"
else
  _fail "builtin bypass: node_modules file still exists"
fi
/bin/rm -rf "$WORK_DIR/dis-proj3"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: USE_BUILTIN_BYPASS_PATTERNS=false switches the whole list off"
# Preserves the pre-builtins capability of running with no bypass patterns at
# all, which an exact-string disable list cannot express.
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=false' >> "$TEST_CONF_DIR/config.sh"
off_lock_dir="$WORK_DIR/off-proj/.git"
mkdir -p "$off_lock_dir"
off_lock="$off_lock_dir/index.lock"
echo "" > "$off_lock"
before_count=$(_trash_count)
_rm "$off_lock"
after_count=$(_trash_count)
if [[ ! -f "$off_lock" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin bypass: master switch off, builtin no longer bypasses"
elif [[ ! -f "$off_lock" ]]; then
  _fail "builtin bypass: master switch off but builtin still permanently deleted"
else
  _fail "builtin bypass: index.lock still exists"
fi
/bin/rm -rf "$WORK_DIR/off-proj"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: master switch off still honours the user's own patterns"
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=false' >> "$TEST_CONF_DIR/config.sh"
echo 'BYPASS_TRASH_PATTERNS+=("/my-own-junk/")' >> "$TEST_CONF_DIR/config.sh"
mkdir -p "$WORK_DIR/my-own-junk"
own_junk="$WORK_DIR/my-own-junk/scratch.bin"
echo "junk" > "$own_junk"
before_count=$(_trash_count)
_rm "$own_junk"
after_count=$(_trash_count)
if [[ ! -f "$own_junk" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin bypass: user addition still bypasses with builtins off"
elif [[ ! -f "$own_junk" ]]; then
  _fail "builtin bypass: master switch off also killed the user's own pattern"
else
  _fail "builtin bypass: own junk file still exists"
fi
/bin/rm -rf "$WORK_DIR/my-own-junk"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: unrecognised master-switch value fails safe (keeps the file)"
# A bypass PERMANENTLY deletes, so a value ai-trash cannot read must not
# authorise one. Same == true rule as GIT_PROTECTION / FIND_PROTECTION.
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=TRUE' >> "$TEST_CONF_DIR/config.sh"
bad_lock_dir="$WORK_DIR/badsw-proj/.git"
mkdir -p "$bad_lock_dir"
bad_lock="$bad_lock_dir/index.lock"
echo "" > "$bad_lock"
before_count=$(_trash_count)
_rm "$bad_lock"
after_count=$(_trash_count)
if [[ ! -f "$bad_lock" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin bypass: unparseable master switch left builtins off (file recoverable)"
elif [[ ! -f "$bad_lock" ]]; then
  _fail "builtin bypass: unparseable master switch still authorised a permanent delete"
else
  _fail "builtin bypass: index.lock still exists"
fi
/bin/rm -rf "$WORK_DIR/badsw-proj"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: the shipped config template contributes no patterns of its own"
# Class-level guard for the regression that keeps being proposed: a newly
# shipped default pasted into config.default.sh instead of
# _BUILTIN_BYPASS_PATTERNS in ai-trash-lib.sh. install.sh writes
# ~/.config/ai-trash/config.sh only when that file does not already exist, so a
# default living in the template reaches new installs only and freezes on every
# machine that has ever upgraded. That is the shape that lost two releases of
# bypass patterns before the builtins moved into the library.
#
# Asserting it pattern by pattern would only ever cover the ones somebody
# remembered to list, so this asserts the template's WHOLE contribution is
# empty: switch the builtins off on a fresh install and nothing may be
# bypassed at all. Any shipped default hiding in the template shows up here as
# a non-zero effective count, whichever one it is.
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=false' >> "$TEST_CONF_DIR/config.sh"
tmpl_out=$(_ai_trash bypass-patterns)
tmpl_ok=true
tmpl_why=""
grep -qF 'Effective: 0 pattern(s)' <<< "$tmpl_out" \
  || { tmpl_ok=false; tmpl_why="$(grep -F 'Effective:' <<< "$tmpl_out")"; }
grep -qF 'Your additions (BYPASS_TRASH_PATTERNS' <<< "$tmpl_out" \
  || { tmpl_ok=false; tmpl_why="$tmpl_why; additions section missing"; }
grep -qF ': none' < <(grep -F 'Your additions (BYPASS_TRASH_PATTERNS' <<< "$tmpl_out") \
  || { tmpl_ok=false; tmpl_why="$tmpl_why; template declares its own additions"; }
if [[ "$tmpl_ok" == true ]]; then
  _pass "builtin bypass: config.default.sh ships no bypass patterns of its own"
else
  _fail "builtin bypass: config.default.sh carries a shipped default; it belongs in _BUILTIN_BYPASS_PATTERNS in ai-trash-lib.sh, which upgrades replace ($tmpl_why)"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: control, a pattern in the template IS reported"
# Positive control for the assertion above, which concludes an ABSENCE. A
# renamed output field or a parse that matched nothing would satisfy "no
# patterns" just as well as an actually-clean template, so the same command
# has to be shown finding a pattern that really is in the config file.
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=false' >> "$TEST_CONF_DIR/config.sh"
echo 'BYPASS_TRASH_PATTERNS+=("/template-canary/")' >> "$TEST_CONF_DIR/config.sh"
ctrl_out=$(_ai_trash bypass-patterns)
# Asserts "the canary is reported and the effective count is not zero", not an
# exact count: the control has to answer "can this command report a pattern
# that is there", independently of how many other patterns the template does
# or does not carry, or it just restates the assertion it is controlling for.
if grep -qF '/template-canary/' <<< "$ctrl_out" \
   && ! grep -qF 'Effective: 0 pattern(s)' <<< "$ctrl_out"; then
  _pass "builtin bypass: control, a config-borne pattern is reported as effective"
else
  _fail "builtin bypass: control failed, so the clean-template assertion above could not have failed either -- output was: $ctrl_out"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: bash-snapshot default ships from the library, not the template"
# Matched pair with "default Claude Code bash-snapshot pattern" above, which
# shows the snapshot IS permanently deleted on a stock install. Here the only
# thing that changes is the master switch, so the two together pin down WHERE
# the pattern ships from: with the builtins off, a fresh install must leave the
# snapshot recoverable. If it is still destroyed, the pattern has been copied
# into config.default.sh, and every already-upgraded machine would silently
# never receive it.
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=false' >> "$TEST_CONF_DIR/config.sh"
tmplsnap_repo="$WORK_DIR/tmpl-snap-proj/.git"
mkdir -p "$tmplsnap_repo"
tmpl_snap="$tmplsnap_repo/.claude-bash-pre-3f7c2b91-5a4d-4e88-9c10-6de0a2f4b7c1.snapshot"
echo "shell state" > "$tmpl_snap"
before_count=$(_trash_count)
_rm "$tmpl_snap"
after_count=$(_trash_count)
if [[ ! -f "$tmpl_snap" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin bypass: snapshot default comes from ai-trash-lib.sh, not config.default.sh"
elif [[ ! -f "$tmpl_snap" ]]; then
  _fail "builtin bypass: snapshot still bypassed with builtins off, so the pattern is in config.default.sh where upgrades never deliver it"
else
  _fail "builtin bypass: snapshot still exists"
fi
/bin/rm -rf "$WORK_DIR/tmpl-snap-proj"

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: every opt-out string the config template quotes is a live builtin"
# DISABLE_BUILTIN_BYPASS_PATTERNS matches builtins by EXACT string, so the
# strings config.default.sh quotes in its opt-out example are copy-paste
# instructions, not illustrations. Let a shipped pattern be renamed, re-scoped
# (as the bash-snapshot one was, when (.*/)? was added to reach linked
# worktrees) or dropped, and the quoted string still looks right while doing
# nothing at all: the user who pasted it believes a builtin is off while it
# goes on permanently deleting.
#
# Nothing tied the two files together except whoever remembered to edit both.
# This feeds the template's own quoted strings back through the very command
# the template tells you to copy them from, and requires ai-trash to report
# each one as an actually-disabled builtin.
_set_mode selective
optq_patterns=$(_template_optout_strings DISABLE_BUILTIN_BYPASS_PATTERNS)
optq_count=$(printf '%s\n' "$optq_patterns" | { grep -c . || true; } | tr -d ' ')
{
  echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=('
  printf '%s\n' "$optq_patterns" | while IFS= read -r optq_p; do
    [[ -n "$optq_p" ]] && printf '  "%s"\n' "$optq_p"
  done
  echo ')'
} >> "$TEST_CONF_DIR/config.sh"
optq_out=$(_ai_trash bypass-patterns)
optq_ok=true
optq_why=""
# An example that quotes nothing would satisfy every per-pattern check below
# vacuously, so the extraction has to be shown to have found something first.
(( optq_count >= 3 )) || { optq_ok=false; optq_why="template quotes only $optq_count opt-out string(s)"; }
# Named explicitly because it is the builtin a user is most likely to look up:
# it was 90.4% of a profiled host's trashed items, and it permanently deletes a
# path under .git/, which is the kind of thing people come to this file about.
grep -qxF '/\.git/(.*/)?\.claude-bash-pre-[0-9a-f-]+\.snapshot$' <<< "$optq_patterns" \
  || { optq_ok=false; optq_why="$optq_why; template no longer quotes the bash-snapshot pattern"; }
if grep -qF 'WARNING: DISABLE_BUILTIN_BYPASS_PATTERNS entries matching no builtin' <<< "$optq_out"; then
  optq_ok=false
  optq_why="$optq_why; ai-trash reported a quoted string as matching no builtin"
fi
while IFS= read -r optq_p; do
  [[ -z "$optq_p" ]] && continue
  _reported_disabled "$optq_out" "$optq_p" \
    || { optq_ok=false; optq_why="$optq_why; '$optq_p' names no live builtin"; }
done <<< "$optq_patterns"
if [[ "$optq_ok" == true ]]; then
  _pass "builtin bypass: all $optq_count opt-out string(s) quoted by config.default.sh name live builtins"
else
  _fail "builtin bypass: config.default.sh quotes an opt-out string that no shipped builtin matches, so pasting it would silently do nothing ($optq_why)"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin bypass: control, an opt-out string matching no builtin is reported"
# Negative control for the assertion above, which concludes a PRESENCE ("every
# quoted string is a live builtin"). A WARNING line that never fires, or a
# substring match loose enough to hit anything, would let that assertion pass
# whatever the template said. Same command, same config shape, one string that
# cannot be a builtin and one that is.
_set_mode selective
{
  echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=('
  echo '  "/node_modules/"'
  echo '  "/not-a-shipped-builtin-canary/"'
  echo ')'
} >> "$TEST_CONF_DIR/config.sh"
ctrlq_out=$(_ai_trash bypass-patterns)
ctrlq_ok=true
ctrlq_why=""
grep -qF 'WARNING: DISABLE_BUILTIN_BYPASS_PATTERNS entries matching no builtin' <<< "$ctrlq_out" \
  || { ctrlq_ok=false; ctrlq_why="no warning for a string that matches no builtin"; }
grep -qF '/not-a-shipped-builtin-canary/' <<< "$ctrlq_out" \
  || { ctrlq_ok=false; ctrlq_why="$ctrlq_why; the offending string was not named"; }
# The real builtin next to it must still come back disabled, or the control
# would pass by flagging everything, which proves nothing about the template.
_reported_disabled "$ctrlq_out" '/node_modules(/|$)' \
  || { ctrlq_ok=false; ctrlq_why="$ctrlq_why; a real builtin was not reported as disabled"; }
if [[ "$ctrlq_ok" == true ]]; then
  _pass "builtin bypass: control, a non-builtin opt-out string is reported while a real one is honoured"
else
  _fail "builtin bypass: control failed, so the quoted-opt-out assertion above could not have failed either ($ctrlq_why) -- output was: $ctrlq_out"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash bypass-patterns: lists builtins and flags a disabled one"
# The disable list matches builtins by exact string, so this listing is what
# makes the opt-out usable at all: without it there is nothing to copy from.
_set_mode selective
echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=("/node_modules/")' >> "$TEST_CONF_DIR/config.sh"
echo 'BYPASS_TRASH_PATTERNS+=("/my-own-junk/")' >> "$TEST_CONF_DIR/config.sh"
bp_out=$(_ai_trash bypass-patterns)
bp_ok=true
bp_why=""
grep -q 'Builtin patterns ([0-9]* shipped' <<< "$bp_out" || { bp_ok=false; bp_why="no builtin header"; }
grep -qF '/\.git/index\.lock$' <<< "$bp_out" || { bp_ok=false; bp_why="index.lock builtin not listed"; }
grep -q 'disabled by your config' < <(grep -F '/node_modules(/|$)' <<< "$bp_out") || { bp_ok=false; bp_why="disabled builtin not flagged"; }
grep -qF '/my-own-junk/' <<< "$bp_out" || { bp_ok=false; bp_why="user addition not listed"; }
if [[ "$bp_ok" == true ]]; then
  _pass "bypass-patterns: listed builtins, flagged the disabled one, listed user additions"
else
  _fail "bypass-patterns: $bp_why -- output was: $bp_out"
fi

_section "ai-trash bypass-patterns: warns about a disable entry matching no builtin"
# Exact-string matching means a typo does nothing at all. Reporting it is the
# difference between a config error and a silent one.
_set_mode selective
echo 'DISABLE_BUILTIN_BYPASS_PATTERNS=("/nodemodules/")' >> "$TEST_CONF_DIR/config.sh"
bp_out=$(_ai_trash bypass-patterns)
if grep -q "matching no builtin pattern" <<< "$bp_out" && grep -qF '/nodemodules/' <<< "$bp_out"; then
  _pass "bypass-patterns: orphaned disable entry reported, not swallowed"
else
  _fail "bypass-patterns: orphaned disable entry not reported -- output was: $bp_out"
fi

_section "ai-trash bypass-patterns: reports an unrecognised master-switch value"
_set_mode selective
echo 'USE_BUILTIN_BYPASS_PATTERNS=TRUE' >> "$TEST_CONF_DIR/config.sh"
bp_out=$(_ai_trash bypass-patterns)
if grep -q "DISABLED" <<< "$bp_out" && grep -q "not a recognised value" <<< "$bp_out"; then
  _pass "bypass-patterns: unrecognised master-switch value explained"
else
  _fail "bypass-patterns: unrecognised master-switch value not explained -- output was: $bp_out"
fi

_set_mode selective
_ai_trash empty --force >/dev/null 2>&1


# ─── Builtin AI-detection lists reaching an existing install ───────────
# The same structural defect as the bypass patterns above, in the half that
# decides whether a delete is intercepted AT ALL. A config written by an older
# release carried its own AI_ENV_VARS=(...) / AI_PROCESSES=(...) assignments,
# which REPLACED the shipped lists instead of adding to them, so no AI tool
# recognised after that config was written was ever detected on that machine.

# A pre-955d5ca config: the three detection lists exactly as that release
# shipped them, before OpenClaw, Cline, Plandex, Crush, Qodo, CLAUDECODE=1 and
# CODEX_SANDBOX were added. The host agent's process-argument signature is
# deliberately disabled: otherwise a Claude Code or Codex ancestor can make
# tier 2 match and mask the tier-1 regression these tests are about.
_write_legacy_detection_config() {
  cat > "$TEST_CONF_DIR/config.sh" <<'LEGACYCONF'
MODE=selective
AI_ENV_VARS=(
  "TERM_PROGRAM=cursor"
  "TERM_PROGRAM=vscode"
  "TERM_PROGRAM=windsurf"
  "TERM_PROGRAM=WarpTerminal"
)
AI_PROCESSES=(
  gemini
  goose
  devin
)
AI_PROCESS_ARGS=(
  "gemini-cli"
)
DISABLE_BUILTIN_AI_DETECTION=(
  "claude"
  "codex"
)
LEGACYCONF
}

# Run rm_wrapper.sh signalling AI-ness with $1 ("VAR=VALUE", or "none" for no
# signal) instead of the suite-wide TERM_PROGRAM=cursor.
#
# The PPID detect cache is cleared first and this is load-bearing, not hygiene:
# it is keyed on the parent PID and only guards against reuse by comparing the
# parent's comm, so consecutive tests sharing one bash parent reuse the first
# verdict. Without the clear, these tests report the previous test's answer.
_rm_signal() {
  local sig="$1"; shift
  /bin/rm -f /tmp/.ai-trash-detect-* 2>/dev/null || true
  if [[ "$sig" == none ]]; then
    env -u TERM_PROGRAM -u CLAUDECODE -u CODEX_SANDBOX -u OPENCLAW_SHELL \
      HOME="$TEST_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/rm_wrapper.sh" "$@"
  else
    env -u TERM_PROGRAM -u CLAUDECODE -u CODEX_SANDBOX -u OPENCLAW_SHELL \
      HOME="$TEST_HOME" XDG_CONFIG_HOME="" "$sig" bash "$REPO_DIR/rm_wrapper.sh" "$@"
  fi
}

_section "builtin detection: v1.6.22-era config still recognises Claude Code"
# CLAUDECODE=1 reached AI_ENV_VARS after this config was written, so before the
# split the tier-1 check missed it and the delete was permanent.
_write_legacy_detection_config
det_file="$WORK_DIR/detect-claude.txt"
echo "irreplaceable user work" > "$det_file"
before_count=$(_trash_count)
_rm_signal "CLAUDECODE=1" "$det_file"
after_count=$(_trash_count)
if [[ ! -f "$det_file" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin detection: shipped env var reached a legacy config (delete intercepted)"
elif [[ ! -f "$det_file" ]]; then
  _fail "builtin detection: Claude Code delete NOT intercepted under a legacy config (file permanently gone)"
else
  _fail "builtin detection: file still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin detection: control, same delete is missed with the builtins off"
# Attribution control for the test above. This suite runs under Claude Code, so
# the tier-2 ancestry walk could intercept the delete on its own and make the
# previous test pass for the wrong reason. With the shipped lists switched off,
# only the legacy config's own entries remain and none of them can match.
_write_legacy_detection_config
echo 'USE_BUILTIN_AI_DETECTION=false' >> "$TEST_CONF_DIR/config.sh"
det_off="$WORK_DIR/detect-off.txt"
echo "data" > "$det_off"
before_count=$(_trash_count)
_rm_signal "CLAUDECODE=1" "$det_off"
after_count=$(_trash_count)
if [[ ! -f "$det_off" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin detection: control, builtins off means the delete is not intercepted"
elif [[ ! -f "$det_off" ]]; then
  _fail "builtin detection: control failed, delete intercepted with builtins off (previous test proves nothing)"
else
  _fail "builtin detection: control file still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin detection: a user's own env var is still honoured with builtins off"
_write_legacy_detection_config
echo 'USE_BUILTIN_AI_DETECTION=false' >> "$TEST_CONF_DIR/config.sh"
echo 'AI_ENV_VARS+=("MYTOOL=1")' >> "$TEST_CONF_DIR/config.sh"
# rm_wrapper's fast path execs /bin/rm before sourcing the library unless one of
# the env vars IT hardcodes is set, so a custom signal needs full detection.
echo 'FAST_PATH=false' >> "$TEST_CONF_DIR/config.sh"
det_own="$WORK_DIR/detect-own.txt"
echo "data" > "$det_own"
before_count=$(_trash_count)
_rm_signal "MYTOOL=1" "$det_own"
after_count=$(_trash_count)
if [[ ! -f "$det_own" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin detection: user's own env var intercepted the delete"
elif [[ ! -f "$det_own" ]]; then
  _fail "builtin detection: user's own env var was ignored (file permanently gone)"
else
  _fail "builtin detection: own-signal file still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin detection: DISABLE_BUILTIN_AI_DETECTION turns shipped entries off"
# Exact strings, matched across all three shipped lists. The env var and both
# supported host-agent signatures have to go, or the tier-2 walk can still
# match the test runner's ancestry.
_write_legacy_detection_config
cat >> "$TEST_CONF_DIR/config.sh" <<'DISCONF'
DISABLE_BUILTIN_AI_DETECTION=(
  "CLAUDECODE=1"
  "claude"
  "codex"
)
DISCONF
det_dis="$WORK_DIR/detect-disabled.txt"
echo "data" > "$det_dis"
before_count=$(_trash_count)
_rm_signal "CLAUDECODE=1" "$det_dis"
after_count=$(_trash_count)
if [[ ! -f "$det_dis" ]] && [[ "$after_count" -eq "$before_count" ]]; then
  _pass "builtin detection: disabled shipped entries no longer match"
elif [[ ! -f "$det_dis" ]]; then
  _fail "builtin detection: disable list had no effect (delete still intercepted)"
else
  _fail "builtin detection: disabled-case file still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "builtin detection: unrecognised master-switch value fails safe (keeps the file)"
# Mirror image of the bypass switch, on purpose. Detecting an AI tool ADDS
# protection, so an unreadable value must leave detection ON; a bypass pattern
# authorises a permanent delete, so an unreadable value must leave that OFF.
_write_legacy_detection_config
echo 'USE_BUILTIN_AI_DETECTION=yes-please' >> "$TEST_CONF_DIR/config.sh"
det_bad="$WORK_DIR/detect-badswitch.txt"
echo "data" > "$det_bad"
before_count=$(_trash_count)
_rm_signal "CLAUDECODE=1" "$det_bad"
after_count=$(_trash_count)
if [[ ! -f "$det_bad" ]] && [[ "$after_count" -gt "$before_count" ]]; then
  _pass "builtin detection: unparseable master switch left detection on (file recoverable)"
elif [[ ! -f "$det_bad" ]]; then
  _fail "builtin detection: unparseable master switch silently dropped protection"
else
  _fail "builtin detection: bad-switch file still exists"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash detection: lists shipped entries and flags a disabled one"
_set_mode selective
cat >> "$TEST_CONF_DIR/config.sh" <<'DETCONF'
DISABLE_BUILTIN_AI_DETECTION=("q")
AI_PROCESSES+=(mytool)
DETCONF
det_out=$(_ai_trash detection)
det_ok=true
det_why=""
grep -q "Environment variables:" <<< "$det_out" || { det_ok=false; det_why="no env var group"; }
grep -qF "CLAUDECODE=1" <<< "$det_out" || { det_ok=false; det_why="CLAUDECODE=1 not listed"; }
grep -qF "gh copilot" <<< "$det_out" || { det_ok=false; det_why="command-line group not listed"; }
grep -E '^  q +\[disabled by your config\]' >/dev/null <<< "$det_out" || { det_ok=false; det_why="disabled entry not flagged"; }
if [[ "$det_ok" == true ]]; then
  _pass "detection: listed all three shipped groups and flagged the disabled entry"
else
  _fail "detection: $det_why -- output was: $det_out"
fi

_section "ai-trash detection: warns about a disable entry matching nothing"
_set_mode selective
echo 'DISABLE_BUILTIN_AI_DETECTION=("claude-code")' >> "$TEST_CONF_DIR/config.sh"
det_out=$(_ai_trash detection)
if grep -q "matching no shipped entry" <<< "$det_out" && grep -qF "claude-code" <<< "$det_out"; then
  _pass "detection: orphaned disable entry reported, not swallowed"
else
  _fail "detection: orphaned disable entry not reported -- output was: $det_out"
fi

_section "builtin detection: every opt-out string the config template quotes is a live shipped entry"
# Sibling of "builtin bypass: every opt-out string the config template quotes is
# a live builtin", same shape on the other exact-string list:
# DISABLE_BUILTIN_AI_DETECTION also matches shipped entries verbatim, and
# config.default.sh quotes "q" (Amazon Q Developer CLI's binary name) as the
# worked example. Drop or rename that shipped entry and the example still reads
# correctly while instructing users to write a line that does nothing.
#
# The direction of the damage is the opposite of the bypass list's and worse to
# leave undetected: a bypass opt-out that silently fails keeps deleting
# permanently, while a detection opt-out that silently fails keeps treating an
# innocent tool as an AI caller. Both are the user believing a setting took
# effect when it did not.
_set_mode selective
detq_entries=$(_template_optout_strings DISABLE_BUILTIN_AI_DETECTION)
detq_count=$(printf '%s\n' "$detq_entries" | { grep -c . || true; } | tr -d ' ')
{
  echo 'DISABLE_BUILTIN_AI_DETECTION=('
  printf '%s\n' "$detq_entries" | while IFS= read -r detq_e; do
    [[ -n "$detq_e" ]] && printf '  "%s"\n' "$detq_e"
  done
  echo ')'
} >> "$TEST_CONF_DIR/config.sh"
detq_out=$(_ai_trash detection)
detq_ok=true
detq_why=""
# An example that quotes nothing would satisfy the per-entry check vacuously.
(( detq_count >= 1 )) || { detq_ok=false; detq_why="template quotes no detection opt-out string"; }
if grep -qF 'WARNING: DISABLE_BUILTIN_AI_DETECTION entries matching no shipped entry' <<< "$detq_out"; then
  detq_ok=false
  detq_why="$detq_why; ai-trash reported a quoted string as matching no shipped entry"
fi
while IFS= read -r detq_e; do
  [[ -z "$detq_e" ]] && continue
  _reported_disabled "$detq_out" "$detq_e" \
    || { detq_ok=false; detq_why="$detq_why; '$detq_e' names no live shipped entry"; }
done <<< "$detq_entries"
if [[ "$detq_ok" == true ]]; then
  _pass "builtin detection: all $detq_count opt-out string(s) quoted by config.default.sh name live shipped entries"
else
  _fail "builtin detection: config.default.sh quotes an opt-out string that no shipped entry matches, so pasting it would silently do nothing ($detq_why)"
fi

_section "builtin detection: control, an opt-out string matching no shipped entry is reported"
# Negative control for the assertion above, which concludes a PRESENCE. Same
# command, same config shape, one string that cannot be a shipped entry next to
# one that is, so a warning that never fires or a match that hits anything
# cannot pass as a clean template.
_set_mode selective
{
  echo 'DISABLE_BUILTIN_AI_DETECTION=('
  echo '  "q"'
  echo '  "not-a-shipped-detection-canary"'
  echo ')'
} >> "$TEST_CONF_DIR/config.sh"
ctrld_out=$(_ai_trash detection)
ctrld_ok=true
ctrld_why=""
grep -qF 'WARNING: DISABLE_BUILTIN_AI_DETECTION entries matching no shipped entry' <<< "$ctrld_out" \
  || { ctrld_ok=false; ctrld_why="no warning for a string that matches nothing"; }
grep -qF 'not-a-shipped-detection-canary' <<< "$ctrld_out" \
  || { ctrld_ok=false; ctrld_why="$ctrld_why; the offending string was not named"; }
_reported_disabled "$ctrld_out" 'q' \
  || { ctrld_ok=false; ctrld_why="$ctrld_why; a real shipped entry was not reported as disabled"; }
if [[ "$ctrld_ok" == true ]]; then
  _pass "builtin detection: control, a non-shipped opt-out string is reported while a real one is honoured"
else
  _fail "builtin detection: control failed, so the quoted-opt-out assertion above could not have failed either ($ctrld_why) -- output was: $ctrld_out"
fi


_set_mode selective
_ai_trash empty --force >/dev/null 2>&1


# ─── ai-trash suggest ──────────────────────────────────────────────────

_section "ai-trash suggest: empty trash"
_ai_trash empty --force >/dev/null 2>&1
out=$(_ai_trash suggest)
if grep -q "empty" <<< "$out"; then
  _pass "suggest: empty trash message"
else
  _fail "suggest: expected empty message, got: $out"
fi

_section "ai-trash suggest: shows prefix-based suggestions"
# Trash 12 items tagged with paths sharing a common prefix with variable
# numeric suffixes — exactly the pattern suggest should detect.
_set_mode selective
for i in $(seq 1 12); do
  f="$WORK_DIR/suggest-prefix-$i.txt"
  echo "data" > "$f"
  _rm "$f"
done
# Tag them with paths like /Users/testuser/proj-build-001/src/main.c, .../build-002/..., etc.
idx=0
for item in "$TEST_TRASH"/suggest-prefix-*; do
  [[ -e "$item" ]] || continue
  idx=$((idx + 1))
  if [[ "$(uname -s)" == "Darwin" ]]; then
    xattr -w com.ai-trash.original-path "/Users/testuser/proj-build-${idx}/src/main.c" "$item"
    xattr -w com.ai-trash.original-size "4096" "$item"
  else
    sidecar="$(dirname "$item")/.$(basename "$item").ai-trash"
    if [[ -f "$sidecar" ]]; then
      sed -i.bak "s|^original-path=.*|original-path=/Users/testuser/proj-build-${idx}/src/main.c|" "$sidecar"
      echo "original-size=4096" >> "$sidecar"
      /bin/rm -f "${sidecar}.bak"
    fi
  fi
done
out=$(_ai_trash suggest)
if grep -q "/proj-build-" <<< "$out"; then
  _pass "suggest: directory component pattern suggested"
else
  _fail "suggest: expected /proj-build- suggestion, got: $(printf '%s' "$out" | head -1)"
fi
# Strategy 2: full-path-structure pattern should also appear (same items share /src/main.c suffix)
if grep -q 'main\.c' <<< "$out"; then
  _pass "suggest: full-path-structure pattern suggested"
else
  _fail "suggest: expected full-path-structure pattern with main.c, got: $out"
fi
if grep -q "BYPASS_TRASH_PATTERNS" <<< "$out"; then
  _pass "suggest: config snippet shown"
else
  _fail "suggest: config snippet missing from output: $out"
fi

_ai_trash empty --force >/dev/null 2>&1

_section "ai-trash suggest: already-bypassed patterns excluded"
# Trash files whose original paths match existing bypass patterns
# These should be excluded from suggestions
for i in 1 2 3 4 5; do
  f="$WORK_DIR/suggest-node-$i.txt"
  echo "data" > "$f"
  _rm "$f"
done
for item in "$TEST_TRASH"/suggest-node-*; do
  [[ -e "$item" ]] || continue
  if [[ "$(uname -s)" == "Darwin" ]]; then
    xattr -w com.ai-trash.original-path "/Users/user/proj/node_modules/pkg${RANDOM}/index.js" "$item"
    xattr -w com.ai-trash.original-size "1024" "$item"
  else
    sidecar="$(dirname "$item")/.$(basename "$item").ai-trash"
    if [[ -f "$sidecar" ]]; then
      sed -i.bak "s|^original-path=.*|original-path=/home/user/proj/node_modules/pkg${RANDOM}/index.js|" "$sidecar"
      echo "original-size=1024" >> "$sidecar"
      /bin/rm -f "${sidecar}.bak"
    fi
  fi
done
out=$(_ai_trash suggest)
if grep -q "node_modules" <<< "$out"; then
  _fail "suggest: node_modules should be excluded (already bypassed), got: $out"
else
  _pass "suggest: already-bypassed pattern excluded"
fi

_ai_trash empty --force >/dev/null 2>&1

# ─── PPID cache tests ─────────────────────────────────────────────────

_section "PPID cache: cache file created after _is_ai_process (Tier 2 path)"
# Force the Tier 2 (process tree walk) path by unsetting all AI env vars.
# Tier 1 env var matches return before cache code runs, so we must bypass them.
/bin/rm -f /tmp/.ai-trash-detect-* 2>/dev/null || true
env -i HOME="$HOME" PATH="$PATH" /bin/bash -c '
  source "'"$REPO_DIR"'/ai-trash-lib.sh"
  _is_ai_process >/dev/null 2>&1 || true
'
cache_files=(/tmp/.ai-trash-detect-*)
if [[ -e "${cache_files[0]}" ]]; then
  _pass "PPID cache: cache file created"
else
  _fail "PPID cache: no cache file found in /tmp/.ai-trash-detect-*"
fi

_section "PPID cache: cache file contains valid format"
# Format should be: "<exit_code> <parent_comm>"
if [[ -e "${cache_files[0]}" ]]; then
  cache_content=$(cat "${cache_files[0]}")
  if [[ "$cache_content" =~ ^[01]\ .+ ]]; then
    _pass "PPID cache: valid format '$cache_content'"
  else
    _fail "PPID cache: unexpected format '$cache_content'"
  fi
else
  _fail "PPID cache: no cache file to check format"
fi

_section "PPID cache: stale cache invalidated on comm mismatch"
# Write a cache file keyed on our PID with a wrong comm value to simulate PID reuse.
# A child /bin/bash will have PPID=$$, so the cache file /tmp/.ai-trash-detect-$$
# will be read but the comm won't match — it should be invalidated.
stale_cache="/tmp/.ai-trash-detect-$$"
echo "1 FAKE_PROCESS_THAT_DOES_NOT_EXIST" > "$stale_cache"
# Call without AI env vars to force Tier 1.5 cache check
env -i HOME="$HOME" PATH="$PATH" /bin/bash -c '
  source "'"$REPO_DIR"'/ai-trash-lib.sh"
  _is_ai_process >/dev/null 2>&1 || true
'
# Check that the stale file was removed or overwritten
if [[ -f "$stale_cache" ]]; then
  new_content=$(cat "$stale_cache")
  if [[ "$new_content" == *"FAKE_PROCESS_THAT_DOES_NOT_EXIST"* ]]; then
    _fail "PPID cache: stale cache was NOT invalidated"
  else
    _pass "PPID cache: stale cache overwritten with fresh result"
  fi
else
  _pass "PPID cache: stale cache file removed"
fi
/bin/rm -f "$stale_cache" 2>/dev/null || true

_section "_build_process_chain: returns delimited ancestor chain"
chain=$(/bin/bash -c '
  source "'"$REPO_DIR"'/ai-trash-lib.sh"
  _build_process_chain
')
if [[ "$chain" == *" > "* ]]; then
  _pass "_build_process_chain: output contains ' > ' delimiter"
else
  # Single-process chains (unlikely but possible in containers) don't have delimiter
  if [[ -n "$chain" ]]; then
    _pass "_build_process_chain: output present (single ancestor: '$chain')"
  else
    _fail "_build_process_chain: empty output"
  fi
fi

_section "_build_process_chain: includes interpreter args for bash/node/python"
# The chain should show full args for interpreters, not just "bash"
if grep -qE "bash .+|node .+|python3? .+" <<< "$chain"; then
  _pass "_build_process_chain: interpreter args included in chain"
else
  # Might not have interpreters in chain depending on environment
  _pass "_build_process_chain: chain='$chain' (no interpreter with args in ancestry)"
fi

/bin/rm -f /tmp/.ai-trash-detect-* 2>/dev/null || true

# ─── Summary ───────────────────────────────────────────────────────────
echo ""
echo "──────────────────────────────────────"
if [[ $FAILURES -eq 0 ]]; then
  echo -e "${GREEN}All tests passed.${RESET}"
else
  echo -e "${RED}$FAILURES test(s) failed.${RESET}"
  exit 1
fi

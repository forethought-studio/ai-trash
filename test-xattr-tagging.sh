#!/bin/bash
# Contract tests for macOS trash tagging: every item an AI rm moves into
# ~/.Trash must carry com.ai-trash.original-path, because ai-trash-cleanup and
# the ai-trash CLI only ever see tagged items. An untagged item is never
# reclaimed by retention or the size cap, so the trash grows without bound.
#
# Incident (2015 MacBook Air, 2026-11-09, t_261109_061445_867): a dead pip
# console-script shim at /usr/local/bin/xattr (its python@3.11 interpreter had
# been removed) shadowed /usr/bin/xattr on PATH. Every tagging call failed with
# its output discarded, so 90 of 90 trashed entries were untagged and the disk
# fell below its 10 GiB free-space floor.
#
# These tests run the real production path (real HOME, so CoreServices moves
# the file into the real ~/.Trash) with uniquely named files that are removed
# by literal path afterwards.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPO_DIR=$(pwd)
FAILURES=0
WORK_DIR="$HOME/ai-trash-xattr-test-$$"
SHIM_DIR="$WORK_DIR/shim-bin"
TRASHED=()

_cleanup() {
  local item
  for item in ${TRASHED[@]+"${TRASHED[@]}"}; do
    /bin/rm -rf "$item"
  done
  /bin/rm -rf "$WORK_DIR"
}
trap _cleanup EXIT

_pass() { printf 'PASS %s\n' "$*"; }
_fail() { printf 'FAIL %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

if [[ "$(uname -s)" != Darwin ]]; then
  _fail "test-xattr-tagging.sh covers macOS xattr tagging; run it on macOS"
  exit 1
fi

mkdir -p "$SHIM_DIR"
# The exact failure shape observed: an executable script whose interpreter no
# longer exists, so exec fails with "bad interpreter" and a non-zero status.
printf '#!/nonexistent/python3.11/bin/python3.11\nprint("unreachable")\n' > "$SHIM_DIR/xattr"
chmod +x "$SHIM_DIR/xattr"

# Run the rm wrapper as an AI caller with the dead shim first on PATH.
_ai_rm_with_shim() {
  PATH="$SHIM_DIR:$PATH" TERM_PROGRAM=cursor bash "$REPO_DIR/rm_wrapper.sh" "$@"
}

# ── 1. Writer: a dead xattr shim on PATH must not leave the item untagged ──
src="$WORK_DIR/tag-under-shadow-$$.txt"
echo "tag me" > "$src"
trashed="$HOME/.Trash/$(basename "$src")"
TRASHED+=("$trashed")
set +e
rm_err=$(_ai_rm_with_shim "$src" 2>&1 >/dev/null)
rm_rc=$?
set -e
if (( rm_rc != 0 )); then
  _fail "rm with dead xattr shim on PATH exited $rm_rc (stderr: $rm_err)"
elif [[ ! -e "$trashed" ]]; then
  _fail "rm with dead xattr shim on PATH: item not found at $trashed (stderr: $rm_err)"
else
  recorded=$(/usr/bin/xattr -p com.ai-trash.original-path "$trashed" 2>&1 || true)
  if [[ "$recorded" == "$src" ]]; then
    _pass "dead xattr shim on PATH: trashed item still tagged with original-path"
  else
    _fail "dead xattr shim on PATH: original-path tag='$recorded' want '$src'; item is invisible to ai-trash-cleanup"
  fi
fi

# ── 2. Reader: the CLI must still see tagged items with the shim on PATH ──
# Isolated HOME: the CLI's trash is $HOME/.Trash, and an isolated one keeps the
# result independent of whether this process may list the real ~/.Trash.
TEST_HOME="$WORK_DIR/home"
mkdir -p "$TEST_HOME/.Trash"
reader_item="$TEST_HOME/.Trash/reader-under-shadow-$$.txt"
echo "listed" > "$reader_item"
/usr/bin/xattr -w com.ai-trash.original-path "$WORK_DIR/reader-under-shadow-$$.txt" "$reader_item"
list_out=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="" PATH="$SHIM_DIR:$PATH" bash "$REPO_DIR/ai-trash" list 2>&1 || true)
if grep -Fq "reader-under-shadow-$$.txt" <<<"$list_out"; then
  _pass "dead xattr shim on PATH: ai-trash list still shows the tagged item"
else
  _fail "dead xattr shim on PATH: ai-trash list omits tagged item reader-under-shadow-$$.txt; output: $list_out"
fi

# ── 3. A tagging failure must be loud, and must not fail the rm itself ──
src2="$WORK_DIR/tag-failure-loud-$$.txt"
echo "untaggable" > "$src2"
trashed2="$HOME/.Trash/$(basename "$src2")"
TRASHED+=("$trashed2")
set +e
fail_err=$(AI_TRASH_XATTR=/usr/bin/false TERM_PROGRAM=cursor \
  bash "$REPO_DIR/rm_wrapper.sh" "$src2" 2>&1 >/dev/null)
fail_rc=$?
set -e
if (( fail_rc != 0 )); then
  _fail "failing xattr: rm exited $fail_rc; a tagging failure must not fail the deletion (stderr: $fail_err)"
elif [[ -e "$src2" ]]; then
  _fail "failing xattr: source $src2 still exists after rm"
else
  _pass "failing xattr: rm still succeeded and removed the source"
fi
if grep -Fq "could not tag" <<<"$fail_err" && grep -Fq "$trashed2" <<<"$fail_err"; then
  _pass "failing xattr: stderr names the untagged trash item"
else
  _fail "failing xattr: no 'could not tag ... $trashed2' warning on stderr; got: '${fail_err}'"
fi

# ── 4. An unreadable trash is an error, never "empty" ──
# A process without permission to list ~/.Trash (macOS TCC, or plain mode bits)
# used to be told "AI trash is empty" by the CLI, and ai-trash-cleanup exited 0
# having reclaimed nothing, so a trash nobody could clean looked healthy.
LOCKED_HOME="$WORK_DIR/locked-home"
mkdir -p "$LOCKED_HOME/.Trash"
locked_item="$LOCKED_HOME/.Trash/locked-$$.txt"
echo "hidden" > "$locked_item"
/usr/bin/xattr -w com.ai-trash.original-path "$WORK_DIR/locked-$$.txt" "$locked_item"
chmod 000 "$LOCKED_HOME/.Trash"
_restore_locked() { chmod 755 "$LOCKED_HOME/.Trash" 2>/dev/null || true; }
trap '_restore_locked; _cleanup' EXIT
for sub in list status; do
  set +e
  out=$(HOME="$LOCKED_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash" "$sub" 2>&1)
  rc=$?
  set -e
  if (( rc != 0 )) && grep -Fq "cannot read" <<<"$out" && ! grep -Fq "empty" <<<"$out"; then
    _pass "unreadable trash: ai-trash $sub fails loudly (exit $rc)"
  else
    _fail "unreadable trash: ai-trash $sub exit $rc, output '$out'; want non-zero with 'cannot read' and no 'empty'"
  fi
done
set +e
out=$(HOME="$LOCKED_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup" 2>&1)
rc=$?
set -e
if (( rc != 0 )) && grep -Fq "cannot read" <<<"$out"; then
  _pass "unreadable trash: ai-trash-cleanup fails loudly (exit $rc)"
else
  _fail "unreadable trash: ai-trash-cleanup exit $rc, output '$out'; want non-zero with 'cannot read'"
fi
_restore_locked
# Negative control: the same commands on the same, now readable, trash succeed.
set +e
out=$(HOME="$LOCKED_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash" list 2>&1); rc=$?
cout=$(HOME="$LOCKED_HOME" XDG_CONFIG_HOME="" bash "$REPO_DIR/ai-trash-cleanup" 2>&1); crc=$?
set -e
if (( rc == 0 && crc == 0 )) && grep -Fq "locked-$$.txt" <<<"$out"; then
  _pass "readable trash control: list shows the item and cleanup exits 0"
else
  _fail "readable trash control: list exit $rc '$out', cleanup exit $crc '$cout'"
fi

if (( FAILURES > 0 )); then
  printf '%d xattr tagging test(s) failed\n' "$FAILURES"
  exit 1
fi
printf 'All xattr tagging tests passed\n'

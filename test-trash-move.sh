#!/bin/bash
# Contract tests for how an AI tool's rm reaches the trash:
#   1. both Trash movers (compiled ai-trash-move and its Python fallback) move
#      the item, tag it with its own original path, and never follow a symlink;
#   2. when the trash cannot be used, rm refuses and the file stays.
#
# Part 1 uses the real HOME on macOS, because CoreServices only ever uses the
# account's own Trash. Its files have unique names and are removed afterwards.
set -u

_die() { printf 'test-trash-move: %s\n' "$*" >&2; exit 1; }
cd "$(dirname "${BASH_SOURCE[0]}")" || _die "cannot enter the repository"

REPO_DIR=$(pwd)
FAILURES=0
# Under HOME, not a temp directory: temp paths are bypassed (really deleted).
WORK_DIR="$HOME/ai-trash-move-test-$$"
TAG="aitmove-$$"
mkdir -p "$WORK_DIR" || _die "cannot create $WORK_DIR"

_cleanup() {
  /bin/rm -rf "$WORK_DIR"
  /bin/rm -rf "$HOME/.Trash/$TAG"*
}
trap _cleanup EXIT

_pass() { printf 'PASS %s\n' "$*"; }
_fail() { printf 'FAIL %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

_ai_rm() {
  TERM_PROGRAM=cursor XDG_CONFIG_HOME="${TEST_CONFIG:-$WORK_DIR/no-config}" \
    bash "$REPO_DIR/rm_wrapper.sh" "$@"
}

_original_path() {
  /usr/bin/xattr -s -p com.ai-trash.original-path "$1" 2>/dev/null
}

# ── 1. Trash movers (macOS) ────────────────────────────────────────────
_check_mover() {
  local label="$1" mover="$2" name trashed errors status records
  local dir="$WORK_DIR/$label" prefix="$TAG-$label"
  local newline_name="$prefix-new"$'\n'"line"
  local accent_name="$prefix-h"$'\xc3\xa9'"llo world.txt"
  mkdir -p "$dir/$prefix-folder" "$dir/linked"
  echo keep > "$dir/linked/keep.txt"
  echo a > "$dir/$prefix-folder/inner.txt"
  echo b > "$dir/$prefix-plain.txt"
  echo c > "$dir/$accent_name"
  echo d > "$dir/$newline_name"
  echo e > "$dir/$prefix-zlast.txt"
  ln -s "$dir/linked" "$dir/$prefix-link"

  errors=$(AI_TRASH_MOVE="$mover" _ai_rm -r "$dir/$prefix"* 2>&1)
  status=$?
  if [[ "$status" == 0 && -z "$errors" ]]; then
    _pass "$label mover: rm of six items succeeds quietly"
  else
    _fail "$label mover: rm exited $status: $errors"
  fi

  for name in "$prefix-folder" "$prefix-plain.txt" "$accent_name" \
              "$prefix-link" "$prefix-zlast.txt"; do
    trashed="$HOME/.Trash/$name"
    if [[ ( -e "$trashed" || -L "$trashed" ) && "$(_original_path "$trashed")" == "$dir/$name" ]]; then
      _pass "$label mover: $name is in the Trash with its own original path"
    else
      _fail "$label mover: $name: original path '$(_original_path "$trashed")', want '$dir/$name'"
    fi
  done
  if [[ -e "$HOME/.Trash/$newline_name" ]]; then
    _pass "$label mover: a name containing a newline is in the Trash"
  else
    _fail "$label mover: the name containing a newline is not in the Trash"
  fi
  if [[ -f "$dir/linked/keep.txt" ]]; then
    _pass "$label mover: the folder behind a link is untouched"
  else
    _fail "$label mover: the folder behind a link was moved"
  fi

  # One record per input, in order; empty for the one that does not exist.
  # Calling the library function directly is what pins the record format.
  echo f > "$dir/$prefix-r1"
  echo g > "$dir/$prefix-r2"
  records=$(AI_TRASH_MOVE="$mover" bash -c 'source "$1"; shift; _fsmove "$@"' _ \
    "$REPO_DIR/ai-trash-lib.sh" "$dir/$prefix-r1" "$dir/missing" "$dir/$prefix-r2" \
    2>/dev/null | tr '\0' '|')
  if [[ "$records" == "$HOME/.Trash/$prefix-r1||$HOME/.Trash/$prefix-r2|" ]]; then
    _pass "$label mover: one record per path, empty for a missing one"
  else
    _fail "$label mover: records were '$records'"
  fi

  # With another HOME it must leave the account's real Trash alone.
  echo h > "$dir/$prefix-other"
  records=$(HOME="$WORK_DIR" AI_TRASH_MOVE="$mover" bash -c 'source "$1"; _fsmove "$2"' _ \
    "$REPO_DIR/ai-trash-lib.sh" "$dir/$prefix-other" | tr '\0' '|')
  if [[ "$records" == "|" && -f "$dir/$prefix-other" ]]; then
    _pass "$label mover: does nothing when HOME is not the account's"
  else
    _fail "$label mover: overridden HOME gave '$records'"
  fi
}

if [[ "$(uname -s)" == Darwin ]]; then
  if bash "$REPO_DIR/scripts/build-mover.sh" "$WORK_DIR/ai-trash-move"; then
    # A python3 that fails when run proves the compiled mover did the work.
    mkdir -p "$WORK_DIR/no-python"
    printf '#!/bin/sh\necho "python3 must not run" >&2\nexit 97\n' > "$WORK_DIR/no-python/python3"
    chmod +x "$WORK_DIR/no-python/python3"
    PATH="$WORK_DIR/no-python:$PATH" _check_mover compiled "$WORK_DIR/ai-trash-move"
  else
    _fail "ai-trash-move does not compile"
  fi
  _check_mover python "$WORK_DIR/not-installed"
fi

# ── 2. Trash cannot be used: an AI tool's delete is refused ────────────
# A file where the trash folder should be makes the folder impossible to create.
BROKEN_HOME="$WORK_DIR/broken-home"
mkdir -p "$BROKEN_HOME/.local/share"
echo "not a folder" > "$BROKEN_HOME/.Trash"
echo "not a folder" > "$BROKEN_HOME/.local/share/Trash"

_refused() {
  local label="$1" target="$2" output status state
  shift 2
  output=$(HOME="$BROKEN_HOME" _ai_rm "$@" "$target" 2>&1)
  status=$?
  state=LOST
  [[ -e "$target" ]] && state=present
  if [[ "$status" -ne 0 && "$state" == present && "$output" == *"not deleted"* ]]; then
    _pass "no trash: $label is refused and the item stays"
  else
    _fail "no trash: $label: exit $status, item $state, output: $output"
  fi
}

mkdir -p "$WORK_DIR/precious"
echo data > "$WORK_DIR/precious/data.txt"
echo data > "$WORK_DIR/precious-1.txt"
echo data > "$WORK_DIR/precious-2.txt"
_refused "rm" "$WORK_DIR/precious-1.txt"
_refused "rm -f" "$WORK_DIR/precious-2.txt" -f
_refused "rm -rf of a folder" "$WORK_DIR/precious" -rf
if [[ -f "$WORK_DIR/precious/data.txt" ]]; then
  _pass "no trash: the folder keeps its contents"
else
  _fail "no trash: the folder lost its contents"
fi

# Control: the documented way to allow deletes there still deletes.
mkdir -p "$WORK_DIR/bypass-config/ai-trash"
printf 'BYPASS_TRASH_PATTERNS=("/bypassed\\.txt$")\n' > "$WORK_DIR/bypass-config/ai-trash/config.sh"
echo data > "$WORK_DIR/bypassed.txt"
TEST_CONFIG="$WORK_DIR/bypass-config" HOME="$BROKEN_HOME" _ai_rm "$WORK_DIR/bypassed.txt"
if [[ ! -e "$WORK_DIR/bypassed.txt" ]]; then
  _pass "no trash: a bypassed path is still deleted"
else
  _fail "no trash: a bypassed path was not deleted"
fi

if [[ "$FAILURES" -ne 0 ]]; then
  _die "$FAILURES test(s) failed"
fi
printf 'All trash-move tests passed.\n'

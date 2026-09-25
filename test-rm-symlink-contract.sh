#!/bin/bash
# End-to-end contract tests for symlink operands handled by rm/rmdir/unlink.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPO_DIR=$(pwd)
REAL_HOME=$HOME
WORK_DIR="$REAL_HOME/ai-trash-symlink-test-$$"
TEST_HOME="$WORK_DIR/home"
CONFIG_ROOT="$TEST_HOME/.config"
CONFIG_DIR="$CONFIG_ROOT/ai-trash"
FAILURES=0

mkdir -p "$CONFIG_DIR"

_cleanup() {
  local mount_dir="$WORK_DIR/external-volume/mount"
  if [[ "$(uname -s)" == Darwin ]] && mount | grep -Fq " on $mount_dir ("; then
    if ! hdiutil detach -quiet "$mount_dir"; then
      printf 'Could not detach test volume at %s; preserving work directory.\n' "$mount_dir" >&2
      return 1
    fi
  fi
  /bin/rm -rf "$WORK_DIR"
}
trap _cleanup EXIT

_pass() { printf 'PASS %s\n' "$*"; }
_fail() { printf 'FAIL %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

_with_timeout() {
  python3 - "$@" <<'PY'
import subprocess
import sys

try:
    completed = subprocess.run(sys.argv[1:], timeout=20)
except subprocess.TimeoutExpired:
    print('command timed out after 20s: ' + ' '.join(sys.argv[1:]), file=sys.stderr)
    sys.exit(124)
sys.exit(completed.returncode)
PY
}

_write_config() {
  local mode="${1:-selective}"
  cp "$REPO_DIR/config.default.sh" "$CONFIG_DIR/config.sh"
  sed -i.bak "s/^MODE=.*/MODE=$mode/" "$CONFIG_DIR/config.sh"
  /bin/rm -f "$CONFIG_DIR/config.sh.bak"
}

_make_target() {
  local kind="$1" target="$2"
  case "$kind" in
    dir)
      mkdir -p "$target/sub"
      printf 'sentinel\n' > "$target/sub/file.txt"
      ;;
    empty-dir)
      mkdir -p "$target"
      ;;
    file)
      printf 'sentinel\n' > "$target"
      ;;
    dangling) ;;
  esac
}

_target_state() {
  [[ -e "$1" ]] && printf present || printf absent
}

_trash_roots() {
  local wrapper_home="$1"
  if [[ "$(uname -s)" == Darwin ]]; then
    printf '%s\n' "$wrapper_home/.Trash" "$wrapper_home/.Trash/ai-trash"
  else
    printf '%s\n' "$wrapper_home/.local/share/Trash/ai-trash"
  fi
}

_find_trashed_link() {
  local wrapper_home="$1" name="$2" root
  while IFS= read -r root; do
    [[ -L "$root/$name" ]] && { printf '%s\n' "$root/$name"; return 0; }
  done < <(_trash_roots "$wrapper_home")
  return 1
}

_cleanup_trash_names() {
  local wrapper_home="$1"; shift
  local root name
  while IFS= read -r root; do
    for name in "$@"; do
      [[ -n "$root" && "$root" != / && -n "$name" ]] || return 1
      /bin/rm -rf "${root:?}/${name:?}" "${root:?}/.${name:?}.ai-trash" 2>/dev/null || true
    done
  done < <(_trash_roots "$wrapper_home")
}

_set_flag_args() {
  FLAG_ARGS=()
  case "$1" in
    none) ;;
    f) FLAG_ARGS=(-f) ;;
    r) FLAG_ARGS=(-r) ;;
    d) FLAG_ARGS=(-d) ;;
  esac
}

_assert_native_control() {
  local kind="$1" flag="$2" slash="$3" status="$4" link_state="$5" target_state="$6" stderr="$7"
  local expected_status expected_link expected_target
  expected_target=$([[ "$kind" == dangling ]] && printf absent || printf present)

  if [[ "$slash" == plain ]]; then
    expected_status=0
    expected_link=absent
  else
    expected_link=present
    if [[ "$kind" == dir && "$flag" == r ]]; then
      expected_status=0
      expected_target=absent
    elif [[ "$flag" == f && "$kind" == dangling ]]; then
      expected_status=0
    elif [[ "$flag" == f && "$kind" == file && "$(uname -s)" != Darwin ]]; then
      expected_status=0
    else
      expected_status=1
    fi
  fi

  if [[ "$status" == "$expected_status" && "$link_state" == "$expected_link" && "$target_state" == "$expected_target" ]]; then
    _pass "native rm control: kind=$kind flag=$flag slash=$slash"
  else
    _fail "native rm control: kind=$kind flag=$flag slash=$slash status=$status link=$link_state target=$target_state stderr=$stderr"
  fi
}

_run_rm_case() {
  local kind="$1" flag="$2" slash="$3" route="$4"
  local case_id="${route}-${kind}-${flag}-${slash}"
  local native_root="$WORK_DIR/native-$case_id"
  local wrapper_root="$WORK_DIR/wrapper-$case_id"
  local native_target="$native_root/target-$case_id"
  local native_link="$native_root/link-$case_id"
  local wrapper_target="$wrapper_root/target-$case_id"
  local wrapper_link="$wrapper_root/link-$case_id"
  local native_operand wrapper_operand native_stderr native_status wrapper_stderr wrapper_status
  local native_link_state native_target_state wrapper_home trashed_link target_metadata=absent

  mkdir -p "$native_root" "$wrapper_root"
  _make_target "$kind" "$native_target"
  _make_target "$kind" "$wrapper_target"
  ln -s "$native_target" "$native_link"
  ln -s "$wrapper_target" "$wrapper_link"
  native_operand="$native_link"
  wrapper_operand="$wrapper_link"
  if [[ "$slash" == slash ]]; then
    native_operand="$native_operand/"
    wrapper_operand="$wrapper_operand/"
  fi
  _set_flag_args "$flag"

  set +e
  native_stderr=$(_with_timeout /bin/rm "${FLAG_ARGS[@]}" "$native_operand" 2>&1)
  native_status=$?
  set -e
  native_link_state=$([[ -L "$native_link" ]] && printf present || printf absent)
  native_target_state=$(_target_state "$native_target")
  _assert_native_control "$kind" "$flag" "$slash" "$native_status" "$native_link_state" "$native_target_state" "$native_stderr"

  if [[ "$route" == boot && "$(uname -s)" == Darwin ]]; then
    wrapper_home="$REAL_HOME"
  else
    wrapper_home="$TEST_HOME"
  fi
  _cleanup_trash_names "$wrapper_home" "${wrapper_link##*/}" "${wrapper_target##*/}"

  set +e
  wrapper_stderr=$(HOME="$wrapper_home" XDG_CONFIG_HOME="$CONFIG_ROOT" CLAUDECODE=1 \
    _with_timeout bash "$REPO_DIR/rm_wrapper.sh" "${FLAG_ARGS[@]}" "$wrapper_operand" 2>&1)
  wrapper_status=$?
  set -e
  trashed_link=$(_find_trashed_link "$wrapper_home" "${wrapper_link##*/}" || true)
  if [[ "$(uname -s)" == Darwin && "$kind" != dangling ]] &&
     xattr -p com.ai-trash.original-path "$wrapper_target" >/dev/null 2>&1; then
    target_metadata=present
  fi

  if [[ "$wrapper_status" == 0 && ! -L "$wrapper_link" && "$(_target_state "$wrapper_target")" == "$([[ "$kind" == dangling ]] && printf absent || printf present)" && -n "$trashed_link" && "$target_metadata" == absent ]]; then
    _pass "protected rm: kind=$kind flag=$flag slash=$slash route=$route"
  else
    _fail "protected rm: kind=$kind flag=$flag slash=$slash route=$route status=$wrapper_status link=$([[ -L "$wrapper_link" ]] && printf present || printf absent) target=$(_target_state "$wrapper_target") target_metadata=$target_metadata trash=${trashed_link:-absent} stderr=$wrapper_stderr"
  fi

  if [[ "$case_id" == fallback-dir-none-plain && -n "$trashed_link" ]]; then
    local list_output
    list_output=$(HOME="$wrapper_home" XDG_CONFIG_HOME="$CONFIG_ROOT" bash "$REPO_DIR/ai-trash" list 2>&1 || true)
    if printf '%s\n' "$list_output" | grep -qF "${wrapper_link##*/}"; then
      _pass "ai-trash list reads metadata from the trashed symlink"
    else
      _fail "ai-trash list omitted trashed symlink: output=$list_output"
    fi
  fi

  if [[ "$case_id" == boot-dir-none-plain || "$case_id" == fallback-dir-none-plain ||
        "$case_id" == boot-file-none-plain ]] && [[ -n "$trashed_link" ]]; then
    _assert_symlink_restore "$wrapper_home" "$trashed_link" "$wrapper_link" "$wrapper_target" "$case_id"
  fi

  _cleanup_trash_names "$wrapper_home" "${wrapper_link##*/}" "${wrapper_target##*/}"
  /bin/rm -rf "$native_root" "$wrapper_root"
}

# Restoring a trashed symlink must put the LINK back at the operand path and
# leave the referent untouched. Recording the resolved path instead would make
# restore target the referent's own path (the referent still exists there).
_assert_symlink_restore() {
  local wrapper_home="$1" trashed_link="$2" link="$3" target="$4" case_id="$5"
  local recorded restore_output restore_status
  if [[ "$(uname -s)" == Darwin ]]; then
    recorded=$(xattr -s -p com.ai-trash.original-path "$trashed_link" 2>/dev/null || true)
  else
    recorded=$(grep '^original-path=' "$(dirname "$trashed_link")/.$(basename "$trashed_link").ai-trash" 2>/dev/null | cut -d= -f2- || true)
  fi
  set +e
  restore_output=$(HOME="$wrapper_home" XDG_CONFIG_HOME="$CONFIG_ROOT" \
    _with_timeout bash "$REPO_DIR/ai-trash" restore "$trashed_link" 2>&1 </dev/null)
  restore_status=$?
  set -e
  if [[ "$recorded" == "$(cd -P "$(dirname "$link")" && pwd)/${link##*/}" && "$restore_status" == 0 &&
        -L "$link" && "$(readlink "$link")" == "$target" && -e "$target" && ! -L "$trashed_link" ]]; then
    _pass "ai-trash restore puts the symlink back at its operand path: $case_id"
  else
    _fail "symlink restore $case_id: recorded=$recorded status=$restore_status link=$([[ -L "$link" ]] && printf present || printf absent) target=$(_target_state "$target") output=$restore_output"
  fi
  /bin/rm -f "$link"
}

_run_safe_mode_case() {
  local case_root="$WORK_DIR/safe-mode"
  local target="$case_root/target" link="$case_root/link"
  local status stderr trashed_link
  mkdir -p "$target/sub"
  printf 'sentinel\n' > "$target/sub/file"
  ln -s "$target" "$link"
  _write_config safe
  printf '%s\n' 'USE_BUILTIN_AI_DETECTION=false' >> "$CONFIG_DIR/config.sh"
  _cleanup_trash_names "$REAL_HOME" "${link##*/}" "${target##*/}"
  set +e
  stderr=$(_with_timeout env -i HOME="$REAL_HOME" XDG_CONFIG_HOME="$CONFIG_ROOT" PATH=/bin:/usr/bin:/usr/local/bin \
    /bin/bash "$REPO_DIR/rm_wrapper.sh" "$link" 2>&1)
  status=$?
  set -e
  trashed_link=$(_find_trashed_link "$REAL_HOME" "${link##*/}" || true)
  if [[ "$status" == 0 && ! -L "$link" && -d "$target" && -n "$trashed_link" ]]; then
    _pass "safe-mode mover preserves a directory symlink target"
  else
    _fail "safe-mode mover: status=$status link=$([[ -L "$link" ]] && printf present || printf absent) target=$(_target_state "$target") trash=${trashed_link:-absent} stderr=$stderr"
  fi
  _cleanup_trash_names "$REAL_HOME" "${link##*/}" "${target##*/}"
  /bin/rm -rf "$case_root"
}

_run_external_volume_case() {
  [[ "$(uname -s)" == Darwin ]] || return 0
  local case_root="$WORK_DIR/external-volume" image="$WORK_DIR/external-volume.dmg"
  local mount_dir="$case_root/mount" target="$case_root/target"
  local native_link="$mount_dir/native-link" wrapper_link="$mount_dir/wrapper-link"
  local native_status wrapper_status native_stderr wrapper_stderr trashed_link
  mkdir -p "$mount_dir" "$target/sub"
  printf 'sentinel\n' > "$target/sub/file"
  _write_config selective
  hdiutil create -quiet -size 16m -fs APFS -volname AITSymlinkTest "$image"
  hdiutil attach -quiet -nobrowse -owners off -mountpoint "$mount_dir" "$image"
  ln -s "$target" "$native_link"
  ln -s "$target" "$wrapper_link"

  set +e
  native_stderr=$(_with_timeout /bin/rm "$native_link" 2>&1)
  native_status=$?
  wrapper_stderr=$(HOME="$REAL_HOME" XDG_CONFIG_HOME="$CONFIG_ROOT" CLAUDECODE=1 \
    _with_timeout bash "$REPO_DIR/rm_wrapper.sh" "$wrapper_link" 2>&1)
  wrapper_status=$?
  set -e
  trashed_link="$mount_dir/.Trashes/$(id -u)/ai-trash/${wrapper_link##*/}"

  if [[ "$native_status" == 0 && ! -L "$native_link" && -d "$target" ]]; then
    _pass "native rm control: external-volume symlink"
  else
    _fail "native external-volume control: status=$native_status stderr=$native_stderr"
  fi
  if [[ "$wrapper_status" == 0 && ! -L "$wrapper_link" && -d "$target" && -L "$trashed_link" ]]; then
    _pass "protected rm: external-volume symlink uses volume trash"
  else
    _fail "protected external-volume rm: status=$wrapper_status link=$([[ -L "$wrapper_link" ]] && printf present || printf absent) target=$(_target_state "$target") trash=$([[ -L "$trashed_link" ]] && printf present || printf absent) stderr=$wrapper_stderr"
  fi
  /bin/rm -f "$trashed_link"
  hdiutil detach -quiet "$mount_dir"
  /bin/rm -rf "$case_root" "$image"
}

_run_bypass_direction_cases() {
  local case_root="$WORK_DIR/bypass-direction" target="$WORK_DIR/bypass-target"
  local link="$case_root/link"
  local status trashed_link stderr
  mkdir -p "$case_root" "$target/sub"
  printf 'sentinel\n' > "$target/sub/file"
  ln -s "$target" "$link"

  _write_config selective
  printf 'BYPASS_TRASH_PATTERNS+=("^%s$")\n' "$target" >> "$CONFIG_DIR/config.sh"
  set +e
  stderr=$(HOME="$REAL_HOME" XDG_CONFIG_HOME="$CONFIG_ROOT" CLAUDECODE=1 _with_timeout bash "$REPO_DIR/rm_wrapper.sh" "$link" 2>&1)
  status=$?
  set -e
  trashed_link=$(_find_trashed_link "$REAL_HOME" "${link##*/}" || true)
  if [[ "$status" == 0 && ! -L "$link" && -d "$target" && -n "$trashed_link" ]]; then
    _pass "bypass uses operand path: referent match does not bypass"
  else
    _fail "bypass referent case: status=$status link=$([[ -L "$link" ]] && printf present || printf absent) target=$(_target_state "$target") trash=${trashed_link:-absent} stderr=$stderr"
  fi
  _cleanup_trash_names "$REAL_HOME" "${link##*/}" "${target##*/}"

  ln -s "$target" "$link"
  _write_config selective
  printf 'BYPASS_TRASH_PATTERNS+=("^%s/")\n' "$case_root" >> "$CONFIG_DIR/config.sh"
  set +e
  stderr=$(HOME="$REAL_HOME" XDG_CONFIG_HOME="$CONFIG_ROOT" CLAUDECODE=1 _with_timeout bash "$REPO_DIR/rm_wrapper.sh" "$link" 2>&1)
  status=$?
  set -e
  trashed_link=$(_find_trashed_link "$REAL_HOME" "${link##*/}" || true)
  if [[ "$status" == 0 && ! -L "$link" && -d "$target" && -z "$trashed_link" ]]; then
    _pass "bypass uses operand path: operand match bypasses safely"
  else
    _fail "bypass operand case: status=$status link=$([[ -L "$link" ]] && printf present || printf absent) target=$(_target_state "$target") trash=${trashed_link:-absent} stderr=$stderr"
  fi
  /bin/rm -rf "$case_root" "$target"
}

_write_config selective

for kind in dir file dangling; do
  for flag in none f r d; do
    for slash in plain slash; do
      _run_rm_case "$kind" "$flag" "$slash" boot
    done
  done
done

_run_rm_case empty-dir none plain boot

for kind in dir file dangling; do
  _run_rm_case "$kind" none plain fallback
done

_run_safe_mode_case
_run_external_volume_case
_run_bypass_direction_cases

if [[ $FAILURES -ne 0 ]]; then
  printf '%s symlink contract test(s) failed.\n' "$FAILURES"
  exit 1
fi
printf 'All symlink contract tests passed.\n'

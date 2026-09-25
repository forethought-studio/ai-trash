#!/bin/bash
# End-to-end symlink contract tests for the unlink and rmdir entry points.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPO_DIR=$(pwd)
WORK_DIR="$HOME/ai-trash-link-entrypoint-test-$$"
TEST_HOME="$WORK_DIR/home"
CONFIG_ROOT="$TEST_HOME/.config"
FAILURES=0

mkdir -p "$CONFIG_ROOT/ai-trash"
cp "$REPO_DIR/config.default.sh" "$CONFIG_ROOT/ai-trash/config.sh"
trap '/bin/rm -rf "$WORK_DIR"' EXIT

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

_run_entrypoint_case() {
  local command_name="$1" slash="$2"
  local case_root="$WORK_DIR/$command_name-$slash" native_root="$WORK_DIR/native-$command_name-$slash"
  local target="$case_root/target" link="$case_root/link" native_target="$native_root/target" native_link="$native_root/link"
  local operand native_operand native_status wrapper_status native_stderr wrapper_stderr
  mkdir -p "$target" "$native_target"
  ln -s "$target" "$link"
  ln -s "$native_target" "$native_link"
  operand="$link"
  native_operand="$native_link"
  [[ "$slash" == slash ]] && { operand="$operand/"; native_operand="$native_operand/"; }

  set +e
  if [[ "$command_name" == unlink ]]; then
    native_stderr=$(_with_timeout /bin/unlink "$native_operand" 2>&1)
  else
    native_stderr=$(_with_timeout /bin/rmdir "$native_operand" 2>&1)
  fi
  native_status=$?
  set -e
  if [[ "$command_name:$slash" == unlink:plain && "$native_status" == 0 && ! -L "$native_link" && -d "$native_target" ]] ||
     [[ "$command_name:$slash" == unlink:slash && "$native_status" != 0 && -L "$native_link" && -d "$native_target" ]] ||
     [[ "$command_name:$slash" == rmdir:plain && "$native_status" != 0 && -L "$native_link" && -d "$native_target" ]] ||
     [[ "$command_name:$slash" == rmdir:slash && "$native_status" == 0 && -L "$native_link" && ! -e "$native_target" ]]; then
    _pass "native $command_name control: slash=$slash"
  else
    _fail "native $command_name control: slash=$slash status=$native_status stderr=$native_stderr"
  fi

  local entry="$WORK_DIR/$command_name"
  ln -sf "$REPO_DIR/rm_wrapper.sh" "$entry"
  set +e
  wrapper_stderr=$(HOME="$TEST_HOME" XDG_CONFIG_HOME="$CONFIG_ROOT" CLAUDECODE=1 \
    _with_timeout bash "$entry" "$operand" 2>&1)
  wrapper_status=$?
  set -e
  if [[ "$command_name" == unlink && "$wrapper_status" == 0 && ! -L "$link" && -d "$target" ]]; then
    _pass "protected unlink: slash=$slash"
  elif [[ "$command_name" == rmdir && "$wrapper_status" != 0 && -L "$link" && -d "$target" ]]; then
    _pass "protected rmdir: slash=$slash"
  else
    _fail "protected $command_name: slash=$slash status=$wrapper_status link=$([[ -L "$link" ]] && printf present || printf absent) target=$([[ -d "$target" ]] && printf present || printf absent) stderr=$wrapper_stderr"
  fi
  /bin/rm -rf "$case_root" "$native_root" "$entry"
}

_run_unlink_fast_path_case() {
  local case_root="$WORK_DIR/unlink-fast-path" target="$WORK_DIR/unlink-fast-target"
  local entry_dir="$WORK_DIR/unlink-fast-bin"
  local link="$case_root/link" entry="$entry_dir/unlink" status stderr
  mkdir -p "$case_root" "$target" "$entry_dir"
  ln -s "$target" "$link"
  ln -s "$REPO_DIR/rm_wrapper.sh" "$entry"
  set +e
  stderr=$(_with_timeout env -i HOME="$TEST_HOME" PATH=/bin:/usr/bin /bin/bash "$entry" "$link" 2>&1)
  status=$?
  set -e
  if [[ "$status" == 0 && ! -L "$link" && -d "$target" ]]; then
    _pass "unlink non-AI fast path uses the platform binary"
  else
    _fail "unlink non-AI fast path: status=$status link=$([[ -L "$link" ]] && printf present || printf absent) target=$([[ -d "$target" ]] && printf present || printf absent) stderr=$stderr"
  fi
}

for command_name in unlink rmdir; do
  for slash in plain slash; do
    _run_entrypoint_case "$command_name" "$slash"
  done
done
_run_unlink_fast_path_case

if [[ $FAILURES -ne 0 ]]; then
  printf '%s link entrypoint test(s) failed.\n' "$FAILURES"
  exit 1
fi
printf 'All link entrypoint tests passed.\n'

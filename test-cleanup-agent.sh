#!/bin/bash
# Contract tests for the cleanup LaunchAgent: the plist install.sh ships must keep
# its diagnostic stream somewhere that survives until someone looks at it, and must run
# the ai-trash-cleanup that install.sh actually installed.
#
# The shipped template used to point StandardErrorPath at /tmp/ai-trash-cleanup.err,
# so a failed purge left nothing behind once the temp directory was cleared. It also
# hard-coded /usr/local/bin/ai-trash-cleanup, a file that does not exist when install.sh
# chose /opt/homebrew/bin. These tests drive the real installer entry point
# (scripts/install-cleanup-agent.sh) and read the plist it writes, the same file
# launchd loads.
#
# Usage: bash test-cleanup-agent.sh   (macOS or Linux, no sudo, never touches launchd)
# Work files live under $HOME, not /tmp, which the rm wrapper treats as disposable.

set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPO_DIR=$(pwd)
INSTALLER="$REPO_DIR/scripts/install-cleanup-agent.sh"
TEMPLATE="$REPO_DIR/com.ai-trash.cleanup.plist"
WORK_DIR="$HOME/ai-trash-cleanup-agent-test-$$"
FAILURES=0

mkdir -p "$WORK_DIR"
trap '/bin/rm -rf "$WORK_DIR"' EXIT

_pass() { printf 'PASS %s\n' "$*"; }
_fail() { printf 'FAIL %s\n' "$*"; FAILURES=$((FAILURES + 1)); }

# Print one top-level key of an XML plist (empty when the key is absent, non-zero
# when the file is not a valid plist). plistlib is the parser launchd's own format
# is defined against and exists on every platform this suite runs on.
_plist_key() {
  python3 - "$1" "$2" <<'PY'
import plistlib
import sys

with open(sys.argv[1], 'rb') as handle:
    document = plistlib.load(handle)
value = document.get(sys.argv[2], '')
if isinstance(value, list):
    value = '\n'.join(value)
print(value)
PY
}

# Print ProgramArguments[<index>] of an XML plist (non-zero when the file is not a
# valid plist or the array is too short).
_plist_argument() {
  python3 - "$1" "$2" <<'PY'
import plistlib
import sys

with open(sys.argv[1], 'rb') as handle:
    document = plistlib.load(handle)
print(document['ProgramArguments'][int(sys.argv[2])])
PY
}

# Path is under storage the OS or a cleaner may empty before triage.
_is_temporary() {
  case "$1" in
    /tmp | /tmp/* | /private/tmp | /private/tmp/* | /var/tmp | /var/tmp/* | /private/var/tmp/* | /dev/null) return 0 ;;
    *) return 1 ;;
  esac
}

# Usage: _run_installer <stderr-file> <home> [KEY=VALUE ...]
# Prints the installer's stdout; its stderr is kept in <stderr-file> so a failing
# assertion can show why the installer refused or died.
_run_installer() {
  local stderr_file="$1" home="$2"; shift 2
  env -u AI_TRASH_AGENT_DIR -u AI_TRASH_LOG_DIR -u AI_TRASH_BIN_DIR HOME="$home" "$@" bash "$INSTALLER" 2>"$stderr_file"
}

# ─── The checked-in template ───────────────────────────────────────────

template_stderr=$(_plist_key "$TEMPLATE" StandardErrorPath 2>&1) || template_stderr="UNPARSEABLE: $template_stderr"
if [[ -z "$template_stderr" ]]; then
  _fail "template: StandardErrorPath is unset, so launchd keeps no diagnostic stream"
elif _is_temporary "$template_stderr"; then
  _fail "template: StandardErrorPath is temporary storage: $template_stderr"
else
  _pass "template: StandardErrorPath is neither unset nor temporary ($template_stderr)"
fi

# ─── Default install: HOME-derived agent and log locations ─────────────

home1="$WORK_DIR/home1"
mkdir -p "$home1"
set +e
out1=$(_run_installer "$WORK_DIR/default.err" "$home1")
rc1=$?
set -e
expected_plist="$home1/Library/LaunchAgents/com.ai-trash.cleanup.plist"
expected_logdir="$home1/Library/Logs/ai-trash"

if [[ "$rc1" == 0 && "$out1" == "$expected_plist" && -f "$expected_plist" ]]; then
  _pass "default install: writes $expected_plist and prints that path"
else
  _fail "default install: rc=$rc1 stdout='$out1' stderr='$(cat "$WORK_DIR/default.err")'"
fi

if [[ -f "$expected_plist" ]]; then
  rendered_stderr=$(_plist_key "$expected_plist" StandardErrorPath 2>&1 || true)
  if [[ "$rendered_stderr" == "$expected_logdir/cleanup.err" ]]; then
    _pass "default install: StandardErrorPath is $rendered_stderr"
  else
    _fail "default install: StandardErrorPath='$rendered_stderr', want '$expected_logdir/cleanup.err'"
  fi
  if _is_temporary "$rendered_stderr"; then
    _fail "default install: rendered StandardErrorPath is temporary storage"
  else
    _pass "default install: rendered StandardErrorPath is not temporary storage"
  fi
  if grep -q '__[A-Z_]*__' "$expected_plist"; then
    _fail "default install: unreplaced placeholder left in the plist"
  else
    _pass "default install: no template placeholder survives rendering"
  fi
  if [[ "$(_plist_key "$expected_plist" Label)" == "com.ai-trash.cleanup" \
     && "$(_plist_key "$expected_plist" StartInterval)" == "$(_plist_key "$TEMPLATE" StartInterval)" \
     && "$(_plist_argument "$expected_plist" 0)" == "$(_plist_argument "$TEMPLATE" 0)" ]]; then
    _pass "default install: Label, StartInterval and the interpreter carry through unchanged"
  else
    _fail "default install: rendering altered Label, StartInterval or the interpreter"
  fi
  # With AI_TRASH_BIN_DIR unset the agent keeps pointing at the historical location.
  default_program=$(_plist_argument "$expected_plist" 1 2>&1 || true)
  if [[ "$default_program" == "/usr/local/bin/ai-trash-cleanup" ]]; then
    _pass "default install: ProgramArguments[1] defaults to /usr/local/bin/ai-trash-cleanup"
  else
    _fail "default install: ProgramArguments[1]='$default_program', want '/usr/local/bin/ai-trash-cleanup'"
  fi
fi

# launchd opens StandardErrorPath but never creates its parent directory.
if [[ -d "$expected_logdir" ]]; then
  _pass "default install: created the log directory launchd will not create"
else
  _fail "default install: log directory $expected_logdir does not exist"
fi

# ─── Re-install keeps existing evidence ────────────────────────────────

mkdir -p "$expected_logdir"
printf 'earlier failure line\n' > "$expected_logdir/cleanup.err"
set +e
_run_installer "$WORK_DIR/reinstall.err" "$home1" >"$WORK_DIR/reinstall.out"
rc_reinstall=$?
set -e
if [[ "$rc_reinstall" == 0 && "$(cat "$expected_logdir/cleanup.err")" == "earlier failure line" ]]; then
  _pass "re-install: an existing log is left untouched"
else
  _fail "re-install: rc=$rc_reinstall log='$(cat "$expected_logdir/cleanup.err")' stderr='$(cat "$WORK_DIR/reinstall.err")'"
fi

# ─── Overrides, and a path the XML must escape ─────────────────────────

odd_home="$WORK_DIR/R&D <odd> home"
mkdir -p "$odd_home"
odd_agents="$WORK_DIR/agents & co"
odd_logs="$WORK_DIR/logs <x> & y"
set +e
_run_installer "$WORK_DIR/odd.err" "$odd_home" AI_TRASH_AGENT_DIR="$odd_agents" AI_TRASH_LOG_DIR="$odd_logs" >"$WORK_DIR/odd.out"
rc_odd=$?
set -e
if [[ "$rc_odd" == 0 && -f "$odd_agents/com.ai-trash.cleanup.plist" ]]; then
  odd_stderr=$(_plist_key "$odd_agents/com.ai-trash.cleanup.plist" StandardErrorPath 2>&1 || true)
  if [[ "$odd_stderr" == "$odd_logs/cleanup.err" ]]; then
    _pass "overrides: a directory containing '&', '<' and spaces round-trips through the plist"
  else
    _fail "overrides: StandardErrorPath='$odd_stderr', want '$odd_logs/cleanup.err'"
  fi
  if [[ -d "$odd_logs" ]]; then
    _pass "overrides: created the overridden log directory"
  else
    _fail "overrides: overridden log directory was not created"
  fi
else
  _fail "overrides: rc=$rc_odd stderr='$(cat "$WORK_DIR/odd.err")'"
fi

# ─── The program path follows the directory install.sh installed into ──

# Usage: _expect_program <description> <bin-dir> <want-ProgramArguments[1]>
# Installs with AI_TRASH_BIN_DIR=<bin-dir> into a fresh agent directory and checks the
# program launchd will run, parsed back out of the written plist.
_bin_case=0
_expect_program() {
  local description="$1" bindir="$2" want="$3" agents got rc
  _bin_case=$((_bin_case + 1))
  agents="$WORK_DIR/agents-bin-$_bin_case"
  set +e
  _run_installer "$WORK_DIR/bin-$_bin_case.err" "$home1" AI_TRASH_AGENT_DIR="$agents" AI_TRASH_LOG_DIR="$WORK_DIR/logs-ok" AI_TRASH_BIN_DIR="$bindir" >"$WORK_DIR/bin-$_bin_case.out"
  rc=$?
  set -e
  if [[ "$rc" != 0 || ! -f "$agents/com.ai-trash.cleanup.plist" ]]; then
    _fail "$description: rc=$rc stderr='$(cat "$WORK_DIR/bin-$_bin_case.err")'"
    return
  fi
  got=$(_plist_argument "$agents/com.ai-trash.cleanup.plist" 1 2>&1 || true)
  if [[ "$got" == "$want" ]]; then
    _pass "$description: ProgramArguments[1] is $got"
  else
    _fail "$description: ProgramArguments[1]='$got', want '$want'"
  fi
  got=$(_plist_key "$agents/com.ai-trash.cleanup.plist" StandardErrorPath 2>&1 || true)
  if [[ "$got" == "$WORK_DIR/logs-ok/cleanup.err" ]]; then
    _pass "$description: StandardErrorPath is still $got"
  else
    _fail "$description: StandardErrorPath='$got', want '$WORK_DIR/logs-ok/cleanup.err'"
  fi
  # A directory whose own name looks like a placeholder makes the survival grep
  # meaningless; the two exact-value assertions above are what cover that case.
  if [[ "$bindir" == *__[A-Z]*__* ]]; then
    return
  fi
  if grep -q '__[A-Z_]*__' "$agents/com.ai-trash.cleanup.plist"; then
    _fail "$description: unreplaced placeholder left in the plist"
  else
    _pass "$description: no template placeholder survives rendering"
  fi
}

_expect_program "homebrew bin directory" "/opt/homebrew/bin" "/opt/homebrew/bin/ai-trash-cleanup"
_expect_program "a bin directory containing '&', '<' and spaces" "$WORK_DIR/bin & co <x>/bin" "$WORK_DIR/bin & co <x>/bin/ai-trash-cleanup"
# A value is substituted once, in one pass: text in it that looks like another
# placeholder is a directory name, not something to substitute again.
_expect_program "a bin directory named like a placeholder" "$WORK_DIR/__LOG_DIRECTORY__/bin" "$WORK_DIR/__LOG_DIRECTORY__/bin/ai-trash-cleanup"

# ─── Fail-safe: refuse a destination that cannot hold evidence ─────────

# The installer's refusal is exit 2 with a message. Any other non-zero code (127 for
# a missing script, 1 for a crash) is a different failure and must not count.
# Usage: _expect_refusal <description> <agent-dir> <log-dir> [KEY=VALUE ...]
_expect_refusal() {
  local description="$1" agents="$2" logs="$3" rc
  shift 3
  set +e
  _run_installer "$WORK_DIR/refuse.err" "$home1" AI_TRASH_AGENT_DIR="$agents" AI_TRASH_LOG_DIR="$logs" "$@" >"$WORK_DIR/refuse.out"
  rc=$?
  set -e
  if [[ "$rc" == 2 && ! -e "$agents/com.ai-trash.cleanup.plist" && -s "$WORK_DIR/refuse.err" ]]; then
    _pass "refuses $description (rc=$rc: $(head -1 "$WORK_DIR/refuse.err"))"
  else
    _fail "$description: rc=$rc, plist written=$([[ -e "$agents/com.ai-trash.cleanup.plist" ]] && echo yes || echo no), stderr='$(cat "$WORK_DIR/refuse.err")'"
  fi
}

_expect_refusal "a relative log directory" "$WORK_DIR/agents-rel" "relative/logs"
_expect_refusal "a /tmp log directory" "$WORK_DIR/agents-tmp" "/tmp/ai-trash-logs"
_expect_refusal "a /private/tmp log directory" "$WORK_DIR/agents-ptmp" "/private/tmp/ai-trash-logs"
_expect_refusal "an empty log directory" "$WORK_DIR/agents-empty" ""

# The program path is as fatal as the log path: launchd fails the job every interval
# when it cannot find the script, so an unusable value is refused, never rendered.
_expect_refusal "an empty bin directory" "$WORK_DIR/agents-bin-empty" "$WORK_DIR/logs-ok" AI_TRASH_BIN_DIR=
_expect_refusal "a relative bin directory" "$WORK_DIR/agents-bin-rel" "$WORK_DIR/logs-ok" AI_TRASH_BIN_DIR=relative/bin
_expect_refusal "a bin directory with a newline" "$WORK_DIR/agents-bin-nl" "$WORK_DIR/logs-ok" "AI_TRASH_BIN_DIR=$WORK_DIR/bin
injected"

# ─── install.sh routes the plist through the renderer ──────────────────

# The complete writable-prefix installer path is exercised by test_install.py. Keep this
# structural assertion beside the renderer contracts so a future installer rewrite cannot
# bypass rendering and copy the placeholder-bearing template verbatim.
if grep -q 'scripts/install-cleanup-agent.sh' "$REPO_DIR/install.sh" \
   && ! grep -Eq 'cp[[:space:]].*com\.ai-trash\.cleanup\.plist' "$REPO_DIR/install.sh"; then
  _pass "install.sh: renders the cleanup plist through scripts/install-cleanup-agent.sh, no verbatim copy"
else
  _fail "install.sh: does not route the cleanup plist through scripts/install-cleanup-agent.sh, or still copies the template verbatim"
fi

# The renderer only helps if install.sh tells it where it installed: without this the
# agent silently falls back to /usr/local/bin whatever $BIN was.
bin_renderer_pattern="AI_TRASH_BIN_DIR=\"\\\$BIN\"[[:space:]]+bash[[:space:]].*scripts/install-cleanup-agent\\.sh"
if grep -Eq "$bin_renderer_pattern" "$REPO_DIR/install.sh"; then
  _pass "install.sh: passes its chosen bin directory to the renderer as AI_TRASH_BIN_DIR"
else
  _fail "install.sh: does not pass AI_TRASH_BIN_DIR=\"\$BIN\" on the scripts/install-cleanup-agent.sh call"
fi

# ─── Summary ───────────────────────────────────────────────────────────

echo ""
if [[ $FAILURES -eq 0 ]]; then
  echo "All cleanup-agent tests passed."
else
  echo "$FAILURES cleanup-agent test(s) failed."
  exit 1
fi

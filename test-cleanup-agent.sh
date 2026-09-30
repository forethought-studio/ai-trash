#!/bin/bash
# Contract tests for the cleanup LaunchAgent: the plist install.sh ships must keep
# its diagnostic stream somewhere that survives until someone looks at it.
#
# The shipped template used to point StandardErrorPath at /tmp/ai-trash-cleanup.err,
# so a failed purge left nothing behind once the temp directory was cleared. These
# tests drive the real installer entry point (scripts/install-cleanup-agent.sh) and
# read the plist it writes, the same file launchd loads.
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
  env -u AI_TRASH_AGENT_DIR -u AI_TRASH_LOG_DIR HOME="$home" "$@" bash "$INSTALLER" 2>"$stderr_file"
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
     && "$(_plist_key "$expected_plist" ProgramArguments)" == "$(_plist_key "$TEMPLATE" ProgramArguments)" \
     && "$(_plist_key "$expected_plist" StartInterval)" == "$(_plist_key "$TEMPLATE" StartInterval)" ]]; then
    _pass "default install: Label, ProgramArguments and StartInterval carry through unchanged"
  else
    _fail "default install: rendering altered Label, ProgramArguments or StartInterval"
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

# ─── Fail-safe: refuse a destination that cannot hold evidence ─────────

# The installer's refusal is exit 2 with a message. Any other non-zero code (127 for
# a missing script, 1 for a crash) is a different failure and must not count.
# Usage: _expect_refusal <description> <agent-dir> <log-dir>
_expect_refusal() {
  local description="$1" agents="$2" logs="$3" rc
  set +e
  _run_installer "$WORK_DIR/refuse.err" "$home1" AI_TRASH_AGENT_DIR="$agents" AI_TRASH_LOG_DIR="$logs" >"$WORK_DIR/refuse.out"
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

# ─── install.sh routes the plist through the renderer ──────────────────

# install.sh needs sudo to place binaries, so it cannot run here. What it must not do
# is copy the template to LaunchAgents verbatim, which would install the unrendered
# placeholder as a literal path launchd cannot use.
if grep -q 'scripts/install-cleanup-agent.sh' "$REPO_DIR/install.sh" \
   && ! grep -Eq 'cp[[:space:]].*com\.ai-trash\.cleanup\.plist' "$REPO_DIR/install.sh"; then
  _pass "install.sh: renders the cleanup plist through scripts/install-cleanup-agent.sh, no verbatim copy"
else
  _fail "install.sh: does not route the cleanup plist through scripts/install-cleanup-agent.sh, or still copies the template verbatim"
fi

# ─── Summary ───────────────────────────────────────────────────────────

echo ""
if [[ $FAILURES -eq 0 ]]; then
  echo "All cleanup-agent tests passed."
else
  echo "$FAILURES cleanup-agent test(s) failed."
  exit 1
fi

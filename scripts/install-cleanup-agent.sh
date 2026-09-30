#!/bin/bash
# install-cleanup-agent.sh -- render the cleanup LaunchAgent plist and write it.
#
# Renders com.ai-trash.cleanup.plist (the template beside this script's parent
# directory) with the log directory filled in, creates that directory, and writes the
# plist into the LaunchAgents directory. It prints the written plist's path on stdout.
# It never talks to launchd: install.sh owns the bootout/bootstrap sequence, which
# keeps this script testable without a session that can load agents.
#
# Why a renderer at all: launchd expands neither variables nor "~" in
# StandardErrorPath, and the log must live in the user's own Library. The template
# used to hard-code /tmp/ai-trash-cleanup.err, so a failed purge left no record once
# /tmp was cleared.
#
# Environment (both optional, both must be absolute when set):
#   AI_TRASH_AGENT_DIR  where the plist is written   (default ~/Library/LaunchAgents)
#   AI_TRASH_LOG_DIR    where the log is kept        (default ~/Library/Logs/ai-trash)
#
# Exit codes: 0 installed; 2 refused a destination that cannot hold evidence (relative,
# empty, or temporary storage) or an unusable template; anything else is an I/O failure
# reported by the failing command.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/../com.ai-trash.cleanup.plist"
PLACEHOLDER="__LOG_DIRECTORY__"
AGENT_LABEL="com.ai-trash.cleanup"

_refuse() {
  echo "install-cleanup-agent: $*" >&2
  exit 2
}

# A directory that is set, absolute, newline-free and not temporary storage.
_require_durable_directory() {
  local name="$1" value="$2"
  [[ -n "$value" ]] || _refuse "$name is empty; give an absolute directory or unset it for the default"
  [[ "$value" == /* ]] || _refuse "$name must be an absolute path, got '$value' (launchd does no ~ or relative expansion)"
  [[ "$value" != *$'\n'* ]] || _refuse "$name must not contain a newline"
  case "$value" in
    /tmp | /tmp/* | /private/tmp | /private/tmp/* | /var/tmp | /var/tmp/* | /private/var/tmp | /private/var/tmp/*)
      _refuse "$name is temporary storage ($value); the log would not survive until someone looks at it" ;;
  esac
}

# Escape the characters XML text cannot carry. sed, not ${var//&/&amp;}: bash 5.2 gives
# "&" in a substitution replacement the meaning "the matched text", bash 3.2 does not.
_xml_escape() {
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'
}

[[ -n "${HOME:-}" ]] || _refuse "HOME is unset, so the default agent and log locations cannot be derived"
# ${VAR-default}, not ${VAR:-default}: an explicitly empty override is a mistake to
# report, not a request for the default.
AGENT_DIR="${AI_TRASH_AGENT_DIR-$HOME/Library/LaunchAgents}"
LOG_DIR="${AI_TRASH_LOG_DIR-$HOME/Library/Logs/ai-trash}"

[[ -n "$AGENT_DIR" && "$AGENT_DIR" == /* ]] || _refuse "AI_TRASH_AGENT_DIR must be an absolute path, got '$AGENT_DIR'"
_require_durable_directory AI_TRASH_LOG_DIR "$LOG_DIR"
[[ -f "$TEMPLATE" ]] || _refuse "template not found: $TEMPLATE"
grep -q "$PLACEHOLDER" "$TEMPLATE" || _refuse "template has no $PLACEHOLDER placeholder, so it cannot route the log: $TEMPLATE"

escaped_log_dir=$(_xml_escape "$LOG_DIR")
mkdir -p "$AGENT_DIR" "$LOG_DIR"
PLIST="$AGENT_DIR/$AGENT_LABEL.plist"

# Render line by line with parameter expansion: the path never passes through a
# regex replacement, so no character in it can be read as a sed or pattern operator.
# Write to a sibling temp file and rename, so a crash never leaves a half-written
# plist in the directory launchd loads from.
rendered="$PLIST.$$.tmp"
trap '/bin/rm -f "$rendered"' EXIT
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" == *"$PLACEHOLDER"* ]]; then
    line="${line%%"$PLACEHOLDER"*}${escaped_log_dir}${line#*"$PLACEHOLDER"}"
  fi
  printf '%s\n' "$line"
done < "$TEMPLATE" > "$rendered"

mv "$rendered" "$PLIST"
printf '%s\n' "$PLIST"

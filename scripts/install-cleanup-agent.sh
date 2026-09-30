#!/bin/bash
# install-cleanup-agent.sh -- render the cleanup LaunchAgent plist and write it.
#
# Renders com.ai-trash.cleanup.plist (the template beside this script's parent
# directory) with the bin and log directories filled in, creates the log directory, and
# writes the plist into the LaunchAgents directory. It prints the written plist's path
# on stdout. It never talks to launchd: install.sh owns the bootout/bootstrap sequence,
# which keeps this script testable without a session that can load agents.
#
# Why a renderer at all: launchd expands neither variables nor "~" in
# StandardErrorPath, and the log must live in the user's own Library. The template
# used to hard-code /tmp/ai-trash-cleanup.err, so a failed purge left no record once
# /tmp was cleared. It also hard-coded /usr/local/bin/ai-trash-cleanup, which does not
# exist when install.sh chose /opt/homebrew/bin, so launchd failed the job every
# interval.
#
# Environment (all optional, all must be absolute when set):
#   AI_TRASH_AGENT_DIR  where the plist is written   (default ~/Library/LaunchAgents)
#   AI_TRASH_LOG_DIR    where the log is kept        (default ~/Library/Logs/ai-trash)
#   AI_TRASH_BIN_DIR    where ai-trash-cleanup lives (default /usr/local/bin; install.sh
#                       passes the directory it installed into)
#
# Exit codes: 0 installed; 2 refused a destination that cannot hold evidence or a
# program path launchd cannot run (relative or empty; a log in temporary storage) or an
# unusable template; anything else is an I/O failure reported by the failing command.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/../com.ai-trash.cleanup.plist"
LOG_PLACEHOLDER="__LOG_DIRECTORY__"
BIN_PLACEHOLDER="__BIN_DIRECTORY__"
AGENT_LABEL="com.ai-trash.cleanup"

_refuse() {
  echo "install-cleanup-agent: $*" >&2
  exit 2
}

# A directory that is set, absolute and newline-free: the only shape launchd can use.
_require_absolute_directory() {
  local name="$1" value="$2"
  [[ -n "$value" ]] || _refuse "$name is empty; give an absolute directory or unset it for the default"
  [[ "$value" == /* ]] || _refuse "$name must be an absolute path, got '$value' (launchd does no ~ or relative expansion)"
  [[ "$value" != *$'\n'* ]] || _refuse "$name must not contain a newline"
}

# An absolute directory that is also not temporary storage.
_require_durable_directory() {
  local name="$1" value="$2"
  _require_absolute_directory "$name" "$value"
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
BIN_DIR="${AI_TRASH_BIN_DIR-/usr/local/bin}"

[[ -n "$AGENT_DIR" && "$AGENT_DIR" == /* ]] || _refuse "AI_TRASH_AGENT_DIR must be an absolute path, got '$AGENT_DIR'"
_require_durable_directory AI_TRASH_LOG_DIR "$LOG_DIR"
_require_absolute_directory AI_TRASH_BIN_DIR "$BIN_DIR"
[[ -f "$TEMPLATE" ]] || _refuse "template not found: $TEMPLATE"
grep -q "$LOG_PLACEHOLDER" "$TEMPLATE" || _refuse "template has no $LOG_PLACEHOLDER placeholder, so it cannot route the log: $TEMPLATE"
grep -q "$BIN_PLACEHOLDER" "$TEMPLATE" || _refuse "template has no $BIN_PLACEHOLDER placeholder, so it cannot point at the installed script: $TEMPLATE"

# Placeholders and their XML-escaped values, index for index.
PLACEHOLDERS=("$LOG_PLACEHOLDER" "$BIN_PLACEHOLDER")
VALUES=("$(_xml_escape "$LOG_DIR")" "$(_xml_escape "$BIN_DIR")")
mkdir -p "$AGENT_DIR" "$LOG_DIR"
PLIST="$AGENT_DIR/$AGENT_LABEL.plist"

# Print one template line with every placeholder replaced. Single pass, leftmost
# placeholder first, over the not-yet-consumed rest of the line: a value is emitted
# and never rescanned, so a directory whose name happens to contain another
# placeholder's text is still just a directory name.
_render_line() {
  local rest="$1" out="" head best_head="" best i
  while :; do
    best=-1
    for i in "${!PLACEHOLDERS[@]}"; do
      head="${rest%%"${PLACEHOLDERS[i]}"*}"
      [[ "$head" != "$rest" ]] || continue
      if (( best < 0 || ${#head} < ${#best_head} )); then
        best=$i
        best_head=$head
      fi
    done
    (( best >= 0 )) || break
    out="$out$best_head${VALUES[best]}"
    rest="${rest#"$best_head${PLACEHOLDERS[best]}"}"
  done
  printf '%s\n' "$out$rest"
}

# Render line by line with parameter expansion: a path never passes through a
# regex replacement, so no character in it can be read as a sed or pattern operator.
# Write to a sibling temp file and rename, so a crash never leaves a half-written
# plist in the directory launchd loads from.
rendered="$PLIST.$$.tmp"
trap '/bin/rm -f "$rendered"' EXIT
while IFS= read -r line || [[ -n "$line" ]]; do
  _render_line "$line"
done < "$TEMPLATE" > "$rendered"

mv "$rendered" "$PLIST"
printf '%s\n' "$PLIST"

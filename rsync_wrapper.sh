#!/bin/bash
# rsync_wrapper.sh – transparent rsync replacement that preserves AI rsync changes
#
# For AI callers, rsync commands that can delete destination files are run with
# rsync's backup mechanism enabled. Backups are imported into ai-trash after
# rsync exits, so overwritten and deleted destination files can be restored.

# ── Close inherited pipe/socket fds >= 3 before any subshell (hang-prevention) ──
# See git_wrapper.sh for the full rationale: leaked caller fds (brew or AI-agent
# pipes) inherited into our $(...)/<(...) subshells make command substitution
# block forever on an EOF that never arrives. We close every inherited PIPE or
# SOCKET fd >= 3 (no fixed ceiling); regular files and devices -- including bash's
# own script descriptor, fd 255 -- are left open, since only pipes/sockets can
# deadlock a reader. Real rsync uses only stdio.
if [[ -d /dev/fd ]]; then
  for _aitfd in /dev/fd/*; do
    _aitfd=${_aitfd##*/}
    case "$_aitfd" in ''|*[!0-9]*) continue ;; esac
    (( _aitfd >= 3 )) || continue
    if [[ -p "/dev/fd/$_aitfd" || -S "/dev/fd/$_aitfd" ]]; then
      eval "exec ${_aitfd}>&-" 2>/dev/null || true
    fi
  done
  unset _aitfd
else
  # No /dev/fd (rare on macOS/Linux): bounded numeric close that stops below
  # bash's script descriptor (255) so we never clobber it.
  for (( _aitfd = 3; _aitfd < 250; _aitfd++ )); do
    eval "exec ${_aitfd}>&-" 2>/dev/null || true
  done
  unset _aitfd
fi

# Homebrew bypass: brew shells out to rsync during fetch/extract. We have
# nothing to trash for brew operations, and the wrapper's $(...) subshells
# can deadlock when brew's coordination FDs are inherited (see git_wrapper
# for the original incident). Short-circuit before any subshell, library
# source, or filesystem walk runs.
# HOMEBREW_BREW_FILE and HOMEBREW_LIBRARY are set only when brew itself
# invokes a subprocess. HOMEBREW_PREFIX, HOMEBREW_CELLAR, and
# HOMEBREW_REPOSITORY are exported by `brew shellenv` in every interactive
# shell on a brew host, so they are NOT brew-origin signals.
if [[ -n "${HOMEBREW_BREW_FILE:-}" || -n "${HOMEBREW_LIBRARY:-}" ]]; then
  for _r in /opt/homebrew/bin/rsync /usr/local/bin/rsync /usr/bin/rsync /bin/rsync; do
    [[ -x "$_r" && ! -L "$_r" ]] && exec "$_r" "$@"
  done
  _wp_self="${BASH_SOURCE[0]}"
  while [[ -L "$_wp_self" ]]; do _wp_self=$(readlink "$_wp_self"); done
  _self_dir=$(cd "$(dirname "$_wp_self")" 2>/dev/null && pwd)
  PATH=$(printf '%s' "$PATH" | tr ':' '\n' | grep -vxF "$_self_dir" | paste -sd: -)
  exec rsync "$@"
fi

# Source shared library (same directory as this script, resolve symlinks)
_WRAPPER_PATH="${BASH_SOURCE[0]}"
while [[ -L "$_WRAPPER_PATH" ]]; do _WRAPPER_PATH=$(readlink "$_WRAPPER_PATH"); done
# shellcheck source=ai-trash-lib.sh
source "$(cd "$(dirname "$_WRAPPER_PATH")" && pwd)/ai-trash-lib.sh"

# Recursion guard (belt + suspenders) — see _ait_recursion_guard in the library.
# Previously rsync resolved the real binary with only a basename skip and NO
# magic-byte check; the shared resolver below closes that gap. (The 2026-06-14
# stale ~/bin/rsync incident was a PATH-ordering problem, separate from this.)
_ait_recursion_guard aitrash-rsync rsync "$@"

REAL_CMD="rsync"

_rsync_option_takes_value() {
  case "$1" in
    --rsh|--rsync-path|--backup-dir|--suffix|--temp-dir|--partial-dir| \
    --compare-dest|--copy-dest|--link-dest|--files-from|--exclude-from| \
    --include-from|--filter|--out-format|--log-file|--log-file-format| \
    --password-file|--chmod|--chown|--usermap|--groupmap|--bwlimit| \
    --max-size|--min-size|--contimeout|--timeout|--info|--debug| \
    --stderr|--confine-root|--checksum-choice|--cc|--block-size| \
    --max-delete|--max-alloc|--modify-window|--compress-choice|--zc| \
    --compress-level|--zl|--compress-threads|--zt|--skip-compress| \
    --exclude|--include|--copy-as|--address|--port|--sockopts|--outbuf| \
    --remote-option|--early-input|--stop-after|--stop-at|--write-batch| \
    --only-write-batch|--read-batch|--protocol|--iconv|--checksum-seed)
      return 0 ;;
  esac
  return 1
}

# Read short-option clusters only up to a value-taking option: in -aebash,
# everything after e is its shell command, not additional options like -b.
# Sets RSYNC_HAS_USER_BACKUP and returns success if the next argv is a value.
_rsync_parse_short_options() {
  local remaining="${1#-}" option
  while [[ -n "$remaining" ]]; do
    option="${remaining:0:1}"
    remaining="${remaining:1}"
    case "$option" in
      b) RSYNC_HAS_USER_BACKUP=true ;;
      e|f|B|@|T|M) [[ -z "$remaining" ]]; return ;;
    esac
  done
  return 1
}

# Parse once so protection guards, operand discovery and option insertion agree
# on values and the end-of-options boundary. Arrays preserve original argv bytes.
_rsync_parse_args() {
  RSYNC_ARGS=("$@")
  OPERANDS=()
  BACKUP_INDEX=$#
  RSYNC_HAS_DELETE=false
  RSYNC_HAS_USER_BACKUP=false
  local state=options arg index=0
  for arg in "$@"; do
    case "$state" in
      value) state=options ;;
      operands) OPERANDS+=("$arg") ;;
      options)
        case "$arg" in
          --) BACKUP_INDEX=$index; state=operands ;;
          --backup|--no-backup|--backup-dir|--backup-dir=*) RSYNC_HAS_USER_BACKUP=true ;;
          --delete|--delete-*|--del) RSYNC_HAS_DELETE=true ;;
          --*) ;;
          -*) _rsync_parse_short_options "$arg" && state=value ;;
          *) OPERANDS+=("$arg") ;;
        esac
        _rsync_option_takes_value "$arg" && state=value ;;
    esac
    index=$(( index + 1 ))
  done
}

_rsync_is_remote_path() {
  local path="$1"
  [[ "$path" == rsync://* || "$path" == *::* ]] && return 0
  [[ "$path" == *:* && "$path" != /* ]] && return 0
  return 1
}

_rsync_abs_path() {
  local path="$1" dir base abs_dir
  if realpath -- "$path" 2>/dev/null; then
    return 0
  fi
  dir=$(dirname -- "$path")
  base=$(basename -- "$path")
  abs_dir=$(cd "$dir" 2>/dev/null && pwd) || return 1
  printf '%s/%s\n' "$abs_dir" "$base"
}

# Resolve the real rsync binary via the shared, magic-byte-filtered resolver.
REAL_RSYNC=$(_ait_resolve_real rsync) || exit 127

# openrsync (Apple's BSD clone, default on macOS 15+) is stricter than GNU
# rsync and fails with "fchownat: Operation not permitted" when --backup-dir
# is used with -a, since it tries to preserve ownership on backup files.
# We can't selectively disable -o for the backup copy only, so pass through.
_rsync_is_openrsync() {
  "$REAL_RSYNC" --version 2>&1 | head -1 | grep -qi openrsync
}

# ─── Guards ────────────────────────────────────────────────────────────
if [[ -z "$HOME" || "$HOME" == "/var/root" ]]; then
  exec "$REAL_RSYNC" "$@"
fi

if [[ -n "${APP_SANDBOX_CONTAINER_ID:-}" ]]; then
  exec "$REAL_RSYNC" "$@"
fi

if [[ "${RSYNC_PROTECTION:-true}" != true ]]; then
  exec "$REAL_RSYNC" "$@"
fi

if _rsync_is_openrsync; then
  exec "$REAL_RSYNC" "$@"
fi

if ! _is_ai_process; then
  exec "$REAL_RSYNC" "$@"
fi

_rsync_parse_args "$@"

if [[ "$RSYNC_HAS_USER_BACKUP" == true ]]; then
  exec "$REAL_RSYNC" "$@"
fi

if [[ "${RSYNC_PROTECT_ALL_LOCAL:-false}" != true && "$RSYNC_HAS_DELETE" != true ]]; then
  exec "$REAL_RSYNC" "$@"
fi

if [[ ${#OPERANDS[@]} -lt 2 ]]; then
  exec "$REAL_RSYNC" "$@"
fi

DEST_ARG="${OPERANDS[$(( ${#OPERANDS[@]} - 1 ))]}"
if _rsync_is_remote_path "$DEST_ARG"; then
  exec "$REAL_RSYNC" "$@"
fi

DEST_ABS=$(_rsync_abs_path "$DEST_ARG") || exec "$REAL_RSYNC" "$@"
DEST_IS_DIR=false
if [[ ${#OPERANDS[@]} -gt 2 || "$DEST_ARG" == */ || -d "$DEST_ARG" ]]; then
  DEST_IS_DIR=true
fi

RUN_ID="$(date -u +%Y%m%dT%H%M%SZ).$$.$RANDOM"
STAGING_BASE="${XDG_CACHE_HOME:-$HOME/.cache}/ai-trash/rsync-staging"
STAGING_DIR="$STAGING_BASE/$RUN_ID"
SUFFIX=".ai-trash-rsync-backup-$RUN_ID"

mkdir -p "$STAGING_DIR" 2>/dev/null || exec "$REAL_RSYNC" "$@"

# Inject protection while rsync is still parsing options. Keep it after the
# caller's options so our staging suffix retains precedence, and leave every
# original argument intact, including a literal -- used as an option value.
"$REAL_RSYNC" "${RSYNC_ARGS[@]:0:$BACKUP_INDEX}" \
  --backup --backup-dir="$STAGING_DIR" --suffix="$SUFFIX" \
  "${RSYNC_ARGS[@]:$BACKUP_INDEX}"
rsync_status=$?

import_rsync_backup_dir_to_ai_trash "$STAGING_DIR" "$DEST_ABS" "$DEST_IS_DIR" "$SUFFIX"
import_status=$?

if [[ $rsync_status -ne 0 ]]; then
  exit "$rsync_status"
fi
exit "$import_status"

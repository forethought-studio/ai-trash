#!/bin/bash
# uninstall.sh — remove ai-trash on macOS or Linux
set -euo pipefail

PLATFORM=$(uname -s)

_refuse() {
  echo "uninstall: $*" >&2
  exit 2
}

# Match the same BIN detection as install.sh
if [[ ${AI_TRASH_INSTALL_BIN+x} ]]; then
  [[ -n "$AI_TRASH_INSTALL_BIN" && "$AI_TRASH_INSTALL_BIN" == /* ]] \
    || _refuse "AI_TRASH_INSTALL_BIN must be an absolute path, got '$AI_TRASH_INSTALL_BIN'"
  [[ "$AI_TRASH_INSTALL_BIN" != *$'\n'* ]] \
    || _refuse "AI_TRASH_INSTALL_BIN must not contain a newline"
  BIN="$AI_TRASH_INSTALL_BIN"
  CANDIDATES=("$BIN")
else
  if [[ "$PLATFORM" == "Darwin" ]]; then
    CANDIDATES=(/opt/homebrew/bin /usr/local/bin)
  else
    CANDIDATES=(/usr/local/bin)
  fi

  BIN=""
  while IFS= read -r dir; do
    for c in "${CANDIDATES[@]}"; do
      if [[ "$dir" == "$c" && -d "$c" ]]; then
        BIN="$c"
        break 2
      fi
    done
  done < <(echo "$PATH" | tr ':' '\n')

  if [[ -z "$BIN" ]]; then
    if [[ -d /opt/homebrew/bin ]]; then
      BIN=/opt/homebrew/bin
    else
      BIN=/usr/local/bin
    fi
  fi
fi
[[ -d "$BIN" ]] || _refuse "install directory does not exist: $BIN"

_mutate_prefix() {
  local prefix="$1"
  shift
  if [[ -w "$prefix" ]]; then
    "$@"
  else
    sudo "$@"
  fi
}

echo "Uninstalling ai-trash..."

# ─── Cleanup scheduler ─────────────────────────────────────────────────

if [[ "$PLATFORM" == "Darwin" ]]; then
  AGENT_DIR="$HOME/Library/LaunchAgents"
  AGENT_LABEL="com.ai-trash.cleanup"
  AGENT_PLIST="$AGENT_DIR/${AGENT_LABEL}.plist"

  if [[ -f "$AGENT_PLIST" ]]; then
    launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || \
    launchctl unload "$AGENT_PLIST" 2>/dev/null || true
    /bin/rm -f "$AGENT_PLIST"
    echo "  LaunchAgent removed"
  fi

else
  # Linux: remove the cron job
  CRON_MARKER="# ai-trash-cleanup"
  if grep -qF "$CRON_MARKER" < <(crontab -l); then
    crontab -l 2>/dev/null | grep -vF "$CRON_MARKER" | crontab -
    echo "  cron job removed"
  fi
fi

# ─── Remove symlinks (only if they point to our wrappers) ──────────────

for cmd in rm rmdir unlink; do
  target=$(readlink "$BIN/$cmd" 2>/dev/null || true)
  if [[ "$target" == *rm_wrapper* ]]; then
    _mutate_prefix "$BIN" /bin/rm -f "$BIN/$cmd"
    echo "  removed $BIN/$cmd"
  fi
done

for cmd in git find rsync; do
  target=$(readlink "$BIN/$cmd" 2>/dev/null || true)
  if [[ "$target" == *"${cmd}_wrapper"* ]]; then
    _mutate_prefix "$BIN" /bin/rm -f "$BIN/$cmd"
    echo "  removed $BIN/$cmd"
  fi
done

# ─── Remove scripts ────────────────────────────────────────────────────

for f in ai-trash-lib.sh ai-trash-move rm_wrapper.sh git_wrapper.sh find_wrapper.sh rsync_wrapper.sh ai-trash-cleanup ai-trash check-path-shadows.sh; do
  if [[ -f "$BIN/$f" ]]; then
    _mutate_prefix "$BIN" /bin/rm -f "$BIN/$f"
    echo "  removed $BIN/$f"
  fi
done

# Restore backed-up wrapper if present
if [[ -f "$BIN/rm_wrapper_old.sh" ]]; then
  _mutate_prefix "$BIN" mv "$BIN/rm_wrapper_old.sh" "$BIN/rm"
  echo "  restored previous $BIN/rm"
fi

# Clean up stale ai-trash installs from other candidate directories
for c in "${CANDIDATES[@]}"; do
  [[ "$c" == "$BIN" ]] && continue
  if [[ -f "$c/rm_wrapper.sh" ]] && grep -q "ai-trash" "$c/rm_wrapper.sh" 2>/dev/null; then
    echo "  removing stale install from $c"
    for f in ai-trash-lib.sh ai-trash-move rm_wrapper.sh git_wrapper.sh find_wrapper.sh rsync_wrapper.sh ai-trash ai-trash-cleanup check-path-shadows.sh; do
      _mutate_prefix "$c" /bin/rm -f "$c/$f"
    done
    for cmd in rm rmdir unlink git find rsync; do
      target=$(readlink "$c/$cmd" 2>/dev/null || true)
      if [[ "$target" == *_wrapper* ]]; then
        _mutate_prefix "$c" /bin/rm -f "$c/$cmd"
      fi
    done
  fi
done

# ─── Done ──────────────────────────────────────────────────────────────

if [[ "$PLATFORM" == "Darwin" ]]; then
  TRASH_DIR="$HOME/.Trash"
else
  TRASH_DIR="$HOME/.local/share/Trash/ai-trash"
fi

echo ""
echo "Uninstalled. Your AI trash contents are still in $TRASH_DIR (run 'ai-trash list' to see them)."
echo "To remove them permanently: /bin/rm -rf $TRASH_DIR"

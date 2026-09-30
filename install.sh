#!/bin/bash
# install.sh — install ai-trash on macOS or Linux
set -euo pipefail

# ─── Remote install detection ──────────────────────────────────────────
# When run via: curl -fsSL https://raw.githubusercontent.com/.../install.sh | bash
# $BASH_SOURCE[0] is empty or /dev/stdin — download the repo and re-exec.
_SRC="${BASH_SOURCE[0]:-}"
if [[ -z "$_SRC" || "$_SRC" == "/dev/stdin" ]]; then
  echo "Downloading ai-trash..."
  _TMP=$(mktemp -d)
  # /bin/rm, not a bare `rm`: on a re-install our own wrapper is already on
  # PATH and would trash the download directory instead of deleting it.
  trap '/bin/rm -rf "$_TMP"' EXIT
  curl -fsSL https://github.com/forethought-studio/ai-trash/archive/refs/heads/main.tar.gz \
    | tar -xz -C "$_TMP" --strip-components=1
  exec bash "$_TMP/install.sh"
fi

PLATFORM=$(uname -s)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ─── Detect install prefix ─────────────────────────────────────────────

if [[ "$PLATFORM" == "Darwin" ]]; then
  # macOS candidates — PATH ordering decides which wins
  CANDIDATES=(/opt/homebrew/bin /usr/local/bin)
else
  CANDIDATES=(/usr/local/bin)
fi

# Walk PATH to find which candidate appears first
BIN=""
while IFS= read -r dir; do
  for c in "${CANDIDATES[@]}"; do
    if [[ "$dir" == "$c" && -d "$c" ]]; then
      BIN="$c"
      break 2
    fi
  done
done < <(echo "$PATH" | tr ':' '\n')

# Fallback if no candidate is in PATH
if [[ -z "$BIN" ]]; then
  if [[ -d /opt/homebrew/bin ]]; then
    BIN=/opt/homebrew/bin
  else
    BIN=/usr/local/bin
  fi
  echo "warning: neither /opt/homebrew/bin nor /usr/local/bin found in PATH."
  echo "         Installing to $BIN — add it to your PATH for rm to work."
fi

# ─── Preflight ─────────────────────────────────────────────────────────

# Check that $BIN comes before /bin in PATH
path_our=$(echo "$PATH" | tr ':' '\n' | grep -nx "$BIN"  | head -1 | cut -d: -f1)
path_bin=$(echo "$PATH" | tr ':' '\n' | grep -nx "/bin$" | head -1 | cut -d: -f1)
if [[ -n "$path_our" && -n "$path_bin" && "$path_our" -gt "$path_bin" ]]; then
  echo "warning: /bin appears before $BIN in your PATH."
  echo "         The rm override won't intercept calls until this is fixed."
fi

# ─── Install binaries ──────────────────────────────────────────────────

echo "Installing to $BIN (may prompt for sudo)..."

# Back up existing rm if it isn't already our wrapper
if [[ -f "$BIN/rm" && ! -L "$BIN/rm" ]]; then
  sudo cp "$BIN/rm" "$BIN/rm_wrapper_old.sh"
  echo "  backed up existing $BIN/rm → $BIN/rm_wrapper_old.sh"
fi

sudo cp "$SCRIPT_DIR/ai-trash-lib.sh"   "$BIN/ai-trash-lib.sh"
sudo cp "$SCRIPT_DIR/rm_wrapper.sh"    "$BIN/rm_wrapper.sh"
sudo cp "$SCRIPT_DIR/git_wrapper.sh"   "$BIN/git_wrapper.sh"
sudo cp "$SCRIPT_DIR/find_wrapper.sh"  "$BIN/find_wrapper.sh"
sudo cp "$SCRIPT_DIR/rsync_wrapper.sh" "$BIN/rsync_wrapper.sh"
sudo cp "$SCRIPT_DIR/ai-trash-cleanup" "$BIN/ai-trash-cleanup"
sudo cp "$SCRIPT_DIR/ai-trash"         "$BIN/ai-trash"
sudo cp "$SCRIPT_DIR/scripts/check-path-shadows.sh" "$BIN/check-path-shadows.sh"

sudo chmod 755 "$BIN/ai-trash-lib.sh" "$BIN/rm_wrapper.sh" "$BIN/git_wrapper.sh" \
  "$BIN/find_wrapper.sh" "$BIN/rsync_wrapper.sh" "$BIN/ai-trash-cleanup" "$BIN/ai-trash" \
  "$BIN/check-path-shadows.sh"

# Create rm, rmdir, and unlink symlinks
sudo ln -sf "$BIN/rm_wrapper.sh" "$BIN/rm"
sudo ln -sf "$BIN/rm_wrapper.sh" "$BIN/rmdir"
sudo ln -sf "$BIN/rm_wrapper.sh" "$BIN/unlink"

# Create git, find, and rsync symlinks
sudo ln -sf "$BIN/git_wrapper.sh" "$BIN/git"
sudo ln -sf "$BIN/find_wrapper.sh" "$BIN/find"
sudo ln -sf "$BIN/rsync_wrapper.sh" "$BIN/rsync"

echo "  ai-trash-lib.sh installed (shared library)"
echo "  rm_wrapper.sh installed"
echo "  $BIN/rm     → rm_wrapper.sh"
echo "  $BIN/rmdir  → rm_wrapper.sh"
echo "  $BIN/unlink → rm_wrapper.sh"
echo "  git_wrapper.sh installed"
echo "  $BIN/git    → git_wrapper.sh"
echo "  find_wrapper.sh installed"
echo "  $BIN/find   → find_wrapper.sh"
echo "  rsync_wrapper.sh installed"
echo "  $BIN/rsync  → rsync_wrapper.sh"
echo "  ai-trash-cleanup installed"
echo "  ai-trash installed"
echo "  check-path-shadows.sh installed (duplicate-wrapper scanner)"

# ─── Config ────────────────────────────────────────────────────────────

CONFIG_DIR="$HOME/.config/ai-trash"
CONFIG_FILE="$CONFIG_DIR/config.sh"

mkdir -p "$CONFIG_DIR"
# Your config is never overwritten, and no longer needs to be: the shipped
# bypass patterns and AI-detection lists live in ai-trash-lib.sh (replaced above
# on every upgrade), not in this template, so new defaults reach existing
# installs without the installer having to merge anything into a file you own.
if [[ ! -f "$CONFIG_FILE" ]]; then
  cp "$SCRIPT_DIR/config.default.sh" "$CONFIG_FILE"
  echo "  config installed → $CONFIG_FILE"
  echo "  (edit this file to customise which AI tools are protected)"
else
  echo "  config already exists, left untouched → $CONFIG_FILE"
  echo "  (shipped defaults still updated; see: ai-trash bypass-patterns / ai-trash detection)"
fi

# ─── Cleanup scheduler ─────────────────────────────────────────────────

if [[ "$PLATFORM" == "Darwin" ]]; then
  AGENT_LABEL="com.ai-trash.cleanup"

  # Render the plist from its template (launchd expands no $HOME or ~, and the
  # failure log must live in ~/Library/Logs/ai-trash, not /tmp), create the log
  # directory, and learn where the plist landed. AI_TRASH_BIN_DIR names the directory
  # ai-trash-cleanup was just copied into, so the agent runs that file and not a
  # hard-coded /usr/local/bin one. It refuses a destination that cannot hold evidence,
  # which aborts the install with its own message.
  AGENT_PLIST=$(AI_TRASH_BIN_DIR="$BIN" bash "$SCRIPT_DIR/scripts/install-cleanup-agent.sh")

  # Unload first in case of re-install
  launchctl unload "$AGENT_PLIST" 2>/dev/null || true
  launchctl bootout "gui/$(id -u)/$AGENT_LABEL" 2>/dev/null || true

  if launchctl bootstrap "gui/$(id -u)" "$AGENT_PLIST" 2>/dev/null ||
     launchctl load "$AGENT_PLIST" 2>/dev/null; then
    echo "  LaunchAgent loaded (runs every 6 hours, purges items >30 days old)"
  else
    echo "  LaunchAgent installed but not loaded (will activate on next login)"
  fi

else
  # Linux: install a cron job for the current user (runs every 6 hours)
  CRON_MARKER="# ai-trash-cleanup"
  CRON_LINE="0 */6 * * * $BIN/ai-trash-cleanup $CRON_MARKER"

  # Only add if not already present
  if crontab -l 2>/dev/null | grep -qF "$CRON_MARKER"; then
    echo "  cron job already installed (runs every 6 hours, purges items >30 days old)"
  else
    ( crontab -l 2>/dev/null; echo "$CRON_LINE" ) | crontab -
    echo "  cron job installed (runs every 6 hours, purges items >30 days old)"
  fi
fi

# ─── One-time PATH-shadow check ────────────────────────────────────────
# ai-trash places its wrappers early in PATH. If another tool already wraps
# one of these commands, the two can conflict (worst case, a wrapper-recursion
# CPU spin). Run a one-shot, read-only check now and warn if so. This changes
# nothing and schedules nothing; re-run anytime with check-path-shadows.sh.
_shadow_report=""
if ! _shadow_report=$(AI_TRASH_INSTALL_DIR="$BIN" bash "$BIN/check-path-shadows.sh" --dry-run 2>&1); then
  echo ""
  echo "warning: another command wrapper on your PATH may conflict with ai-trash:"
  printf '%s\n' "$_shadow_report" | sed 's/^/  /'
  echo "  ai-trash is installed and working; resolve the above to be safe."
  echo "  Re-check anytime with: check-path-shadows.sh"
fi

# ─── Done ──────────────────────────────────────────────────────────────

if [[ "$PLATFORM" == "Darwin" ]]; then
  TRASH_EXAMPLE="~/.Trash"
else
  TRASH_EXAMPLE="~/.local/share/Trash/ai-trash/"
fi

echo ""
echo "Done. AI-triggered deletions are now protected."
echo ""
echo "  rm myfile.txt           → moves to $TRASH_EXAMPLE (recoverable)"
echo "  git clean -fd           → snapshots files before cleaning"
echo "  git reset --hard        → snapshots changes before resetting"
echo "  rsync -a --delete       → backs up replaced/deleted destination files"
echo "  ai-trash list           → show everything in AI trash"
echo "  ai-trash restore <name> → restore to original location"
echo "  ai-trash empty          → permanently delete all AI trash"

# ─── Stale install cleanup ─────────────────────────────────────────────
# Remove any ai-trash wrappers left in other candidate directories.
for c in "${CANDIDATES[@]}"; do
  [[ "$c" == "$BIN" ]] && continue
  if [[ -f "$c/rm_wrapper.sh" ]] && grep -q "ai-trash" "$c/rm_wrapper.sh" 2>/dev/null; then
    echo "  removing stale install from $c"
    for f in ai-trash-lib.sh rm_wrapper.sh git_wrapper.sh find_wrapper.sh rsync_wrapper.sh ai-trash ai-trash-cleanup check-path-shadows.sh; do
      sudo /bin/rm -f "$c/$f"
    done
    for cmd in rm rmdir unlink git find rsync; do
      target=$(readlink "$c/$cmd" 2>/dev/null || true)
      if [[ "$target" == *_wrapper* ]]; then
        sudo /bin/rm -f "$c/$cmd"
      fi
    done
  fi
done

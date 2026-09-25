#!/bin/bash
# rm_wrapper.sh – transparent rm/rmdir/unlink replacement that routes files to ai-trash

# ── Close inherited pipe/socket fds >= 3 before any subshell (hang-prevention) ──
# See git_wrapper.sh for the full rationale: leaked caller fds (brew or AI-agent
# pipes) inherited into our $(...)/<(...) subshells make command substitution
# block forever on an EOF that never arrives. We close every inherited PIPE or
# SOCKET fd >= 3 (no fixed ceiling); regular files and devices -- including bash's
# own script descriptor, fd 255 -- are left open, since only pipes/sockets can
# deadlock a reader. Real rm/rmdir/unlink use only stdio.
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

# Homebrew bypass: brew shells out to rm during cleanup, uninstall, and
# formula scripts. We have nothing to trash for brew operations, and the
# wrapper's $(...) subshells can deadlock when brew's coordination FDs are
# inherited (see git_wrapper for the original incident). Short-circuit
# before any subshell, library source, or detection logic runs.
# HOMEBREW_BREW_FILE and HOMEBREW_LIBRARY are set only when brew itself
# invokes a subprocess. HOMEBREW_PREFIX/CELLAR/REPOSITORY are exported by
# `brew shellenv` in every interactive shell and are NOT brew-origin signals.
if [[ -n "${HOMEBREW_BREW_FILE:-}" || -n "${HOMEBREW_LIBRARY:-}" ]]; then
  case "${0##*/}" in
    rmdir*) exec /bin/rmdir "$@" ;;
    unlink) exec /bin/unlink "$@" ;;
    *)      exec /bin/rm "$@" ;;
  esac
fi

# ─── Fast path: skip library sourcing when clearly not AI ──────────────
# When no AI environment variables are set and mode is selective (default),
# bypass the entire library + process-tree detection. This cuts per-rm
# overhead from ~0.4s to ~0.01s for build tools (./configure, make) that
# call rm hundreds of times from a regular terminal.
#
# Tradeoff: standalone AI tools that ONLY set process names (not env vars)
# are not detected here. All major AI platforms set env vars and are caught.
# Set FAST_PATH=false in config to disable this and force full detection.
if [[ -n "${HOME:-}" && "$HOME" != "/var/root" ]] \
   && [[ -z "${APP_SANDBOX_CONTAINER_ID:-}" ]]; then
  case "${TERM_PROGRAM:-}" in
    cursor|vscode|windsurf|WarpTerminal) ;;
    *)
      if [[ "${CLAUDECODE:-}" != "1" ]] \
         && [[ "${CODEX_SANDBOX:-}" != "seatbelt" ]] \
         && [[ "${OPENCLAW_SHELL:-}" != "exec" ]]; then
        _cfg="${XDG_CONFIG_HOME:-$HOME/.config}/ai-trash/config.sh"
        if [[ ! -f "$_cfg" ]] || ! grep -qE 'MODE=.*safe|FAST_PATH=false' "$_cfg" 2>/dev/null; then
          case "${0##*/}" in
            rmdir*) exec /bin/rmdir "$@" ;;
            unlink) exec /bin/unlink "$@" ;;
            *) exec /bin/rm "$@" ;;
          esac
        fi
      fi
      ;;
  esac
fi

# Source shared library (same directory as this script, resolve symlinks)
_WRAPPER_PATH="${BASH_SOURCE[0]}"
while [[ -L "$_WRAPPER_PATH" ]]; do _WRAPPER_PATH=$(readlink "$_WRAPPER_PATH"); done
# shellcheck source=ai-trash-lib.sh
source "$(cd "$(dirname "$_WRAPPER_PATH")" && pwd)/ai-trash-lib.sh"

SCRIPT_NAME="${0##*/}"

# Recursion guard (belt + suspenders) — see _ait_recursion_guard in the library.
# rm/rmdir/unlink already exec hardcoded real binaries (/bin/rm, /bin/rmdir,
# /bin/unlink) and so cannot recurse into a wrapper by construction; the
# guard is kept for uniformity and as defense in depth (it bails to a real
# binary if depth ever runs away across a mixed wrapper chain). Derive the real
# command name so a break (rare) targets the right binary.
case "$SCRIPT_NAME" in
  rmdir*) _ait_recursion_guard aitrash-rm rmdir "$@" ;;
  unlink) _ait_recursion_guard aitrash-rm unlink "$@" ;;
  *)      _ait_recursion_guard aitrash-rm rm "$@" ;;
esac

# Determine the real command based on how we were called
case "$SCRIPT_NAME" in
  rmdir|rmdir_wrapper.sh|rmdir_wrapper)
    REAL_CMD="rmdir"
    ;;
  unlink)
    REAL_CMD="unlink"
    ;;
  *)
    REAL_CMD="rm"
    ;;
esac

# Guard: fall through to real rm/rmdir/unlink in non-user contexts
# (system launchd daemons where $HOME is unset or is root's home)
if [[ -z "$HOME" || "$HOME" == "/var/root" ]]; then
  if [[ "$REAL_CMD" == "unlink" ]]; then
    exec /bin/unlink "$@"
  else
    exec /bin/"$REAL_CMD" "$@"
  fi
fi

# Guard: macOS App Sandbox — pass through to real binary
if [[ -n "${APP_SANDBOX_CONTAINER_ID:-}" ]]; then
  if [[ "$REAL_CMD" == "unlink" ]]; then
    exec /bin/unlink "$@"
  else
    exec /bin/"$REAL_CMD" "$@"
  fi
fi

# selective (default) — non-AI calls pass straight through to /bin/rm unchanged
# safe                — non-AI calls route to the system Trash instead of /bin/rm
SAFE_PASSTHROUGH=false
if [[ "$MODE" == "safe" ]]; then
  if ! _is_ai_process; then
    SAFE_PASSTHROUGH=true
  fi
else
  if ! _is_ai_process; then
    if [[ "$REAL_CMD" == "unlink" ]]; then
      exec /bin/unlink "$@"
    else
      exec /bin/"$REAL_CMD" "$@"
    fi
  fi
fi

# A trailing slash makes native rm/rmdir follow a directory symlink on macOS
# and Linux. Protected commands instead act on the named link, so a spelling
# difference cannot expand a link deletion into deletion of its referent.
_normalize_symlink_operand() {
  local path="$1" candidate="$1"
  while [[ "$candidate" != / && "$candidate" == */ ]]; do
    candidate="${candidate%/}"
  done
  if [[ -L "$candidate" ]]; then
    printf '%s' "$candidate"
  else
    printf '%s' "$path"
  fi
}

# ─── Handle unlink mode ──────────────────────────────────────────────────
# unlink takes exactly one argument, no flags.
if [[ "$REAL_CMD" == "unlink" ]]; then
  if [[ $# -ne 1 ]]; then
    exec /bin/unlink "$@"  # let real unlink handle the error
  fi

  local_file=$(_normalize_symlink_operand "$1")

  if [[ ! -e "$local_file" && ! -L "$local_file" ]]; then
    echo "unlink: $local_file: No such file or directory" >&2
    exit 1
  fi

  if [[ ! -L "$local_file" && -d "$local_file" ]]; then
    echo "unlink: $local_file: Is a directory" >&2
    exit 1
  fi

  if [[ "$SAFE_PASSTHROUGH" == true ]]; then
    move_to_system_trash "$local_file"
  else
    move_to_ai_trash "$local_file"
  fi
  exit $?
fi

# Pass through unsupported rm options to /bin/rm (e.g. --help, -P)
for arg in "$@"; do
  if [[ "$arg" == "--help" || "$arg" == "-h" || "$arg" == "-P" || "$arg" == "--version" ]]; then
    exec /bin/"$REAL_CMD" "$@"
  fi
done

# If filename is exactly "/", ".", or ".." – behave like real rm
for path in "$@"; do
  if [[ "$path" == "/" || "$path" == "." || "$path" == ".." ]]; then
    echo "$REAL_CMD: illegal file name – refusing to remove \"$path\"" >&2
    exit 1
  fi
done

# Check for invalid options by testing with the real command first
# This ensures we get proper error messages for invalid flags
# Important: respect -- (arguments after it are operands, not options)
if [[ "$REAL_CMD" == "rm" ]]; then
  # Valid rm options: -d, -f, -i, -I, -P, -R, -r, -v, -W, -x
  after_dd=false
  for arg in "$@"; do
    if [[ "$after_dd" == false && "$arg" == "--" ]]; then
      after_dd=true
      continue
    fi
    if [[ "$after_dd" == false && "$arg" =~ ^- ]]; then
      if [[ ! "$arg" =~ ^-[dfiIPRrvWx]+$ ]]; then
        # Invalid option detected, let real rm handle the error
        exec /bin/rm "$@"
      fi
    fi
  done
elif [[ "$REAL_CMD" == "rmdir" ]]; then
  # Valid rmdir options: -p, -v
  after_dd=false
  for arg in "$@"; do
    if [[ "$after_dd" == false && "$arg" == "--" ]]; then
      after_dd=true
      continue
    fi
    if [[ "$after_dd" == false && "$arg" =~ ^- ]]; then
      if [[ ! "$arg" =~ ^-[pv]+$ ]]; then
        # Invalid option detected, let real rmdir handle the error
        exec /bin/rmdir "$@"
      fi
    fi
  done
fi

# ─── Handle rmdir mode ─────────────────────────────────────────────────
if [[ "$REAL_CMD" == "rmdir" ]]; then
  # Parse arguments with -- support for rmdir
  operands=()
  rmdir_p=false
  rmdir_v=false
  after_double_dash=false

  for arg in "$@"; do
    if [[ "$after_double_dash" == false && "$arg" == "--" ]]; then
      after_double_dash=true
      continue
    fi
    if [[ "$after_double_dash" == false && "$arg" =~ ^- ]]; then
      [[ "$arg" =~ p ]] && rmdir_p=true
      [[ "$arg" =~ v ]] && rmdir_v=true
      continue
    else
      operands+=("$(_normalize_symlink_operand "$arg")")
    fi
  done

  exit_code=0

  # Helper: remove single empty directory
  remove_empty_dir() {
    local dir="$1"

    # Reject symlinks — real rmdir(2) doesn't follow symlinks
    if [[ -L "$dir" ]]; then
      echo "rmdir: $dir: Not a directory" >&2
      return 1
    fi

    if [[ ! -d "$dir" ]]; then
      echo "rmdir: $dir: No such file or directory" >&2
      return 1
    fi

    if ! is_empty_dir "$dir"; then
      echo "rmdir: $dir: Directory not empty" >&2
      return 1
    fi

    if [[ "$rmdir_v" == true ]]; then
      echo "rmdir: removing directory, '$dir'"
    fi

    if [[ "$SAFE_PASSTHROUGH" == true ]]; then
      move_to_system_trash "$dir"
    else
      move_to_ai_trash "$dir"
    fi
    return $?
  }

  # Process each operand
  for dir in "${operands[@]}"; do
    if ! remove_empty_dir "$dir"; then
      exit_code=1
      continue
    fi

    # Handle -p: remove parent directories
    if [[ "$rmdir_p" == true ]]; then
      parent="$dir"
      while true; do
        # Get parent directory
        parent="${parent%/*}"

        # Stop at root or current dir
        [[ "$parent" == "/" || "$parent" == "." || -z "$parent" ]] && break

        # Try to remove parent (will fail if not empty, which is fine)
        if is_empty_dir "$parent"; then
          if ! remove_empty_dir "$parent"; then
            # Parent not removable, stop climbing
            break
          fi
        else
          # Parent not empty, stop climbing
          break
        fi
      done
    fi
  done

  exit $exit_code
fi

# ─── rm mode: Parse arguments with -- support ──────────────────────────
flags=()
operands=()
after_double_dash=false

for arg in "$@"; do
  if [[ "$after_double_dash" == false && "$arg" == "--" ]]; then
    after_double_dash=true
    flags+=("--")
    continue
  fi
  if [[ "$after_double_dash" == false && "$arg" =~ ^- ]]; then
    flags+=("$arg")
  else
    operands+=("$(_normalize_symlink_operand "$arg")")
  fi
done

# ─── Extract flag meanings ─────────────────────────────────────────────
has_recursive=false
has_dir_flag=false
has_interactive=false
has_interactive_once=false
has_force=false
has_verbose=false

for flag in "${flags[@]}"; do
  [[ "$flag" == "--" ]] && continue
  [[ "$flag" =~ [rR] ]] && has_recursive=true
  [[ "$flag" =~ d ]] && has_dir_flag=true
  [[ "$flag" =~ i ]] && has_interactive=true
  [[ "$flag" =~ I ]] && has_interactive_once=true
  [[ "$flag" =~ f ]] && has_force=true
  [[ "$flag" =~ v ]] && has_verbose=true
done

# -f overrides -i/-I
if [[ "$has_force" == true ]]; then
  has_interactive=false
  has_interactive_once=false
fi

# No TTY: suppress interactive prompts to avoid hanging in pipes or launchd user agents
if [[ ! -t 0 ]]; then
  has_interactive=false
  has_interactive_once=false
fi

# Build rm_flags: flags for /bin/rm with -i/-I stripped (we handle prompting)
rm_flags=()
for flag in "${flags[@]}"; do
  if [[ "$flag" == "--" ]]; then
    rm_flags+=("$flag")
  else
    # Strip i and I from the flag
    stripped="${flag//i/}"
    stripped="${stripped//I/}"
    # Only add if there's something left besides the dash
    if [[ "$stripped" != "-" && -n "$stripped" ]]; then
      rm_flags+=("$stripped")
    fi
  fi
done

# ─── Check directories without -r/-R/-d (don't exit early) ─────────────
exit_code=0
had_dir_error=false

if [[ "$has_recursive" == false && "$has_dir_flag" == false ]]; then
  for path in "${operands[@]}"; do
    if [[ ! -L "$path" && -d "$path" ]]; then
      echo "rm: $path: is a directory" >&2
      had_dir_error=true
    fi
  done
fi

# ─── Classify operands ─────────────────────────────────────────────────
files=()
empty_dirs=()  # for -d flag

for path in "${operands[@]}"; do
  if [[ ! -L "$path" ]] && [[ -d "$path" ]]; then
    if [[ "$has_recursive" == true ]]; then
      files+=("$path")  # mv handles directories recursively
    elif [[ "$has_dir_flag" == true ]]; then
      if is_empty_dir "$path"; then
        empty_dirs+=("$path")
      else
        echo "rm: $path: Directory not empty" >&2
        had_dir_error=true
      fi
    fi
    # else: already errored above, skip
  else
    # Regular files and symlinks (existing or not - move_to_ai_trash handles missing)
    files+=("$path")
  fi
done

trash_files=("${files[@]}")
trash_dirs=("${empty_dirs[@]}")

# ─── Interactive prompts (-I: prompt once if >3 items or recursive) ────
total_count=$((${#trash_files[@]} + ${#trash_dirs[@]}))

if [[ "$has_interactive_once" == true ]]; then
  should_prompt=false
  if [[ $total_count -gt 3 ]]; then
    should_prompt=true
  fi
  # Also prompt for recursive directory deletion
  if [[ "$has_recursive" == true ]]; then
    for f in "${trash_files[@]}"; do
      if [[ ! -L "$f" && -d "$f" ]]; then
        should_prompt=true
        break
      fi
    done
  fi

  if [[ "$should_prompt" == true ]]; then
    read -p "rm: remove $total_count arguments? " response
    if [[ ! "$response" =~ ^[Yy] ]]; then
      exit 0
    fi
  fi
fi

# ─── Process deletions ─────────────────────────────────────────────────

# Helper for interactive single-file prompts
prompt_and_process() {
  local file="$1"

  if [[ "$has_interactive" == true ]]; then
    read -p "rm: remove '$file'? " response
    if [[ ! "$response" =~ ^[Yy] ]]; then
      return 0  # Skip this file
    fi
  fi

  if [[ "$has_verbose" == true ]]; then
    echo "$file"
  fi
  if [[ "$SAFE_PASSTHROUGH" == true ]]; then
    move_to_system_trash "$file"
  else
    move_to_ai_trash "$file"
  fi

  return $?
}

# Trash files
if [[ ${#trash_files[@]} -gt 0 ]]; then
  if [[ "$has_interactive" == true ]]; then
    for f in "${trash_files[@]}"; do
      prompt_and_process "$f"
      [[ $? -ne 0 ]] && exit_code=1
    done
  else
    if [[ "$has_verbose" == true ]]; then
      printf '%s\n' "${trash_files[@]}"
    fi
    if [[ "$SAFE_PASSTHROUGH" == true ]]; then
      move_to_system_trash "${trash_files[@]}"
    else
      move_to_ai_trash "${trash_files[@]}"
    fi
    [[ $? -ne 0 ]] && exit_code=1
  fi
fi

# Trash empty directories (for -d flag)
if [[ ${#trash_dirs[@]} -gt 0 ]]; then
  if [[ "$has_interactive" == true ]]; then
    for d in "${trash_dirs[@]}"; do
      prompt_and_process "$d"
      [[ $? -ne 0 ]] && exit_code=1
    done
  else
    if [[ "$has_verbose" == true ]]; then
      printf '%s\n' "${trash_dirs[@]}"
    fi
    if [[ "$SAFE_PASSTHROUGH" == true ]]; then
      move_to_system_trash "${trash_dirs[@]}"
    else
      move_to_ai_trash "${trash_dirs[@]}"
    fi
    [[ $? -ne 0 ]] && exit_code=1
  fi
fi

# Set error if we had directory errors earlier
[[ "$had_dir_error" == true ]] && exit_code=1

exit $exit_code

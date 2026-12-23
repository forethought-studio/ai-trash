#!/bin/bash
# build-mover.sh: compile ai-trash-move, the macOS Trash mover.
#
# Usage: bash scripts/build-mover.sh <output-path>
# Used by install.sh, the Homebrew formula and the tests, so all three build the
# same program. Needs Apple's Command Line Tools. Exits with the compiler's
# status and message.

if [[ $# -ne 1 ]]; then
  echo "Usage: build-mover.sh <output-path>" >&2
  exit 2
fi
SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ai-trash-move.c"
cc -O2 -Wall -Wextra -o "$1" "$SOURCE" -framework CoreServices

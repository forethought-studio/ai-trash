#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"
python3 test_rsync.py
bash test.sh "$@"
bash test-git-recovery.sh "$@"
bash test-rm-symlink-contract.sh "$@"
bash test-link-entrypoints.sh "$@"
bash test-cleanup-agent.sh "$@"
bash test-xattr-tagging.sh
bash test-trash-move.sh
python3 test_install.py

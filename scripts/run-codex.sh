#!/bin/bash
# Minimal convenience wrapper around the Python runner.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

exec python3 "$SCRIPT_DIR/codex_run.py" "$@"

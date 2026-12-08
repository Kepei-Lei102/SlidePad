#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SLIDES_DIR="${1:-$HOME/Library/Application Support/SlidePad/Slides}"

cd "$SCRIPT_DIR"
exec python3 "$SCRIPT_DIR/server.py" --dir "$SLIDES_DIR"

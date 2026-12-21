#!/bin/zsh
# Packages and launches Skydeck.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
"$ROOT/scripts/package_app.sh" release
open "$ROOT/dist/Skydeck.app"

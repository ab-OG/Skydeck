#!/bin/zsh
# Prints the live permission/configuration state of the packaged app.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

"$ROOT/scripts/package_app.sh" release >/dev/null
exec "$ROOT/dist/Skydeck.app/Contents/MacOS/Skydeck" --doctor

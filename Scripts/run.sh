#!/bin/bash
# Builds Skyfall (Debug) and opens it. The app goes to .build/Skyfall.app.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen" >&2; exit 1; }
xcodegen generate >/dev/null
BUILD="local $(git rev-parse --short HEAD 2>/dev/null || echo new)$([ -z "$(git status --porcelain 2>/dev/null)" ] || echo '+changes') $(date '+%H:%M')"
echo "==> Building Skyfall ($BUILD)"
mkdir -p .build
if ! xcodebuild -project Skyfall.xcodeproj -scheme Skyfall -configuration Debug -destination "platform=macOS" \
  -derivedDataPath .build/DerivedData build SKYFALL_BUILD="$BUILD" > .build/build.log 2>&1; then
  grep -E "error:|BUILD FAILED" .build/build.log | head -n 40 >&2
  echo "Full log: $ROOT/.build/build.log" >&2
  exit 1
fi
APP="$ROOT/.build/Skyfall.app"
if pgrep -x Skyfall >/dev/null; then
  osascript -e 'tell application id "io.github.joshdeanski.skyfall" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 50); do pgrep -x Skyfall >/dev/null || break; sleep 0.1; done
fi
rm -rf "$APP"
ditto .build/DerivedData/Build/Products/Debug/Skyfall.app "$APP"
open "$APP"
echo "Opened: $APP (it's in the menu bar)"

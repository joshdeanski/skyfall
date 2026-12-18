#!/bin/bash
# Builds a Release copy of Skyfall into ./dist.
#   NOTARY_PROFILE=<notarytool keychain profile>  also notarizes and staples it (needs a Developer ID).
# Signing comes from Config/Signing.xcconfig and your own Config/Signing.local.xcconfig.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "Install XcodeGen first: brew install xcodegen" >&2; exit 1; }
xcodegen generate >/dev/null
mkdir -p .build dist
echo "==> Building Skyfall (Release)"
xcodebuild -project Skyfall.xcodeproj -scheme Skyfall -configuration Release -destination "platform=macOS" \
  -derivedDataPath .build/DerivedData build CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
  SKYFALL_BUILD="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)" > .build/release.log 2>&1 \
  || { grep -E "error:|BUILD FAILED" .build/release.log | head -40 >&2; exit 1; }
rm -rf dist/Skyfall.app
ditto .build/DerivedData/Build/Products/Release/Skyfall.app dist/Skyfall.app
codesign --verify --deep --strict dist/Skyfall.app
if [ -n "${NOTARY_PROFILE:-}" ]; then
  echo "==> Notarizing"
  ditto -c -k --keepParent dist/Skyfall.app .build/Skyfall.zip
  xcrun notarytool submit .build/Skyfall.zip --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple dist/Skyfall.app
fi
ditto -c -k --keepParent dist/Skyfall.app dist/Skyfall.zip
echo "Built: dist/Skyfall.app and dist/Skyfall.zip"

#!/bin/bash
# Tests Skyfall on this Mac with the real app, real models and real apps on screen. It takes over the
# screen, so nobody can work on the Mac meanwhile. Moving the mouse or pressing Esc twice stops it.
#
#   Scripts/test-skyfall.sh                the quick test
#   Scripts/test-skyfall.sh full --times 3   everything, three times each, with different voices
#   Scripts/test-skyfall.sh "dictation"    only the tasks or groups with that in their name
#   Scripts/test-skyfall.sh rehearsal      only puts everything on screen and clears it away: no
#                                          models, no cost, just to see that the test works here
#
# It waits until nobody has touched the Mac for two minutes. --now starts straight away. --wait 10
# waits for ten minutes of that, however long it takes, and for the screen to be unlocked: for leaving
# it to run by itself.
# --build only builds. --keep tests the last build again.
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP="$ROOT/.build/Skyfall Test.app"
RESULTS="$HOME/Library/Logs/Skyfall/Tests"
WHAT=quick; TIMES=1; NOW=no; BUILD=yes; RUN=yes; LEFT=120; PATIENT=no
while [ $# -gt 0 ]; do
  case "$1" in
    --times) TIMES="$2"; shift ;;
    --now) NOW=yes ;;
    --wait) LEFT=$(( $2 * 60 )); PATIENT=yes; shift ;;
    --build) RUN=no ;;
    --keep) BUILD=no ;;
    *) WHAT="$1" ;;
  esac
  shift
done

if [ "$BUILD" = yes ]; then
  command -v xcodegen >/dev/null && xcodegen generate >/dev/null
  NAME="test $(git rev-parse --short HEAD)$([ -z "$(git status --porcelain)" ] || echo '+changes') $(date '+%H:%M')"
  echo "==> Building Skyfall for a test ($NAME)"
  # Its own folder for the result, so the copy the user works with is never touched.
  mkdir -p "$ROOT/.build"
  if ! xcodebuild -project Skyfall.xcodeproj -scheme Skyfall -configuration Debug -destination "platform=macOS" \
    -derivedDataPath "$ROOT/.build/DerivedData" build SKYFALL_BUILD="$NAME" > "$ROOT/.build/test-build.log" 2>&1; then
    grep -E "error:|BUILD FAILED" "$ROOT/.build/test-build.log" | head -n 40 >&2
    exit 1
  fi
  if pgrep -f "$APP/Contents/MacOS/Skyfall" >/dev/null; then echo "A test is running. Stop it first." >&2; exit 1; fi
  rm -rf "$APP"
  ditto "$ROOT/.build/DerivedData/Build/Products/Debug/Skyfall.app" "$APP"
  codesign --verify --deep --strict "$APP"
fi
[ "$RUN" = yes ] || { echo "Built: $APP"; exit 0; }

idle() { ioreg -c IOHIDSystem | awk '/"HIDIdleTime"/ { print int($NF / 1000000000); exit }'; }
locked() { python3 - <<'PY' 2>/dev/null || ioreg -n Root -d1 | grep -q '"CGSSessionScreenIsLocked"=Yes'
import sys
import Quartz
sys.exit(0 if (Quartz.CGSessionCopyCurrentDictionary() or {}).get("CGSSessionScreenIsLocked") else 1)
PY
}
# A test moves the mouse itself. If nobody has touched the Mac since the last one ended, it's free.
[ -f "$ROOT/.build/last-test" ] && [ $(( $(date +%s) - $(idle) )) -le $(( $(cat "$ROOT/.build/last-test") + 2 )) ] && { LEFT=0; UNTOUCHED=-pilotTestUntouched; }
if [ "$NOW" = no ]; then
  while [ "$(idle)" -lt "$LEFT" ] || { [ "$PATIENT" = yes ] && locked; }; do
    [ -n "${SAID:-}" ] || { echo "Waiting until the Mac has been left alone for $(( LEFT / 60 )) minutes."; SAID=1; }
    sleep 5
  done
fi
if locked; then echo "The screen is locked. Unlock the Mac first." >&2; exit 2; fi

# Only one Skyfall can run at a time: copies share their permissions, keys and shortcut.
WAS="$(ps -axo command= | sed -n 's#^\(.*/Skyfall[^/]*\.app\)/Contents/MacOS/Skyfall.*#\1#p' | grep -v "Skyfall Test.app" | head -1 || true)"
if pgrep -x Skyfall >/dev/null; then
  osascript -e 'tell application id "io.github.joshdeanski.skyfall" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 100); do pgrep -x Skyfall >/dev/null || break; sleep 0.1; done
  if pgrep -x Skyfall >/dev/null; then echo "Skyfall is still open. Quit it, then run this again." >&2; exit 1; fi
fi
# As if these were under Settings → Listening → Names and words to know.
NAMES="${SKYFALL_NAMES-}"
BEFORE="$(ls -1 "$RESULTS" 2>/dev/null | grep '^20' | tail -1 || true)"
echo "==> Testing: $WHAT, $TIMES time(s). Hands off the mouse."
# Through `open`, so macOS sees Skyfall with Skyfall's own permissions. Started straight from a script
# it would count as part of whatever runs the script, which has none.
# SKYFALL_MODEL picks the Claude model for this run; SKYFALL_OWN_EMAILS (a@x.com,b@y.com) are the only
# addresses a real-world task may send to. Neither is stored anywhere.
EXTRA=()
[ -n "${SKYFALL_MODEL:-}" ] && EXTRA+=(-pilotModel "$SKYFALL_MODEL")
[ -n "${SKYFALL_OWN_EMAILS:-}" ] && EXTRA+=(-ownEmails "$SKYFALL_OWN_EMAILS")
open -W "$APP" --args -pilotTest "$WHAT" -pilotTestTimes "$TIMES" -pilotTestQuit ${UNTOUCHED:-} -pilotNames "$NAMES" "${EXTRA[@]}" || true
date +%s > "$ROOT/.build/last-test"
# Give the user's own copy back.
[ -z "$WAS" ] || open "$WAS"
LAST="$(ls -1 "$RESULTS" 2>/dev/null | grep '^20' | tail -1 || true)"
if [ -z "$LAST" ] || [ "$LAST" = "$BEFORE" ]; then echo "The test never began." >&2; exit 1; fi
cat "$RESULTS/$LAST/summary.txt" 2>/dev/null || { echo "The test didn't finish. What there is: $RESULTS/$LAST" >&2; exit 1; }
echo
echo "Report: $RESULTS/$LAST/report.html"

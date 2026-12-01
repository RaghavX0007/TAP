#!/bin/bash
# Builds mac-knock from the command line (no Xcode).
#
#   app/build.sh                      signed with "mac-knock local signing" if it exists, else ad-hoc
#   SIGN_ID="My Cert" app/build.sh    signed with another certificate
#
# Outputs, all in build/:
#   dev.noindex/mac-knock.app   the menu-bar app (from app/Sources/*.swift)
#   replay          replays a recording through the detector (if app/Tools/replay exists)
#   action-test     runs one action for a live test (if app/Tools/action-test exists)

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$ROOT/app"
OUT="$ROOT/build"
# The dev copy lives in a folder ending in .noindex so Spotlight doesn't list it next to
# /Applications/mac-knock.app (clicking it would start a second copy).
APP="$OUT/dev.noindex/mac-knock.app"
SWIFTC=(swiftc -O -swift-version 5)

mkdir -p "$OUT/dev.noindex"
built=()

# 1. The app bundle. Compile to a temporary file first so a failed build leaves the old app intact.
echo "== mac-knock.app"
plutil -lint -s "$SRC/Info.plist"
"${SWIFTC[@]}" "$SRC"/Sources/*.swift -o "$OUT/mac-knock.bin.tmp"
mkdir -p "$APP/Contents/MacOS"
cp "$SRC/Info.plist" "$APP/Contents/Info.plist"
mv -f "$OUT/mac-knock.bin.tmp" "$APP/Contents/MacOS/mac-knock"
# Default: the local certificate from stage2/make-signing-cert.sh, so macOS keeps the
# permissions you granted across rebuilds. Falls back to ad-hoc if it doesn't exist.
LOCAL_CERT="mac-knock local signing"
if [[ -z "${SIGN_ID:-}" ]] && security find-certificate -c "$LOCAL_CERT" >/dev/null 2>&1; then
  SIGN_ID="$LOCAL_CERT"
fi
codesign --force --sign "${SIGN_ID:--}" --timestamp=none "$APP"
codesign --verify --strict "$APP"
# Keep Spotlight/Launchpad/login items pointing at /Applications/mac-knock.app, not this dev copy
# (same bundle id; on 1 Dec 2026 macOS opened this copy instead and two ran at once).
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -u "$APP" 2>/dev/null || true
built+=("$APP (signed: ${SIGN_ID:-ad-hoc})")

# 2. Detector replay tool.
if [[ -f "$SRC/Tools/replay/main.swift" ]]; then
    echo "== replay"
    "${SWIFTC[@]}" "$SRC/Sources/Core.swift" "$SRC/Sources/KnockDetector.swift" "$SRC/Tools/replay/main.swift" \
        -o "$OUT/replay"
    built+=("$OUT/replay")
fi

# 3. Action test tool.
if [[ -f "$SRC/Tools/action-test/main.swift" ]]; then
    echo "== action-test"
    "${SWIFTC[@]}" "$SRC/Sources/Core.swift" "$SRC/Sources/Actions.swift" "$SRC/Tools/action-test/main.swift" \
        -o "$OUT/action-test"
    built+=("$OUT/action-test")
fi

echo "== Built"
for item in "${built[@]}"; do
    echo "   $item"
done

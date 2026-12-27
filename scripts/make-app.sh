#!/usr/bin/env bash
# Builds "Disc to Plex.app" from the Swift package.
#
#   scripts/make-app.sh [output-folder]        (default: build/)
#
# Environment:
#   CODESIGN_IDENTITY  identity to sign with. Default: "Disc to Plex Local Signing" if it is in the
#                      keychain (made by scripts/make-signing-identity.sh), else "-" (ad hoc).
#                      A "Developer ID" identity also gets a timestamp and the hardened runtime.
#   BUNDLE_ID          default io.github.rholighaus.DiscToPlex
#   FFMPEG_DIR         folder with ffmpeg and ffprobe to bundle (default vendor/ffmpeg/build/bin,
#                      made by scripts/build-ffmpeg.sh). Without it the app falls back to Homebrew.
#   APP_VERSION, BUILD_NUMBER   default: the VERSION file, and the number of commits
#   UPDATE_FEED_URL, UPDATE_PUBLIC_KEY, UPDATE_TEST   only for scripts/test-update.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$ROOT/build}"
LOCAL_IDENTITY="Disc to Plex Local Signing"
if [[ -z "${CODESIGN_IDENTITY:-}" ]] && security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1; then
  CODESIGN_IDENTITY="$LOCAL_IDENTITY"
fi
IDENTITY="${CODESIGN_IDENTITY:--}"
BUNDLE_ID="${BUNDLE_ID:-io.github.rholighaus.DiscToPlex}"
FFMPEG_DIR="${FFMPEG_DIR:-$ROOT/vendor/ffmpeg/build/bin}"
VERSION="${APP_VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION")}"
BUILD_NUMBER="${BUILD_NUMBER:-$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)}"
APP="$OUT/Disc to Plex.app"
# In-app updates (Sparkle). The private half of this key is only in the release Mac's
# Keychain (account "disc-to-plex"); updates not signed with it are refused.
FEED_URL="${UPDATE_FEED_URL:-https://github.com/rholighaus/disc-to-plex/releases/latest/download/appcast.xml}"
PUBLIC_KEY="${UPDATE_PUBLIC_KEY:-A5UetSsKrCfFsopXC8zQkJr4Cif1/WhH07J28OwCh60=}"
SPARKLE="$ROOT/.build/artifacts/sparkle/Sparkle"
TEST_KEYS=""
if [[ -n "${UPDATE_TEST:-}" ]]; then TEST_KEYS="<key>DiscToPlexUpdateTest</key><true/><key>SUAutomaticallyUpdate</key><true/>"; fi
AUTOMATIC="$([[ -n "${UPDATE_TEST:-}" ]] && echo true || echo false)"

echo "==> Building release binary"
swift build --package-path "$ROOT" -c release --arch arm64 --product DiscToPlex
BIN="$(swift build --package-path "$ROOT" -c release --arch arm64 --show-bin-path)/DiscToPlex"

echo "==> Assembling $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp "$BIN" "$APP/Contents/MacOS/DiscToPlex"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
ditto "$SPARKLE/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" "$FRAMEWORK"
# Only sandboxed apps use the XPC services; headers are for building.
rm -rf "$FRAMEWORK"/{XPCServices,Headers,PrivateHeaders,Modules} "$FRAMEWORK"/Versions/B/{XPCServices,Headers,PrivateHeaders,Modules}
cp "$SPARKLE/LICENSE" "$APP/Contents/Resources/Sparkle-LICENSE.txt"
cp "$ROOT/THIRD_PARTY_NOTICES.md" "$APP/Contents/Resources/"
cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"   # drawn by scripts/make-icon.swift

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$BUNDLE_ID</string>
  <key>CFBundleName</key><string>Disc to Plex</string>
  <key>CFBundleDisplayName</key><string>Disc to Plex</string>
  <key>CFBundleExecutable</key><string>DiscToPlex</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>LSUIElement</key><true/>
  <key>SUFeedURL</key><string>$FEED_URL</string>
  <key>SUPublicEDKey</key><string>$PUBLIC_KEY</string>
  <key>SUEnableAutomaticChecks</key><true/>
  <key>SUAllowsAutomaticUpdates</key><$AUTOMATIC/>
  <key>SUVerifyUpdateBeforeExtraction</key><true/>
  <key>SURequireSignedFeed</key><true/>
  <key>SURequireFeedBundleIdentifier</key><true/>
  <key>SUSignedFeedFailureExpirationInterval</key><integer>0</integer>
  $TEST_KEYS
  <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Ralf Holighaus. MIT License.</string>
</dict>
</plist>
PLIST

if [[ -x "$FFMPEG_DIR/ffmpeg" && -x "$FFMPEG_DIR/ffprobe" ]]; then
  echo "==> Bundling ffmpeg from $FFMPEG_DIR"
  mkdir -p "$APP/Contents/Resources/bin"
  cp "$FFMPEG_DIR/ffmpeg" "$FFMPEG_DIR/ffprobe" "$APP/Contents/Resources/bin/"
  cp "$ROOT/licenses/FFmpeg-LGPL-2.1.txt" "$APP/Contents/Resources/"
else
  echo "warning: no ffmpeg in $FFMPEG_DIR; the app will look for Homebrew's (run scripts/build-ffmpeg.sh)" >&2
fi

echo "==> Signing ($([[ "$IDENTITY" == "-" ]] && echo "ad hoc" || echo "$IDENTITY"))"
SIGN=(codesign --force --timestamp=none --sign "$IDENTITY")
if [[ "$IDENTITY" == "Developer ID"* ]]; then SIGN=(codesign --force --timestamp --options runtime --sign "$IDENTITY"); fi
# Inside out: nested executables first, then the app.
"${SIGN[@]}" "$FRAMEWORK/Versions/B/Autoupdate"
"${SIGN[@]}" "$FRAMEWORK/Versions/B/Updater.app"
"${SIGN[@]}" "$FRAMEWORK"
for tool in "$APP/Contents/Resources/bin/"*; do [[ -f "$tool" ]] && "${SIGN[@]}" "$tool"; done
"${SIGN[@]}" "$APP"
codesign --verify --strict --deep "$APP"

echo "==> Done: $APP ($VERSION build $BUILD_NUMBER)"

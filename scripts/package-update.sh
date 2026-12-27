#!/usr/bin/env bash
# Zips a built app and writes the signed appcast (the update list the app reads) next to it.
#
#   scripts/package-update.sh <app> <empty-folder> <notes.md> <download-url-prefix> [key options]
#
# Key options go to Sparkle's generate_appcast (default: --account disc-to-plex, the
# Keychain key; macOS may ask for access to it).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$ROOT/.build/artifacts/sparkle/Sparkle/bin"
APP="$1"; OUT="$2"; NOTES="$3"; PREFIX="$4"; shift 4
KEY=("$@"); [[ ${#KEY[@]} -gt 0 ]] || KEY=(--account disc-to-plex)
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"; }
VERSION="$(plist CFBundleShortVersionString)"
NAME="Disc-to-Plex-$VERSION"

mkdir -p "$OUT"
[[ -z "$(ls -A "$OUT")" ]] || { echo "error: $OUT is not empty" >&2; exit 1; }
codesign --verify --strict --deep "$APP"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$OUT/$NAME.zip"
cp "$NOTES" "$OUT/$NAME.md"
"$BIN/generate_appcast" "${KEY[@]}" --download-url-prefix "$PREFIX" --embed-release-notes --maximum-deltas 0 \
  --link "https://github.com/rholighaus/disc-to-plex" "$OUT" >/dev/null

FEED="$OUT/appcast.xml"
grep -q "sparkle:edSignature=" "$FEED" || { echo "error: the update is not signed" >&2; exit 1; }
grep -q "<sparkle:bundleIdentifier>$(plist CFBundleIdentifier)<" "$FEED" || { echo "error: no bundle identifier in the feed" >&2; exit 1; }
"$BIN/sign_update" "${KEY[@]}" --verify "$FEED" >/dev/null || { echo "error: the feed's signature does not verify" >&2; exit 1; }
# What people will unpack must still be validly signed.
CHECK="$(mktemp -d)"; trap 'rm -rf "$CHECK"' EXIT
ditto -x -k "$OUT/$NAME.zip" "$CHECK"
codesign --verify --strict --deep "$CHECK/$(basename "$APP")"
echo "Packaged and checked: $OUT/$NAME.zip and appcast.xml"

#!/usr/bin/env bash
# Builds a release and, only with --publish, puts it on GitHub, where installed apps find it.
#
#   scripts/release.sh              dry run: everything is built and checked in dist/, nothing uploaded
#   scripts/release.sh --publish    the same, then creates the GitHub release
#
# Before: set VERSION, write docs/releases/<version>.md (what's new), commit and push.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
PUBLISH=0
case "${1:-}" in "") ;; --publish) PUBLISH=1 ;; *) echo "usage: scripts/release.sh [--publish]" >&2; exit 2 ;; esac
REPO="rholighaus/disc-to-plex"
VERSION="$(tr -d '[:space:]' < VERSION)"
TAG="v$VERSION"
NOTES="docs/releases/$VERSION.md"
DIST="$ROOT/dist/$VERSION"
IDENTITY="Disc to Plex Local Signing"
BUNDLE_ID_EXPECTED="io.github.rholighaus.DiscToPlex"
FEED="https://github.com/$REPO/releases/latest/download/appcast.xml"
# Leftovers from tests or other builds must not end up in a release.
unset UPDATE_TEST UPDATE_FEED_URL UPDATE_PUBLIC_KEY BUNDLE_ID FFMPEG_DIR APP_VERSION BUILD_NUMBER
FFMPEG_VERSION="$(grep -E '^FFMPEG_VERSION=' scripts/ffmpeg.version | cut -d= -f2)"
FFMPEG_SHA256="$(grep -E '^FFMPEG_SHA256=' scripts/ffmpeg.version | cut -d= -f2)"
FFMPEG_SOURCE="vendor/ffmpeg/src/ffmpeg-$FFMPEG_VERSION.tar.xz"

problems=()
[[ -f "$NOTES" ]] || problems+=("$NOTES is missing (what's new, shown in the update window)")
[[ -z "$(git status --porcelain)" ]] || problems+=("there are uncommitted changes")
[[ "$(git branch --show-current)" == main ]] || problems+=("not on main")
git fetch -q origin main && [[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/main)" ]] || problems+=("main and GitHub differ: push or pull first")
[[ -z "$(git ls-remote --tags origin "refs/tags/$TAG")" ]] || problems+=("$TAG already exists: raise VERSION")
# Updates are only accepted by installed apps when the signer stays the same.
[[ -n "${CODESIGN_IDENTITY:-}" ]] || security find-certificate -c "$IDENTITY" >/dev/null 2>&1 || problems+=("no \"$IDENTITY\" certificate")
{ [[ -f "$FFMPEG_SOURCE" ]] && echo "$FFMPEG_SHA256  $FFMPEG_SOURCE" | shasum -a 256 -c - >/dev/null 2>&1; } || problems+=("$FFMPEG_SOURCE is missing or changed (the ffmpeg source goes with each release)")
# Installed apps ignore a release whose build number isn't higher than their own.
BUILD="$(git rev-list --count HEAD)"
[[ "$(git rev-parse --is-shallow-repository)" == false ]] || problems+=("this is a shallow clone, so the build number (commit count) is wrong")
STATUS="$(curl -sSL -o "${TMPDIR:-/tmp}/dtp-feed.$$" -w '%{http_code}' "$FEED" || true)"
PUBLISHED=""
case "$STATUS" in
  200) PUBLISHED="$(sed -n 's:.*<sparkle\:version>\([0-9]*\)</sparkle\:version>.*:\1:p' "${TMPDIR:-/tmp}/dtp-feed.$$" | sort -n | tail -1)"
       [[ -n "$PUBLISHED" ]] || problems+=("the published update list has no build number")
       [[ -z "$PUBLISHED" || "$BUILD" -gt "$PUBLISHED" ]] || problems+=("build $BUILD is not higher than the published build $PUBLISHED") ;;
  404) [[ -z "$(gh release list --repo "$REPO" --limit 1)" ]] || problems+=("the latest release has no appcast.xml, so installed apps can't find updates") ;;
  *) problems+=("can't read the published update list (HTTP $STATUS)") ;;
esac
rm -f "${TMPDIR:-/tmp}/dtp-feed.$$"
if [[ ${#problems[@]} -gt 0 ]]; then
  printf 'not ready: %s\n' "${problems[@]}" >&2
  [[ $PUBLISH == 0 && -f "$NOTES" ]] || exit 1
  echo "(dry run: building anyway)" >&2
fi

make test
SIGNER="${CODESIGN_IDENTITY:-$IDENTITY}"
CODESIGN_IDENTITY="$SIGNER" scripts/make-app.sh "$ROOT/dist/app"

# Check the finished app, not what the scripts meant to build.
APP="$ROOT/dist/app/Disc to Plex.app"
PUBLIC_KEY="$(sed -n 's/^PUBLIC_KEY=.*:-\(.*\)}"$/\1/p' scripts/make-app.sh)"
bad() { echo "error: the built app is wrong: $*" >&2; exit 1; }
plist() { /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist" 2>/dev/null || true; }
expect() { [[ -n "$2" && "$(plist "$1")" == "$2" ]] || bad "$1 is \"$(plist "$1")\", not \"$2\""; }
expect CFBundleIdentifier "$BUNDLE_ID_EXPECTED"
expect CFBundleShortVersionString "$VERSION"
expect CFBundleVersion "$BUILD"
expect SUFeedURL "$FEED"
expect SUPublicEDKey "$PUBLIC_KEY"
expect SUAllowsAutomaticUpdates false
for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do expect "$key" true; done
[[ -z "$(plist DiscToPlexUpdateTest)$(plist SUAutomaticallyUpdate)" ]] || bad "it is a test build"
SIGNED_BY="$(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
[[ "$SIGNED_BY" == "$SIGNER" && ( "$SIGNER" == "$IDENTITY" || "$SIGNER" == "Developer ID Application:"* ) ]] || bad "signed by \"${SIGNED_BY:-nobody}\""
for file in AppIcon.icns bin/ffmpeg bin/ffprobe FFmpeg-LGPL-2.1.txt Sparkle-LICENSE.txt THIRD_PARTY_NOTICES.md; do
  [[ -s "$APP/Contents/Resources/$file" ]] || bad "$file is missing"
done
rm -rf "$DIST"
scripts/package-update.sh "$ROOT/dist/app/Disc to Plex.app" "$DIST" "$NOTES" "https://github.com/$REPO/releases/download/$TAG/"

COMMAND=(gh release create "$TAG" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "Disc to Plex $VERSION" --notes-file "$NOTES"
         "$DIST/Disc-to-Plex-$VERSION.zip" "$DIST/appcast.xml" "$FFMPEG_SOURCE")
if [[ $PUBLISH == 1 ]]; then
  "${COMMAND[@]}"
else
  echo; echo "Dry run: nothing uploaded. With --publish this would run:"; printf '  %q' "${COMMAND[@]}"; echo
fi

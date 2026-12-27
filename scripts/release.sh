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
if [[ ${#problems[@]} -gt 0 ]]; then
  printf 'not ready: %s\n' "${problems[@]}" >&2
  [[ $PUBLISH == 0 && -f "$NOTES" ]] || exit 1
  echo "(dry run: building anyway)" >&2
fi

make test
CODESIGN_IDENTITY="${CODESIGN_IDENTITY:-$IDENTITY}" scripts/make-app.sh "$ROOT/dist/app"
[[ -x "$ROOT/dist/app/Disc to Plex.app/Contents/Resources/bin/ffmpeg" ]] || { echo "error: ffmpeg is not in the app" >&2; exit 1; }
rm -rf "$DIST"
scripts/package-update.sh "$ROOT/dist/app/Disc to Plex.app" "$DIST" "$NOTES" "https://github.com/$REPO/releases/download/$TAG/"

COMMAND=(gh release create "$TAG" --repo "$REPO" --target "$(git rev-parse HEAD)" --title "Disc to Plex $VERSION" --notes-file "$NOTES"
         "$DIST/Disc-to-Plex-$VERSION.zip" "$DIST/appcast.xml" "$FFMPEG_SOURCE")
if [[ $PUBLISH == 1 ]]; then
  "${COMMAND[@]}"
else
  echo; echo "Dry run: nothing uploaded. With --publish this would run:"; printf '  %q' "${COMMAND[@]}"; echo
fi

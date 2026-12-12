#!/usr/bin/env bash
# Builds arm64 ffmpeg + ffprobe for bundling in Disc to Plex.
#
# - LGPL only: no --enable-gpl, no --enable-nonfree.
# - --disable-autodetect so nothing from Homebrew leaks in; only macOS frameworks
#   (VideoToolbox, AudioToolbox, CoreFoundation…) and system zlib are linked.
# - Verifies the features the app relies on and fails the build if any is missing.
#
# Usage: scripts/build-ffmpeg.sh [output-dir]   (default: vendor/ffmpeg/build)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# Plain grep/cut: macOS ships bash 3.2, where `source <(...)` reads nothing.
version_value() { grep -E "^$1=" "$ROOT/scripts/ffmpeg.version" | head -1 | cut -d= -f2; }
FFMPEG_VERSION="$(version_value FFMPEG_VERSION)"
FFMPEG_SHA256="$(version_value FFMPEG_SHA256)"
[[ -n "$FFMPEG_VERSION" && -n "$FFMPEG_SHA256" ]] || { echo "error: scripts/ffmpeg.version incomplete" >&2; exit 1; }
OUT="${1:-$ROOT/vendor/ffmpeg/build}"
WORK="$ROOT/vendor/ffmpeg/src"
TARBALL="$WORK/ffmpeg-$FFMPEG_VERSION.tar.xz"
MIN_MACOS=14.0

if [[ "$FFMPEG_SHA256" == "UNSET" ]]; then
  echo "error: set FFMPEG_SHA256 in scripts/ffmpeg.version first" >&2
  exit 1
fi

mkdir -p "$WORK" "$OUT"
if [[ ! -f "$TARBALL" ]]; then
  curl --fail --location --proto '=https' --tlsv1.2 -o "$TARBALL" \
    "https://ffmpeg.org/releases/ffmpeg-$FFMPEG_VERSION.tar.xz"
fi
echo "$FFMPEG_SHA256  $TARBALL" | shasum -a 256 -c -

SRC="$WORK/ffmpeg-$FFMPEG_VERSION"
rm -rf "$SRC"
tar -xJf "$TARBALL" -C "$WORK"
cd "$SRC"

./configure \
  --prefix="$OUT" \
  --arch=arm64 --target-os=darwin --cc=clang \
  --extra-cflags="-mmacosx-version-min=$MIN_MACOS" \
  --extra-ldflags="-mmacosx-version-min=$MIN_MACOS" \
  --disable-autodetect \
  --enable-videotoolbox --enable-audiotoolbox --enable-zlib \
  --enable-static --disable-shared \
  --disable-ffplay --disable-doc --disable-debug --disable-network \
  --enable-pthreads

make -j"$(sysctl -n hw.ncpu)"
make install

BIN="$OUT/bin"
fail() { echo "verify: $*" >&2; exit 1; }

for tool in ffmpeg ffprobe; do
  lipo -archs "$BIN/$tool" | grep -qx arm64 || fail "$tool is not arm64-only"
  # Only system libraries may be linked.
  if otool -L "$BIN/$tool" | tail -n +2 | awk '{print $1}' | grep -vE '^(/usr/lib/|/System/Library/)'; then
    fail "$tool links a non-system library"
  fi
done

"$BIN/ffmpeg" -hide_banner -buildconf | grep -q -- '--enable-gpl' && fail "GPL build"
enc="$("$BIN/ffmpeg" -hide_banner -encoders)"
dec="$("$BIN/ffmpeg" -hide_banner -decoders)"
bsf="$("$BIN/ffmpeg" -hide_banner -bsfs)"
for e in hevc_videotoolbox eac3 srt; do grep -qw "$e" <<<"$enc" || fail "missing encoder $e"; done
for d in truehd dca ac3 eac3 pgssub dvdsub mpeg2video h264 hevc vc1; do grep -qw "$d" <<<"$dec" || fail "missing decoder $d"; done
grep -qx dovi_rpu <<<"$bsf" || fail "missing bitstream filter dovi_rpu"
# (`-h filter=X` exits 0 even for unknown filters, so check the list instead.)
flt="$("$BIN/ffmpeg" -hide_banner -filters)"
for f in bwdif fieldmatch decimate idet format; do grep -qw "$f" <<<"$flt" || fail "missing filter $f"; done

echo "ffmpeg $FFMPEG_VERSION built and verified in $BIN"

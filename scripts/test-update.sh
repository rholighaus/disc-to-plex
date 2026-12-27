#!/usr/bin/env bash
# Runs a whole in-app update on this Mac: a throwaway app at version 0.0.1 finds 0.0.2 on a
# local web server, checks it, replaces itself and restarts. Then the same with an update
# signed by a different key and with a swapped download, which must both be refused.
#
#   scripts/test-update.sh [folder to run the app from]     (default: a temporary folder)
#
# The throwaway app has its own identifier and keys, watches no discs and reads neither
# the real settings nor the Keychain. Everything is removed afterwards.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ID="io.github.rholighaus.DiscToPlex.update-test"
WORK="$(mktemp -d)"
RUN="${1:-$WORK}/Disc to Plex Update Test.app"
PORT=$((20000 + RANDOM % 20000))
[[ ! -e "$RUN" ]] || { echo "error: $RUN already exists" >&2; exit 1; }
SERVER=""
stop_app() { pkill -f "$RUN/Contents/MacOS/DiscToPlex" 2>/dev/null || true; }
cleanup() { stop_app; [[ -z "$SERVER" ]] || kill "$SERVER" 2>/dev/null || true; rm -rf "$RUN" "$WORK"; defaults delete "$ID" >/dev/null 2>&1 || true; }
trap cleanup EXIT

cat > "$WORK/keys.swift" <<'SWIFT'
import CryptoKit
import Foundation
for name in ["good", "forged"] {
    let key = Curve25519.Signing.PrivateKey()
    let folder = URL(filePath: CommandLine.arguments[1])
    try key.rawRepresentation.base64EncodedString().write(to: folder.appending(path: "\(name).key"), atomically: true, encoding: .utf8)
    try key.publicKey.rawRepresentation.base64EncodedString().write(to: folder.appending(path: "\(name).pub"), atomically: true, encoding: .utf8)
}
SWIFT
swift "$WORK/keys.swift" "$WORK"
build() { # folder version build-number public-key
  UPDATE_TEST=1 BUNDLE_ID="$ID" APP_VERSION="$2" BUILD_NUMBER="$3" UPDATE_PUBLIC_KEY="$(cat "$WORK/$4.pub")" \
    UPDATE_FEED_URL="http://127.0.0.1:$PORT/appcast.xml" "$ROOT/scripts/make-app.sh" "$WORK/$1" > "$WORK/build-$1.log" 2>&1 || { tail -20 "$WORK/build-$1.log"; exit 1; }
}
build old 0.0.1 1 good; build good 0.0.2 2 good; build forged 0.0.2 2 forged
echo "Test update" > "$WORK/notes.md"
for key in good forged; do
  "$ROOT/scripts/package-update.sh" "$WORK/$key/Disc to Plex.app" "$WORK/feed-$key" "$WORK/notes.md" "http://127.0.0.1:$PORT/" --ed-key-file "$WORK/$key.key" >/dev/null
done
# The genuine update list, but the download was swapped.
cp -R "$WORK/feed-good" "$WORK/feed-swapped"
cp "$WORK/feed-forged/Disc-to-Plex-0.0.2.zip" "$WORK/feed-swapped/"

update_error() { defaults read "$ID" UpdateTestError 2>/dev/null || true; }
installed() { /usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$RUN/Contents/Info.plist" 2>/dev/null || true; }
launch() { # feed
  defaults delete "$ID" >/dev/null 2>&1 || true
  ditto "$WORK/old/Disc to Plex.app" "$RUN"
  python3 -m http.server "$PORT" --bind 127.0.0.1 --directory "$WORK/feed-$1" > "$WORK/server-$1.log" 2>&1 & SERVER=$!
  sleep 1
  open -n "$RUN"
  LAUNCHED=$SECONDS
}
finish() { stop_app; kill "$SERVER" 2>/dev/null || true; wait "$SERVER" 2>/dev/null || true; SERVER=""; rm -rf "$RUN"; }

echo "==> Real update"
launch good
for _ in $(seq 40); do grep -q "Disc-to-Plex-0.0.2.zip" "$WORK/server-good.log" && break; sleep 0.25; done
sleep 4
[[ "$(installed)" == 1 ]] && pgrep -f "$RUN/Contents/MacOS/DiscToPlex" >/dev/null || { echo "FAILED: installed or quit during a film"; exit 1; }
echo "ok: downloaded, but waits while a film is in progress"
for _ in $(seq 60); do [[ "$(installed)" == 2 ]] && pgrep -f "$RUN/Contents/MacOS/DiscToPlex" >/dev/null && break; sleep 0.5; done
sleep 2
[[ "$(installed)" == 2 ]] || { echo "FAILED: still version $(installed)"; cat "$WORK/server-good.log"; exit 1; }
codesign --verify --strict --deep "$RUN"
[[ -z "$(update_error)" ]] || { echo "FAILED: $(update_error)"; exit 1; }
pgrep -f "$RUN/Contents/MacOS/DiscToPlex" >/dev/null || { echo "FAILED: updated but not restarted"; exit 1; }
echo "ok: 0.0.1 replaced itself with 0.0.2, the signature is valid, and it restarted"
finish

refused() { # feed, what the app must have fetched, the refusal Sparkle must report
  launch "$1"
  for _ in $(seq 40); do grep -q "$2" "$WORK/server-$1.log" && break; sleep 0.5; done
  grep -q "$2" "$WORK/server-$1.log" || { echo "FAILED: the app never fetched $2, so this proves nothing"; cat "$WORK/server-$1.log"; exit 1; }
  # The app holds every install back for its first 12 seconds, so look well after that,
  # and want Sparkle's own refusal too: "not installed yet" is no proof.
  while (( SECONDS - LAUNCHED < 20 )); do sleep 0.5; done
  [[ "$(installed)" == 1 ]] || { echo "FAILED: a bad update was installed"; exit 1; }
  [[ "$(update_error)" == "SUSparkleErrorDomain $3:"*"improperly signed"* ]] || { echo "FAILED: not installed, but not refused for its signature either: $(update_error)"; exit 1; }
  echo "ok: refused, still 0.0.1 ($(update_error))"
  finish
}
echo "==> Update list and app signed with another key"
refused forged appcast.xml 1000        # SUAppcastError
echo "==> Genuine update list, swapped download"
refused swapped Disc-to-Plex-0.0.2.zip 4005   # SUInstallationError

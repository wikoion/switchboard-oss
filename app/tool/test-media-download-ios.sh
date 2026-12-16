#!/bin/bash
# Saves a received photo and video to Photos through the chat's Save to
# Photos action, in the real app on a throwaway iOS Simulator, against the
# throwaway demo backend's "Saved media" chat
# (integration_test/media_download_test.dart). From the repository root:
#
#   app/tool/test-media-download-ios.sh [output dir]
#
# It runs the test twice, with Photos access denied and then granted; checks
# that what landed in the Simulator's Photos library is byte for byte the
# uploaded originals, that the photo decodes and that the video decodes to
# the end; then opens the photo and plays the video in the Photos app
# (tool/photos-app-check). The log, the Photos files and the Photos app's
# screenshots go to the output dir. The Simulator and the demo backend are
# deleted afterwards.
#
# The demo backend is this run's own: its own Docker containers, volume
# and network, and free ports, so it never meets another run's.
#
# Needs Xcode, Docker (for tool/demo/demo.sh), ffprobe, ffmpeg and the
# xcodeproj gem (CocoaPods ships it).
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
app=$repo/app
out=${1:-${TMPDIR:-/tmp}/media-download-ios.$$}
mkdir -p "$out"
out=$(cd "$out" && pwd)
exec > >(tee "$out/test.log") 2>&1

bundle=com.richarddraycott.switchboard
flutter=${FLUTTER:-flutter}
demo=$app/tool/demo/demo.sh
export SB_DEMO_DIR=$out/demo
export SB_DEMO_NAME=sbmedia-$$
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port=$(free_port)
export SB_DEMO_PORT=$port SB_DEMO_HUB_PORT=$(free_port) SB_DEMO_BRIDGE_PORT=$(free_port)
udid=
# Set before the demo backend starts: everything it makes carries this
# run's name, so cleaning up after a start that failed half way removes
# only this run's leftovers.
demo_started=

step() { printf '\n== %s (%s)\n' "$1" "$(date +%H:%M:%S)"; }

cleanup() {
  status=$?
  step "Cleaning up"
  if [ -n "$udid" ]; then
    xcrun simctl shutdown "$udid" >/dev/null 2>&1 || true
    xcrun simctl delete "$udid" || true
  fi
  if [ -n "$demo_started" ]; then sh "$demo" down || true; fi
  echo "test-media-download-ios: exit $status"
}
trap cleanup EXIT

step "Demo backend ($SB_DEMO_NAME on localhost:$port)"
demo_started=1
sh "$demo" up
media_json=$(sh "$demo" media)
cp "$media_json" "$out/media.json"
python3 - "$media_json" "$SB_DEMO_DIR/secrets/password" "$port" > "$out/defines.json" <<'EOF'
import json, sys
media = json.load(open(sys.argv[1]))
print(json.dumps({
    "SB_MEDIA_SERVER": f"http://localhost:{sys.argv[3]}",
    "SB_MEDIA_USER": "alex",
    "SB_MEDIA_PASSWORD": open(sys.argv[2]).read().strip(),
    "SB_MEDIA_ROOM": media["room"],
}))
EOF

step "Simulator"
runtime=$(xcrun simctl list -j runtimes available | python3 -c '
import json, sys
rs = [r for r in json.load(sys.stdin)["runtimes"] if r["platform"] == "iOS" and r["isAvailable"]]
rs.sort(key=lambda r: [int(p) for p in r["version"].split(".")])
print(rs[-1]["identifier"])')
for model in "iPhone 17" "iPhone 16"; do
  udid=$(xcrun simctl create "Switchboard media download test" "$model" "$runtime" 2>/dev/null) && break
done
[ -n "$udid" ] || { echo "couldn't create a Simulator" >&2; exit 1; }
echo "$model, $runtime: $udid"
xcrun simctl boot "$udid"
xcrun simctl bootstatus "$udid" -b >/dev/null
dcim=$HOME/Library/Developer/CoreSimulator/Devices/$udid/data/Media/DCIM

run_test() {
  (cd "$app" && "$flutter" test integration_test/media_download_test.dart -d "$udid" \
    --dart-define-from-file="$out/defines.json" --dart-define=SB_MEDIA_PHOTOS="$1")
}

step "Photos access denied"
xcrun simctl privacy "$udid" revoke photos-add "$bundle"
xcrun simctl privacy "$udid" revoke photos "$bundle" || true
run_test denied

library() { if [ -d "$dcim" ]; then find "$dcim" -type f | sort; fi; }
library > "$out/library-before.txt"

step "Photos access granted (add only)"
xcrun simctl privacy "$udid" grant photos-add "$bundle"
run_test granted

step "Photos library"
library > "$out/library-after.txt"
comm -13 "$out/library-before.txt" "$out/library-after.txt" > "$out/library-new.txt"
cat "$out/library-new.txt"
mkdir -p "$out/photos"
photo=
video=
while read -r f; do
  cp "$f" "$out/photos/"
  sum=$(shasum -a 256 "$f" | cut -d' ' -f1)
  kind=$(python3 -c '
import json, sys
m = json.load(open(sys.argv[1]))
print(next((k for k in ("photo", "video") if m[k]["sha256"] == sys.argv[2]), "other"))' "$out/media.json" "$sum")
  echo "$(basename "$f"): sha256 $sum, $kind"
  case $kind in
    photo) photo=$f ;;
    video) video=$f ;;
  esac
done < "$out/library-new.txt"
new=$(wc -l < "$out/library-new.txt" | tr -d ' ')
[ "$new" = 2 ] || { echo "expected 2 new items in Photos (the photo and the video), found $new" >&2; exit 1; }
[ -n "$photo" ] || { echo "no file in Photos matches the uploaded photo" >&2; exit 1; }
[ -n "$video" ] || { echo "no file in Photos matches the uploaded video" >&2; exit 1; }
echo "Photo: $(sips -g format -g pixelWidth -g pixelHeight "$photo" | tail -n 3 | tr -s ' \n' ' ')"
echo "Video: $(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height:format=duration \
  -of compact=p=0 "$video" | tr '\n' ' ')"
# Every frame decodes.
frames=$(ffmpeg -v error -i "$video" -map 0:v:0 -f framemd5 - | grep -vc '^#')
echo "Video decodes: $frames frames"
[ "$frames" -gt 0 ]

step "Photos app"
# Opens the newest photo and the newest video, the two just saved, and
# watches the video play.
"$app/tool/photos-app-check/check-photos-app.sh" "$udid" "$out/photos-app"
echo "Photos app screenshots: $out/photos-app"
echo "PASS: both saves reached Photos as the originals, and open and play there; see $out"

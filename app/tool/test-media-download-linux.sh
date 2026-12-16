#!/bin/bash
# Saves a received photo and video to Downloads through the chat's Save to
# Downloads action, in the real Linux app under Xvfb, against this run's own
# demo backend's "Saved media" chat (integration_test/media_download_test.dart).
# On a Linux machine, from the repository root:
#
#   app/tool/test-media-download-linux.sh [output dir]
#
# The app runs with a throwaway home folder whose user-dirs.dirs names a
# Downloads folder of its own ("Saved downloads"); Flutter's, cargo's and
# rustup's caches stay where they are, on a private D-Bus bus
# with a throwaway keyring for the app's session. The test saves both
# attachments, saves the photo again, and opens and plays the saved files;
# afterwards this script checks the files in that folder again itself: the
# uploaded originals byte for byte, the first copy kept, and the video
# decoding to the end. The demo backend and the home folder are deleted
# afterwards; the log and the saved files stay in the output dir.
#
# With SB_MEDIA_SERVER, SB_MEDIA_PASSWORD and SB_MEDIA_ROOM set (SB_MEDIA_USER
# defaults to alex), it uses that backend instead, for example a demo
# backend on another machine after `demo.sh media`, and needs no Docker.
#
# Needs Docker (for tool/demo/demo.sh), Xvfb, dbus-run-session,
# gnome-keyring-daemon, xdg-user-dir (xdg-user-dirs), ffprobe and ffmpeg.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
app=$repo/app
out=${1:-${TMPDIR:-/tmp}/media-download-linux.$$}
mkdir -p "$out"
out=$(cd "$out" && pwd)
exec > >(tee "$out/test.log") 2>&1

flutter=${FLUTTER:-flutter}
demo=$app/tool/demo/demo.sh
export SB_DEMO_DIR=$out/demo
export SB_DEMO_NAME=sbmedia-$$
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
port=$(free_port)
export SB_DEMO_PORT=$port SB_DEMO_HUB_PORT=$(free_port) SB_DEMO_BRIDGE_PORT=$(free_port)
display=:${SB_XVFB_DISPLAY:-79}
home=$(mktemp -d)
downloads="$home/Saved downloads"
demo_started=
xvfb=

step() { printf '\n== %s (%s)\n' "$1" "$(date +%H:%M:%S)"; }

cleanup() {
  status=$?
  step "Cleaning up"
  if [ -n "$xvfb" ]; then kill "$xvfb" 2>/dev/null || true; fi
  if [ -n "$demo_started" ]; then sh "$demo" down || true; fi
  if [ -d "$downloads" ]; then cp -R "$downloads" "$out/downloads" || true; fi
  python3 -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$home"
  echo "test-media-download-linux: exit $status"
}
trap cleanup EXIT

if [ -n "${SB_MEDIA_SERVER:-}" ]; then
  step "Backend $SB_MEDIA_SERVER"
  server=$SB_MEDIA_SERVER
  password=${SB_MEDIA_PASSWORD:?set SB_MEDIA_PASSWORD with SB_MEDIA_SERVER}
  room=${SB_MEDIA_ROOM:?set SB_MEDIA_ROOM with SB_MEDIA_SERVER}
else
  step "Demo backend ($SB_DEMO_NAME on localhost:$port)"
  demo_started=1
  sh "$demo" up
  media_json=$(sh "$demo" media)
  cp "$media_json" "$out/media.json"
  server=http://localhost:$port
  password=$(cat "$SB_DEMO_DIR/secrets/password")
  room=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["room"])' "$media_json")
fi
python3 - "$server" "${SB_MEDIA_USER:-alex}" "$password" "$room" "$downloads" "$app/integration_test/fixtures" \
  > "$out/defines.json" <<'EOF'
import json, sys
keys = ["SB_MEDIA_SERVER", "SB_MEDIA_USER", "SB_MEDIA_PASSWORD", "SB_MEDIA_ROOM", "SB_MEDIA_DOWNLOADS", "SB_MEDIA_FIXTURES"]
print(json.dumps(dict(zip(keys, sys.argv[1:]))))
EOF

step "Throwaway home folder"
mkdir -p "$home/.config"
# xdg-user-dir reads this; the folder itself doesn't exist yet, so the
# first save has to make it.
printf 'XDG_DOWNLOAD_DIR="$HOME/Saved downloads"\n' > "$home/.config/user-dirs.dirs"
cat "$home/.config/user-dirs.dirs"
echo "HOME=$home"

step "Save through the chat (Xvfb $display)"
Xvfb "$display" -screen 0 1280x900x24 -nolisten tcp >/dev/null 2>&1 &
xvfb=$!
sleep 1
bus=$out/session-bus.conf
cat > "$bus" <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <servicedir>/usr/share/dbus-1/services</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
# The app keeps its session with libsecret: a throwaway keyring in the
# throwaway home, unlocked, and named as the default one. Without it the
# first write asks, in a prompt nobody answers, to create one; an empty
# password doesn't create it either.
mkdir -p "$home/.local/share/keyrings"
printf login > "$home/.local/share/keyrings/default"
(cd "$app" && dbus-run-session --config-file="$bus" -- \
  env -u GNOME_KEYRING_CONTROL -u WAYLAND_DISPLAY -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u XDG_CACHE_HOME \
  HOME="$home" PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}" CARGO_HOME="${CARGO_HOME:-$HOME/.cargo}" \
  RUSTUP_HOME="${RUSTUP_HOME:-$HOME/.rustup}" NO_AT_BRIDGE=1 DISPLAY="$display" GDK_BACKEND=x11 \
  sh -c 'printf throwaway | gnome-keyring-daemon --unlock --components=secrets >/dev/null &&
    exec "$0" test integration_test/media_download_test.dart -d linux --dart-define-from-file="$1"' \
  "$flutter" "$out/defines.json")

step "Downloads, checked again"
ls -l "$downloads"
check() {
  local saved=$downloads/$1 original=$app/integration_test/fixtures/$2
  [ -f "$saved" ] || { echo "missing: $saved" >&2; exit 1; }
  cmp "$saved" "$original" || { echo "$1 differs from the uploaded $2" >&2; exit 1; }
  echo "$1: same bytes as the uploaded $2 ($(wc -c < "$saved" | tr -d ' ') bytes)"
}
check pier.png pier.png
check "pier (2).png" pier.png
check harbour.mp4 harbour.mp4
echo "Video: $(ffprobe -v error -select_streams v:0 -show_entries stream=codec_name,width,height:format=duration \
  -of compact=p=0 "$downloads/harbour.mp4" | tr '\n' ' ')"
frames=$(ffmpeg -v error -i "$downloads/harbour.mp4" -map 0:v:0 -f framemd5 - | grep -vc '^#')
echo "Video decodes: $frames frames"
[ "$frames" -gt 0 ]
echo "PASS: both saves reached $downloads as the originals; see $out"

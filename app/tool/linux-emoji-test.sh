#!/bin/sh
# Runs integration_test/emoji_test.dart in the real Linux window under Xvfb
# on a private D-Bus bus, and types, pastes and clicks into that window with
# xdotool when the test asks. It checks the bundled emoji font draws skin
# tones, flags and joined emoji as single glyphs, that shortcodes expand
# only where they should, and screenshots the picker, the composer and the
# conversation into the output directory to look at. Only those files
# there are replaced; the rest of the directory is left alone.
#   tool/linux-emoji-test.sh [out-dir]   (default build/emoji-test)
# Needs Xvfb, xdotool, fontconfig's fc-list and ImageMagick's import. The
# point is a host with no emoji font installed, so it stops if it finds one.
# It leaves the test as the debug bundle's entry point: run
# `flutter build linux --debug` before tool/linux-shot.sh.
set -eu
cd "$(dirname "$0")/.."
out=${1:-build/emoji-test}
if [ -n "${FLUTTER_ROOT:-}" ]; then
  flutter=$FLUTTER_ROOT/bin/flutter
else
  flutter=$(command -v flutter || echo "$HOME/development/flutter/bin/flutter")
fi
display=:${SB_XVFB_DISPLAY:-79}
x() { env DISPLAY="$display" xdotool "$@"; }

# Text fonts such as DejaVu Sans carry a few monochrome emoji like U+1F602,
# but only an emoji font has the skin-tone modifiers and regional
# indicators that tones and flags are built from.
emoji_fonts=$(fc-list ':charset=1f3fd 1f1ec' family)
if [ -n "$emoji_fonts" ]; then
  echo "An emoji font is installed ($emoji_fonts); run this where none is." >&2
  exit 1
fi
echo "fc-list :charset='1f3fd 1f1ec' found no font"
echo "fonts with U+1F602: $(fc-list ':charset=1f602' family | tr '\n' ';')"

mkdir -p "$out"
out=$(cd "$out" && pwd)
shots="picker tones composer conversation"
for shot in $shots; do rm -f "$out/$shot.png"; done
steps=$(mktemp -d)

Xvfb "$display" -screen 0 1400x1000x24 -nolisten tcp >/dev/null 2>&1 &
xvfb=$!
bus=$(mktemp)
test=
trap 'kill $test $xvfb 2>/dev/null || true; rm -rf "$bus" "$steps"' EXIT
# A bus with no service files, so nothing on it reaches the real session.
cat >"$bus" <<'EOF'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
EOF
sleep 1

dbus-run-session --config-file="$bus" -- \
  env -u GNOME_KEYRING_CONTROL -u WAYLAND_DISPLAY NO_AT_BRIDGE=1 \
  DISPLAY="$display" GDK_BACKEND=x11 \
  "$flutter" test integration_test/emoji_test.dart -d linux \
  --dart-define=SB_EMOJI_DIR="$steps" &
test=$!

# Do each step the test asks for, in order, until it ends. No window
# manager runs under Xvfb, so the window has no title bar and its own
# coordinates are the Flutter view's.
n=1
while kill -0 "$test" 2>/dev/null; do
  if [ ! -f "$steps/$n.todo" ]; then
    sleep 0.2
    continue
  fi
  action=$(sed -n 1p "$steps/$n.todo")
  arg=$(sed -n 2p "$steps/$n.todo")
  w=$(x search --onlyvisible --name '^Switchboard$' | head -n 1)
  echo "step $n: $action $arg"
  case $action in
    type)
      x windowfocus --sync "$w"
      x type --delay 60 -- "$arg"
      ;;
    key)
      x windowfocus --sync "$w"
      x key -- "$arg"
      ;;
    click)
      x mousemove --window "$w" ${arg% *} ${arg#* } click 1
      ;;
    rightclick)
      x mousemove --window "$w" ${arg% *} ${arg#* } click 3
      ;;
    shot)
      sleep 1
      import -display "$display" -window "$w" "$out/$arg.png"
      echo "  $out/$arg.png"
      ;;
  esac
  sleep 0.3
  touch "$steps/$n.done"
  n=$((n + 1))
done
status=0
wait "$test" || status=$?
test=
for shot in $shots; do ls -l "$out/$shot.png" || status=1; done
exit $status

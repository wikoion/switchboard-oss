#!/bin/sh
# Focused Simulator check of the Share extension: the app-to-extension
# session handoff, the chat chooser, and real photo and video sends, against
# the demo backend with its generated test account. Run it from the
# repository root, through the build lane (it builds the app and boots its
# own Simulator):
#
#   foreman lane app/tool/test-incoming-media-share-ios.sh
#
# What it does, in order, stopping at the first failure:
#  1. starts a demo backend of its own (app/tool/demo/demo.sh up, with
#     containers named for this run and free ports, so it neither collides
#     with nor removes another run's), gives a fictional contact a real
#     device (core/examples/share_receiver.rs) and makes the share chats
#     (tool/share-fixtures/share_fixtures.py): plain, encrypted, an
#     invitation, a read-only chat, a photos-only chat, a PNG-only chat,
#     one that takes photos up to 1 KB, one that takes photos up to 64
#     pixels wide and one that takes no video of any length
#  2. builds the app at the base commit (origin/main, or SB_SHARE_BASE) and
#     this tree for the Simulator, signed in to the demo account by itself,
#     and checks this build embeds ShareExtension.appex with the App Group
#     and keychain group, and the core's share calls
#  3. upgrade: installs the base build on a new Simulator, lets it sign in
#     and sync the encrypted chat, backs up its data container, installs
#     this build over it and checks the store moved into the App Group (the
#     old one kept as a backup) without a new device or sign-in, and that
#     Switchboard shows the encrypted chat's message from before the upgrade
#     (ios/RunnerUITests/ShareSheetUITests.swift, testHistoryAfterUpgrade)
#  4. with Switchboard terminated, drives Photos' and Files' share sheets
#     into the extension (the same UI tests) and checks on the server, after
#     each:
#       cancelling sends nothing; invited, read-only, photos-only, PNG-only,
#       1 KB, 64-pixel and video-length chats can't be chosen for what they
#       can't take
#       a photo arrives in the plain chat as m.image
#       a photo and a video arrive in the encrypted chat, and the contact's
#       device decrypts both
#       a video shared from Files arrives as m.video
#     Every received file is decoded on this Mac
#     (tool/share-fixtures/open_media.swift): the photo to pixels, a frame
#     of the video.
#  5. opens Switchboard, sends it to the background, has the contact send a
#     message meanwhile, and checks it shows once Switchboard is back in the
#     foreground (testResumesAfterBackground)
#  The Files share runs last, after step 5: its UI changes most between iOS
#  versions.
#
# The base build's worktree ($work/base-<commit>, under app/build) is kept
# for the next run: building it from nothing takes over an hour here.
# Remove it with git worktree remove when done.
#
# SB_SHARE_KEEP=1 keeps the Simulator and backend afterwards;
# SB_SHARE_UPGRADE=0 skips the base build and the upgrade (step 3);
# SB_SHARE_RUNTIME picks the iOS runtime (default: the newest installed).
# The team for signing (the app and extension share a keychain group) comes
# from ios/Flutter/Local.xcconfig, SB_TEAM, or the Apple Development
# certificate in the login keychain.
set -eu

[ -x app/tool/test-incoming-media-share-ios.sh ] || {
  echo "run this from the repository root" >&2
  exit 2
}
root=$(pwd)
work=${SB_SHARE_WORK:-$root/app/build/share-check}
mkdir -p "$work"
. app/tool/rust-path.sh

# The demo backend's containers, volume and network are this run's alone,
# on free ports: another run's backend is neither in the way nor taken down.
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
export SB_DEMO_NAME=${SB_DEMO_NAME:-sbshare-$$}
export SB_DEMO_PORT=${SB_DEMO_PORT:-$(free_port)}
export SB_DEMO_HUB_PORT=${SB_DEMO_HUB_PORT:-$(free_port)}
export SB_DEMO_BRIDGE_PORT=${SB_DEMO_BRIDGE_PORT:-$(free_port)}

bundle=com.richarddraycott.switchboard
hs=http://localhost:$SB_DEMO_PORT
domain=demo.internal
owner=alex
demo_dir=$work/demo-$SB_DEMO_NAME
export SB_DEMO_DIR=$demo_dir
fixtures=$work/fixtures.json
receiver_dir=$work/receiver
results=$work/results.txt
: > "$results"

step() { printf '\n== %s\n' "$*"; }
pass() { echo "PASS $*" | tee -a "$results"; }
fail() {
  echo "FAIL $*" | tee -a "$results" >&2
  exit 1
}
now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }

device=
local_xcconfig=
demo_started=
cleanup() {
  status=$?
  if [ "${SB_SHARE_KEEP:-0}" != 1 ]; then
    [ -n "$device" ] && xcrun simctl delete "$device" >/dev/null 2>&1 || true
    # Only this run's backend, by its own name.
    [ -n "$demo_started" ] && sh app/tool/demo/demo.sh down >/dev/null 2>&1 || true
  fi
  [ -n "$local_xcconfig" ] && rm -f "$local_xcconfig"
  echo
  echo "Results ($results):"
  cat "$results"
  exit $status
}
trap cleanup EXIT INT TERM

# --- Signing team -----------------------------------------------------------
team_config() {
  dir=$1/app/ios/Flutter
  [ -f "$dir/Local.xcconfig" ] && return 0
  team=${SB_TEAM:-}
  if [ -z "$team" ]; then
    team=$(security find-certificate -c "Apple Development" -p 2>/dev/null |
      openssl x509 -noout -subject -nameopt multiline 2>/dev/null |
      sed -n 's/^ *organizationalUnitName *= *//p' | head -n 1)
  fi
  [ -n "$team" ] || fail "no signing team: set SB_TEAM or add ios/Flutter/Local.xcconfig"
  echo "DEVELOPMENT_TEAM = $team" > "$dir/Local.xcconfig"
  [ "$1" = "$root" ] && local_xcconfig=$dir/Local.xcconfig
  return 0
}

# --- 1. Backend, receiver and chats ------------------------------------------
step "demo backend ($SB_DEMO_NAME on port $SB_DEMO_PORT)"
demo_started=1
sh app/tool/demo/demo.sh up
password=$(cat "$demo_dir/secrets/password")
as_token=$(cat "$demo_dir/secrets/as_token")

step "receiver device"
receiver=$(cd core && cargo run --quiet --example share_receiver -- prepare "$hs" "$as_token" "$receiver_dir" share_device)
echo "receiver: $receiver"

step "share chats"
python3 app/tool/share-fixtures/share_fixtures.py setup "$hs" "$domain" "$owner" "$as_token" "$fixtures" "$receiver"
room() { python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["rooms"][sys.argv[2]])' "$fixtures" "$1"; }
contact=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["contact"])' "$fixtures")

# Decodes received media on this Mac, as a receiver's client would.
xcrun swiftc -o "$work/open_media" app/tool/share-fixtures/open_media.swift > "$work/open_media-build.log" 2>&1 ||
  { cat "$work/open_media-build.log"; fail "building open_media"; }

# --- 2. Builds ------------------------------------------------------------------
defines="--dart-define=SB_DEV_SERVER=$hs --dart-define=SB_DEV_USER=$owner --dart-define=SB_DEV_PASSWORD=$password"
build() {
  (cd "$1/app" && flutter pub get >/dev/null && flutter build ios --simulator --debug $defines)
}

step "this build"
team_config "$root"
build "$root"
new_app=$root/app/build/ios/iphonesimulator/Runner.app
appex=$new_app/PlugIns/ShareExtension.appex
[ -d "$appex" ] || fail "ShareExtension.appex is not embedded"
[ "$(plutil -extract NSExtension.NSExtensionPointIdentifier raw "$appex/Info.plist")" = com.apple.share-services ] ||
  fail "the extension is not a share extension"
# Simulator builds are signed ad hoc with no entitlements: Xcode puts them
# in the executable's __TEXT,__entitlements section, which the Simulator
# reads. Device builds have them in the signature.
entitlements() {
  exe=$1/$(plutil -extract CFBundleExecutable raw "$1/Info.plist")
  xcrun segedit "$exe" -extract __TEXT __entitlements /dev/stdout 2>/dev/null || true
  codesign -d --entitlements - --xml "$1" 2>/dev/null || true
}
for target in "$new_app" "$appex"; do
  ents=$(entitlements "$target")
  echo "$ents" | grep -q "group.com.richarddraycott.switchboard<" || fail "$(basename "$target") lacks the App Group"
  echo "$ents" | grep -q "com.richarddraycott.switchboard.shared" || fail "$(basename "$target") lacks the keychain group"
done
nm -gU "$new_app/Frameworks/switchboard_core.framework/switchboard_core" | grep -q '_sb_share_send$' ||
  fail "the core framework doesn't export the share calls"
otool -L "$appex/ShareExtension" | grep -q switchboard_core.framework || fail "the extension doesn't link the core"
pass "ShareExtension.appex embedded, with the App Group, keychain group and core share calls"


if [ "${SB_SHARE_UPGRADE:-1}" = 1 ]; then
  step "base build"
  base=${SB_SHARE_BASE:-origin/main}
  base_tree=$work/base-$(git rev-parse --short "$base")
  [ -d "$base_tree" ] || { git worktree prune; git worktree add --detach "$base_tree" "$base"; }
  team_config "$base_tree"
  build "$base_tree"
  base_app=$base_tree/app/build/ios/iphonesimulator/Runner.app
fi

# --- Simulator ----------------------------------------------------------------
step "simulator"
runtime=${SB_SHARE_RUNTIME:-$(xcrun simctl list runtimes available | sed -n 's/.* - \(com\.apple\.CoreSimulator\.SimRuntime\.iOS-[0-9-]*\)$/\1/p' | tail -n 1)}
device=$(xcrun simctl create "sb-share-$$" "iPhone 16" "$runtime")
xcrun simctl boot "$device"
xcrun simctl bootstatus "$device" -b >/dev/null
echo "device $device on $runtime" | tee -a "$results"
# The video for Files' On My iPhone (Photos gets it before the share sheet
# step, below).
local_storage=$(xcrun simctl get_app_container "$device" com.apple.DocumentsApp groups 2>/dev/null |
  sed -n 's/^group\.com\.apple\.FileProvider\.LocalStorage[[:space:]]*//p')
if [ -n "$local_storage" ]; then
  mkdir -p "$local_storage/File Provider Storage"
  cp app/tool/share-fixtures/blue-1s.mp4 "$local_storage/File Provider Storage/share-video.mp4"
fi

data_container() { xcrun simctl get_app_container "$device" "$bundle" data; }
group_container() {
  xcrun simctl get_app_container "$device" "$bundle" groups | sed -n 's/^group\.com\.richarddraycott\.switchboard[[:space:]]*//p'
}
wait_for_file() {
  i=0
  until [ -e "$1" ]; do
    i=$((i + 1))
    [ $i -lt "${2:-180}" ] || return 1
    sleep 1
  done
}
devices_json() {
  curl -fsS -H "Authorization: Bearer $as_token" "$hs/_matrix/client/v3/devices?user_id=%40$owner%3A$domain"
}
ios_devices() {
  devices_json | python3 -c 'import json,sys; print(" ".join(sorted(d["device_id"] for d in json.load(sys.stdin)["devices"] if d.get("display_name") == "Switchboard iOS")))'
}
# On a fresh Simulator under load, a simctl call (addmedia, launch) can
# hang for good while the system finishes setting up; one sent later works.
# So each try gets a time limit.
simctl=$(xcrun -f simctl)
sim_launch() {
  for try in 1 2 3 4 5 6; do
    perl -e 'alarm shift; exec @ARGV' 90 "$simctl" launch "$device" "$1" >/dev/null && return 0
    echo "launching $1 didn't finish (try $try)"
    sleep 30
  done
  fail "couldn't launch $1 on the Simulator"
}
run_app() {
  sim_launch "$bundle"
  sleep "${1:-45}"
  xcrun simctl terminate "$device" "$bundle" >/dev/null 2>&1 || true
}
encrypted=$(room encrypted)
plain=$(room plain)

# Built once, where flutter build put the app (its BUILD_DIR and Swift
# packages), so the plugins' packages find the Flutter framework; then
# each test runs on its own without building.
step "UI tests build"
: > "$work/ui-build.stamp"
(cd app/ios && xcodebuild build-for-testing -workspace Runner.xcworkspace -scheme ShareSheetUITests \
  -destination "id=$device" -clonedSourcePackagesDirPath "$root/app/build/ios/SourcePackages" \
  "BUILD_DIR=$root/app/build/ios" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES) > "$work/ui-build.log" 2>&1 ||
  { tail -n 40 "$work/ui-build.log"; fail "building the UI tests (see $work/ui-build.log)"; }
# The .xctestrun goes to DerivedData's products folder, not BUILD_DIR
# (-H: DerivedData may be a symlink).
xctestrun=$(find -H "$root/app/build/ios" "$HOME/Library/Developer/Xcode/DerivedData" -maxdepth 4 \
  -name 'ShareSheetUITests_*.xctestrun' -newer "$work/ui-build.stamp" 2>/dev/null | head -n 1)
[ -n "$xctestrun" ] || fail "no .xctestrun after building the UI tests (see $work/ui-build.log)"
ui_test() {
  rm -rf "$work/$1.xcresult"
  xcodebuild test-without-building -xctestrun "$xctestrun" \
    -destination "id=$device" -only-testing:"RunnerUITests/ShareSheetUITests/$1" \
    -resultBundlePath "$work/$1.xcresult" > "$work/$1.log" 2>&1 ||
    { tail -n 40 "$work/$1.log"; fail "$1 (see $work/$1.log)"; }
}

# --- 3. Upgrade ---------------------------------------------------------------
if [ "${SB_SHARE_UPGRADE:-1}" = 1 ]; then
  step "upgrade from $base"
  xcrun simctl install "$device" "$base_app"
  run_app 60
  old_store=$(data_container)/Library/Application\ Support/matrix
  wait_for_file "$old_store/matrix-sdk-crypto.sqlite3" 120 || fail "the base build didn't make its store"
  # History in the encrypted chat: the contact's device writes to it, and
  # the base build syncs and decrypts it.
  (cd core && cargo run --quiet --example share_receiver -- say "$hs" "$receiver_dir" "$encrypted" "Before the upgrade")
  run_app 45
  before=$(ios_devices)
  [ -n "$before" ] || fail "the base build isn't signed in"
  cp -R "$(data_container)" "$work/backup-data-container"
  echo "backed up the base build's data container to $work/backup-data-container"
  xcrun simctl install "$device" "$new_app"
  run_app 60
  group=$(group_container)
  [ -n "$group" ] && [ -f "$group/matrix/matrix-sdk-crypto.sqlite3" ] || fail "the store didn't move into the App Group"
  [ -d "$(data_container)/Library/Application Support/matrix.backup-before-app-group" ] ||
    fail "the old store wasn't kept as a backup"
  [ ! -e "$(data_container)/Library/Application Support/matrix" ] || fail "the old store is still in use"
  after=$(ios_devices)
  [ "$before" = "$after" ] || fail "the upgrade changed the device ($before -> $after)"
  pass "upgrade kept the device ($after) and moved the store into the App Group, with a backup"
  ui_test testHistoryAfterUpgrade
  pass "after the upgrade, Switchboard shows the encrypted chat's message from before it"
else
  xcrun simctl install "$device" "$new_app"
  run_app 60
  group=$(group_container)
  [ -n "$group" ] && [ -f "$group/matrix/matrix-sdk-crypto.sqlite3" ] || fail "the store isn't in the App Group"
fi
xcrun simctl io "$device" screenshot "$work/app-after-upgrade.png" >/dev/null 2>&1 || true

# --- 4. Share sheet -------------------------------------------------------------
# The Simulator ships sample photos; the video goes in with simctl addmedia.
# A fresh Simulator upgrades its photo library first (about 10 minutes at
# load average 500), and an import sent meanwhile hangs for good, so it
# waits until now and each try gets 2 minutes.
step "video into Photos"
imported=
for attempt in 1 2 3 4 5 6 7 8; do
  if perl -e 'alarm shift; exec @ARGV' 120 "$simctl" addmedia "$device" app/tool/share-fixtures/blue-1s.mp4; then
    imported=1
    break
  fi
  echo "addmedia didn't finish (try $attempt)"
  sleep 30
done
[ -n "$imported" ] || fail "couldn't add the video to the Simulator's photo library"
echo "video imported (try $attempt)" | tee -a "$results"

events() { python3 app/tool/share-fixtures/share_fixtures.py events "$hs" "$as_token" "$fixtures" "$@"; }
# Checks the received media messages are the msgtypes given and that each
# file decodes as its kind: "opened FILE m.image m.video".
opened() { python3 app/tool/share-fixtures/check_opened.py "$work/open_media" "$@"; }
media=$work/received
rm -rf "$work"/*.xcresult

step "cancel"
since=$(now_ms)
ui_test testCancelSendsNothing
for key in plain encrypted photos pngonly small narrow short; do
  [ "$(events "$key" "$since")" = "[]" ] || fail "cancelling sent something to $key"
done
pass "cancelling sent nothing; for a JPEG photo, the invitation, read-only, PNG-only, 1 KB and 64-pixel chats couldn't be chosen and the photos-only and video-length chats could"

step "photo to the plain chat"
since=$(now_ms)
ui_test testSendPhoto
sleep 3
events plain "$since" "$media/plain-photo" > "$work/plain-photo.json"
opened "$work/plain-photo.json" m.image || fail "the photo didn't arrive as an m.image that opens: $(cat "$work/plain-photo.json")"
pass "photo arrived in the plain chat as m.image, and the contact's copy decodes"

step "photo and video to the encrypted chat"
since=$(now_ms)
ui_test testSendMixedToEncrypted
sleep 3
(cd core && cargo run --quiet --example share_receiver -- verify "$hs" "$receiver_dir" "$encrypted" "$since" "$media/encrypted") \
  > "$work/encrypted.json"
cat "$work/encrypted.json"
python3 -c '
import json, sys
got = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
sys.exit(0 if got and all(g.get("encrypted") for g in got) else 1)' "$work/encrypted.json" ||
  fail "the shares to the encrypted chat weren't encrypted: $(cat "$work/encrypted.json")"
opened "$work/encrypted.json" m.image m.video || fail "the contact couldn't open both: $(cat "$work/encrypted.json")"
pass "with the photos-only and video-length chats greyed out, photo and video arrived encrypted; the contact's device decrypted them, and both decode"

# --- 5. The app syncs again ---------------------------------------------------
step "app resumes"
# xcodebuild hands TEST_RUNNER_-prefixed variables to the tests, unprefixed.
export TEST_RUNNER_SB_SHARE_HS=$hs TEST_RUNNER_SB_SHARE_AS_TOKEN=$as_token
export TEST_RUNNER_SB_SHARE_ROOM=$plain TEST_RUNNER_SB_SHARE_SENDER=$contact
ui_test testResumesAfterBackground
pass "after the shares, Switchboard went to the background and back, and showed a message sent meanwhile"

# --- 6. Files, last: its UI varies most between iOS versions ---------------
step "video from Files"
if [ -n "$local_storage" ]; then
  since=$(now_ms)
  ui_test testSendVideoFromFiles
  sleep 3
  events plain "$since" "$media/plain-video" > "$work/plain-video.json"
  opened "$work/plain-video.json" m.video || fail "the video didn't arrive as an m.video that opens: $(cat "$work/plain-video.json")"
  pass "video shared from Files arrived in the plain chat as m.video, and a frame of the contact's copy decodes"
else
  echo "SKIP Files: its local storage wasn't found on this runtime" | tee -a "$results"
fi

echo "all passed"

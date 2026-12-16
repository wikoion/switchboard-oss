#!/bin/bash
# Opens the newest photo and plays the newest video in the Photos app of a
# booted Simulator, through a throwaway XCUITest (PhotosAppCheckUITests.swift).
# Each step's screenshot and accessibility tree go to the output dir.
#
#   app/tool/photos-app-check/check-photos-app.sh <simulator udid> <output dir>
#
# Needs Xcode and the xcodeproj gem (CocoaPods ships it).
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
udid=$1
out=$2
mkdir -p "$out"
out=$(cd "$out" && pwd)
work=$out/project

ruby_with_xcodeproj() {
  if ruby -e 'require "xcodeproj"' 2>/dev/null; then
    ruby "$@"
    return
  fi
  local pods
  pods=$(ls -d /opt/homebrew/Cellar/cocoapods/*/libexec 2>/dev/null | tail -n 1)
  [ -n "$pods" ] || { echo "no xcodeproj gem (install CocoaPods)" >&2; return 1; }
  GEM_HOME=$pods /opt/homebrew/opt/ruby/bin/ruby "$@"
}

ruby_with_xcodeproj "$here/gen.rb" "$work"
xcodebuild build-for-testing -project "$work/PhotosAppCheck.xcodeproj" -scheme PhotosAppCheck \
  -destination "id=$udid" -derivedDataPath "$work/build" > "$out/build.log" 2>&1 \
  || { tail -n 30 "$out/build.log"; echo "building the Photos check failed (see $out/build.log)" >&2; exit 1; }
xctestrun=$(find "$work/build/Build/Products" -maxdepth 1 -name '*.xctestrun' | head -n 1)
status=0
TEST_RUNNER_PHOTOS_CHECK_OUT=$out xcodebuild test-without-building -xctestrun "$xctestrun" \
  -destination "id=$udid" -resultBundlePath "$out/result.xcresult" > "$out/test.log" 2>&1 || status=$?
grep -E 'photos-app-check:|error:|Test Case .*(passed|failed)|\*\* TEST' "$out/test.log" || true
exit $status

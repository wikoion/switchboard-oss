#!/bin/sh
# Runs add_share_extension.rb (or, with ui-tests, add_share_ui_tests.rb) with the xcodeproj gem CocoaPods ships,
# the same way Homebrew's pod wrapper does (GEM_HOME only).
set -eu
pods=$(dirname "$(dirname "$(readlink -f "$(command -v pod)")")")/libexec
script=add_share_extension.rb
[ "${1:-}" = ui-tests ] && script=add_share_ui_tests.rb
GEM_HOME="$pods" /opt/homebrew/opt/ruby/bin/ruby "$(dirname "$0")/$script"

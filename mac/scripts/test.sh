#!/bin/sh
# Runs the Mac unit tests.
#
# With only the Command Line Tools installed (no Xcode.app), SwiftPM does not
# know where Swift Testing lives, and a plain `swift test` builds and then runs
# zero tests without saying so. This passes the search paths explicitly.
set -eu

cd "$(dirname "$0")/.."

developer_dir="$(xcode-select -p 2>/dev/null || true)"
clt=/Library/Developer/CommandLineTools
frameworks="$clt/Library/Developer/Frameworks"

if [ "$developer_dir" = "$clt" ] && [ -d "$frameworks/Testing.framework" ]; then
  exec swift test \
    -Xswiftc -F -Xswiftc "$frameworks" \
    -Xswiftc -plugin-path -Xswiftc "$clt/usr/lib/swift/host/plugins/testing" \
    -Xswiftc -Xfrontend -Xswiftc -disable-cross-import-overlays \
    -Xlinker -F -Xlinker "$frameworks" \
    -Xlinker -rpath -Xlinker "$frameworks" \
    "$@"
fi

exec swift test "$@"

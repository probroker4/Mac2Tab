#!/bin/sh
# Reports what is ready and what is missing: adb, the tablet, the tablet app,
# and the macOS permissions.
set -eu

mac_dir="$(cd "$(dirname "$0")/../mac" && pwd)"
tool="$mac_dir/.build/release/extendctl"

if [ ! -x "$tool" ]; then
  echo "Building the diagnostic tool (first run only)..." >&2
  (cd "$mac_dir" && swift build -c release --product extendctl >&2)
fi

exec "$tool" doctor

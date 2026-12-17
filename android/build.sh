#!/bin/sh
# Runs Gradle for the tablet app with a known-good JDK and the Android SDK located.
#
#   ./build.sh :app:assembleDebug
#   ./build.sh :app:testDebugUnitTest
set -eu

cd "$(dirname "$0")"

# Prefer JDK 21 (what this build is tested with), then 17, then whatever is active.
if [ -z "${EXTEND_KEEP_JAVA_HOME:-}" ]; then
  for version in 21 17; do
    if home="$(/usr/libexec/java_home -v "$version" 2>/dev/null)" && [ -n "$home" ]; then
      case "$("$home/bin/java" -version 2>&1 | head -1)" in
        *"\"$version."*) JAVA_HOME="$home"; export JAVA_HOME; break ;;
      esac
    fi
  done
fi

if [ -z "${ANDROID_HOME:-}" ]; then
  if [ -n "${ANDROID_SDK_ROOT:-}" ]; then
    ANDROID_HOME="$ANDROID_SDK_ROOT"
  else
    ANDROID_HOME="$HOME/Library/Android/sdk"
  fi
  export ANDROID_HOME
fi
if [ ! -d "$ANDROID_HOME/platforms" ]; then
  echo "Android SDK not found at $ANDROID_HOME. Set ANDROID_HOME to your SDK location." >&2
  exit 1
fi

exec ./gradlew --console=plain "$@"

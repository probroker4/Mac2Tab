#!/bin/sh
# Builds mac/build/Mac2Tab.app: the menu bar app with the tablet APK inside it.
#
#   mac/scripts/bundle.sh
#
# Environment:
#   MAC2TAB_SIGN_IDENTITY  code signing identity. Defaults to the certificate
#                          made by mac/scripts/signing-identity.sh, else "-"
#                          (ad hoc).
#                          macOS ties Screen Recording and Accessibility grants
#                          to the signature. Ad hoc signatures change on every
#                          build, so the grants must be given again after each
#                          rebuild. A stable certificate keeps them (see README).
set -eu

mac_dir="$(cd "$(dirname "$0")/.." && pwd)"
root_dir="$(cd "$mac_dir/.." && pwd)"
app="$mac_dir/build/Mac2Tab.app"
apk="$root_dir/android/app/build/outputs/apk/debug/app-debug.apk"
metadata="$root_dir/android/app/build/outputs/apk/debug/output-metadata.json"
# The certificate made by signing-identity.sh, if there is one, keeps the
# signature stable so the permission grants survive rebuilds.
signing_dir="$HOME/Library/Application Support/Mac2Tab"
if [ -z "${MAC2TAB_SIGN_IDENTITY:-}" ] && [ -f "$signing_dir/signing.keychain-db" ]; then
  security unlock-keychain -p "$(cat "$signing_dir/signing.password")" "$signing_dir/signing.keychain-db"
  MAC2TAB_SIGN_IDENTITY="$(security find-identity -p codesigning "$signing_dir/signing.keychain-db" \
    | awk '$1 ~ /^[0-9]+\)$/ { print $2; exit }')"
fi
identity="${MAC2TAB_SIGN_IDENTITY:--}"

echo "Building the Mac app..."
(cd "$mac_dir" && swift build -c release --product Extend)

echo "Building the tablet app..."
sh "$root_dir/android/build.sh" -q :app:assembleDebug
[ -f "$apk" ] || { echo "tablet APK was not produced at $apk" >&2; exit 1; }
version_code="$(plutil -extract elements.0.versionCode raw -o - "$metadata")"
version_name="$(plutil -extract elements.0.versionName raw -o - "$metadata")"
case "$version_code" in
  ''|*[!0-9]*) echo "could not read the tablet app versionCode from $metadata" >&2; exit 1 ;;
esac

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$mac_dir/.build/release/Extend" "$app/Contents/MacOS/Mac2Tab"
cp "$apk" "$app/Contents/Resources/extend-tablet.apk"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>Mac2Tab</string>
    <key>CFBundleIdentifier</key>
    <string>dev.extend.mac</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Mac2Tab</string>
    <key>CFBundleDisplayName</key>
    <string>Mac2Tab</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$version_name</string>
    <key>CFBundleVersion</key>
    <string>$version_code</string>
    <key>ExtendTabletVersionCode</key>
    <integer>$version_code</integer>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMultipleInstancesProhibited</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
PLIST
plutil -lint "$app/Contents/Info.plist" >/dev/null

codesign --force --sign "$identity" --identifier dev.extend.mac "$app"
codesign --verify --strict "$app"

echo "Built $app (tablet app versionCode $version_code)"
if [ "$identity" = "-" ]; then
  echo "Signed ad hoc: macOS will ask for Screen Recording and Accessibility again after each rebuild."
  echo "Run mac/scripts/signing-identity.sh once to avoid that."
fi

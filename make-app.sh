#!/bin/sh
# Builds VIctor.app (the binary inside is still called fg60) as .build/VIctor.app and installs it in /Applications.
# --no-install: build and sign only (release.sh uses this).
set -e
cd "$(dirname "$0")"
swift build -c release
app=.build/VIctor.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp .build/release/fg60 "$app/Contents/MacOS/fg60"
cp Info.plist "$app/Contents/Info.plist"
# App icon: Icon Composer file (brand/make-logo.py) → Assets.car (Liquid Glass, all appearances) + VIctor.icns
xcrun actool brand/VIctor.icon --compile "$app/Contents/Resources" --platform macosx --minimum-deployment-target 26.0 \
  --app-icon VIctor --output-partial-info-plist "$(mktemp -d)/icon.plist" >/dev/null
# Control window: bridge.js + themes (test themes _*.html and notes stay out; -L copies what links point to).
rsync -aL --exclude '_*' --exclude '*.md' ui/app/ "$app/Contents/Resources/ui/"
# Sign with your own certificate if there is one: macOS then remembers the Screen Recording
# permission across rebuilds. Ad-hoc signing ("-") works too but asks again after every build.
# Hardened runtime as in a release (release.sh signs again with the Developer ID certificate).
identity=$(security find-identity -v -p codesigning | awk 'NR==1 && $2 ~ /^[0-9A-F]+$/ {print $2}')
sign() { codesign --force --options runtime --entitlements VIctor.entitlements --sign "$1" "$app"; }
sign "${identity:--}" 2>/dev/null || sign -
[ "$1" = --no-install ] && exit 0
rm -rf /Applications/VIctor.app
cp -R "$app" /Applications/VIctor.app
echo "Installed /Applications/VIctor.app"

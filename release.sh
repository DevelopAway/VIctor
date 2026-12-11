#!/bin/sh
# Release: builds VIctor, signs it with the Developer ID certificate (hardened runtime, secure timestamp), packs it
# into dist/VIctor-<version>.dmg, notarizes and staples both app and DMG. Version and build number come from Info.plist
# (tools/bump.sh sets the next ones).
#
# Once per Mac: a "Developer ID Application" certificate in the keychain, and the notarization login stored as
#   xcrun notarytool store-credentials victor-notary --apple-id <apple id> --team-id <team id>
#
# --local: sign with the first certificate there is and skip notarization. Tests the packaging; Gatekeeper
#          still refuses the result on other Macs.
set -e
cd "$(dirname "$0")"
[ "$1" = --local ] && local=1 || local=
[ -n "$local" ] || [ -z "$(git status --porcelain)" ] || { echo "Uncommitted changes: a release is built from a commit."; exit 1; }
p=/usr/libexec/PlistBuddy
version=$($p -c 'Print CFBundleShortVersionString' Info.plist)
build=$($p -c 'Print CFBundleVersion' Info.plist)
kind=$([ -n "$local" ] || echo "Developer ID Application")
id=$(security find-identity -v -p codesigning | awk -v k="$kind" 'index($0, k) && $2 ~ /^[0-9A-F]+$/ {print $2; exit}')
[ -n "$id" ] || { echo "No ${kind:-code signing} certificate in the keychain."; exit 1; }

./make-app.sh --no-install
app=.build/VIctor.app
codesign --force --options runtime --timestamp --entitlements VIctor.entitlements --sign "$id" "$app"
codesign --verify --strict --deep "$app"

if [ -z "$local" ]; then
  # The app gets its own ticket: once copied out of the DMG, it must pass Gatekeeper offline too.
  ditto -c -k --keepParent "$app" .build/VIctor.zip
  xcrun notarytool submit .build/VIctor.zip --keychain-profile victor-notary --wait
  rm .build/VIctor.zip
  xcrun stapler staple "$app"
fi

dmg=dist/VIctor-$version.dmg
rm -rf dist/dmg "$dmg"
mkdir -p dist/dmg
cp -R "$app" dist/dmg/
ln -s /Applications dist/dmg/Applications
hdiutil create -quiet -volname "VIctor $version" -srcfolder dist/dmg -format UDZO "$dmg"
rm -rf dist/dmg
codesign --force --timestamp --sign "$id" "$dmg"

if [ -z "$local" ]; then
  xcrun notarytool submit "$dmg" --keychain-profile victor-notary --wait
  xcrun stapler staple "$dmg"
  spctl -a -t open --context context:primary-signature -v "$dmg"
fi
shasum -a 256 "$dmg"
echo "Built $dmg (version $version, build $build)."
[ -n "$local" ] || echo "Publish: git tag v$version && git push origin main v$version && gh release create v$version $dmg --title \"VIctor $version\" --notes-file <notes>"

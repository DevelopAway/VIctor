#!/bin/sh
# Sets the next release's version and build number in Info.plist.
# Version = calendar version YY.M.PATCH: 26.12.0 is the first release of December 2026, 26.12.1 the next one that
# month, 27.1.0 the first one in January 2027. Build number = last build + 1, never reused (updates compare it).
# sed instead of PlistBuddy: PlistBuddy rewrites the file and drops its comments.
set -e
cd "$(dirname "$0")/.."
p=/usr/libexec/PlistBuddy
old=$($p -c 'Print CFBundleShortVersionString' Info.plist)
build=$($p -c 'Print CFBundleVersion' Info.plist)
month=$(date +%y).$(date +%m | sed 's/^0//')
case "$old" in
  "$month".*) new=$month.$((${old##*.} + 1)) ;;
  *) new=$month.0 ;;
esac
sed -i '' -e "s|<key>CFBundleShortVersionString</key><string>[^<]*</string>|<key>CFBundleShortVersionString</key><string>$new</string>|" \
  -e "s|<key>CFBundleVersion</key><string>[^<]*</string>|<key>CFBundleVersion</key><string>$((build + 1))</string>|" Info.plist
plutil -lint -s Info.plist
echo "$old (build $build) -> $new (build $((build + 1)))"

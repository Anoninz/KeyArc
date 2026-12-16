#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
source "$project/scripts/macos-target.sh"
app="$("$project/build.sh" "$@")"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
suffix="$(/usr/bin/plutil -extract KeyArcPackageSuffix raw "$app/Contents/Info.plist")"
output="$project/build/KeyArc-$version$suffix-macOS27-$macos_arch.dmg"
if [[ -e "$output" ]]; then
    printf 'Disk image already exists at %s\n' "$output" >&2
    exit 1
fi
stage="$(mktemp -d "$project/build/.dmg.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
mkdir "$stage/content"
/usr/bin/ditto "$app" "$stage/content/KeyArc.app"
ln -s /Applications "$stage/content/Applications"
/usr/bin/hdiutil create -srcfolder "$stage/content" -volname "KeyArc $version" \
    -fs HFS+ -format UDZO "$stage/package.dmg" >&2
/usr/bin/hdiutil verify "$stage/package.dmg" >&2
mv -n "$stage/package.dmg" "$output"
test ! -e "$stage/package.dmg"
printf '%s\n' "$output"

#!/bin/bash
set -euo pipefail

signing_identity="-"
if [[ $# -ne 0 ]]; then
    if [[ $# -ne 2 || "$1" != --signing-identity || -z "$2" ]]; then
        printf 'Usage: %s [--signing-identity <identity>]\n' "$0" >&2
        exit 2
    fi
    signing_identity="$2"
fi

project="$(cd "$(dirname "$0")" && pwd)"
read -r version build_number extra < "$project/VERSION"
version_format='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "$version" =~ $version_format || ! "$build_number" =~ ^[1-9][0-9]*$ || -n "$extra" ]]; then
    printf 'VERSION must contain a release version and build number, for example: 0.2.13 17\n' >&2
    exit 1
fi
output="$project/build"
mkdir -p "$output"
stage="$(mktemp -d "$output/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/KeyRemap.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$project/Info.plist" "$app/Contents/"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
cp "$project/Resources/rules-editor.html" "$project/Resources/example-rules.json" \
   "$project/LICENSE" "$project/THIRD-PARTY-NOTICES.txt" "$app/Contents/Resources/"

xcrun --sdk macosx swiftc -swift-version 5 -O \
    -target "$(uname -m)-apple-macos27.0" \
    -module-cache-path "$stage/.module-cache" \
    "$project"/Sources/*.swift -o "$app/Contents/MacOS/KeyRemap"
/usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"

destination="$output/KeyRemap.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
printf '%s\n' "$destination"

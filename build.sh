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

if [[ "$signing_identity" != "-" ]]; then
    identity_upper="$(printf '%s' "$signing_identity" | /usr/bin/tr '[:lower:]' '[:upper:]')"
    identity_pattern='^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"([^"]+)"(.*)$'
    matched_valid=false
    while IFS= read -r line; do
        if [[ "$line" =~ $identity_pattern ]]; then
            hash="$(printf '%s' "${BASH_REMATCH[1]}" | /usr/bin/tr '[:lower:]' '[:upper:]')"
            name="${BASH_REMATCH[2]}"
            status="${BASH_REMATCH[3]}"
            if [[ "$hash" == "$identity_upper" || "$name" == "$signing_identity" || "$name" == *"$signing_identity"* ]]; then
                if [[ "$status" == *CSSMERR_* ]]; then
                    printf 'Signing identity %s is not usable:%s\n' "$signing_identity" "$status" >&2
                    exit 1
                fi
                matched_valid=true
            fi
        fi
    done < <(/usr/bin/security find-identity -v -p codesigning)
    if [[ "$matched_valid" != true ]]; then
        printf 'No valid code signing identity matched: %s\n' "$signing_identity" >&2
        exit 1
    fi
fi

project="$(cd "$(dirname "$0")" && pwd)"
read -r version build_number extra < "$project/VERSION"
version_format='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "$version" =~ $version_format || ! "$build_number" =~ ^[1-9][0-9]*$ || -n "$extra" ]]; then
    printf 'VERSION must contain a release version and build number, for example: 0.3.0 19\n' >&2
    exit 1
fi
output="$project/build"
mkdir -p "$output"
stage="$(mktemp -d "$output/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/KeyArc.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$project/Info.plist" "$app/Contents/"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
cp "$project/Resources/rules-editor.html" "$project/Resources/en.json" "$project/Resources/example-rules.json" \
   "$project/Resources/example-gestures.json" "$project/Resources/AppIcon.icns" \
   "$project/LICENSE" "$project/THIRD-PARTY-NOTICES.txt" "$app/Contents/Resources/"
cp -R "$project/Resources/en.lproj" "$project/Resources/zh-Hans.lproj" "$app/Contents/Resources/"

xcrun --sdk macosx swiftc -swift-version 5 -O \
    -target "$(uname -m)-apple-macos27.0" \
    -module-cache-path "$stage/.module-cache" \
    "$project"/Sources/*.swift -o "$app/Contents/MacOS/KeyArc"
/usr/bin/codesign --force --sign "$signing_identity" --timestamp=none "$app"
/usr/bin/codesign --verify --strict "$app"

destination="$output/KeyArc.app"
if [[ -e "$destination" ]]; then
    mv "$destination" "$stage/previous.app"
fi
if ! mv "$app" "$destination"; then
    if [[ -e "$stage/previous.app" ]]; then mv "$stage/previous.app" "$destination"; fi
    exit 1
fi
printf '%s\n' "$destination"

#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")" && pwd)"
source "$project/scripts/macos-target.sh"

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

read -r version build_number extra < "$project/VERSION"
version_format='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
if [[ ! "$version" =~ $version_format || ! "$build_number" =~ ^[1-9][0-9]*$ || -n "$extra" ]]; then
    printf 'VERSION must contain a release version and build number, for example: 0.3.0 19\n' >&2
    exit 1
fi
if ! command -v cargo >/dev/null 2>&1; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi
if ! command -v cargo >/dev/null 2>&1; then
    printf 'Rust toolchain required (cargo was not found). Install Rust with rustup.\n' >&2
    exit 1
fi
export CARGO_TARGET_DIR="$project/target"
(cd "$project" && cargo build --locked -p keyarc_core --release --target "$rust_target")
output="$project/build"
mkdir -p "$output"
stage="$(mktemp -d "$output/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/KeyArc.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$project/Info.plist" "$app/Contents/"
/usr/bin/plutil -insert CFBundleShortVersionString -string "$version" "$app/Contents/Info.plist"
/usr/bin/plutil -insert CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"
python3 "$project/scripts/build_info.py" --plist "$app/Contents/Info.plist"
cp "$project/Resources/rules-editor.html" "$project/Resources/bridge.js" "$project/Resources/layout.js" "$project/Resources/sharing.js" "$project/Resources/en.json" "$project/Resources/example-rules.json" \
   "$project/Resources/example-gestures.json" "$project/Resources/AppIcon.icns" \
   "$project/LICENSE" "$project/THIRD-PARTY-NOTICES.txt" "$app/Contents/Resources/"
cp -R "$project/Resources/en.lproj" "$project/Resources/zh-Hans.lproj" "$app/Contents/Resources/"
python3 "$project/core/license_notices.py" > "$app/Contents/Resources/Rust-THIRD-PARTY-NOTICES.txt"

# Keep the complete v1 C interface in the app before the platform router is wired.
core_exports=()
for name in abi_version create start stop try_push_input command poll platform_result destroy; do
    core_exports+=(-Xlinker -u -Xlinker "_keyarc_core_$name")
done
# cargo rustc -- --print=native-static-libs reports iconv, System, c and m.
xcrun --sdk macosx swiftc -swift-version 5 -O \
    -target "$swift_target" \
    -module-cache-path "$stage/.module-cache" \
    -import-objc-header "$project/core/include/keyarc_core.h" \
    -L "$CARGO_TARGET_DIR/$rust_target/release" -lkeyarc_core -liconv -lc -lm \
    -Xlinker -dead_strip "${core_exports[@]}" \
    "$project"/Sources/*.swift -o "$app/Contents/MacOS/KeyArc"
/usr/bin/strip -x "$app/Contents/MacOS/KeyArc"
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

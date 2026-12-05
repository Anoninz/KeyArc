#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/keyarc-tests.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT

xcrun --sdk macosx swiftc -swift-version 5 \
    -target "$(uname -m)-apple-macos27.0" \
    -module-cache-path "$scratch/module-cache" \
    "$project/Sources/AppLocalization.swift" \
    "$project/Sources/AppPreferences.swift" \
    "$project/Sources/ConfigurationFile.swift" \
    "$project/Sources/EventTap.swift" \
    "$project/Sources/GestureStore.swift" \
    "$project/Sources/KeyboardRemapper.swift" \
    "$project/Sources/KeyMap.swift" \
    "$project/Sources/MediaKey.swift" \
    "$project/Sources/MenuBarStatus.swift" \
    "$project/Sources/MouseGestureRecognizer.swift" \
    "$project/Sources/RuleStore.swift" \
    "$project/Sources/RunningApps.swift" \
    "$project/Sources/SystemNaturalScroll.swift" \
    "$project/Sources/UpdatePackage.swift" \
    "$project/tests/KeyArcTests.swift" -o "$scratch/KeyArcTests"

"$scratch/KeyArcTests" "$project/Resources"

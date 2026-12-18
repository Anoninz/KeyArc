#!/bin/bash
set -euo pipefail

project="$(cd "$(dirname "$0")/.." && pwd)"
source "$project/scripts/macos-target.sh"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/keyarc-tests.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
node "$project/tests/bridge-tests.js"
if grep -Eq 'Host\.current\(|ProcessInfo(\.processInfo)?\.hostName' "$project/Sources/KVMController.swift"; then
    echo "KVM startup must use a local computer name without DNS resolution" >&2
    exit 1
fi

if ! command -v cargo >/dev/null 2>&1; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi
export CARGO_TARGET_DIR="$project/target"
(cd "$project" && cargo build --locked -p keyarc_core --release --target "$rust_target")

compile_swift_tests() {
    xcrun --sdk macosx swiftc -swift-version 5 \
        -target "$swift_target" \
        -module-cache-path "$scratch/module-cache" \
        "$project/Sources/AppLocalization.swift" \
        "$project/Sources/AppPreferences.swift" \
        "$project/Sources/ConfigurationFile.swift" \
        -import-objc-header "$project/core/include/keyarc_core.h" \
        -L "$CARGO_TARGET_DIR/$rust_target/release" -lkeyarc_core -liconv -lc -lm \
        "$project/Sources/EventTap.swift" \
        "$project/Sources/InputInspector.swift" \
        "$project/Sources/InputRouter.swift" \
        "$project/Sources/KVMTopology.swift" \
        "$project/Sources/KVMEdgeOverlay.swift" \
        "$project/Sources/MouseScrollReverser.swift" \
        "$project/Sources/MouseGestureController.swift" \
        "$project/Sources/MouseGestureOverlay.swift" \
        "$project/Sources/MouseRuleStore.swift" \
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
        "$@"
}

compile_swift_tests "$project/tests/KeyArcTests.swift" -o "$scratch/KeyArcTests"

"$scratch/KeyArcTests" "$project/Resources"

xcrun --sdk macosx swiftc -swift-version 5 -O \
    -target "$swift_target" \
    -module-cache-path "$scratch/module-cache" \
    -import-objc-header "$project/core/include/keyarc_core.h" \
    -L "$CARGO_TARGET_DIR/$rust_target/release" -lkeyarc_core -liconv -lc -lm \
    "$project/Sources/KeyArcCoreBridge.swift" "$project/tests/KeyArcCoreSmoke.swift" \
    -o "$scratch/KeyArcCoreSmoke"
"$scratch/KeyArcCoreSmoke"

compile_swift_tests -D KVM_TESTS "$project/Sources/KVMIPC.swift" "$project/Sources/CursorCoordinator.swift" \
    "$project/Sources/KVMController.swift" "$project/Sources/KVMHotKey.swift" "$project/Sources/MacInputInjector.swift" \
    "$project/Sources/KeyArcCoreBridge.swift" "$project/Sources/EditorWindow.swift" \
    "$project/tests/KVMTests.swift" -o "$scratch/KVMTests"
"$scratch/KVMTests" "$scratch"

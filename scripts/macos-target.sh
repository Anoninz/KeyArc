# Sourced by the macOS build, test and packaging scripts.
macos_arch="$(uname -m)"
if [[ "$macos_arch" != arm64 ]]; then
    printf 'KeyArc requires a native arm64 macOS shell (found %s).\n' "$macos_arch" >&2
    exit 1
fi

rust_target=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=27.0
swift_target="$macos_arch-apple-macos$MACOSX_DEPLOYMENT_TARGET"

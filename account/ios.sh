#!/usr/bin/env bash
# Build the same locked OPAQUE client as Web and Qt. No device or account secrets.
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo "The iPhone build needs Xcode on macOS." >&2; exit 1; }
xcrun --sdk iphoneos --show-sdk-path >/dev/null
toolchain=1.98.0
target=aarch64-apple-ios
rustup toolchain install "$toolchain" --profile minimal --no-self-update --target "$target"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
export IPHONEOS_DEPLOYMENT_TARGET=17.0
cargo "+$toolchain" rustc --locked --release --lib --crate-type staticlib --target "$target"
mkdir -p lib
file="$CARGO_TARGET_DIR/$target/release/libpadesk_account.a"
xcrun lipo "$file" -verify_arch arm64
cp "$file" lib/libpadesk_account.a
if [[ "${1:-}" == --with-host-tests ]]; then
  cargo "+$toolchain" rustc --locked --release --lib --crate-type staticlib
  cp "$CARGO_TARGET_DIR/release/libpadesk_account.a" lib/libpadesk_account_host.a
fi

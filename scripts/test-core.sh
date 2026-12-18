#!/usr/bin/env bash
# Native Swift protocol and file tests. The optional PaCore executable is only started by interop.py.
set -euo pipefail
cd "$(dirname "$0")/.."
root="$PWD"
out="${PADESK_TEST_DIR:-$root/.build/checks}"
mkdir -p "$out"
vendor="${PADESK_SODIUM:-$root/.vendor/swift-sodium-0.11.0/Clibsodium.xcframework}"
case "$(uname -s)" in
  Darwin)
    include="$vendor/macos-arm64_arm64e_x86_64/Headers/Clibsodium"
    link=("$vendor/macos-arm64_arm64e_x86_64/libsodium.a")
    link+=(-lsqlite3)
    ;;
  Linux)
    include="$vendor/ios-arm64_arm64e/Headers/Clibsodium"
    library="${PADESK_LINUX_SODIUM:-/lib/x86_64-linux-gnu/libsodium.so.23}"
    link=(-Xlinker "$library")
    header="${PADESK_SQLITE_HEADER:-/usr/include/sqlite3.h}"
    test -f "$header" || { echo "Supply PADESK_SQLITE_HEADER or install libsqlite3-dev." >&2; exit 1; }
    mkdir -p "$out/sqlite"
    cp "$header" "$out/sqlite/sqlite3.h"
    printf '%s\n' 'module SQLite3 [system] { header "sqlite3.h" export * }' > "$out/sqlite/module.modulemap"
    link+=(-I "$out/sqlite" -Xlinker "${PADESK_SQLITE_LIBRARY:-/lib/x86_64-linux-gnu/libsqlite3.so.0}")
    ;;
  *) echo "Requires swiftc on macOS or Linux." >&2; exit 1 ;;
esac
if [[ -n "${PADESK_ACCOUNT_LIBRARY:-}" ]]; then
  test -f "$PADESK_ACCOUNT_LIBRARY" || { echo "Missing account engine library." >&2; exit 1; }
  link+=(-D PADESK_ACCOUNT "$PADESK_ACCOUNT_LIBRARY")
  if [[ "$(uname -s)" == Linux ]]; then
    link+=(-lc -lm -lrt -lpthread -lgcc_s -lutil -ldl)
  fi
fi
test -f "$include/module.modulemap" || { echo "Run setup.sh or supply PADESK_SODIUM." >&2; exit 1; }
swiftc -swift-version 5 -warnings-as-errors -whole-module-optimization -parse-as-library \
  -I "$include" -module-cache-path "$out/modules" Core/*.swift Tests/*.swift "${link[@]}" -o "$out/PaDeskChecks"
swiftc -frontend -parse -target arm64-apple-ios17.0 App/*.swift Core/*.swift Shared/*.swift Transport/*.swift
swiftc -frontend -parse -target arm64-apple-ios17.0 -D SHARING App/*.swift Core/*.swift Shared/*.swift Transport/*.swift
swiftc -frontend -parse -target arm64-apple-ios17.0 -D SHARING Share/*.swift Shared/*.swift
cd "$out"
./PaDeskChecks
if [[ -n "${1:-}" ]]; then
  python3 -B "$root/Tests/interop.py" --server "$1" -- ./PaDeskChecks
  if [[ -n "${PADESK_PREVIOUS_CORE:-}" ]]; then
    python3 -B "$root/Tests/interop.py" --server "$1" --migrate-from "$PADESK_PREVIOUS_CORE" -- ./PaDeskChecks
  fi
fi

#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

echo "==> Building greencord-ffi (release, arm64)..."
if ! xcode-select -p >/dev/null 2>&1 && [ -d /Library/Developer/CommandLineTools ]; then
    export DEVELOPER_DIR=/Library/Developer/CommandLineTools
fi
cargo build --release --offline -p greencord-ffi

mkdir -p "$ROOT_DIR/app/Vendor"
cp "$ROOT_DIR/target/release/libgreencord_ffi.a" "$ROOT_DIR/app/Vendor/libgreencord_ffi.a"
cp "$ROOT_DIR/crates/greencord-ffi/include/greencord_ffi.h" "$ROOT_DIR/app/Vendor/greencord_ffi.h"

cat > "$ROOT_DIR/app/Vendor/module.modulemap" <<'EOF'
module GreencordFFI {
    header "greencord_ffi.h"
    export *
}
EOF

echo "==> Copied libgreencord_ffi.a ($(du -h "$ROOT_DIR/app/Vendor/libgreencord_ffi.a" | awk '{print $1}')) and header to app/Vendor/"

#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")"

MODULE_CACHE="${SALUKA_MODULE_CACHE:-/tmp/salukakey-module-cache}"
OUT_BIN="/tmp/SalukaKeyTests"

mkdir -p "${MODULE_CACHE}"

echo "🧪 Compiling SalukaKey tests ..."
swiftc -O \
    -module-cache-path "${MODULE_CACHE}" \
    -o "${OUT_BIN}" \
    Sources/LayoutCore.swift \
    Tests/main.swift \
    -framework AppKit \
    -framework Carbon

echo "▶️ Running SalukaKey tests ..."
"${OUT_BIN}"
rm -f "${OUT_BIN}"

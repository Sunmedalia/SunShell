#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
master_png="$root/Assets/SunShellIcon.png"
iconset=$(mktemp -d "${TMPDIR:-/tmp}/sunshell-icon.XXXXXX").iconset
icns_output=$(mktemp "${TMPDIR:-/tmp}/sunshell-icon.XXXXXX.icns")

trap 'rm -rf "$iconset" "$icns_output"' EXIT
mkdir -p "$iconset"

if [[ ! -f "$master_png" ]]; then
    echo "Missing icon source: $master_png" >&2
    exit 1
fi

for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$master_png" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double_size=$((size * 2))
    sips -z "$double_size" "$double_size" "$master_png" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done

module_cache="${TMPDIR:-/tmp}/sunshell-swift-module-cache"
SWIFT_MODULECACHE_PATH="$module_cache" \
CLANG_MODULE_CACHE_PATH="$module_cache" \
    swift "$root/Scripts/pack-iconset.swift" \
        "$iconset" "$icns_output"
mv "$icns_output" "$root/Assets/SunShell.icns"
chmod 644 "$root/Assets/SunShell.icns"

echo "$master_png"
echo "$root/Assets/SunShell.icns"

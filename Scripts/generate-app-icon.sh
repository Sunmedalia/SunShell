#!/bin/zsh
set -euo pipefail

root=${0:A:h:h}
source_svg="$root/Assets/SunShellIcon.svg"
master_png="$root/Assets/SunShellIcon.png"
iconset=$(mktemp -d "${TMPDIR:-/tmp}/sunshell-icon.XXXXXX").iconset

trap 'rm -rf "$iconset"' EXIT
mkdir -p "$iconset"

sips -s format png "$source_svg" --out "$master_png" >/dev/null
sips -z 1024 1024 "$master_png" --out "$master_png" >/dev/null

for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$master_png" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    double_size=$((size * 2))
    sips -z "$double_size" "$double_size" "$master_png" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done

iconutil --convert icns --output "$root/Assets/SunShell.icns" "$iconset"

echo "$master_png"
echo "$root/Assets/SunShell.icns"

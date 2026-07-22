#!/bin/zsh
set -euo pipefail

configuration=${1:-debug}
case "$configuration" in
  debug|release) ;;
  *) echo "usage: $0 [debug|release]" >&2; exit 64 ;;
esac

root=${0:A:h:h}
cd "$root"

swift build -c "$configuration"
bin_dir=$(swift build -c "$configuration" --show-bin-path)
app="$root/dist/SunShell.app"

rm -rf "$root/dist/TaskShell.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
cp "$root/Config/Info.plist" "$app/Contents/Info.plist"
cp "$bin_dir/SunShell" "$app/Contents/MacOS/SunShell"
cp "$bin_dir/SunShellAskPass" "$app/Contents/Helpers/SunShellAskPass"
cp "$root/Assets/SunShell.icns" "$app/Contents/Resources/SunShell.icns"

# SwiftPM resource accessors look for these bundles below mainBundle.resourceURL.
for bundle in "$bin_dir"/*.bundle(N); do
  cp -R "$bundle" "$app/Contents/Resources/"
done

# SwiftTerm falls back to compiling Shaders.metal synchronously when the first
# terminal attaches. Package a metallib so release builds avoid that visible
# main-thread hitch. Machines with Command Line Tools only keep the CPU fallback.
shader_source=$(find "$app/Contents/Resources" -name Shaders.metal -print -quit)
if [[ -n "$shader_source" ]] && xcrun -f metal >/dev/null 2>&1 && xcrun -f metallib >/dev/null 2>&1; then
  shader_bundle=${shader_source:h}
  shader_air=$(mktemp -t sunshell-shaders).air
  trap 'rm -f "$shader_air"' EXIT
  xcrun -sdk macosx metal -mmacosx-version-min=14.0 -c "$shader_source" -o "$shader_air"
  xcrun -sdk macosx metallib "$shader_air" -o "$shader_bundle/default.metallib"
  rm -f "$shader_air"
  trap - EXIT
else
  echo "warning: Metal compiler unavailable; packaged app will use the CPU renderer" >&2
fi

codesign --force --sign - "$app/Contents/Helpers/SunShellAskPass"
codesign --force --sign - --entitlements "$root/Config/SunShell.entitlements" "$app"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict --verbose=2 "$app"
echo "$app"

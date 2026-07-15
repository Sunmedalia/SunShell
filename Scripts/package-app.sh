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
app="$root/dist/TaskShell.app"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Helpers"
cp "$root/Config/Info.plist" "$app/Contents/Info.plist"
cp "$bin_dir/TaskShell" "$app/Contents/MacOS/TaskShell"
cp "$bin_dir/TaskShellAskPass" "$app/Contents/Helpers/TaskShellAskPass"

# SwiftPM resource accessors look for these bundles below mainBundle.resourceURL.
for bundle in "$bin_dir"/*.bundle(N); do
  cp -R "$bundle" "$app/Contents/Resources/"
done

codesign --force --sign - "$app/Contents/Helpers/TaskShellAskPass"
codesign --force --sign - --entitlements "$root/Config/TaskShell.entitlements" "$app"
plutil -lint "$app/Contents/Info.plist"
codesign --verify --deep --strict --verbose=2 "$app"
echo "$app"

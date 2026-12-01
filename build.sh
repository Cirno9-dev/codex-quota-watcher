#!/bin/sh
set -eu
cd "$(dirname "$0")"
swift build -c release
bin_dir=$(swift build -c release --show-bin-path)
app="build/Codex Quota Watcher.app"
iconset=".build/AppIcon.iconset"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$iconset"
for size in 16 32 128 256 512; do
    for scale in 1 2; do
        suffix=""
        if [ "$scale" -eq 2 ]; then suffix="@2x"; fi
        pixels=$((size * scale))
        sips -s format png -z "$pixels" "$pixels" Assets/AppIcon.svg \
            --out "$iconset/icon_${size}x${size}$suffix.png" >/dev/null
    done
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"
install -m 755 "$bin_dir/CodexQuotaWatcher" "$app/Contents/MacOS/CodexQuotaWatcher"
install -m 644 Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
echo "$app"

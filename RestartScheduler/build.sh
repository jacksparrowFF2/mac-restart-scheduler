#!/bin/zsh
set -euo pipefail

source_dir=$(cd "$(dirname "$0")" && pwd)
output="${1:-$source_dir/../定时重启.app}"
build_dir=$(mktemp -d "${TMPDIR:-/tmp}/restart-scheduler.XXXXXXXX")
trap 'rm -rf "$build_dir"' EXIT
bundle="$build_dir/定时重启.app"
iconset="$build_dir/AppIcon.iconset"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Library/LaunchAgents" "$bundle/Contents/Resources" "$iconset"
cp "$source_dir/Info.plist" "$bundle/Contents/Info.plist"
cp "$source_dir/local.restart-scheduler.restore.plist" "$bundle/Contents/Library/LaunchAgents/"
cp "$source_dir/local.restart-scheduler.login.plist" "$bundle/Contents/Library/LaunchAgents/"
app_icon="$bundle/Contents/Resources/AppIcon.png"
# This crop maps the original blue tile to the legacy macOS grid:
# an 824 × 824 pixel silhouette centered on a transparent 1024 × 1024 canvas.
/usr/bin/sips -c 975 987 --cropOffset 27 16 "$source_dir/AppIcon.png" \
    --out "$build_dir/AppIcon-cropped.png" >/dev/null
/usr/bin/sips -z 1024 1024 "$build_dir/AppIcon-cropped.png" --out "$app_icon" >/dev/null

for size in 16 32 128 256 512; do
    /usr/bin/sips -z "$size" "$size" "$app_icon" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    /usr/bin/sips -z "$((size * 2))" "$((size * 2))" "$app_icon" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil -c icns "$iconset" -o "$bundle/Contents/Resources/AppIcon.icns"

for architecture in arm64 x86_64; do
    xcrun swiftc -O -target "$architecture-apple-macos14.0" \
        -module-cache-path "$build_dir/module-cache" \
        "$source_dir/Schedule.swift" "$source_dir/IntervalSchedule.swift" \
        "$source_dir/AppRestore.swift" "$source_dir/RestartScheduler.swift" \
        -o "$build_dir/$architecture"
done

xcrun lipo -create "$build_dir/arm64" "$build_dir/x86_64" \
    -output "$bundle/Contents/MacOS/RestartScheduler"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/ditto "$bundle" "$output"

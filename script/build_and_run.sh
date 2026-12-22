#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mode="run"
if [[ $# -gt 0 ]]; then mode="$1"; fi
app="$PWD/dist/Rollcall.app"
build=(swift build -c release)
if [[ "$mode" == "--bundle" ]]; then
    # The installer or release script owns the staging directory and signs the bundle.
    [[ $# == 2 && "$2" == /* && -d "$2" ]] || exit 2
    app="$2/Rollcall.app"
    mkdir "$app"
    build+=(--scratch-path "$2/build")
fi
"${build[@]}" --jobs 3 --product Rollcall
bin="$("${build[@]}" --show-bin-path)/Rollcall"
out="$app/Contents"
mkdir -p "$out/MacOS" "$out/Resources"
cp "$bin" "$out/MacOS/Rollcall"
cp Resources/AppIcon.icns "$out/Resources/AppIcon.icns"
cat > "$out/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.taskwatch.menubar</string>
<key>CFBundleExecutable</key><string>Rollcall</string>
<key>CFBundleName</key><string>Rollcall</string>
<key>CFBundleDisplayName</key><string>Rollcall</string>
<key>CFBundleIconFile</key><string>AppIcon.icns</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>LSUIElement</key><true/>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST
[[ "$mode" == "--bundle" ]] && exit 0
codesign --force --sign - "$app"
codesign --verify --strict "$app"
[[ "$mode" == "--build" ]] && exit 0
if pgrep -x Rollcall >/dev/null; then
    osascript -e 'tell application id "local.taskwatch.menubar" to quit'
fi
open -ng "$app"
if [[ "$mode" == "--verify" ]]; then
    sleep 2
    pgrep -x Rollcall
fi

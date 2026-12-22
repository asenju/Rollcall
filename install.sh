#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"

fail() { printf '%s\n' "$1" >&2; exit 1; }
[[ "$(uname -s)" == Darwin ]] || fail "Rollcall requires macOS."
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 14 ]] || fail "Rollcall requires macOS 14 or later."
[[ $# == 0 ]] || fail "Run ./install.sh without arguments."
tools="Install current Apple Command Line Tools with xcode-select --install, or select a recent Xcode."
xcrun --find swift >/dev/null 2>&1 || fail "$tools"
swift --version | awk '/Swift version/ {split($4,v,"."); ok=(v[1]+0>5 || (v[1]+0==5 && v[2]+0>=9))} END {exit !ok}' ||
    fail "Rollcall needs Swift 5.9 or later. $tools"
[[ "$(xcrun --sdk macosx --show-sdk-version | cut -d. -f1)" -ge 14 ]] ||
    fail "Rollcall needs the macOS 14 SDK or later. $tools"

system=/Applications
personal="$HOME/Applications"
bundleID=local.taskwatch.menubar
previous=""
for path in "$system/Rollcall.app" "$system/Task Watch.app" \
            "$personal/Rollcall.app" "$personal/Task Watch.app"; do
    [[ ! -L "$path" ]] || fail "Please move the symbolic link at $path before installing."
    [[ -e "$path" ]] || continue
    id="$(plutil -extract CFBundleIdentifier raw -o - "$path/Contents/Info.plist" 2>/dev/null || true)"
    if [[ "$id" != "$bundleID" ]]; then
        [[ "$path" != */Rollcall.app ]] || fail "A different app already uses $path. Nothing was replaced."
        continue
    fi
    [[ -z "$previous" ]] || fail "Found both $previous and $path. Keep one copy and run this again."
    previous="$path"
done

# Never fall back to a second location when updating an existing installation.
if [[ -n "$previous" ]]; then
    dir="${previous%/*}"
elif [[ -w "$system" ]]; then
    dir="$system"
else
    dir="$personal"
fi
app="$dir/Rollcall.app"
mkdir -p "$dir"
[[ -w "$dir" ]] || fail "Cannot write to $dir. Nothing was installed."
stage="$(mktemp -d "$dir/.rollcall.XXXXXXXX")"
cleanup() {
    if [[ -d "$stage/previous" ]]; then
        if [[ ! -e "$previous" ]]; then mv "$stage/previous" "$previous" || return; else
            echo "Saved the previous version in $stage/previous" >&2
            return
        fi
    fi
    rm -rf "$stage"
}
trap cleanup EXIT
echo "Building Rollcall on this Mac…"
./script/build_and_run.sh --bundle "$stage"
codesign --force --sign - "$stage/Rollcall.app"
codesign --verify --strict "$stage/Rollcall.app"
if [[ -n "$previous" ]]; then
    executable="$(plutil -extract CFBundleExecutable raw -o - "$previous/Contents/Info.plist")"
    running() { ps -axo comm= | grep -Fx "$previous/Contents/MacOS/$executable" >/dev/null; }
    if running; then
        osascript -e 'tell application id "local.taskwatch.menubar" to quit'
        for i in {1..30}; do if ! running; then break; fi; sleep 0.1; done
        if running; then fail "Quit the previous copy of Rollcall and try again."; fi
    fi
    mv "$previous" "$stage/previous"
fi
mv "$stage/Rollcall.app" "$app"
if ! codesign --verify --strict "$app" || ! open "$app"; then
    mv "$app" "$stage/failed"
    fail "Rollcall could not open. Check your macOS version and build tools."
fi
if [[ -n "$previous" ]]; then mv "$stage/previous" "$stage/replaced"; fi
echo "Installed $app. Look for the checkmark in your menu bar."

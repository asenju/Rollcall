#!/bin/bash
# Open a separate copy of Rollcall with its own app ID, home folder and sample threads.
# It starts watching right away. Pass --setup to see the first-run screen instead.
set -euo pipefail
cd "$(dirname "$0")/../../.."
id=local.rollcall.verify
./script/build_and_run.sh --build
dir="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/rollcall-verify.XXXXXXXX")" && pwd -P)"
cleanup() {
    defaults delete "$id" >/dev/null 2>&1 || true
    rm -rf "$dir"
    rm -f "$HOME/Library/Preferences/$id.plist"
}
trap cleanup EXIT
defaults delete "$id" >/dev/null 2>&1 || true
app="$dir/Rollcall Test.app"
cp -R dist/Rollcall.app "$app"
plutil -replace CFBundleIdentifier -string "$id" "$app/Contents/Info.plist"
plutil -replace CFBundleName -string "Rollcall Test" "$app/Contents/Info.plist"
plutil -replace CFBundleDisplayName -string "Rollcall Test" "$app/Contents/Info.plist"
codesign --force --sign - "$app" 2>/dev/null

logs="$dir/home/.claude/projects/-sample-storefront"
mkdir -p "$logs"
line() { # file, title, type, message
    printf '{"type":"%s","timestamp":"%s","cwd":"/sample/Storefront","customTitle":"%s","message":%s}\n' \
        "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$2" "$4" >> "$logs/$1.jsonl"
}
ask='{"content":"Sample request"}'
line 11111111-1111-4111-8111-111111111111 "Test mobile checkout" user "$ask"
line 11111111-1111-4111-8111-111111111111 "Test mobile checkout" assistant \
    '{"id":"m1","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t1","name":"Bash"}]}'
line 22222222-2222-4222-8222-222222222222 "Plan the spring launch" user "$ask"
line 22222222-2222-4222-8222-222222222222 "Plan the spring launch" assistant \
    '{"id":"m2","stop_reason":"tool_use","content":[{"type":"tool_use","id":"t2","name":"AskUserQuestion"}]}'
line 33333333-3333-4333-8333-333333333333 "Write the release notes" user "$ask"
line 33333333-3333-4333-8333-333333333333 "Write the release notes" assistant \
    '{"id":"m3","stop_reason":"end_turn","content":[{"type":"text","text":"Done."}]}'

if [[ "${1:-}" != --setup ]]; then
    mkdir -p .build/check
    swiftc -module-cache-path .build/modules Sources/Rollcall/{Activity,Progress,Outputs,Claude,Changes}.swift \
        .agents/skills/verify/SampleSettings.swift -o .build/check/sample-settings
    defaults write "$id" displayOptions -data "$(.build/check/sample-settings)"
fi

# macOS only gives a menu bar icon to an app opened this way.
open -n -g --env "CFFIXED_USER_HOME=$dir/home" "$app"
pid=""
for _ in {1..20}; do
    pid="$(pgrep -f "^$app/Contents/MacOS/Rollcall" || true)"
    [[ -z "$pid" ]] || break
    sleep 0.5
done
[[ -n "$pid" ]] || { echo "Rollcall Test did not start" >&2; exit 1; }
echo "Rollcall Test is running as process $pid"
echo "Folder: $dir"
while kill -0 "$pid" 2>/dev/null; do sleep 1; done

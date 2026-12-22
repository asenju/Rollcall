#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Run a copy with an isolated PATH. Only the archive and plist tools are real.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/Rollcall checks.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/script" "$tmp/bin"
cp script/{release,build_and_run}.sh "$tmp/script/"
cp -R Resources "$tmp/"
cd "$tmp"
for tool in awk cat cp dirname ditto grep mkdir mktemp mv plutil rm tee uname; do
    ln -s "$(command -v "$tool")" "bin/$tool"
done

cat > bin/stub <<'MOCK'
#!/bin/bash
set -eu
tool="${0##*/}"
printf '%s %s\n' "$tool" "$*" >> "$PWD/log"
case "$tool" in
    security) echo '  1) 1234567890123456789012345678901234567890 "Developer ID Application: Test (TESTTEAM01)"' ;;
    swift)
        [[ "$*" != *--show-bin-path ]] || echo "$PWD"
        echo 'mock binary' > Rollcall ;;
    codesign)
        if [[ "$1" == -dvvv ]]; then
            echo "Authority=$DEVELOPER_ID_APPLICATION"
            echo 'CodeDirectory v=20500 size=500 flags=0x10000(runtime)'
            [[ "$CASE" == unsigned ]] || echo 'Timestamp=mock'
        fi ;;
    xcrun)
        case "$1 $2" in
            "--find notarytool"|"--find stapler") exit 0 ;;
            "notarytool submit")
                [[ -s "$3" && "$4" == --keychain-profile && "$5" == 'Mock Profile' &&
                   "$6 $7 $8" == '--wait --output-format json' ]]
                if [[ "$CASE" == invalid ]]; then
                    echo '{"status":"Invalid","message":"Not Accepted"}'
                else
                    echo '{"status":"Accepted"}'
                    [[ "$CASE" != interrupted ]]
                fi ;;
            "stapler staple") echo 'mock ticket' > "$3/Contents/ticket" ;;
            "stapler validate") [[ -s "$3/Contents/ticket" && "$CASE" != ticket ]] ;;
            *) exit 1 ;;
        esac ;;
    spctl) [[ "$*" == '--assess --type execute '*'/unpacked/Rollcall.app' && "$CASE" != blocked ]] ;;
esac
MOCK
chmod +x bin/stub
for tool in security swift codesign xcrun spctl; do ln -s stub "bin/$tool"; done
export PATH="$tmp/bin"
export DEVELOPER_ID_APPLICATION="Developer ID Application: Test (TESTTEAM01)"
export NOTARY_PROFILE="Mock Profile" CASE=ok
release=./script/release.sh

./script/build_and_run.sh --build
grep -Fq 'codesign --force --sign - ' log
echo 'local build' > "dist/Rollcall.app/Contents/MacOS/Rollcall"
: > log
if DEVELOPER_ID_APPLICATION='' "$release" --release 2>/dev/null; then exit 1; fi
[[ ! -s log ]]
if DEVELOPER_ID_APPLICATION='Developer ID Application: Test' "$release" --check 2>/dev/null; then exit 1; fi
"$release" --check
if grep -E '^(swift|codesign|xcrun notarytool submit)' log; then exit 1; fi

for CASE in unsigned invalid interrupted ticket blocked; do
    : > log
    if "$release" --release > output 2>&1; then exit 1; fi
    [[ ! -e "dist/release/Rollcall-1.0-$(uname -m).zip" ]]
    case "$CASE" in
        unsigned) grep -Fq 'Secure timestamp is missing' output ;;
        invalid|interrupted)
            grep -Fq 'xcrun notarytool submit' log
            if grep -Fq 'xcrun stapler staple' log; then exit 1; fi ;;
        ticket) grep -Fq 'xcrun stapler validate' log ;;
        blocked) grep -Fq 'spctl --assess' log ;;
    esac
done

: > log
CASE=ok "$release" --release
grep -Fq 'codesign --force --options runtime --timestamp --sign 1234567890123456789012345678901234567890 ' log
grep -Fq 'xcrun stapler validate' log
grep -Fq 'spctl --assess' log
grep -Fxq 'local build' "dist/Rollcall.app/Contents/MacOS/Rollcall"
ditto -x -k "dist/release/Rollcall-1.0-$(uname -m).zip" extracted
[[ -s "extracted/Rollcall.app/Contents/ticket" ]]
test -s "extracted/Rollcall.app/Contents/Resources/AppIcon.icns"
echo 'PASS isolated development build, release checks, failure handling and stapled ZIP'

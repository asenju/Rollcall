#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Exercise the real installer and bundle builder with both Applications folders
# redirected into a disposable tree. Never quit, launch or install a real app.
tmp="$(mktemp -d "${TMPDIR:-/tmp}/Rollcall install.XXXXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp"/{Applications,home,script,bin}
cp script/build_and_run.sh "$tmp/script/"
cp -R Resources "$tmp/"
sed 's|^system=/Applications$|system="$PWD/Applications"|' install.sh > "$tmp/install.sh"
cd "$tmp"
if grep -Eq '(^|[=" ])/Applications' install.sh; then exit 1; fi
export HOME="$tmp/home"
app="$PWD/Applications/Rollcall.app"
personal="$HOME/Applications/Rollcall.app"
for tool in awk cat cp cut dirname ditto grep mkdir mktemp mv plutil rm uname; do
    ln -s "$(command -v "$tool")" "bin/$tool"
done
cat > bin/stub <<'MOCK'
#!/bin/bash
set -eu
case "${0##*/}" in
    sw_vers) echo 14.0 ;;
    xcrun) echo 14.0 ;;
    swift)
        case "$*" in
            --version) echo 'Apple Swift version 5.9' ;;
            *--show-bin-path) echo "$PWD" ;;
            *) echo "$VERSION" > Rollcall ;;
        esac ;;
    codesign) [[ "${FAIL:-}" != sign ]] ;;
    ps) if [[ -f running ]]; then cat running; fi ;;
    osascript) mv running stopped ;;
    open) echo "$1" > opened; [[ "${FAIL:-}" != launch ]] ;;
esac
MOCK
chmod +x bin/stub
for tool in sw_vers xcrun swift codesign ps osascript open; do ln -s stub "bin/$tool"; done
export PATH="$tmp/bin" VERSION=old

# Start with an existing system copy and a hidden backup, like a manual move.
./script/build_and_run.sh --build
mv dist/Rollcall.app "$app"
ditto "$app" dist/.Rollcall.app-backup
echo "$app/Contents/MacOS/Rollcall" > running
for VERSION in first second; do
    : > opened
    /bin/bash install.sh
    if [[ -e "$personal" || -e dist/Rollcall.app ]]; then
        echo "FAIL duplicate in ~/Applications or dist" >&2
        exit 1
    fi
    grep -Fxq "$VERSION" "$app/Contents/MacOS/Rollcall"
    plutil -extract CFBundleIconFile raw -o - "$app/Contents/Info.plist" | grep -Fxq AppIcon.icns
    test -s "$app/Contents/Resources/AppIcon.icns"
    grep -Fxq old dist/.Rollcall.app-backup/Contents/MacOS/Rollcall
    grep -Fxq "$app/Contents/MacOS/Rollcall" stopped
    grep -Fxq "$app" opened
done

export VERSION=bad
for FAIL in sign launch; do
    if FAIL="$FAIL" /bin/bash install.sh > output 2>&1; then exit 1; fi
    grep -Fxq second "$app/Contents/MacOS/Rollcall"
    [[ ! -e "$personal" && ! -e dist/Rollcall.app ]]
    if compgen -G 'Applications/.rollcall.*' >/dev/null; then exit 1; fi
done

mkdir -p "$HOME/Applications"
ditto "$app" "$personal"
if /bin/bash install.sh > output 2>&1; then exit 1; fi
grep -Fq "Found both $app and $personal" output
grep -Fxq second "$personal/Contents/MacOS/Rollcall"
grep -Fxq second "$app/Contents/MacOS/Rollcall"
mv "$app" saved
mv "$personal" "$HOME/Applications/Task Watch.app"
VERSION=upgraded /bin/bash install.sh
grep -Fxq upgraded "$personal/Contents/MacOS/Rollcall"
[[ ! -e "$app" && ! -e "$HOME/Applications/Task Watch.app" && ! -e dist/Rollcall.app ]]
mv "$personal" migrated
VERSION=fresh /bin/bash install.sh
grep -Fxq fresh "$app/Contents/MacOS/Rollcall"
[[ ! -e "$personal" && ! -e dist/Rollcall.app ]]
echo 'PASS repeat updates, rollback, duplicate protection, Task Watch migration and fresh install'

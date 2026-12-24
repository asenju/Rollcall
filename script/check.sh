#!/bin/bash
# Every automatic check. Pull requests run this same script.
set -euo pipefail
cd "$(dirname "$0")/.."
step() {
    echo "== $1"
    shift
    "$@" || { echo "FAILED: $*" >&2; exit 1; }
}
step "Progress script" python3 Tests/test_progress_hook.py
step "Release script" ./Tests/test_release.sh
step "Installer" ./Tests/test_install.sh
step "App logic" ./script/test.sh
step "App build" ./script/build_and_run.sh --build
echo "All checks passed"

#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/check
swiftc -module-cache-path .build/modules Sources/Rollcall/{Activity,Progress,Outputs,Changes,AutomationRead,Codex,Claude,Projects,Monitor,ThreadExport}.swift Tests/main.swift -o .build/check/tests
.build/check/tests
swiftc -module-cache-path .build/modules Sources/Rollcall/{Activity,Progress,Outputs,Claude,Navigation}.swift Tests/NavigationChecks.swift -o .build/check/navigation-tests
.build/check/navigation-tests

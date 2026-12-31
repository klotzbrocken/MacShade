#!/bin/bash
# No game, GUI, Vulkan driver or existing profile needed.
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d "${TMPDIR:-/tmp}/macshade-logging.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
clang++ -std=c++17 -mmacosx-version-min=13.0 -Wall -Wextra -I reshade/source \
    mac/platform/dll_log_mac.cpp mac/tests/logging.cpp -o "$work/check"
cd "$work"
unset MACSHADE_LOGGING
export MACSHADE_LOG_STDERR=1
./check legacy 2> legacy.log
grep -q 'legacy stderr' legacy.log
MACSHADE_LOGGING=0 ./check off 2> status.log
diff -u - status.log <<'EXPECTED'
MACSHADE_STATUS Initializing ReShade
MACSHADE_STATUS Bridge: first presentDrawable:
MACSHADE_STATUS Bridge: first drawable present
MACSHADE_STATUS MACSHADE_PATH=metal-sync
MACSHADE_STATUS MACSHADE_PATH=filter-pipeline
MACSHADE_STATUS MACSHADE_EFFECTS=active
MACSHADE_STATUS Screen filter: hotkey 3 could not be registered
MACSHADE_STATUS failed to compile
EXPECTED
MACSHADE_LOGGING=0 ./check disconnect
MACSHADE_LOGGING=1 ./check on 2> on.log
test ! -s on.log
grep -q 'Uncaught exception: mutex lock failed: Invalid argument' ReShade.log
echo 'MacShade logging tests passed'

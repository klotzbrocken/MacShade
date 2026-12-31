#!/bin/bash
# Run from anywhere after generating GLAD and fetching Vulkan-Headers.
set -eu
cd "$(dirname "$0")/../.."
source mac/flags.sh
work=$(mktemp -d "${TMPDIR:-/tmp}/macshade-bridge.XXXXXXXX")
trap 'rm -f "$work/bridge_failures" "$work/filter_fallback" "$work/metal_present"; rmdir "$work"' EXIT

# Strip unused rendering paths so the tests need no game or Vulkan runtime.
clang++ $FLAGS -mmacosx-version-min=13.0 -I third_party/Vulkan-Headers/include \
    -I reshade/source/vulkan -I mac/platform -DRESHADE_LOCALIZATION=1 \
    -O1 -Wl,-dead_strip -framework CoreMedia mac/tests/bridge_failures.cpp -o "$work/bridge_failures"
"$work/bridge_failures"

# Optional test with a real Metal command buffer and a synthetic IOSurface.
if [[ ${1:-} == --metal ]]; then
    clang++ -std=c++17 -fobjc-arc -mmacosx-version-min=13.0 -I reshade/source \
        -framework AppKit -framework Carbon -framework CoreMedia -framework CoreVideo \
        -framework IOSurface -framework Metal -framework QuartzCore -framework ScreenCaptureKit \
        mac/tests/filter_fallback.mm -o "$work/filter_fallback"
    "$work/filter_fallback"
    clang++ -std=c++17 -fobjc-arc -mmacosx-version-min=13.0 -I reshade/source \
        -framework AppKit -framework IOSurface -framework Metal -framework QuartzCore \
        mac/tests/metal_present.mm -o "$work/metal_present"
    env -u MACSHADE_PIPELINE_METAL "$work/metal_present"
    MACSHADE_PIPELINE_METAL=1 "$work/metal_present"
fi

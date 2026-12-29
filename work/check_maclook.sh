#!/bin/bash
# Run with bash work/check_maclook.sh [directory containing ReShade.fxh].
# Requires the normal ReShade shader headers and SPIRV-Tools. No game or GPU needed.
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
clang++ -std=c++17 -DNDEBUG -fdeclspec -include mac/compat/mac_compat.h \
    -Imac/compat -Ireshade/source -Ireshade/deps/spirv/include/spirv/unified1 \
    -Ireshade/deps/utfcpp/source -Ireshade/deps -Ireshade/include \
    work/check_maclook.cpp reshade/source/ini_file.cpp \
    reshade/source/effect_{lexer,parser_exp,parser_stmt,preprocessor,symbol_table,expression,codegen_spirv}.cpp \
    -o "$work/check"
"$work/check" "${1:-third_party/reshade-shaders/Shaders}" "$work"
checked=0
for module in "$work"/*.spv; do
    spirv-val --target-env vulkan1.1 "$module"
    case "$module" in
        */Sharp-Only.edit.E__PS_Final.spv) expected=5 ;;
        *-Mix.edit.E__PS_Final.spv) expected=2 ;;
        */Look-Soft.edit.E__PS_Final.spv) expected=6 ;;
        *) continue ;;
    esac
    actual=$(spirv-opt --target-env=vulkan1.1 -O "$module" -o - | spirv-dis - | grep -c OpImageSample)
    echo "$(basename "$module") $actual samples per output pixel"
    [[ "$actual" == "$expected" ]]
    checked=$((checked + 1))
done
[[ "$checked" == 7 ]]

#pragma once

#include "effect_preprocessor.hpp"
#include "version.h"

// Reference configuration only. A game or a preset can override FX definitions.
namespace macshade_fx
{
constexpr unsigned width = 3840, height = 2160;

inline void configure(reshadefx::preprocessor &pp, bool performance = false)
{
	pp.add_macro_definition("__RESHADE__", std::to_string(VERSION_MAJOR * 10000 + VERSION_MINOR * 100 + VERSION_REVISION));
	pp.add_macro_definition("__RESHADE_PERMUTATION__", "0");
	pp.add_macro_definition("__RESHADE_PERFORMANCE_MODE__", performance ? "1" : "0");
	pp.add_macro_definition("__VENDOR__", "4203"); // Apple
	pp.add_macro_definition("__DEVICE__", "0");
	pp.add_macro_definition("__RENDERER__", "135424"); // Vulkan 1.1
	pp.add_macro_definition("__APPLICATION__", "0");
	pp.add_macro_definition("BUFFER_WIDTH", std::to_string(width));
	pp.add_macro_definition("BUFFER_HEIGHT", std::to_string(height));
	pp.add_macro_definition("BUFFER_RCP_WIDTH", "(1.0 / BUFFER_WIDTH)");
	pp.add_macro_definition("BUFFER_RCP_HEIGHT", "(1.0 / BUFFER_HEIGHT)");
	pp.add_macro_definition("BUFFER_COLOR_SPACE", "1");
	pp.add_macro_definition("BUFFER_COLOR_FORMAT", "87");
	pp.add_macro_definition("BUFFER_COLOR_BIT_DEPTH", "8");
	pp.add_macro_definition("RESHADE_DEPTH_INPUT_IS_REVERSED", "0");

	// Compatibility definitions from runtime::load_effect.
	pp.append_string(R"(
#define tex2Doffset(s, coords, offset) tex2D(s, coords, offset)
#define tex2Dlodoffset(s, coords, offset) tex2Dlod(s, coords, offset)
#define tex2Dgather(s, t, c) tex2Dgather##c(s, t)
#define tex2Dgatheroffset(s, t, o, c) tex2Dgather##c(s, t, o)
#define tex2Dgather0 tex2DgatherR
#define tex2Dgather1 tex2DgatherG
#define tex2Dgather2 tex2DgatherB
#define tex2Dgather3 tex2DgatherA
)");
}
}

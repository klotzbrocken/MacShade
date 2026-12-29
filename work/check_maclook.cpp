// Offline regression test for the shipped templates, using ReShade's INI reader and FX compiler.
#include "effect_codegen.hpp"
#include "effect_parser.hpp"
#include "../mac/tools/fx_defaults.hpp"
#include "ini_file.hpp"
#include <fstream>
#include <iostream>
#include <memory>
#include <stdexcept>

namespace fs = std::filesystem;
fs::path g_reshade_base_path; // required by ini_file.cpp

static void check(const fs::path &path, const fs::path &includes, const fs::path &out,
                  int expected_mode, bool performance)
{
	const reshade::ini_file preset(path);
	const auto require = [&](bool ok, const std::string &message) {
		if (!ok) throw std::runtime_error(path.string() + ": " + message);
	};
	std::vector<std::string> ids, sorting;
	preset.get({}, "Techniques", ids);
	preset.get({}, "TechniqueSorting", sorting);
	std::vector<std::string> expected = {"MacLook@MacLook.fx"};
	if (expected_mode == 2) expected.push_back("ContrastAdaptiveSharpen@CAS.fx");
	require(ids == expected && sorting == expected, "technique or order changed");

	// Only skip terms whose contribution is exactly zero in the shipped look.
	auto require_zero = [&](const char *key) {
		float value = 0;
		require(preset.get("MacLook.fx", key, value) && value == 0, key);
	};
	if (expected_mode == 1) {
		require_zero("BloomIntensity");
		require_zero("Vibrance");
		require_zero("VignetteAmount");
	}
	if (expected_mode == 2) require_zero("SharpStrength");

	reshadefx::preprocessor pp;
	pp.add_include_path(includes);
	macshade_fx::configure(pp, performance);
	// Read effect-local definitions in the same format as runtime::load_effects.
	std::vector<std::pair<std::string, std::string>> definitions;
	preset.get("MacLook.fx", "PreprocessorDefinitions", definitions);
	for (const auto &[name, value] : definitions)
		pp.add_macro_definition(name, value.empty() ? "1" : value);
	const bool loaded = pp.append_file("App/Resources/Collections/MacShade/Shaders/MacLook.fx");
	require(loaded, pp.errors());
	bool visible = false;
	for (const auto &[name, value] : pp.used_macro_definitions())
		if (name == "MACLOOK_MODE" && trim(value) == std::to_string(expected_mode)) visible = true;
	require(visible, "wrong or missing MACLOOK_MODE in overlay definitions");

	std::unique_ptr<reshadefx::codegen> cg(reshadefx::create_codegen_spirv(true, false, performance, false, false));
	reshadefx::parser parser;
	const bool parsed = parser.parse(pp.output(), cg.get());
	require(parsed, parser.errors());
	const auto &module = cg->module();
	require(module.techniques.size() == 1 && module.techniques[0].name == "MacLook", "technique changed");
	const auto &passes = module.techniques[0].passes;
	for (const auto &pass : passes)
		require(pass.clear_render_targets, "MacLook must not load stale destination contents");
	require(passes.size() == (expected_mode == 1 ? 1 : 4) && passes.back().name == "Final", "pass count");
	const auto &params = performance ? module.spec_constants : module.uniforms;
	require(params.size() == (expected_mode == 1 ? 2 : expected_mode == 2 ? 6 : 8), "parameter count");
	for (const auto &[entry, stage] : module.entry_points) {
		std::string code, assembly, errors;
		const bool assembled = cg->assemble_code_for_entry_point(entry, code, assembly, errors);
		require(assembled, errors);
		const std::string suffix = performance ? ".perf." : ".edit.";
		std::ofstream file(out / (path.stem().string() + suffix + entry + ".spv"), std::ios::binary);
		file.write(code.data(), code.size());
		require(file.good(), "could not write " + entry);
	}
}

int main(int argc, char **argv) try
{
	if (argc != 3) return 2;
	const fs::path presets = "App/Resources/Presets";
	for (const bool performance : {false, true}) {
		check(presets / "_all/Look-Soft.ini", argv[1], argv[2], 0, performance);
		check(presets / "_all/Sharp-Only.ini", argv[1], argv[2], 1, performance);
		for (const char *name : {"doom/Doom", "quake/Quake", "quetoo/Quetoo", "ut2004/UT2004", "ut99/UT99"})
			check(presets / (std::string(name) + "-Mix.ini"), argv[1], argv[2], 2, performance);
	}
	return 0;
}
catch (const std::exception &error)
{
	std::cerr << error.what() << '\n';
	return 1;
}

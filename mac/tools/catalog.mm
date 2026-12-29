// Build-time index of the packaged collections. No game, GPU or injected library required.
#import <CommonCrypto/CommonDigest.h>
#import <Foundation/Foundation.h>
#include "effect_codegen.hpp"
#include "effect_parser.hpp"
#include "fx_defaults.hpp"
#include <iostream>
#include <memory>
#include <set>
#include <stdexcept>

namespace fs = std::filesystem;

static NSString *sha256(const fs::path &file)
{
	NSData *bytes = [NSData dataWithContentsOfFile:@(file.c_str())];
	if (!bytes || bytes.length > UINT32_MAX)
		throw std::runtime_error("cannot read source for SHA-256");
	unsigned char digest[CC_SHA256_DIGEST_LENGTH];
	CC_SHA256(bytes.bytes, static_cast<CC_LONG>(bytes.length), digest);
	char hex[2 * CC_SHA256_DIGEST_LENGTH + 1];
	for (size_t i = 0; i < sizeof(digest); ++i)
		std::snprintf(hex + i * 2, 3, "%02x", digest[i]);
	return @(hex);
}

static void index_effect(const fs::path &file, const std::set<fs::path> &includes, NSMutableArray *entries)
{
	reshadefx::preprocessor pp;
	for (const auto &path : includes) pp.add_include_path(path);
	macshade_fx::configure(pp);
	std::unique_ptr<reshadefx::codegen> cg(reshadefx::create_codegen_spirv(true, false, false, false, false));
	reshadefx::parser parser;
	if (!pp.append_file(file) || !parser.parse(pp.output(), cg.get()))
		throw std::runtime_error(pp.errors() + parser.errors());

	const auto &module = cg->module();
	NSString *hash = sha256(file);
	for (const auto &technique : module.techniques) {
		unsigned full = 0;
		bool depth = false;
		for (const auto &pass : technique.passes) {
			// A back-buffer pass has no explicit render target or viewport.
			if (pass.cs_entry_point.empty() && (pass.render_target_names[0].empty() ||
				(pass.viewport_width == macshade_fx::width && pass.viewport_height == macshade_fx::height)))
				++full;

			// ReShade.fxh always declares depth. Only count actual bindings.
			for (const auto &binding : pass.texture_bindings) {
				const auto &name = module.samplers.at(binding.index).texture_name;
				for (const auto &tex : module.textures)
					if (tex.unique_name == name && tex.semantic == "DEPTH") depth = true;
			}
		}
		[entries addObject:@{
			@"name": @(technique.name.c_str()), @"file": @(file.filename().c_str()),
			@"passes": @(technique.passes.size()), @"full": @(full),
			@"depth": @(depth), @"sha256": hash
		}];
	}
}

int main(int argc, char **argv) try
{
	if (argc != 3) {
		std::cerr << "usage: macshade_catalog Collections Techniques.json\n";
		return 2;
	}
	@autoreleasepool {
		std::set<fs::path> files, includes;
		for (const auto &collection : fs::directory_iterator(fs::absolute(argv[1]))) {
			const auto shaders = collection.path() / "Shaders";
			if (!fs::is_directory(shaders)) continue;
			includes.insert(shaders);
			for (const auto &entry : fs::recursive_directory_iterator(shaders)) {
				if (entry.is_directory()) includes.insert(entry.path());
				if (entry.is_regular_file() && entry.path().extension() == ".fx") files.insert(entry.path());
			}
		}

		NSMutableArray *entries = [NSMutableArray array];
		for (const auto &file : files) {
			try {
				index_effect(file, includes, entries);
			} catch (const std::exception &error) {
				std::cerr << file << ": warning: " << error.what() << '\n';
			}
		}
		if (!entries.count) throw std::runtime_error("no techniques found");
		NSError *error = nil;
		NSData *json = [NSJSONSerialization dataWithJSONObject:entries options:NSJSONWritingSortedKeys error:&error];
		if (![json writeToFile:@(argv[2]) options:NSDataWritingAtomic error:&error])
			throw std::runtime_error(error.localizedDescription.UTF8String);
		std::cout << entries.count << " techniques indexed in " << argv[2] << '\n';
	}
	return 0;
}
catch (const std::exception &error)
{
	std::cerr << "macshade_catalog: " << error.what() << '\n';
	return 1;
}

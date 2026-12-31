// Standalone test of the macOS writer. See check_logging.sh.
#include "dll_log.hpp"
#include "../platform/logging_mac.hpp"
#include <csignal>
#include <fstream>
#include <sys/stat.h>
#include <unistd.h>

namespace fs = std::filesystem;
using namespace reshade::log;

int main(int argc, char **argv)
{
	assert(argc == 2);
	std::error_code ec;
	const fs::path file = "ReShade.log";
	const std::string mode = argv[1];
	if (mode == "legacy")
	{
		assert(macshade::file_logging_enabled(true));
		assert(!macshade::file_logging_enabled(false));
		message(level::info, "legacy stderr");
	}
	else if (mode == "on")
	{
		assert(macshade::file_logging_enabled(false));
		std::ofstream("existing") << "unchanged";
		fs::create_symlink("existing", file);
		assert(!open_log_file(file, ec) && ec);
		fs::remove(file);
		fs::create_hard_link("existing", file);
		assert(!open_log_file(file, ec) && ec);
		assert(fs::file_size("existing") == 9);
		fs::remove(file);
		std::ofstream(file) << "old";
		fs::permissions(file, fs::perms::owner_all | fs::perms::others_read);
		assert(open_log_file(file, ec) && !ec);
		assert(fs::file_size(file) == 0);
		assert(fs::status(file).permissions() == (fs::perms::owner_read | fs::perms::owner_write));
		message(level::info, "Enabled");
		assert(fs::file_size(file) > 0);
		assert(open_log_file(file, ec) && fs::file_size(file) == 0);
		message(level::error, "Uncaught exception: %s", "mutex lock failed: Invalid argument");
	}
	else if (mode == "off")
	{
		assert(!macshade::file_logging_enabled(true));
		assert(!open_log_file(file, ec) && ec && !fs::exists(file));
		message(level::info, "Initializing ReShade version '6.8' loaded from '%s'", "/Users/private");
		message(level::info, "Bridge: first presentDrawable: on %s (app Vulkan: %d).", "secret", 0);
		message(level::info, "Bridge: first drawable present (Metal 4 / display link): on %s.", "secret");
		message(level::info, "MACSHADE_PATH=%s", "metal-sync");
		message(level::info, "MACSHADE_PATH=filter-pipeline");
		message(level::info, "MACSHADE_EFFECTS=%s", "active");
		message(level::warning, "Screen filter: hotkey %d (key code %d) could not be registered (status %d)", 3, 10, 4);
		message(level::error, "Failed to compile '%s'", "secret");
		message(level::error, "Uncaught exception: %s", "secret");
		message(level::info, "MACSHADE_PATH=%s", "gl-sync\nsecret");
		message(level::info, "MACSHADE_EFFECTS=%s", "secret");
		message(level::info, "%s", "MACSHADE_PATH=gl-sync");
		assert(!fs::exists(file));
	}
	else if (mode == "disconnect")
	{
		std::signal(SIGPIPE, SIG_DFL);
		int fds[2];
		assert(pipe(fds) == 0);
		close(fds[0]);
		assert(dup2(fds[1], STDERR_FILENO) == STDERR_FILENO);
		close(fds[1]);
		message(level::info, "MACSHADE_PATH=vulkan");
	}
	else return 2;
}

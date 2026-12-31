// macOS replacement for dll_log.cpp (POSIX file + optional stderr echo).
#include "dll_log.hpp"
#include "logging_mac.hpp"
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <fcntl.h>
#include <pthread.h>
#include <string_view>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

static int s_log_fd = -1;

bool reshade::log::open_log_file(const std::filesystem::path &path, std::error_code &ec)
{
	// The overlay's Clear Log button also calls this function directly.
	if (macshade::log_mode() == macshade::LogMode::status_only)
	{
		ec = std::make_error_code(std::errc::operation_not_permitted);
		return false;
	}
	const bool diagnostics = macshade::log_mode() == macshade::LogMode::diagnostics;
	const int flags = diagnostics ? O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK : O_TRUNC;
	const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | flags, diagnostics ? 0600 : 0644);
	if (fd < 0) { ec.assign(errno, std::system_category()); return false; }
	if (diagnostics)
	{
		// Earlier versions created this file with 0644. Restrict it before writing.
		struct stat st = {};
		if (::fstat(fd, &st) != 0 || !S_ISREG(st.st_mode) || st.st_nlink != 1 || st.st_uid != ::geteuid())
			ec = std::make_error_code(std::errc::operation_not_permitted);
		else if (::fchmod(fd, 0600) != 0 || ::ftruncate(fd, 0) != 0)
			ec.assign(errno, std::system_category());
		else ec.clear();
		if (ec) { ::close(fd); return false; }
	}
	if (s_log_fd >= 0) ::close(s_log_fd);
	s_log_fd = fd;
	ec.clear();
	return true;
}

// Only send fixed status tokens to the launcher's live pipe. Never echo a
// formatted log line, filename, driver message, shader name or exception text.
static void send_status(std::string_view format, va_list args)
{
	const char *status = nullptr;
	if (format.find("Initializing ReShade") == 0) status = "Initializing ReShade";
	else if (format.find("Bridge: first presentDrawable:") == 0) status = "Bridge: first presentDrawable:";
	else if (format.find("Bridge: first drawable present") == 0) status = "Bridge: first drawable present";
	else if (format.find("Failed to compile") == 0 || format.find("failed to compile") != format.npos ||
	         format.find("uses unknown technique") != format.npos || format.find("failed to load effect") != format.npos)
		status = "failed to compile";
	else if (format.find("Screen filter: hotkey %d ") == 0 && format.find("could not be registered") != format.npos)
	{
		switch (va_arg(args, int))
		{
		case 1: status = "Screen filter: hotkey 1 could not be registered"; break;
		case 2: status = "Screen filter: hotkey 2 could not be registered"; break;
		case 3: status = "Screen filter: hotkey 3 could not be registered"; break;
		}
	}
	else if (format.find("MACSHADE_PATH=") == 0 || format.find("MACSHADE_EFFECTS=") == 0)
	{
		char text[64];
		const int length = std::vsnprintf(text, sizeof(text), format.data(), args);
		if (length <= 0 || static_cast<size_t>(length) >= sizeof(text)) return;
		for (const char *token : {
			"MACSHADE_PATH=metal-sync", "MACSHADE_PATH=metal4-sync", "MACSHADE_PATH=metal-pipeline",
			"MACSHADE_PATH=gl-sync", "MACSHADE_PATH=gl-pipeline", "MACSHADE_PATH=vulkan",
			"MACSHADE_PATH=filter-sync", "MACSHADE_PATH=filter-pipeline", "MACSHADE_PATH=filter-failed",
			"MACSHADE_EFFECTS=loading", "MACSHADE_EFFECTS=active", "MACSHADE_EFFECTS=off", "MACSHADE_EFFECTS=error" })
			if (std::string_view(text, length) == token) { status = token; break; }
	}
	if (status == nullptr) return;
	// A game can outlive its launcher. Never let a closed pipe kill the game.
	static const int protected_pipe = ::fcntl(STDERR_FILENO, F_SETNOSIGPIPE, 1);
	(void)protected_pipe;
	char record[96];
	const int length = std::snprintf(record, sizeof(record), "MACSHADE_STATUS %s\n", status);
	if (length > 0 && static_cast<size_t>(length) < sizeof(record))
		(void)::write(STDERR_FILENO, record, length);
}

void reshade::log::message(level level, const char *format, ...)
{
	if (macshade::log_mode() == macshade::LogMode::status_only)
	{
		va_list args; va_start(args, format);
		send_status(format, args);
		va_end(args);
		return;
	}
	static const bool echo = macshade::log_mode() == macshade::LogMode::legacy && std::getenv("MACSHADE_LOG_STDERR") != nullptr;
	if (s_log_fd < 0 && !echo) return;
	static constexpr char level_names[][6] = { "ERROR", "WARN ", "INFO ", "DEBUG" };
	if (static_cast<size_t>(level) == 0) level = level::error;
	if (static_cast<size_t>(level) > std::size(level_names)) level = level::debug;

	timeval tv; gettimeofday(&tv, nullptr);
	std::tm tm; localtime_r(&tv.tv_sec, &tm);
	uint64_t tid = 0; pthread_threadid_np(nullptr, &tid);

	std::string line(256, '\0');
	const int meta = std::snprintf(line.data(), line.size(), "%02d:%02d:%02d:%03d [%5llu] | %.5s | ",
		tm.tm_hour, tm.tm_min, tm.tm_sec, static_cast<int>(tv.tv_usec / 1000), static_cast<unsigned long long>(tid), level_names[static_cast<size_t>(level) - 1]);

	va_list args; va_start(args, format);
	const int content = std::vsnprintf(line.data() + meta, line.size() + 1 - meta, format, args);
	va_end(args);
	if (content < 0) return;
	const bool more = static_cast<size_t>(meta) + static_cast<size_t>(content) > line.size();
	line.resize(static_cast<size_t>(meta) + static_cast<size_t>(content));
	if (more) { va_start(args, format); std::vsnprintf(line.data() + meta, line.size() + 1 - meta, format, args); va_end(args); }
	line += '\n';

	if (s_log_fd >= 0) (void)::write(s_log_fd, line.data(), line.size());
	if (echo) (void)::write(STDERR_FILENO, line.data(), line.size());
}

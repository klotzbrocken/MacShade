#pragma once

#include <cstdlib>
#include <cstring>

namespace macshade
{
	enum class LogMode { legacy, status_only, diagnostics };

	// Decide once per launch, without persisting an override in ReShade.ini.
	inline LogMode log_mode()
	{
		static const LogMode mode = [] {
			const char *value = std::getenv("MACSHADE_LOGGING");
			if (value == nullptr) return LogMode::legacy;
			return std::strcmp(value, "1") == 0 ? LogMode::diagnostics : LogMode::status_only;
		}();
		return mode;
	}

	inline bool file_logging_enabled(bool ini_enabled)
	{
		return log_mode() == LogMode::legacy ? ini_enabled : log_mode() == LogMode::diagnostics;
	}

	inline bool allow_diagnostic_output()
	{
		return log_mode() != LogMode::status_only;
	}
}

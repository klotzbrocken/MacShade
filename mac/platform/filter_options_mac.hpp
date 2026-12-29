#pragma once

#include <CoreMedia/CoreMedia.h>
#include <cmath>
#include <cstdlib>
#include <cstring>

namespace macshade
{
	inline bool filter_pipeline_enabled(const char *filter, const char *legacy)
	{
		// Old launchers shared MACSHADE_PIPELINE with OpenGL and tested for presence.
		return filter != nullptr ? std::strcmp(filter, "1") == 0 : legacy != nullptr;
	}

	inline CMTime filter_frame_interval(const char *value)
	{
		const double fps = value ? std::atof(value) : 0;
		if (!std::isfinite(fps) || fps < 1 || fps > INT32_MAX) return kCMTimeZero;
		// Keep integer rates exact (144 Hz is not representable in 600 ticks/s).
		if (std::trunc(fps) == fps) return CMTimeMake(1, static_cast<CMTimeScale>(fps));
		return CMTimeMakeWithSeconds(1.0 / fps, 1'000'000'000);
	}
}

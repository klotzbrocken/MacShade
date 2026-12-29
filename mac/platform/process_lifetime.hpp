#pragma once

#include <atomic>

namespace macshade
{
	// No locks or GPU waits in an exit handler: a driver callback could be
	// waiting for the main thread. Already running calls retain their globals.
	inline std::atomic<bool> process_exiting{false};
}

#include <cstdlib>
#include "process_lifetime.hpp"
// Linked last, so that its constructor runs after the static initializers of every other translation unit.
void macshade_attach_late();
void macshade_detach();

__attribute__((constructor)) static void late_init()
{
	macshade_attach_late();
	std::atexit([] {
		macshade::process_exiting.store(true, std::memory_order_release);
		macshade_detach();
	});
}

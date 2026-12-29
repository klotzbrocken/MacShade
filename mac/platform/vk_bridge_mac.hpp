#pragma once

#include <cstdint>

// Shared by the OpenGL and Metal hooks and the screen-filter helper.
bool macshade_bridge_process(uint32_t width, uint32_t height, void *layer, void *io_surface, const char *path);
// Diagnostic fallback for the synchronous Metal path only.
bool macshade_legacy_metal_sync();
void macshade_bridge_reset();
bool macshade_bridge_is_idle(bool *fps_only);

bool macshade_bridge_pipeline_init(uint32_t width, uint32_t height, void *layer, void *const io_surfaces[3], void *const depth_surfaces[3]);
bool macshade_bridge_pipeline_uses_depth();
// On failure the caller must stop using the ring. A failed wait does not retire a slot.
bool macshade_bridge_pipeline_submit(int slot, bool with_depth);
bool macshade_bridge_pipeline_submit_to(int slot, bool with_depth, int out, int source, int source_x, int source_y);
bool macshade_bridge_pipeline_wait(int slot);
bool macshade_bridge_pipeline_drain();
// Import failures can use Metal copies unless a submission is still outstanding.
bool macshade_bridge_pipeline_failed();
int macshade_bridge_pipeline_import_source(void *surface, uint32_t id, uint32_t width, uint32_t height);
void macshade_bridge_pipeline_clear_sources();
bool macshade_bridge_pipeline_set_outputs(void *const surfaces[], int count);

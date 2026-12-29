// Exercise the real screen-filter render path with a synthetic frame and a
// failing Vulkan backend. This never starts a capture stream or opens a window.
#include "../platform/capture_filter_mac.mm"

namespace
{
	int starts, resets, sync_frames;
	bool failed, can_drain = true;

	void require(bool ok, const char *description)
	{
		if (!ok) { std::fprintf(stderr, "FAILED: %s\n", description); std::exit(1); }
	}

	CMSampleBufferRef make_frame()
	{
		CVPixelBufferRef pixels = nullptr;
		NSDictionary *props = @{ (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
		require(CVPixelBufferCreate(nullptr, 64, 32, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)props, &pixels) == kCVReturnSuccess, "create synthetic frame");
		CVPixelBufferLockBaseAddress(pixels, 0);
		std::memset(CVPixelBufferGetBaseAddress(pixels), 0x7f, CVPixelBufferGetBytesPerRow(pixels) * 32);
		CVPixelBufferUnlockBaseAddress(pixels, 0);
		CMVideoFormatDescriptionRef format = nullptr;
		require(CMVideoFormatDescriptionCreateForImageBuffer(nullptr, pixels, &format) == noErr, "create format");
		CMSampleBufferRef frame = nullptr;
		CMSampleTimingInfo timing = { CMTimeMake(1, 60), kCMTimeZero, kCMTimeInvalid };
		require(CMSampleBufferCreateReadyWithImageBuffer(nullptr, pixels, format, &timing, &frame) == noErr, "wrap frame");
		CFRelease(format);
		CFRelease(pixels);
		return frame;
	}
}

std::filesystem::path g_target_executable_path;
void reshade::log::message(level, const char *, ...) {}
void macshade_set_window_override(void *, void *) {}
void macshade_bridge_set_overlay(bool) {}
bool macshade_bridge_overlay_open() { return false; }
bool macshade_bridge_is_idle(bool *) { return false; }
void macshade_bridge_toggle_effects() {}
void macshade_bridge_request_screenshot() {}
bool macshade_bridge_pipeline_drain() { return can_drain; }
bool macshade_bridge_pipeline_failed() { return failed; }
void macshade_bridge_pipeline_clear_sources() {}
bool macshade_bridge_pipeline_set_outputs(void *const[], int) { std::abort(); }
int macshade_bridge_pipeline_import_source(void *, uint32_t, uint32_t, uint32_t) { std::abort(); }
bool macshade_bridge_pipeline_submit_to(int, bool, int, int, int, int) { std::abort(); }
bool macshade_bridge_pipeline_wait(int) { std::abort(); }

bool macshade_bridge_pipeline_init(uint32_t, uint32_t, void *, void *const[3], void *const[3])
{
	++starts;
	failed = true;   // the actual bridge latches errors until reset
	return false;
}

void macshade_bridge_reset()
{
	++resets;
	failed = false;
}

bool macshade_bridge_process(uint32_t w, uint32_t h, void *, void *surface, const char *path)
{
	require(!failed && w == 64 && h == 32 && !std::strcmp(path, "filter-sync"), "sync fallback after reset");
	IOSurfaceRef image = static_cast<IOSurfaceRef>(surface);
	IOSurfaceLock(image, kIOSurfaceLockReadOnly, nullptr);
	require(*static_cast<uint8_t *>(IOSurfaceGetBaseAddress(image)) == 0x7f, "fallback processed original input");
	IOSurfaceUnlock(image, kIOSurfaceLockReadOnly, nullptr);
	return ++sync_frames <= 2;
}

int main()
{
	@autoreleasepool {
		require(MTLCreateSystemDefaultDevice() != nil, "this test needs Metal");
		setenv("MACSHADE_PIPELINE_FILTER", "1", 1);
		dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
			@autoreleasepool {
				CMSampleBufferRef sample = make_frame();
				MSFilterController *filter = [MSFilterController new];
				[filter render:sample];
				require(starts == 1 && resets == 1 && sync_frames == 1, "same-frame fallback");
				[filter render:sample];
				require(starts == 1 && resets == 1 && sync_frames == 2, "stays synchronous");
				[filter render:sample];
				dispatch_sync(dispatch_get_main_queue(), ^{ require(filter.exitStatus == 4, "sync failure exits helper"); });
				[filter render:sample];
				require(sync_frames == 3, "ignore frames after failure");
				can_drain = false;
				MSFilterController *busy = [MSFilterController new];
				[busy render:sample];
				dispatch_sync(dispatch_get_main_queue(), ^{ require(busy.exitStatus == 4, "failed drain exits helper"); });
				require(resets == 1 && sync_frames == 3, "never reset or reuse a busy ring");
				CFRelease(sample);
				std::puts("Screen-filter fallback checks passed.");
				std::exit(0);
			}
		});
		dispatch_main();
	}
}

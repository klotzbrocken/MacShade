// Exercise the real Metal hooks with an offscreen drawable and a recording game buffer.
#include "../platform/metal_bridge_mac.mm"
#include <cassert>

bool g_app_uses_vulkan = false;
void macshade_frame_limit() {}
void macshade_set_window_override(void *, void *) {}
void reshade::log::message(level, const char *, ...) {}
void macshade_bridge_reset()
{
	// MoltenVK can re-enter nextDrawable while setup owns the bridge.
	assert(pass_through_now());
}
bool macshade_bridge_is_idle(bool *) { return false; }
bool macshade_legacy_metal_sync() { return false; }
bool macshade_bridge_process(uint32_t, uint32_t, void *, void *, const char *) { return true; }
bool macshade_bridge_pipeline_init(uint32_t, uint32_t, void *, void *const[3], void *const[3]) { return true; }
bool macshade_bridge_pipeline_uses_depth() { return false; }
bool macshade_bridge_pipeline_drain() { return true; }
bool macshade_bridge_pipeline_submit(int, bool) { return true; }
bool macshade_bridge_pipeline_wait(int) { return true; }

@interface GameBuffer : NSObject
@property(copy) MTLCommandBufferHandler completion;
@end
@implementation GameBuffer
- (void)addCompletedHandler:(MTLCommandBufferHandler)handler { assert(!_completion); self.completion = handler; }
- (MTLCommandBufferStatus)status { return MTLCommandBufferStatusCompleted; }
@end

// An MTLDrawable that is not backed by a CAMetalLayer.
@interface OtherDrawable : NSObject
@end
@implementation OtherDrawable
- (void)present { assert(false && "drawable presented before game commit"); }
@end

static int calls;
static __weak id last_buffer, last_drawable;
static SEL last_selector;
static CFTimeInterval last_time;

static void record(id buffer, SEL selector, id<MTLDrawable> drawable, CFTimeInterval time)
{
	++calls;
	last_buffer = buffer;
	last_drawable = drawable;
	last_selector = selector;
	last_time = time;
}

int main()
{
	@autoreleasepool {
		CAMetalLayer *layer = [CAMetalLayer layer];
		layer.device = MTLCreateSystemDefaultDevice();
		layer.drawableSize = CGSizeMake(64, 32);
		assert(layer.device && s_orig_next_drawable);
		GameBuffer *game = [GameBuffer new];
		s_orig_present = [](id buffer, SEL sel, id<MTLDrawable> d) { record(buffer, sel, d, 0); };
		s_orig_present_at = s_orig_present_after = record;

		auto check = [&](id<MTLDrawable> d, int variant) {
			const int before = calls;
			const SEL sel = variant == 0 ? @selector(presentDrawable:) :
				variant == 1 ? @selector(presentDrawable:atTime:) : @selector(presentDrawable:afterMinimumDuration:);
			if (variant == 0) hooked_present_drawable(game, sel, d);
			else if (variant == 1) hooked_present_at(game, sel, d, 42.5);
			else hooked_present_after(game, sel, d, 0.02);
			assert(calls == before + 1 && !game.completion);
			assert(last_buffer == game && last_drawable == d && last_selector == sel);
			assert(last_time == (variant == 0 ? 0 : variant == 1 ? 42.5 : 0.02));
		};

		check((id<MTLDrawable>)[OtherDrawable new], 0);
		layer.framebufferOnly = YES;
		id<CAMetalDrawable> opaque = s_orig_next_drawable(layer, @selector(nextDrawable));
		assert(opaque.texture.framebufferOnly);
		check(opaque, 1);
		layer.framebufferOnly = NO;
		id<CAMetalDrawable> d = [layer nextDrawable];
		assert(d && !d.texture.framebufferOnly);
		for (int i = 0; i < 9; ++i) check(d, i % 3);
		assert(!s_state.device);
		hooked_present_drawable(game, @selector(presentDrawable:), d);
		assert(game.completion && calls == 11);
		game.completion((id<MTLCommandBuffer>)game);
		assert(!s_state.failed);
		if (pipeline_enabled()) {
			assert(s_state.n == 1 && s_state.copy_cb[0]);
			[s_state.copy_cb[0] waitUntilCompleted];
			assert(s_state.copy_cb[0].status == MTLCommandBufferStatusCompleted);
		} else {
			assert(calls == 12 && last_buffer != game && last_drawable == d && s_state.output);
			[s_state.output waitUntilCompleted];
			assert(s_state.output.status == MTLCommandBufferStatusCompleted);
		}
		// A latched failure must take precedence over a stale ring index or copy.
		s_state.failed = true;
		game.completion = nil;
		check(d, 2);
		puts(pipeline_enabled() ? "Buffered Metal presentation checks passed." : "Synchronous Metal presentation checks passed.");
	}
}

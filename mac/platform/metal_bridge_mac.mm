// Metal side of the OpenGL/Metal bridge (see vk_bridge_mac.cpp for the idea).
//
// Metal games present through -[MTLCommandBuffer presentDrawable:] (SDL_GPU, MetalKit, native engines). We take over the present:
// once the game's command buffer has finished rendering, the drawable texture is copied into an IOSurface-backed texture, ReShade
// processes the IOSurface through its private Vulkan device, the result is copied back into the drawable and the drawable is presented.
#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include "dll_log.hpp"
#include "logging_mac.hpp"
#include "process_lifetime.hpp"
#include "vk_bridge_mac.hpp"
#include <cstdlib>
#include <mutex>
#include <chrono>
#include <atomic>

extern bool g_app_uses_vulkan;
void macshade_set_window_override(void *surface_handle, void *window);
void macshade_frame_limit();

namespace
{
	// The first nine readable frames belong to the game. Count at submission
	// so they don't depend on a GPU callback just to present the original image.
	constexpr unsigned warmup_frames = 9;
	std::atomic<unsigned> s_warmup{0};
	bool warming_up()
	{
		return s_warmup.load(std::memory_order_relaxed) < warmup_frames &&
			s_warmup.fetch_add(1, std::memory_order_relaxed) < warmup_frames;
	}

	struct MetalState
	{
		id<MTLDevice> device = nil;
		id<MTLCommandQueue> queue = nil;
		IOSurfaceRef surface = nullptr;
		id<MTLTexture> texture = nil;
		id<MTLCommandBuffer> output = nil; // retains the current frame's copy until it is safe to reuse the IOSurface
		CAMetalLayer *detached = nil;
		MTLPixelFormat format = MTLPixelFormatInvalid;
		NSUInteger width = 0, height = 0;
		bool failed = false;
		unsigned frame = warmup_frames;
		// pipelined mode: three frames circulate (see process_pipelined)
		IOSurfaceRef ring_surface[3] = {};
		id<MTLTexture> ring_tex[3] = {};
		id<MTLCommandBuffer> copy_cb[3] = {};
		uint64_t n = 0;
		// depth for ReShade's depth effects: the game's scene depth texture -> (render pass) R32F IOSurface texture
		IOSurfaceRef depth_surface[3] = {};
		id<MTLTexture> depth_tex[3] = {};
		id<MTLCommandBuffer> depth_cb[3] = {};
		bool depth_valid[3] = {}, depth_ok = false;
	} s_state;
	std::atomic<bool> s_depth_wanted{false};   // set by the processing thread (an enabled effect reads depth), read by the game's encoding thread
	id<MTLTexture> s_game_depth = nil;         // the largest recent depth attachment the game rendered to
	std::mutex s_depth_mutex;
	std::mutex s_mutex;
	// Setting up our own MoltenVK surfaces can call nextDrawable on this
	// thread. Internal requests must not query or lock the bridge again.
	thread_local bool s_processing = false;
	struct ProcessingScope
	{
		std::lock_guard<std::mutex> lock{s_mutex};
		ProcessingScope() { s_processing = true; }
		~ProcessingScope() { s_processing = false; }
	};

	bool bridge_enabled() { static const bool on = std::getenv("MACSHADE_DISABLE_METAL_BRIDGE") == nullptr; return on && !macshade::process_exiting.load() && !g_app_uses_vulkan; }

	// A present call alone does not mean a readable frame reached the bridge.
	// Record each milestone once, even with multiple Metal completion threads.
	enum class MetalEvent { other_drawable, incomplete, framebuffer_only, readable, setup };
	void note_metal_event(MetalEvent event)
	{
		if (macshade::log_mode() != macshade::LogMode::diagnostics) return;
		static std::atomic_uint seen{0};
		const unsigned i = static_cast<unsigned>(event), bit = 1u << i;
		if ((seen.load(std::memory_order_relaxed) & bit) || (seen.fetch_or(bit, std::memory_order_relaxed) & bit)) return;
		static constexpr const char *names[] = {
			"skipped non-CAMetalDrawable", "command buffer did not complete", "skipped framebuffer-only drawable",
			"first readable drawable", "starting setup at frame 10"
		};
		reshade::log::message(reshade::log::level::info, "Bridge: Metal %s", names[i]);
	}

	/// Format of the IOSurface texture for a given drawable format: same bytes when it already is BGRA8, otherwise a conversion pass is used.
	MTLPixelFormat io_format(MTLPixelFormat f) { return (f == MTLPixelFormatBGRA8Unorm || f == MTLPixelFormatBGRA8Unorm_sRGB) ? f : MTLPixelFormatBGRA8Unorm; }

	// Fullscreen pass that converts between pixel formats (10-bit, float16, RGBA8, ...)
	NSString *const kConvertSource = @"#include <metal_stdlib>\nusing namespace metal;\n"
		"struct VOut { float4 pos [[position]]; float2 uv; };\n"
		"vertex VOut vs_copy(uint vid [[vertex_id]]) { float2 p = float2((vid << 1) & 2, vid & 2); VOut o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o; }\n"
		"fragment float4 fs_copy(VOut in [[stage_in]], texture2d<float> t [[texture(0)]]) { constexpr sampler s(filter::nearest); return saturate(t.sample(s, in.uv)); }\n"
		"fragment float4 fs_depth(VOut in [[stage_in]], depth2d<float> t [[texture(0)]]) { constexpr sampler s(filter::nearest); return float4(t.sample(s, in.uv), 0.0, 0.0, 1.0); }\n"
		"fragment float4 fs_depth_ms(VOut in [[stage_in]], depth2d_ms<float> t [[texture(0)]]) { return float4(t.read(uint2(in.pos.xy), 0), 0.0, 0.0, 1.0); }\n";
	id<MTLLibrary> s_library = nil;
	NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *s_pipelines = nil;

	id<MTLRenderPipelineState> pipeline_for(MTLPixelFormat format)
	{
		if (s_pipelines == nil) s_pipelines = [NSMutableDictionary dictionary];
		if (id<MTLRenderPipelineState> cached = s_pipelines[@(format)]) return cached;
		if (s_library == nil) s_library = [s_state.device newLibraryWithSource:kConvertSource options:nil error:nil];
		if (s_library == nil) return nil;
		MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
		d.vertexFunction = [s_library newFunctionWithName:@"vs_copy"];
		d.fragmentFunction = [s_library newFunctionWithName:@"fs_copy"];
		d.colorAttachments[0].pixelFormat = format;
		NSError *error = nil;
		id<MTLRenderPipelineState> state = [s_state.device newRenderPipelineStateWithDescriptor:d error:&error];
		if (state) s_pipelines[@(format)] = state;
		return state;
	}

	bool setup(id<MTLTexture> source)
	{
		MetalState &s = s_state;
		macshade_bridge_reset();
		if (s.surface) { CFRelease(s.surface); s.surface = nullptr; }
		s.texture = nil;
		s.width = source.width; s.height = source.height; s.format = source.pixelFormat;
		const int w = (int)s.width, h = (int)s.height, bytes_per_row = (w * 4 + 63) & ~63;
		NSDictionary *props = @{
			(id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(bytes_per_row),
			(id)kIOSurfacePixelFormat: @((uint32_t)'BGRA'),
		};
		s.surface = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		if (s.surface == nullptr) return false;
		MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:io_format(s.format) width:s.width height:s.height mipmapped:NO];
		desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
		desc.storageMode = MTLStorageModeShared;
		s.texture = [s.device newTextureWithDescriptor:desc iosurface:s.surface plane:0];
		if (s.texture == nil) return false;

		s.detached = [CAMetalLayer layer];
		s.detached.device = s.device;
		s.detached.pixelFormat = MTLPixelFormatBGRA8Unorm;
		s.detached.drawableSize = CGSizeMake(w, h);
		s.detached.frame = CGRectMake(0, 0, w, h);
		return true;
	}

	id<MTLRenderPipelineState> depth_pipeline(bool multisample)
	{
		static id<MTLRenderPipelineState> cache[2] = {};
		if (cache[multisample]) return cache[multisample];
		if (s_library == nil) s_library = [s_state.device newLibraryWithSource:kConvertSource options:nil error:nil];
		if (s_library == nil) return nil;
		MTLRenderPipelineDescriptor *d = [MTLRenderPipelineDescriptor new];
		d.vertexFunction = [s_library newFunctionWithName:@"vs_copy"];
		d.fragmentFunction = [s_library newFunctionWithName:multisample ? @"fs_depth_ms" : @"fs_depth"];
		d.colorAttachments[0].pixelFormat = MTLPixelFormatR32Float;
		NSError *error = nil;
		cache[multisample] = [s_state.device newRenderPipelineStateWithDescriptor:d error:&error];
		if (!cache[multisample]) reshade::log::message(reshade::log::level::warning, "Bridge: depth pipeline: %s", error.localizedDescription.UTF8String);
		return cache[multisample];
	}

	/// Renders the game's depth texture into `to` (R32Float): one float per pixel, row 0 = top.
	id<MTLCommandBuffer> encode_depth(id<MTLTexture> depth, id<MTLTexture> to)
	{
		id<MTLCommandBuffer> cb = [s_state.queue commandBuffer];
		if (!(depth.usage & MTLTextureUsageShaderRead))   // the game's depth texture cannot be sampled: copy it into one that can
		{
			static id<MTLTexture> copy = nil;
			if (copy == nil || copy.width != depth.width || copy.height != depth.height || copy.pixelFormat != depth.pixelFormat || copy.textureType != depth.textureType || copy.sampleCount != depth.sampleCount)
			{
				MTLTextureDescriptor *td = [MTLTextureDescriptor new];
				td.textureType = depth.textureType; td.pixelFormat = depth.pixelFormat; td.width = depth.width; td.height = depth.height; td.sampleCount = depth.sampleCount;
				td.usage = MTLTextureUsageShaderRead; td.storageMode = MTLStorageModePrivate;
				copy = [s_state.device newTextureWithDescriptor:td];
				if (copy == nil) return nil;
			}
			id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
			[blit copyFromTexture:depth toTexture:copy];
			[blit endEncoding];
			depth = copy;
		}
		id<MTLRenderPipelineState> pipeline = depth_pipeline(depth.textureType == MTLTextureType2DMultisample);
		if (pipeline == nil) return nil;
		MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
		pass.colorAttachments[0].texture = to;
		pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
		pass.colorAttachments[0].storeAction = MTLStoreActionStore;
		id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
		[encoder setRenderPipelineState:pipeline];
		[encoder setFragmentTexture:depth atIndex:0];
		[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
		[encoder endEncoding];
		return cb;
	}

	/// Encodes "copy `from` into `to`" (a blit, or a render pass when the pixel formats differ) into a new, not yet committed command buffer.
	id<MTLCommandBuffer> encode_copy(id<MTLTexture> from, id<MTLTexture> to)
	{
		id<MTLCommandBuffer> cb = [s_state.queue commandBuffer];
		if (cb == nil) return nil;
		if (from.pixelFormat == to.pixelFormat)
		{
			id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
			if (blit == nil) return nil;
			[blit copyFromTexture:from sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(from.width, from.height, 1)
			            toTexture:to destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
			[blit endEncoding];
		}
		else
		{
			id<MTLRenderPipelineState> pipeline = pipeline_for(to.pixelFormat);
			if (pipeline == nil) { s_state.failed = true; reshade::log::message(reshade::log::level::error, "Bridge: cannot convert pixel format %d.", (int)to.pixelFormat); return nil; }
			MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
			pass.colorAttachments[0].texture = to;
			pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
			pass.colorAttachments[0].storeAction = MTLStoreActionStore;
			id<MTLRenderCommandEncoder> encoder = [cb renderCommandEncoderWithDescriptor:pass];
			if (encoder == nil) return nil;
			[encoder setRenderPipelineState:pipeline];
			[encoder setFragmentTexture:from atIndex:0];
			[encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
			[encoder endEncoding];
		}
		return cb;
	}

	bool finish_copy(id<MTLCommandBuffer> cb)
	{
		if (cb.status != MTLCommandBufferStatusCompleted) [cb waitUntilCompleted];
		if (cb.status == MTLCommandBufferStatusCompleted) return true;
		reshade::log::message(reshade::log::level::error, "Bridge: Metal copy failed: %s", cb.error.localizedDescription.UTF8String);
		return false;
	}

	bool copy(id<MTLTexture> from, id<MTLTexture> to)
	{
		id<MTLCommandBuffer> cb = encode_copy(from, to);
		if (cb == nil) return false;
		[cb commit];
		return finish_copy(cb);
	}

	// MACSHADE_BRIDGE_STATS=1: average milliseconds per frame, logged every 300 frames
	using Clock = std::chrono::steady_clock;
	double ms(Clock::time_point a, Clock::time_point b) { return std::chrono::duration<double, std::milli>(b - a).count(); }
	/// Always on (one log line per 300 frames): the rate at which the game hands over frames and how many of them the bridge left untouched (effects off), to see in a log what the bridge did
	void note_present(bool passed_through)
	{
		static unsigned n = 0, passed = 0; static Clock::time_point first{};
		const auto now = Clock::now();
		if (n == 0) first = now;
		if (passed_through) ++passed;
		if (++n == 301)
		{
			reshade::log::message(reshade::log::level::info, "Present rate of the game: %.1f fps (%.2f ms per frame); %u%% of the frames passed through untouched%s.", 300000.0 / ms(first, now), ms(first, now) / 300.0, passed * 100 / 301, bridge_enabled() ? "" : " (bridge off)");
			n = 0; passed = 0;
		}
	}
	void note_frame(double process_ms)
	{
		static const bool on = std::getenv("MACSHADE_BRIDGE_STATS") != nullptr;
		if (!on) return;
		static double total = 0; static unsigned n = 0;
		total += process_ms;
		if (++n == 300) { reshade::log::message(reshade::log::level::info, "Bridge stats (Metal): process (CPU time including waits and copy-out submission) %.2f ms/frame", total / n); total = 0; n = 0; }
	}

	/// Runs ReShade over the finished frame. Returns true only if we scheduled its presentation.
	bool process(id<CAMetalDrawable> drawable, const char *path, void (^show)(id<MTLCommandBuffer>))
	{
		const auto t_start = Clock::now();
		ProcessingScope scope;
		struct Stat { Clock::time_point t; ~Stat() { note_frame(ms(t, Clock::now())); } } stat{ t_start };
		MetalState &s = s_state;
		if (s.failed || macshade::process_exiting.load()) return false;
		@autoreleasepool
		{
			// Retire the previous copy before idle, resize or any other reuse of the
			// shared surface. The game has already rendered the next frame by now.
			if (s.output != nil)
			{
				const bool ok = finish_copy(s.output);
				s.output = nil;
				if (!ok) { s.failed = true; return false; }
			}
			id<MTLTexture> target = drawable.texture;
			if (s.device == nil) { s.device = target.device; s.queue = [s.device newCommandQueue]; }
			if (++s.frame == warmup_frames + 1) note_metal_event(MetalEvent::setup);
			if (s.texture == nil || target.width != s.width || target.height != s.height || target.pixelFormat != s.format)
			{
				if (!setup(target)) { s.failed = true; reshade::log::message(reshade::log::level::error, "Bridge: could not set up the Metal side."); return false; }
				// Input (overlay clicks, hotkeys) belongs to the game's window
				CAMetalLayer *game_layer = drawable.layer;
				NSWindow *window = nil;
				if ([game_layer.delegate isKindOfClass:[NSView class]]) window = ((NSView *)game_layer.delegate).window;
				if (window == nil) window = NSApp.keyWindow ?: NSApp.mainWindow ?: NSApp.windows.firstObject;
				if (window != nil) macshade_set_window_override((__bridge void *)s.detached, (__bridge void *)window);
				reshade::log::message(reshade::log::level::info, "Bridge: processing %lux%lu Metal drawables (pixel format %d).", (unsigned long)s.width, (unsigned long)s.height, (int)s.format);
			}
			{ bool fps_only = false; if (macshade_bridge_is_idle(&fps_only)) return false; }   // effects off, menu closed: the game's frame stays as it is
			static const bool debug = std::getenv("MACSHADE_BRIDGE_DEBUG") != nullptr;
			const bool trace = debug && s.frame < 14;
			if (trace) reshade::log::message(reshade::log::level::info, "Bridge: frame %u: copy in (thread %s)", s.frame, [NSThread isMainThread] ? "main" : "other");
			if (!copy(target, s.texture)) { s.failed = true; return false; }
			if (trace) reshade::log::message(reshade::log::level::info, "Bridge: frame %u: reshade", s.frame);
			if (!macshade_bridge_process((uint32_t)s.width, (uint32_t)s.height, (__bridge void *)s.detached, s.surface, path)) { s.failed = true; return false; }
			if (macshade::process_exiting.load()) return false;
			if (trace) reshade::log::message(reshade::log::level::info, "Bridge: frame %u: copy out", s.frame);
			if (show != nil && !macshade_legacy_metal_sync())
			{
				// Present this very drawable, with the game's original timing, on the
				// copy command buffer. No extra frame of latency or CPU wake-up.
				id<MTLCommandBuffer> out = encode_copy(s.texture, target);
				if (out == nil) { s.failed = true; return false; }
				s.output = out;
				show(out);
				[out commit];
				return true;
			}
			// Direct Metal 4 presentation has no command-buffer callback.
			if (!copy(s.texture, target)) { s.failed = true; return false; }
			if (trace) reshade::log::message(reshade::log::level::info, "Bridge: frame %u: done", s.frame);
			return false;
		}
	}

	/// Metal games are pipelined only when asked for explicitly (MACSHADE_PIPELINE_METAL): two frames more delay, and the game keeps its own pacing otherwise
	bool pipeline_enabled() { static const bool on = std::getenv("MACSHADE_PIPELINE_METAL") != nullptr; return on; }

	typedef void (*PresentDrawableFn)(id, SEL, id<MTLDrawable>);
	extern PresentDrawableFn s_orig_present;

	bool setup_ring(id<MTLTexture> source, id<CAMetalDrawable> drawable)
	{
		MetalState &s = s_state;
		macshade_bridge_reset();
		for (int i = 0; i < 3; ++i) { if (s.ring_surface[i]) CFRelease(s.ring_surface[i]); s.ring_surface[i] = nullptr; s.ring_tex[i] = nil; s.copy_cb[i] = nil; }
		s.n = 0; s.surface = nullptr; s.texture = nil;
		s.width = source.width; s.height = source.height; s.format = source.pixelFormat;
		const int w = (int)s.width, h = (int)s.height, bytes_per_row = (w * 4 + 63) & ~63;
		for (int i = 0; i < 3; ++i)
		{
			NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @(bytes_per_row), (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') };
			s.ring_surface[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
			if (s.ring_surface[i] == nullptr) return false;
			MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:io_format(s.format) width:s.width height:s.height mipmapped:NO];
			desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
			desc.storageMode = MTLStorageModeShared;
			s.ring_tex[i] = [s.device newTextureWithDescriptor:desc iosurface:s.ring_surface[i] plane:0];
			if (s.ring_tex[i] == nil) return false;
		}
		s.detached = [CAMetalLayer layer];
		s.detached.device = s.device;
		s.detached.pixelFormat = MTLPixelFormatBGRA8Unorm;
		s.detached.drawableSize = CGSizeMake(w, h);
		s.detached.frame = CGRectMake(0, 0, w, h);
		// Input (overlay clicks, hotkeys) belongs to the game's window
		NSWindow *window = nil;
		if ([drawable.layer.delegate isKindOfClass:[NSView class]]) window = ((NSView *)drawable.layer.delegate).window;
		if (window == nil) window = NSApp.keyWindow ?: NSApp.mainWindow ?: NSApp.windows.firstObject;
		if (window != nil) macshade_set_window_override((__bridge void *)s.detached, (__bridge void *)window);
		void *surfaces[3] = { s.ring_surface[0], s.ring_surface[1], s.ring_surface[2] };
		// depth (optional): R32Float textures backed by IOSurfaces; without them the pipeline works as before
		static const bool want_depth = std::getenv("MACSHADE_NO_DEPTH") == nullptr;
		bool depth_ready = want_depth;
		for (int i = 0; i < 3 && depth_ready; ++i)
		{
			if (s.depth_surface[i]) { CFRelease(s.depth_surface[i]); s.depth_surface[i] = nullptr; }
			NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @((w * 4 + 63) & ~63), (id)kIOSurfacePixelFormat: @((uint32_t)'L00f') };
			s.depth_surface[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
			MTLTextureDescriptor *dd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR32Float width:s.width height:s.height mipmapped:NO];
			dd.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget; dd.storageMode = MTLStorageModeShared;
			s.depth_tex[i] = s.depth_surface[i] ? [s.device newTextureWithDescriptor:dd iosurface:s.depth_surface[i] plane:0] : nil;
			if (s.depth_tex[i] == nil) depth_ready = false;
		}
		void *depth_surfaces[3] = { s.depth_surface[0], s.depth_surface[1], s.depth_surface[2] };
		s.depth_ok = depth_ready && macshade_bridge_pipeline_init((uint32_t)w, (uint32_t)h, (__bridge void *)s.detached, surfaces, depth_surfaces);
		if (!s.depth_ok)
		{
			if (depth_ready) { reshade::log::message(reshade::log::level::info, "Bridge: depth buffer not available, continuing without."); macshade_bridge_reset(); }
			if (!macshade_bridge_pipeline_init((uint32_t)w, (uint32_t)h, (__bridge void *)s.detached, surfaces, nullptr)) return false;
		}
		reshade::log::message(reshade::log::level::info, "Bridge: pipelined processing of %lux%lu Metal drawables (pixel format %d).", (unsigned long)s.width, (unsigned long)s.height, (int)s.format);
		reshade::log::message(reshade::log::level::info, "MACSHADE_PATH=metal-pipeline");
		return true;
	}

	/// Pipelined: copies the finished frame n into a ring slot (not awaited), hands frame n-1 to ReShade (not awaited) and shows frame n-2, processed, in this
	/// drawable. The game's own frame is therefore not shown, but two frames later; in exchange nothing here ever waits for the GPU for long.
	void process_pipelined(id<CAMetalDrawable> drawable, void (^present)(void), void (^show)(id<MTLCommandBuffer>))
	{
		struct Stat { Clock::time_point t = Clock::now(); ~Stat() { note_frame(ms(t, Clock::now())); } } stat;
		ProcessingScope scope;
		MetalState &s = s_state;
		if (s.failed || macshade::process_exiting.load()) { present(); return; }
		const auto fail = [&] {
			s_depth_wanted = false;
			s.failed = true;
			present();   // the game can keep presenting its own unmodified frames
		};
		@autoreleasepool
		{
			id<MTLTexture> target = drawable.texture;
			if (s.device == nil) { s.device = target.device; s.queue = [s.device newCommandQueue]; }
			if (++s.frame == warmup_frames + 1) note_metal_event(MetalEvent::setup);
			if (s.ring_tex[0] == nil || target.width != s.width || target.height != s.height || target.pixelFormat != s.format)
				if (!setup_ring(target, drawable)) { reshade::log::message(reshade::log::level::error, "Bridge: could not set up the Metal pipeline."); fail(); return; }

			bool fps_only = false;
			if (macshade_bridge_is_idle(&fps_only))   // nothing to show: leave the frame alone. (ReShade's FPS counter alone is not worth two full-size copies per frame, so it is hidden while the effects are off; the OpenGL bridge has its own cheap counter.)
			{
				s_depth_wanted = false;
				if (s.n != 0 && !macshade_bridge_pipeline_drain()) { fail(); return; }
				s.n = 0;
				present(); return;
			}
			const uint64_t n = s.n++;
			const int cur = (int)(n % 3);
			id<MTLCommandBuffer> in = encode_copy(target, s.ring_tex[cur]);
			if (in == nil) { fail(); return; }
			[in commit];
			s.copy_cb[cur] = in;
			const bool wants_depth = s.depth_ok && macshade_bridge_pipeline_uses_depth();
			{ static int last = -1; if (last != (int)wants_depth) { last = (int)wants_depth; reshade::log::message(reshade::log::level::info, "Bridge: depth wanted: %d (depth supported: %d).", (int)wants_depth, (int)s.depth_ok); } }
			s_depth_wanted = wants_depth;   // from now on the game's passes keep their depth (see hooked_render_encoder)
			s.depth_valid[cur] = false; s.depth_cb[cur] = nil;
			if (wants_depth)
			{
				id<MTLTexture> game_depth = nil;
				{ std::lock_guard<std::mutex> depth_lock(s_depth_mutex); game_depth = s_game_depth; }
				if (game_depth != nil && game_depth.width == s.width && game_depth.height == s.height)
					if (id<MTLCommandBuffer> dcb = encode_depth(game_depth, s.depth_tex[cur])) { [dcb commit]; s.depth_cb[cur] = dcb; s.depth_valid[cur] = true; }
			}
			if (n >= 1)
			{
				const int prev = (int)((n - 1) % 3);
				[s.copy_cb[prev] waitUntilCompleted];   // long done: one frame ago
				if (s.copy_cb[prev].status != MTLCommandBufferStatusCompleted) { fail(); return; }
				if (s.depth_valid[prev]) {
					[s.depth_cb[prev] waitUntilCompleted];
					s.depth_valid[prev] = s.depth_cb[prev].status == MTLCommandBufferStatusCompleted;
				}
				if (!macshade_bridge_pipeline_submit(prev, s.depth_valid[prev])) { fail(); return; }
			}
			if (n < 2) { present(); return; }
			const int old = (int)((n - 2) % 3);
			if (!macshade_bridge_pipeline_wait(old)) { fail(); return; }
			id<MTLCommandBuffer> out = encode_copy(s.ring_tex[old], target);
			if (out == nil) { fail(); return; }
			show(out);   // presented with the game's own call (plain, at a time, after a minimum duration: the game's frame pacing stays), when the copy has finished
			[out commit];
		}
	}

	// ---- hooks ----
	typedef void (*PresentAtTimeFn)(id, SEL, id<MTLDrawable>, CFTimeInterval);
	PresentDrawableFn s_orig_present = nullptr;
	PresentAtTimeFn s_orig_present_at = nullptr, s_orig_present_after = nullptr;

	// Preserve the original selector and timing on the game's command buffer
	// for frames we won't process. Calling [drawable present] here would
	// present before commit, while waiting for completion can delay startup.
	bool needs_processing(id<MTLDrawable> drawable)
	{
		if (![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) { note_metal_event(MetalEvent::other_drawable); return false; }
		id<MTLTexture> texture = ((id<CAMetalDrawable>)drawable).texture;
		if (texture == nil) return false;
		if (texture.framebufferOnly) { note_metal_event(MetalEvent::framebuffer_only); return false; }
		note_metal_event(MetalEvent::readable);
		return !warming_up();
	}

	void present_later(id<MTLCommandBuffer> cb, id<MTLDrawable> drawable, void (^present)(void), void (^show)(id<MTLCommandBuffer>))
	{
		[cb addCompletedHandler:^(id<MTLCommandBuffer> completed) {
			if (macshade::process_exiting.load()) { present(); return; }
			if (completed.status != MTLCommandBufferStatusCompleted) { note_metal_event(MetalEvent::incomplete); present(); return; }
			if (pipeline_enabled()) process_pipelined((id<CAMetalDrawable>)drawable, present, show);
			else if (!process((id<CAMetalDrawable>)drawable, "metal-sync", show)) present();
		}];
	}

	/// Nothing for ReShade to draw and nothing of ours in flight: the game's present is left exactly as the game made it (no waiting for the command buffer, no change of timing).
	bool pass_through_now()
	{
		static const bool allowed = std::getenv("MACSHADE_NO_PASS_THROUGH") == nullptr;
		if (s_processing) return true;
		if (!allowed || s_warmup.load(std::memory_order_relaxed) < warmup_frames) return false;
		// The completion thread can be setting up or resetting the bridge.
		// Don't inspect its ring or runtime concurrently, or block the game.
		std::unique_lock<std::mutex> lock(s_mutex, std::try_to_lock);
		if (!lock) return false;
		if (s_state.failed) return true;
		if (s_state.n != 0 || s_state.output != nil) return false;
		bool fps_only = false;
		return macshade_bridge_is_idle(&fps_only);
	}

	const void *const kHandledKey = &kHandledKey;   // associated-object key: this drawable goes through the command-buffer path
	bool pass_through_drawable(id self, id<MTLDrawable> drawable)
	{
		if (macshade::process_exiting.load()) return true;
		objc_setAssociatedObject(drawable, kHandledKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
		static std::atomic_bool logged{false};
		if (!logged.load(std::memory_order_relaxed) && !logged.exchange(true, std::memory_order_relaxed))
			reshade::log::message(reshade::log::level::info, "Bridge: first presentDrawable: on %s (app Vulkan: %d).", class_getName(object_getClass(self)), (int)g_app_uses_vulkan);
		const bool pass = !bridge_enabled() || pass_through_now() || !needs_processing(drawable);
		note_present(pass);
		macshade_frame_limit();
		return pass;
	}
	void hooked_present_drawable(id self, SEL cmd, id<MTLDrawable> drawable)
	{
		if (pass_through_drawable(self, drawable)) return s_orig_present(self, cmd, drawable);
		present_later(self, drawable, ^{ [drawable present]; }, ^(id<MTLCommandBuffer> out) { s_orig_present(out, @selector(presentDrawable:), drawable); });
	}
	void hooked_present_at(id self, SEL cmd, id<MTLDrawable> drawable, CFTimeInterval time)
	{
		if (pass_through_drawable(self, drawable)) return s_orig_present_at(self, cmd, drawable, time);
		present_later(self, drawable, ^{ [drawable presentAtTime:time]; }, ^(id<MTLCommandBuffer> out) { s_orig_present_at(out, @selector(presentDrawable:atTime:), drawable, time); });
	}
	void hooked_present_after(id self, SEL cmd, id<MTLDrawable> drawable, CFTimeInterval duration)
	{
		if (pass_through_drawable(self, drawable)) return s_orig_present_after(self, cmd, drawable, duration);
		present_later(self, drawable, ^{ [drawable presentAfterMinimumDuration:duration]; }, ^(id<MTLCommandBuffer> out) { s_orig_present_after(out, @selector(presentDrawable:afterMinimumDuration:), drawable, duration); });
	}

	// The game's scene depth: remember the depth attachment of the render passes, and while an effect needs depth keep it (many games discard it at the end of the pass)
	id (*s_orig_render_encoder)(id, SEL, MTLRenderPassDescriptor *) = nullptr;
	id hooked_render_encoder(id self, SEL cmd, MTLRenderPassDescriptor *desc)
	{
		if (s_depth_wanted.load(std::memory_order_relaxed))
		{
			id<MTLTexture> depth = desc.depthAttachment.texture;
			static id<MTLTexture> logged = nil;
			if (depth != nil && depth != logged && depth.width >= 320) { logged = depth; reshade::log::message(reshade::log::level::info, "Bridge: depth attachment %lux%lu, format %d, type %d, usage 0x%x, storage %d, store action %d.", (unsigned long)depth.width, (unsigned long)depth.height, (int)depth.pixelFormat, (int)depth.textureType, (unsigned)depth.usage, (int)depth.storageMode, (int)desc.depthAttachment.storeAction); }
			if (depth != nil && depth.width >= 320 && depth.storageMode != MTLStorageModeMemoryless)
			{
				if (desc.depthAttachment.storeAction == MTLStoreActionDontCare) desc.depthAttachment.storeAction = MTLStoreActionStore;
				std::lock_guard<std::mutex> lock(s_depth_mutex);
				s_game_depth = depth;
			}
		}
		return s_orig_render_encoder(self, cmd, desc);
	}


	// ---- Metal 4 / display-link games: no command buffer presents; the drawable presents itself ([drawable present]) after the MTL4 queue's work ----
	// The game's queue is remembered at -[MTL4CommandQueue signalDrawable:]. At the present call a shared event is signalled on that queue (it runs after everything
	// the game committed), and the frame is processed and presented from the event's listener, so the game's thread never waits.
	const void *const kQueueKey = &kQueueKey;
	void (*s_orig_signal_drawable)(id, SEL, id) = nullptr;
	void (*s_orig_drawable_present)(id, SEL) = nullptr;
	void (*s_orig_drawable_present_after)(id, SEL, CFTimeInterval) = nullptr;

	void hooked_signal_drawable(id self, SEL cmd, id drawable)
	{
		objc_setAssociatedObject(drawable, kQueueKey, self, OBJC_ASSOCIATION_ASSIGN);   // the queue lives as long as the game
		s_orig_signal_drawable(self, cmd, drawable);
	}

	/// Returns true when the present was taken over (it is carried out later); false: the caller presents as the game asked.
	bool present_drawable_later(id drawable, void (^present)(void))
	{
		static std::atomic<bool> logged{false};
		if (!bridge_enabled() || ![drawable conformsToProtocol:@protocol(CAMetalDrawable)]) return false;
		if (objc_getAssociatedObject(drawable, kHandledKey) != nil) return false;   // the command-buffer path owns this one
		id<CAMetalDrawable> d = (id<CAMetalDrawable>)drawable;
		if (!logged.exchange(true)) reshade::log::message(reshade::log::level::info, "Bridge: first drawable present (Metal 4 / display link): on %s.", class_getName(object_getClass(drawable)));
		const bool pass = pass_through_now();
		note_present(pass);
		macshade_frame_limit();
		if (pass) return false;
		CAMetalLayer *layer = d.layer;
		if (d.texture.framebufferOnly) { layer.framebufferOnly = NO; return false; }   // this drawable cannot be read; the next ones can
		id queue = objc_getAssociatedObject(drawable, kQueueKey);
		if (queue == nil || warming_up()) return false;
		static id<MTLSharedEvent> event = nil; static MTLSharedEventListener *listener = nil; static std::atomic<uint64_t> value{0};
		static dispatch_once_t once;
		dispatch_once(&once, ^{ event = [d.texture.device newSharedEvent]; listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:dispatch_queue_create("macshade.bridge.present", DISPATCH_QUEUE_SERIAL)]; });
		const uint64_t v = ++value;
		((void (*)(id, SEL, id, uint64_t))objc_msgSend)(queue, sel_registerName("signalEvent:value:"), event, v);
		[event notifyListener:listener atValue:v block:^(id<MTLSharedEvent>, uint64_t) {
			process(d, "metal4-sync", nil);
			present();
		}];
		return true;
	}

	void hooked_drawable_present(id self, SEL cmd)
	{
		if (!present_drawable_later(self, ^{ s_orig_drawable_present(self, cmd); })) s_orig_drawable_present(self, cmd);
	}
	void hooked_drawable_present_after(id self, SEL cmd, CFTimeInterval duration)
	{
		if (!present_drawable_later(self, ^{ s_orig_drawable_present_after(self, cmd, duration); })) s_orig_drawable_present_after(self, cmd, duration);
	}

	id (*s_orig_next_drawable)(id, SEL) = nullptr;
	id hooked_next_drawable(id self, SEL cmd)
	{
		if (bridge_enabled())
		{
			// the drawable has to be readable while ReShade works on it; while it does not (effects off for a few seconds) the layer goes back to what the game had chosen (Core Animation can optimise display)
			static __weak CAMetalLayer *changed = nil; static int idle_frames = 0;
			CAMetalLayer *layer = (CAMetalLayer *)self;
			if (pass_through_now()) { if (++idle_frames >= 180 && changed == layer && !layer.framebufferOnly) layer.framebufferOnly = YES; }
			else { idle_frames = 0; if (layer.framebufferOnly) { layer.framebufferOnly = NO; changed = layer; } }
		}
		return s_orig_next_drawable(self, cmd);
	}

	/// The class in the hierarchy of `cls` that implements `sel` itself (swizzling there covers all subclasses, e.g. every kind of command buffer).
	Class owner_class(Class cls, SEL sel)
	{
		for (Class c = cls; c != nil; c = class_getSuperclass(c))
		{
			unsigned int count = 0;
			Method *methods = class_copyMethodList(c, &count);
			bool found = false;
			for (unsigned int i = 0; i < count && !found; ++i) found = method_getName(methods[i]) == sel;
			free(methods);
			if (found) return c;
		}
		return cls;
	}

	template <typename F> bool swizzle(Class cls, SEL sel, void *replacement, F &original)
	{
		cls = owner_class(cls, sel);
		Method method = class_getInstanceMethod(cls, sel);
		if (method == nullptr) return false;
		original = reinterpret_cast<F>(method_getImplementation(method));
		class_replaceMethod(cls, sel, reinterpret_cast<IMP>(replacement), method_getTypeEncoding(method));
		return true;
	}

	__attribute__((constructor)) void install_metal_hooks()
	{
		if (std::getenv("MACSHADE_DISABLE_METAL_BRIDGE") && !std::getenv("MACSHADE_BRIDGE_STATS")) return;   // with the statistics on, the hooks stay as counters
		@autoreleasepool
		{
			// concrete command buffer class of this GPU (an AGX... class on Apple silicon)
			id<MTLDevice> device = MTLCreateSystemDefaultDevice();
			if (device == nil) return;
			id<MTLCommandBuffer> sample = [[device newCommandQueue] commandBuffer];
			Class cb_class = object_getClass(sample);
			swizzle(cb_class, @selector(presentDrawable:), (void *)&hooked_present_drawable, s_orig_present);
			swizzle(cb_class, @selector(renderCommandEncoderWithDescriptor:), (void *)&hooked_render_encoder, s_orig_render_encoder);
			swizzle(cb_class, @selector(presentDrawable:atTime:), (void *)&hooked_present_at, s_orig_present_at);
			swizzle(cb_class, @selector(presentDrawable:afterMinimumDuration:), (void *)&hooked_present_after, s_orig_present_after);
			swizzle([CAMetalLayer class], @selector(nextDrawable), (void *)&hooked_next_drawable, s_orig_next_drawable);

			// Metal 4 (macOS 26): the game's queue is an MTL4CommandQueue and the drawable presents itself
			CAMetalLayer *sample_layer = [CAMetalLayer layer]; sample_layer.device = device; sample_layer.drawableSize = CGSizeMake(16, 16);
			if (id<CAMetalDrawable> sample_drawable = [sample_layer nextDrawable])
			{
				Class drawable_class = object_getClass(sample_drawable);
				swizzle(drawable_class, @selector(present), (void *)&hooked_drawable_present, s_orig_drawable_present);
				swizzle(drawable_class, @selector(presentAfterMinimumDuration:), (void *)&hooked_drawable_present_after, s_orig_drawable_present_after);
			}
			SEL make_queue = sel_registerName("newMTL4CommandQueue");
			if ([device respondsToSelector:make_queue])
				if (id queue4 = ((id (*)(id, SEL))objc_msgSend)(device, make_queue))
					swizzle(object_getClass(queue4), sel_registerName("signalDrawable:"), (void *)&hooked_signal_drawable, s_orig_signal_drawable);
		}
	}
}

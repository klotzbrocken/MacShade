// Screen filter mode (opt-in, per game): ReShade for games that cannot be hooked.
//
// The game runs completely untouched (no copy, no injection). A helper process (MacShadeFilter, which loads this library) captures the
// game's window with ScreenCaptureKit, feeds every frame through the same ReShade bridge the OpenGL/Metal path uses, and shows the result in a
// borderless window that sits exactly above the game window and lets mouse input pass through:
//
//   game window --ScreenCaptureKit--> IOSurface --blit--> private IOSurface --macshade_bridge_process (ReShade)--> overlay window layer
//
// Cost: one or two frames of delay, no depth buffer. Gain: works with Metal games, Mac App Store titles, DRM and hardened runtime.
// ReShade's overlay and the effect toggle are opened with global hotkeys (Carbon, no extra permission); while the overlay is open the window
// takes mouse and keyboard, afterwards the focus goes back to the game.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <IOSurface/IOSurface.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#include "dll_log.hpp"
#include "logging_mac.hpp"
#include "filter_options_mac.hpp"
#include "vk_bridge_mac.hpp"
#include <filesystem>
extern std::filesystem::path g_target_executable_path;   // dll_main_mac.cpp: ReShade names screenshots after it
#include <atomic>
#include <cstdlib>
#include <cstdio>
#include <cstring>
#include <string>

void macshade_set_window_override(void *surface_handle, void *window);
void macshade_bridge_set_overlay(bool open);
bool macshade_bridge_overlay_open();
void macshade_bridge_toggle_effects();
void macshade_bridge_request_screenshot();

namespace
{
	struct HotKey { int code = -1; UInt32 modifiers = 0; };

	HotKey parse_hotkey(const char *text)   // "<mac key code>:<mods>", mods: 1 ctrl, 2 shift, 4 option
	{
		HotKey k; int code = -1, mods = 0;
		if (text != nullptr && std::sscanf(text, "%d:%d", &code, &mods) >= 1) { k.code = code; if (mods & 1) k.modifiers |= controlKey; if (mods & 2) k.modifiers |= shiftKey; if (mods & 4) k.modifiers |= optionKey; }
		return k;
	}
}

/// Borderless window that can become key (needed while ReShade's overlay is open).
@interface MSFilterWindow : NSWindow
@end
@implementation MSFilterWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen { return frameRect; }   // the overlay has to sit exactly on the game window, also over the menu bar
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface MSFilterController : NSObject <SCStreamOutput, SCStreamDelegate>
@property pid_t pid;
@property HotKey overlayKey, effectsKey, screenshotKey;
@property double captureScale;
@property BOOL dynamicResolution;   // the capture size follows the load: 100 %, 90 %, 75 % (not with a fixed half resolution)
@property int exitStatus;
- (void)start;
- (void)hotkey:(UInt32)which;
- (void)failFilter:(const char *)reason;
@end

static MSFilterController *s_controller = nil;

static OSStatus hotkey_handler(EventHandlerCallRef, EventRef event, void *)
{
	EventHotKeyID id; GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID, nullptr, sizeof(id), nullptr, &id);
	dispatch_async(dispatch_get_main_queue(), ^{ [s_controller hotkey:id.id]; });
	return noErr;
}

@implementation MSFilterController
{
	NSRunningApplication *_game;
	MSFilterWindow *_window;
	NSView *_view;
	SCStream *_stream;
	dispatch_queue_t _queue;
	id<MTLDevice> _device;
	id<MTLCommandQueue> _commands;
	// ReShade works on _work (never shown); only finished frames are copied into one of the display surfaces the window may still be reading
	IOSurfaceRef _work; id<MTLTexture> _workTex;
	IOSurfaceRef _out[5];
	id<MTLTexture> _outTex[5];
	int _next;
	uint32_t _w, _h;
	CAMetalLayer *_detached;
	CMSampleBufferRef _last;
	NSLock *_lock;
	CGWindowID _windowID;
	CGSize _captureSize;
	BOOL _starting, _interactive;
	NSTimer *_tick, *_redraw;
	NSDate *_lastFrame;
	int _missing, _hideTicks, _restartTicks;
	CGRect _contentRect;   // normalised: the window content inside the captured frame
	NSString *_lastGeometry; int _geometryLogs;
	CGSize _windowPoints;   // the window as the window list reports it (points); with _sourceSize it gives the part of the captured picture that lies above the screen
	CGSize _sourceSize;   // the window's real size in points as ScreenCaptureKit sees it (content size / content scale); can be larger than the window list says
	BOOL _extraLogged;
	CGFloat _pixelScale;   // pixels per point as ScreenCaptureKit reports it for the filter (macOS 14 and later), 0 = not known
	BOOL _hotkeysOn; EventHotKeyRef _hotkeyRefs[3];
	BOOL _bypass, _bypassEnabled, _idleCheckPending; int _idleTicks; NSDate *_noBypassUntil;   // effects off: the game runs unfiltered, the capture is stopped
	// statistics, logged every few seconds
	unsigned _statFrames, _statShown, _statDropped; double _statMs, _statIn, _statShade, _statOut; NSDate *_statSince;
	double _gpuBlitIn, _gpuBlitOut; unsigned _gpuBlitInN, _gpuBlitOutN;   // GPU time of the two Metal copies (guarded by _lock)
	std::atomic<bool> _pending[5];   // display surfaces whose copy has not finished on the GPU yet
	// pipelined mode (MACSHADE_PIPELINE_FILTER): the result is shown two frames late
	std::atomic<bool> _pipelined, _failed;
	IOSurfaceRef _ring[3]; id<MTLTexture> _ringTex[3]; id<MTLCommandBuffer> _ringCb[3];
	int _dynLevel, _dynHigh, _dynLow; double _dynBusy; NSDate *_dynSince; CFAbsoluteTime _dynQuietUntil;   // dynamic resolution controller
	CMSampleBufferRef _hold[3]; int _srcIdx[3], _srcX[3], _srcY[3]; BOOL _directIn;   // direct input: the captured frame itself is read by Vulkan; it is held until the job of its slot is done
	int _outFor[3]; BOOL _directOut;   // direct output: display surface chosen for the job in each ring slot (-1: none), ReShade's copy goes straight into it
	uint64_t _frameNumber; uint32_t _pipeW, _pipeH;
	CFAbsoluteTime _lastCapture; int _flushLeft;   // idle: the captured frame is fed again a few times so the pipeline empties
	CMSampleBufferRef _flushSample;
	CGWindowID _pendingWID;
	CGSize _pendingSize;
	NSDate *_holdShownUntil;
}

- (instancetype)init
{
	if ((self = [super init])) {
		_queue = dispatch_queue_create("macshade.filter", DISPATCH_QUEUE_SERIAL);
		_lock = [NSLock new];
		_device = MTLCreateSystemDefaultDevice();
		_pipelined = macshade::filter_pipeline_enabled(std::getenv("MACSHADE_PIPELINE_FILTER"), std::getenv("MACSHADE_PIPELINE"));
		_failed = false;
		for (auto &pending : _pending) pending = false;
		_bypassEnabled = std::getenv("MACSHADE_FILTER_NO_BYPASS") == nullptr;
		_directOut = std::getenv("MACSHADE_FILTER_METAL_COPY") == nullptr;   // MACSHADE_FILTER_METAL_COPY=1: the old way, a Metal blit from the ring into the display surface
		_directIn = _directOut && std::getenv("MACSHADE_FILTER_METAL_IN") == nullptr;   // MACSHADE_FILTER_METAL_IN=1: copy the captured frame through Metal into the ring
		for (int &o : _outFor) o = -1;
		for (int i = 0; i < 3; ++i) { _hold[i] = nullptr; _srcIdx[i] = -1; }
		_commands = [_device newCommandQueue];
	}
	return self;
}

- (void)start
{
	_game = [NSRunningApplication runningApplicationWithProcessIdentifier:self.pid];
	_window = [[MSFilterWindow alloc] initWithContentRect:NSMakeRect(0, 0, 640, 360) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
	_window.opaque = YES; _window.backgroundColor = NSColor.blackColor; _window.hasShadow = NO;
	_window.ignoresMouseEvents = YES; _window.releasedWhenClosed = NO;
	_window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
	_view = [[NSView alloc] initWithFrame:_window.contentView.bounds];
	_view.wantsLayer = YES; _view.layer.contentsGravity = kCAGravityResize; _view.layer.magnificationFilter = (self.captureScale > 0 && self.captureScale < 0.99) ? kCAFilterLinear : kCAFilterNearest;   // half resolution looks pixelated with nearest-neighbour enlargement
	if (self.dynamicResolution) _view.layer.magnificationFilter = kCAFilterLinear;   // smoothed when the capture is smaller than the window
	_view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
	[_window.contentView addSubview:_view];

	EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
	InstallApplicationEventHandler(&hotkey_handler, 1, &spec, nullptr, nullptr);   // the keys themselves are registered while the game is in front (updateHotkeys)
	if (std::getenv("MACSHADE_FILTER_OPEN_OVERLAY")) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self hotkey:1]; });   // debug aid
	if (_pipelined) _redraw = [NSTimer scheduledTimerWithTimeInterval:1.0 / 20 repeats:YES block:^(NSTimer *) { [self redrawLast]; }];
	_tick = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *) { [self tick]; }];
	[self tick];
}

/// The hotkeys are system-wide, so they are only taken while the game (or this helper, with the menu open) is the frontmost program; otherwise the keys belong to whatever else is in front.
- (void)updateHotkeys
{
	const BOOL gameFront = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == self.pid;
	const BOOL handover = _holdShownUntil != nil && [_holdShownUntil timeIntervalSinceNow] > 0;
	const BOOL want = gameFront || NSApp.active || _interactive || handover;
	if (want == _hotkeysOn) return;
	_hotkeysOn = want;
	const HotKey keys[3] = { self.overlayKey, self.effectsKey, self.screenshotKey };
	for (int i = 0; i < 3; ++i) {
		if (want) {
			if (keys[i].code < 0) continue;
			const OSStatus st = RegisterEventHotKey(keys[i].code, keys[i].modifiers, EventHotKeyID{ 'MSHD', (UInt32)(i + 1) }, GetApplicationEventTarget(), 0, &_hotkeyRefs[i]);
			if (st != noErr) reshade::log::message(reshade::log::level::warning, "Screen filter: hotkey %d (key code %d) could not be registered (status %d); another program may use it.", i + 1, keys[i].code, (int)st);
		} else if (_hotkeyRefs[i]) { UnregisterEventHotKey(_hotkeyRefs[i]); _hotkeyRefs[i] = nullptr; }
	}
}

- (void)hotkey:(UInt32)which
{
	if (_bypass) { _bypass = NO; _noBypassUntil = [NSDate dateWithTimeIntervalSinceNow:3.0]; reshade::log::message(reshade::log::level::info, "Screen filter: bypass ended by a hotkey"); }   // the request is applied with the next frame, so frames have to flow again
	reshade::log::message(reshade::log::level::info, "Screen filter: hotkey %u", (unsigned)which);
	if (which == 1) {
		const bool open = !macshade_bridge_overlay_open();
		macshade_bridge_set_overlay(open);
		[self setInteractive:open];
	} else if (which == 2) macshade_bridge_toggle_effects();
	else if (which == 3) macshade_bridge_request_screenshot();
}

- (void)enterBypass
{
	_bypass = YES; _idleTicks = 0;
	SCStream *old = _stream; _stream = nil; _windowID = 0;
	[old stopCaptureWithCompletionHandler:^(NSError *) {}];
	[_window orderOut:nil];
	reshade::log::message(reshade::log::level::info, "Screen filter: bypass started: ReShade has nothing to draw, the capture is stopped and the game runs unfiltered.");
}

- (void)setInteractive:(BOOL)on
{
	if (_interactive == on) return;
	_interactive = on;
	_holdShownUntil = [NSDate dateWithTimeIntervalSinceNow:1.5];
	reshade::log::message(reshade::log::level::info, "Screen filter: interactive %d", (int)on);
	_window.ignoresMouseEvents = !on;
	[_redraw invalidate]; _redraw = nil;
	if (on) {
		[NSApp activateIgnoringOtherApps:YES];
		[_window makeKeyAndOrderFront:nil];
		// the game may not deliver new frames while it is idle: keep redrawing the last one so ReShade's menu stays responsive
		_redraw = [NSTimer scheduledTimerWithTimeInterval:1.0 / 30 repeats:YES block:^(NSTimer *) { [self redrawLast]; }];
	} else {
		[_window resignKeyWindow];
		[_game activateWithOptions:NSApplicationActivateIgnoringOtherApps];
		if (_pipelined) _redraw = [NSTimer scheduledTimerWithTimeInterval:1.0 / 20 repeats:YES block:^(NSTimer *) { [self redrawLast]; }];
	}
}

/// The game window to filter: the one captured now while it is still on screen, otherwise the largest one (games often have several windows; switching between them restarts the capture).
- (NSDictionary *)gameWindowInfo
{
	NSArray *list = CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
	NSDictionary *best = nil, *current = nil; double bestArea = 0;
	for (NSDictionary *w in list) {
		if ([w[(id)kCGWindowOwnerPID] intValue] != self.pid || [w[(id)kCGWindowLayer] intValue] < 0) continue;   // any level: games with a borderless full-screen window often raise it above normal windows
		CGRect r; if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)w[(id)kCGWindowBounds], &r)) continue;
		if (r.size.width < 200 || r.size.height < 150 || [w[(id)kCGWindowAlpha] doubleValue] < 0.1) continue;
		if (_windowID != 0 && [w[(id)kCGWindowNumber] unsignedIntValue] == _windowID) current = w;
		if (r.size.width * r.size.height > bestArea) { bestArea = r.size.width * r.size.height; best = w; }
	}
	return current ?: best;
}

- (void)logState:(const char *)what
{
	static std::string last; static int repeats = 0;
	if (last == what) { ++repeats; return; }
	reshade::log::message(reshade::log::level::info, "Screen filter: %s (previous state held for %d ticks)", what, repeats); last = what; repeats = 0;
}

- (void)failFilter:(const char *)reason
{
	if (_failed.exchange(true)) return;
	reshade::log::message(reshade::log::level::error, "Screen filter stopped: %s", reason);
	reshade::log::message(reshade::log::level::error, "MACSHADE_PATH=filter-failed");
	if (macshade::allow_diagnostic_output()) std::fprintf(stderr, "MACSHADE_FILTER_FAILED %s\n", reason);
	dispatch_async(dispatch_get_main_queue(), ^{
		// Stop only this helper. The game may have already been running before the filter.
		self.exitStatus = 4;
		[self->_tick invalidate]; [self->_redraw invalidate];
		[self->_window orderOut:nil];
		[self->_stream stopCaptureWithCompletionHandler:^(NSError *) {}];
		[NSApp stop:nil];
		// Wake -run even if the failure arrived while it was waiting for an event.
		[NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:YES];
	});
}

- (void)tick
{
	if (_failed) return;
	if (_game == nil || _game.terminated) { [NSApp terminate:nil]; return; }
	[self updateHotkeys];
	NSDictionary *info = [self gameWindowInfo];
	if (info == nil) {
		[self logState:"game window not found"];
		if (++_hideTicks >= 4 && !_interactive) [_window orderOut:nil];   // gone for a second: hide (a short gap, e.g. a mode change, keeps the picture)
		return;
	}
	CGRect r; CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)info[(id)kCGWindowBounds], &r);
	if (const char *fake = std::getenv("MACSHADE_FILTER_FAKE_TITLEBAR")) { const double d = std::atof(fake); r.origin.y += d; r.size.height -= d; }   // test aid: the window list reports only the lower part, as if a title bar lay above the screen
	const CGFloat top = NSScreen.screens.firstObject.frame.size.height;
	// ScreenCaptureKit can know the window as larger than the window list says (a title bar above the top of the screen): the frame then holds the whole window, shrunk to fit.
	// The overlay has to be as large as that window, with the extra part above and beyond the screen, so that the picture and the real window coincide.
	[_lock lock]; const CGSize source = _sourceSize; [_lock unlock];
	CGFloat extraW = 0, extraH = 0;
	if (source.width > r.size.width + 1.5 && source.width < r.size.width + 400) extraW = source.width - r.size.width;
	if (source.height > r.size.height + 1.5 && source.height < r.size.height + 400) extraH = source.height - r.size.height;
	if ((extraW > 0 || extraH > 0) && !_extraLogged) { _extraLogged = YES; reshade::log::message(reshade::log::level::info, "Screen filter: the window list says %.1fx%.1f pt, ScreenCaptureKit sees the window as %.1fx%.1f pt: the capture is taken at that size, the extra %.1f pt (width) and %.1f pt (height, above the window) are cut off before ReShade, the overlay sits on the visible window.", r.size.width, r.size.height, source.width, source.height, extraW, extraH); }
	[_lock lock]; _windowPoints = r.size; [_lock unlock];
	NSRect frame = NSMakeRect(r.origin.x, top - r.origin.y - r.size.height, r.size.width, r.size.height);   // the overlay covers the visible window; ReShade's menu and counter sit inside it
	const CGSize capturePoints = CGSizeMake(r.size.width + extraW, r.size.height + extraH);   // what ScreenCaptureKit has to capture to show the whole window without shrinking it
	if (fabs(frame.origin.x - _window.frame.origin.x) > 0.5 || fabs(frame.origin.y - _window.frame.origin.y) > 0.5 || fabs(frame.size.width - _window.frame.size.width) > 0.5 || fabs(frame.size.height - _window.frame.size.height) > 0.5) {
		[_window setFrame:frame display:YES];
		NSMutableString *screens = [NSMutableString string];
		for (NSScreen *sc in NSScreen.screens) [screens appendFormat:@"[%.0f,%.0f %.0fx%.0f @%.0fx] ", sc.frame.origin.x, sc.frame.origin.y, sc.frame.size.width, sc.frame.size.height, sc.backingScaleFactor];
		const NSRect got = _window.frame;
		reshade::log::message(reshade::log::level::info, "Screen filter: game window (CG) %.0f,%.0f %.0fx%.0f -> overlay wanted %.0f,%.0f %.0fx%.0f, got %.0f,%.0f %.0fx%.0f; screens %s",
			r.origin.x, r.origin.y, r.size.width, r.size.height, frame.origin.x, frame.origin.y, frame.size.width, frame.size.height, got.origin.x, got.origin.y, got.size.width, got.size.height, screens.UTF8String);
	}

	// nothing for ReShade to draw (effects off, menu closed): stop capturing and show the game itself; a hotkey brings the filter back
	if (_bypassEnabled && !_bypass && !_interactive && _stream != nil && (_noBypassUntil == nil || [_noBypassUntil timeIntervalSinceNow] <= 0)) {
		if (!_idleCheckPending) {
			// Inspect the runtime only on the rendering queue. A concurrent reset can
			// invalidate its swapchain during a resize or synchronous fallback.
			_idleCheckPending = YES;
			SCStream *stream = _stream;
			dispatch_async(_queue, ^{
				const bool idle = !self->_failed && macshade_bridge_is_idle(nullptr);
				dispatch_async(dispatch_get_main_queue(), ^{
					self->_idleCheckPending = NO;
					if (!idle || self->_failed || self->_interactive || self->_stream != stream || macshade_bridge_overlay_open()) self->_idleTicks = 0;
					else if (++self->_idleTicks >= 3) [self enterBypass];
				});
			});
		}
	} else _idleTicks = 0;
	if (_bypass) { [_window orderOut:nil]; [self logState:"bypass: effects are off, the game is shown unfiltered"]; return; }
	const BOOL gameFront = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier == self.pid;
	const BOOL weFront = NSApp.active;
	const BOOL handover = _holdShownUntil != nil && [_holdShownUntil timeIntervalSinceNow] > 0;   // focus moves between the game and this helper: nobody is in front for a moment
	if (gameFront || weFront || handover || _interactive) {
		_hideTicks = 0;
		_window.level = MAX((NSInteger)NSFloatingWindowLevel, (NSInteger)[info[(id)kCGWindowLayer] intValue] + 1);   // above the game's own window level
		[_window orderFrontRegardless];
		[self logState:gameFront ? "overlay shown (game in front)" : "overlay shown (helper in front)"];
	} else if (++_hideTicks >= 3) { [_window orderOut:nil]; [self logState:"overlay hidden (another app in front)"]; }
	if (_interactive && !macshade_bridge_overlay_open() && !handover) [self setInteractive:NO];   // closed from inside ReShade

	// scale of the display the game window is on; a new size or window has to stay the same for two ticks before the capture is restarted
	NSScreen *screen = NSScreen.mainScreen; CGFloat bestOverlap = -1;
	for (NSScreen *sc in NSScreen.screens) { NSRect i = NSIntersectionRect(sc.frame, frame); const CGFloat o = i.size.width * i.size.height; if (o > bestOverlap) { bestOverlap = o; screen = sc; } }
	const CGWindowID wid = [info[(id)kCGWindowNumber] unsignedIntValue];
	const CGFloat factor = (_pixelScale > 0 ? _pixelScale : screen.backingScaleFactor) * (self.captureScale > 0 ? self.captureScale : 1.0);   // the same rule as in startStream
	CGSize size = CGSizeMake(round(capturePoints.width * factor), round(capturePoints.height * factor));
	if (const char *forced = std::getenv("MACSHADE_FILTER_FORCE_SIZE")) { int fw = 0, fh = 0; if (std::sscanf(forced, "%dx%d", &fw, &fh) == 2 && fw > 0 && fh > 0) size = CGSizeMake(fw, fh); }
	const BOOL differs = wid != _windowID || fabs(size.width - _captureSize.width) > 2 || fabs(size.height - _captureSize.height) > 2;
	if (!differs) { _restartTicks = 0; return; }
	if (wid == _pendingWID && fabs(size.width - _pendingSize.width) <= 2 && fabs(size.height - _pendingSize.height) <= 2) ++_restartTicks; else { _pendingWID = wid; _pendingSize = size; _restartTicks = 1; }
	if (!_starting && (_stream == nil || _restartTicks >= 2)) { _restartTicks = 0; [self startStream:wid points:capturePoints backing:screen.backingScaleFactor]; }
}

- (void)startStream:(CGWindowID)wid points:(CGSize)points backing:(CGFloat)backing
{
	_starting = YES;
	SCStream *old = _stream; _stream = nil;
	[old stopCaptureWithCompletionHandler:^(NSError *) {}];
	[SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:YES completionHandler:^(SCShareableContent *content, NSError *error) {
		dispatch_async(dispatch_get_main_queue(), ^{
			SCWindow *target = nil;
			for (SCWindow *w in content.windows) if (w.windowID == wid) { target = w; break; }
			if (target == nil) { if (error) reshade::log::message(reshade::log::level::error, "Screen filter: cannot list windows: %s", error.localizedDescription.UTF8String); self->_starting = NO; return; }
			SCContentFilter *filter = [[SCContentFilter alloc] initWithDesktopIndependentWindow:target];
			// pixels per point: ScreenCaptureKit's own value (macOS 14+) instead of the screen's backing scale, which is wrong for scaled display modes
			CGFloat pps = 0; CGRect filterRect = CGRectZero;
			if (@available(macOS 14.0, *)) { pps = filter.pointPixelScale; filterRect = filter.contentRect; }
			const CGFloat unit = pps > 0 ? pps : backing;
			const CGFloat halve = self.captureScale > 0 ? self.captureScale : 1.0;   // half resolution capture: fewer pixels for ReShade
			CGSize size = CGSizeMake(round(points.width * unit * halve), round(points.height * unit * halve));
			if (const char *forced = std::getenv("MACSHADE_FILTER_FORCE_SIZE")) { int fw = 0, fh = 0; if (std::sscanf(forced, "%dx%d", &fw, &fh) == 2 && fw > 0 && fh > 0) size = CGSizeMake(fw, fh); }   // test aid: provoke scale-to-fit
			self->_pixelScale = pps;
			reshade::log::message(reshade::log::level::info, "Screen filter: capture size: window %.1fx%.1f pt (filter content rect %.1f,%.1f %.1fx%.1f), pointPixelScale %.3f, screen backingScaleFactor %.3f, scale %.2f -> %.0fx%.0f px", points.width, points.height, filterRect.origin.x, filterRect.origin.y, filterRect.size.width, filterRect.size.height, pps, backing, halve, size.width, size.height);
			SCStreamConfiguration *config = [SCStreamConfiguration new];
			config.width = (size_t)size.width; config.height = (size_t)size.height;
			config.pixelFormat = kCVPixelFormatType_32BGRA;
			config.showsCursor = NO; config.queueDepth = (self->_pipelined && self->_directIn) ? 6 : 4;   // direct input holds up to three frames
			// the frame rate limit of the game page limits the captured (and so the filtered) picture; the game itself keeps running at its own rate
			config.minimumFrameInterval = macshade::filter_frame_interval(std::getenv("MACSHADE_FPS_LIMIT"));
			SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:config delegate:self];
			NSError *addError = nil;
			[stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_queue error:&addError];
			[stream startCaptureWithCompletionHandler:^(NSError *startError) {
				dispatch_async(dispatch_get_main_queue(), ^{
					if (startError || addError) {
						reshade::log::message(reshade::log::level::error, "Screen filter: capture failed: %s", (startError ?: addError).localizedDescription.UTF8String);
						if (macshade::allow_diagnostic_output()) fprintf(stderr, "MACSHADE_CAPTURE_FAILED %s\n", (startError ?: addError).localizedDescription.UTF8String);
						[self failFilter:"ScreenCaptureKit could not start capture."];
					} else {
						self->_stream = stream; self->_windowID = wid; self->_captureSize = size; [self releaseSources];
						reshade::log::message(reshade::log::level::info, "Screen filter: capturing window %u of pid %d at %.0fx%.0f.", wid, (int)self.pid, size.width, size.height);
					}
					self->_starting = NO;
				});
			}];
		});
	}];
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error
{
	reshade::log::message(reshade::log::level::warning, "Screen filter: stream stopped: %s", error.localizedDescription.UTF8String);
	dispatch_async(dispatch_get_main_queue(), ^{ self->_stream = nil; self->_windowID = 0; });   // the next tick starts it again
}

- (void)stream:(SCStream *)stream didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer ofType:(SCStreamOutputType)type
{
	if (type != SCStreamOutputTypeScreen || !CMSampleBufferIsValid(sampleBuffer)) return;
	NSArray *attachments = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
	if ([attachments.firstObject[SCStreamFrameInfoStatus] integerValue] != SCFrameStatusComplete) return;
	// Where the window content lies inside the frame. ContentRect is in points of the surface, ScaleFactor is pixels per point, ContentScale is how much
	// ScreenCaptureKit shrank the window to fit the surface (below 1 when the window is larger than the surface: e.g. a title bar above the screen edge).
	NSDictionary *a = attachments.firstObject; CGRect bounding = CGRectZero, content = CGRectZero;
	if (@available(macOS 14.0, *)) CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)a[SCStreamFrameInfoBoundingRect], &bounding);   // the key does not exist before macOS 14
	CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)a[SCStreamFrameInfoContentRect], &content);
	IOSurfaceRef surface = CVPixelBufferGetIOSurface(CMSampleBufferGetImageBuffer(sampleBuffer));
	const double surfW = surface ? (double)IOSurfaceGetWidth(surface) : 0, surfH = surface ? (double)IOSurfaceGetHeight(surface) : 0;
	const double scaleFactor = [a[SCStreamFrameInfoScaleFactor] doubleValue], contentScale = [a[SCStreamFrameInfoContentScale] doubleValue];
	const double ppp = scaleFactor >= 1.0 ? scaleFactor : (bounding.size.width > 0 && surfW > 0 ? surfW / bounding.size.width : 1.0);   // pixels per point
	CGRect fraction = CGRectMake(0, 0, 1, 1);
	if (surfW > 0 && surfH > 0 && content.size.width > 0 && content.size.height > 0) {
		fraction = CGRectMake(content.origin.x * ppp / surfW, content.origin.y * ppp / surfH, content.size.width * ppp / surfW, content.size.height * ppp / surfH);
		if (fraction.origin.x < 0 || fraction.origin.y < 0 || CGRectGetMaxX(fraction) > 1.01 || CGRectGetMaxY(fraction) > 1.01) fraction = CGRectMake(0, 0, 1, 1);   // implausible: do not crop
	}
	CGSize source = CGSizeZero;
	if (content.size.width > 0 && contentScale > 0.2 && contentScale <= 1.01) source = CGSizeMake(content.size.width / contentScale, content.size.height / contentScale);
	// the captured window can be larger than the part the window list reports (a title bar above the screen edge): ReShade only gets the visible part, so its menu and counter are not cut off
	[_lock lock]; const CGSize window = _windowPoints; [_lock unlock];
	const double cs = (contentScale > 0.2 && contentScale <= 1.01) ? contentScale : 1.0;
	if (source.width > 0 && window.width > 0 && surfW > 0 && surfH > 0) {
		const double extraW = (source.width > window.width + 1.5 && source.width < window.width + 400) ? source.width - window.width : 0;
		const double extraH = (source.height > window.height + 1.5 && source.height < window.height + 400) ? source.height - window.height : 0;
		fraction.origin.y += extraH * cs * ppp / surfH; fraction.size.height -= extraH * cs * ppp / surfH;   // the extra height is above the window
		fraction.size.width -= extraW * cs * ppp / surfW;                                                       // extra width: at the right (unverified)
		if (fraction.size.width < 0.2 || fraction.size.height < 0.2) fraction = CGRectMake(0, 0, 1, 1);
	}
	[_lock lock]; _contentRect = fraction; _sourceSize = source; [_lock unlock];
	{   // log every change of the geometry (not of the position, a window sliding in would use up the log): what ScreenCaptureKit reports
		id screenRect = nil;
		if (@available(macOS 13.1, *)) screenRect = a[SCStreamFrameInfoScreenRect];
		NSString *geometry = [NSString stringWithFormat:@"surface %.0fx%.0f, boundingRect %.1f,%.1f %.1fx%.1f, contentRect %.1f,%.1f %.1fx%.1f, contentScale %.4f, scaleFactor %.2f -> window as seen by ScreenCaptureKit %.1fx%.1f pt, crop %.3f,%.3f %.3fx%.3f",
			surfW, surfH, bounding.origin.x, bounding.origin.y, bounding.size.width, bounding.size.height, content.origin.x, content.origin.y, content.size.width, content.size.height, contentScale, scaleFactor,
			source.width, source.height, fraction.origin.x, fraction.origin.y, fraction.size.width, fraction.size.height];
		if (![geometry isEqualToString:_lastGeometry] && _geometryLogs++ < 20) { _lastGeometry = geometry; reshade::log::message(reshade::log::level::info, "Screen filter: frame geometry: %s; screenRect %s", geometry.UTF8String, [[screenRect description] stringByReplacingOccurrencesOfString:@"\n" withString:@" "].UTF8String); }
	}
	[_lock lock];
	if (_last) CFRelease(_last);
	_last = (CMSampleBufferRef)CFRetain(sampleBuffer);
	_lastCapture = CFAbsoluteTimeGetCurrent(); _flushLeft = 3;
	[_lock unlock];
	[self render:sampleBuffer];
}

- (void)redrawLast
{
	if (_bypass) return;
	if (_pipelined && !_interactive) {   // pipelined and the capture is quiet: feed the last frame again so the frames still inside the pipeline come out
		[_lock lock]; const BOOL quiet = CFAbsoluteTimeGetCurrent() - _lastCapture > 0.06 && _flushLeft > 0; if (quiet) --_flushLeft; [_lock unlock];
		if (!quiet) return;
	}
	[_lock lock]; CMSampleBufferRef sb = _last ? (CMSampleBufferRef)CFRetain(_last) : nullptr; [_lock unlock];
	if (sb == nullptr) return;
	dispatch_async(_queue, ^{ [self render:sb]; CFRelease(sb); });
}

/// Runs on `_queue`: copies the captured frame into a private surface, lets ReShade work on it and hands it to the overlay window.
/// (Re)creates the surfaces and the bridge for a new picture size. Everything in flight has to be finished first.
/// Dynamic resolution: once a second the share of time this thread spent on frames is looked at. Busy for three seconds (the GPU cannot keep up): one step down.
/// At a lower step the load the higher one would cause is estimated (cost grows with the pixel count); only when that is comfortably low for ten seconds: one step up.
- (void)dynamicFrame:(double)ms
{
	if (!self.dynamicResolution) return;
	static const double levels[3] = { 1.0, 0.9, 0.75 };
	static const double downThreshold = std::getenv("MACSHADE_DYN_DOWN") ? std::atof(std::getenv("MACSHADE_DYN_DOWN")) : 0.55, upThreshold = downThreshold * 0.8;
	_dynBusy += ms;
	if (_dynSince == nil) { _dynSince = [NSDate date]; _dynBusy = 0; return; }
	const double elapsed = -[_dynSince timeIntervalSinceNow];
	if (elapsed < 1.0) return;
	const double busy = _dynBusy / 1000.0 / elapsed; _dynBusy = 0; _dynSince = [NSDate date];
	if (_interactive || CFAbsoluteTimeGetCurrent() < _dynQuietUntil) { _dynHigh = _dynLow = 0; return; }   // menu open, or right after a change (the restart disturbs the numbers)
	int target = _dynLevel;
	if (_dynLevel < 2 && busy > downThreshold) { if (++_dynHigh >= 3) target = _dynLevel + 1; } else _dynHigh = 0;
	if (_dynLevel > 0) { const double r = levels[_dynLevel - 1] / levels[_dynLevel]; if (busy * r * r < upThreshold) { if (++_dynLow >= 10) target = _dynLevel - 1; } else _dynLow = 0; } else _dynLow = 0;
	if (target == _dynLevel) return;
	reshade::log::message(reshade::log::level::info, "Screen filter: dynamic resolution %.0f%% -> %.0f%% (busy %.2f).", levels[_dynLevel] * 100, levels[target] * 100, busy);
	_dynLevel = target; _dynHigh = _dynLow = 0; _dynQuietUntil = CFAbsoluteTimeGetCurrent() + 6;
	self.captureScale = levels[target];   // the next tick sees the new size and restarts the capture
}

/// Everything in flight finished; display surfaces promised to jobs and held capture frames are given back.
- (BOOL)drainPipeline
{
	if (!macshade_bridge_pipeline_drain()) { [self failFilter:"Could not drain pending GPU work."]; return NO; }
	for (int i = 0; i < 3; ++i) if (_ringCb[i]) { [_ringCb[i] waitUntilCompleted]; _ringCb[i] = nil; }
	for (int i = 0; i < 3; ++i) { if (_outFor[i] >= 0) _pending[_outFor[i]] = false; _outFor[i] = -1; if (_hold[i]) { CFRelease(_hold[i]); _hold[i] = nullptr; } _srcIdx[i] = -1; }
	_frameNumber = 0;   // never submit a stale slot after a stream restart at the same size
	return YES;
}

- (void)releaseSources   // a new capture stream brings new surfaces
{
	dispatch_async(_queue, ^{
		if (!self->_failed && self->_pipelined && self->_directIn && [self drainPipeline])
			macshade_bridge_pipeline_clear_sources();
	});
}

- (BOOL)setupPipelineWidth:(uint32_t)w height:(uint32_t)h
{
	if (![self drainPipeline]) return NO;
	if (_directIn) macshade_bridge_pipeline_clear_sources();
	for (int spin = 0; ; ++spin) {
		BOOL busy = NO;
		for (auto &pending : _pending) busy |= pending.load();
		if (!busy) break;
		if (spin >= 200) { [self failFilter:"Display surfaces did not become available."]; return NO; }
		usleep(5000);
	}
	NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @((w * 4 + 63) & ~63), (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') };
	MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
	d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget; d.storageMode = MTLStorageModeShared;
	for (int i = 0; i < 3; ++i) {
		if (_ring[i]) { CFRelease(_ring[i]); _ring[i] = nullptr; }
		_ring[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		_ringTex[i] = _ring[i] ? [_device newTextureWithDescriptor:d iosurface:_ring[i] plane:0] : nil;
		if (_ringTex[i] == nil) return NO;
	}
	for (int i = 0; i < 5; ++i) {
		if (_out[i]) { CFRelease(_out[i]); _out[i] = nullptr; }
		_out[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		_outTex[i] = _out[i] ? [_device newTextureWithDescriptor:d iosurface:_out[i] plane:0] : nil;
		if (_outTex[i] == nil) return NO;
	}
	_detached = [CAMetalLayer layer]; _detached.device = _device; _detached.pixelFormat = MTLPixelFormatBGRA8Unorm;
	_detached.drawableSize = CGSizeMake(w, h); _detached.frame = CGRectMake(0, 0, w, h);
	NSWindow *window = _window; CAMetalLayer *layer = _detached;
	dispatch_sync(dispatch_get_main_queue(), ^{ macshade_set_window_override((__bridge void *)layer, (__bridge void *)window); });
	void *surfaces[3] = { _ring[0], _ring[1], _ring[2] };
	if (!macshade_bridge_pipeline_init(w, h, (__bridge void *)_detached, surfaces, nullptr)) return NO;
	if (_directOut) {
		void *outs[5];
		for (int i = 0; i < 5; ++i) outs[i] = _out[i];
		if (!macshade_bridge_pipeline_set_outputs(outs, 5)) {
			if (macshade_bridge_pipeline_failed()) { [self failFilter:"Waiting for the display surfaces failed."]; return NO; }
			_directOut = NO;
			reshade::log::message(reshade::log::level::warning, "Screen filter: direct output failed, copying through Metal.");
		}
	}
	_pipeW = w; _pipeH = h; _frameNumber = 0; _w = w; _h = h;
	reshade::log::message(reshade::log::level::info, "Screen filter: pipelined processing of %ux%u frames (result shown two frames late).", w, h);
	reshade::log::message(reshade::log::level::info, "MACSHADE_PATH=filter-pipeline");
	return YES;
}

/// Pipelined: copies this frame into a ring slot (not awaited), hands the previous one to ReShade (not awaited) and shows the one before that.
- (void)renderPipelined:(IOSurfaceRef)source sample:(CMSampleBufferRef)sample crop:(CGRect)crop frame:(CGSize)frame
{
	const uint32_t cx = (uint32_t)crop.origin.x, cy = (uint32_t)crop.origin.y, w = (uint32_t)crop.size.width, h = (uint32_t)crop.size.height;
	NSDate *t0 = [NSDate date];
	++_statFrames;
	const uint64_t n = _frameNumber++;
	const int cur = (int)(n % 3);
	if (_hold[cur]) { CFRelease(_hold[cur]); _hold[cur] = nullptr; }
	_srcIdx[cur] = -1; _ringCb[cur] = nil;
	if (_directIn) {   // Vulkan reads the captured frame itself: no Metal copy into the ring
		const int idx = macshade_bridge_pipeline_import_source(source, IOSurfaceGetID(source), (uint32_t)frame.width, (uint32_t)frame.height);
		if (idx >= 0) { _hold[cur] = (CMSampleBufferRef)CFRetain(sample); _srcIdx[cur] = idx; _srcX[cur] = (int)cx; _srcY[cur] = (int)cy; }
		else if (macshade_bridge_pipeline_failed()) {
			_hold[cur] = (CMSampleBufferRef)CFRetain(sample);
			[self failFilter:"Waiting for a capture surface failed."];
			return;
		}
	}
	if (_srcIdx[cur] < 0) {
		MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:(NSUInteger)frame.width height:(NSUInteger)frame.height mipmapped:NO];
		sd.usage = MTLTextureUsageShaderRead; sd.storageMode = MTLStorageModeShared;
		id<MTLTexture> src = [_device newTextureWithDescriptor:sd iosurface:source plane:0];
		if (src == nil) { [self failFilter:"Cannot read a capture surface."]; return; }
		id<MTLCommandBuffer> cb = [_commands commandBuffer];
		id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
		if (!blit) { [self failFilter:"Cannot create the capture copy."]; return; }
		[blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(cx, cy, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:_ringTex[cur] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
		[blit endEncoding];
		[cb addCompletedHandler:^(id<MTLCommandBuffer> done) { [self->_lock lock]; self->_gpuBlitIn += (done.GPUEndTime - done.GPUStartTime) * 1000.0; ++self->_gpuBlitInN; [self->_lock unlock]; }];
		[cb commit];
		_ringCb[cur] = cb;
	}
	if (n >= 1) {
		const int prev = (int)((n - 1) % 3);
		NSDate *t1 = [NSDate date];
		[_ringCb[prev] waitUntilCompleted];   // a whole frame ago: normally done
		if (_ringCb[prev] && _ringCb[prev].status != MTLCommandBufferStatusCompleted) { [self failFilter:"Capture copy failed."]; return; }
		NSDate *t2 = [NSDate date];
		int outSlot = -1;
		if (_directOut) {   // a display surface that is neither promised to a job nor still held by the window server
			for (int k = 0; k < 5 && outSlot < 0; ++k) { const int c = (_next + k) % 5; if (!_pending[c].load() && !IOSurfaceIsInUse(_out[c])) outSlot = c; }
			if (outSlot >= 0) { _next = (outSlot + 1) % 5; _pending[outSlot] = true; }
			_outFor[prev] = outSlot;
		}
		if (!macshade_bridge_pipeline_submit_to(prev, false, outSlot, _srcIdx[prev], _srcX[prev], _srcY[prev])) {
			[self failFilter:"Submitting the frame to the GPU failed."];
			return;
		}
		_statIn += [t2 timeIntervalSinceDate:t1] * 1000.0; _statShade += -[t2 timeIntervalSinceNow] * 1000.0;
	}
	if (n >= 2) {
		const int old = (int)((n - 2) % 3);
		NSDate *t3 = [NSDate date];
		if (!macshade_bridge_pipeline_wait(old)) { [self failFilter:"Waiting for the filtered frame failed."]; return; }
		if (_hold[old]) { CFRelease(_hold[old]); _hold[old] = nullptr; }   // its captured frame has been read
		_statOut += -[t3 timeIntervalSinceNow] * 1000.0;
		if (_directOut) {   // ReShade's copy already went into the display surface: show it
			const int slot = _outFor[old]; _outFor[old] = -1;
			if (slot >= 0) {
				IOSurfaceRef shown = _out[slot]; NSView *view = _view; std::atomic<bool> *flag = &_pending[slot];
				dispatch_async(dispatch_get_main_queue(), ^{ [CATransaction begin]; [CATransaction setDisableActions:YES]; view.layer.contents = (__bridge id)shown; [CATransaction commit]; flag->store(false); });
				++_statShown;
			} else ++_statDropped;
		} else {
		int slot = -1;
		for (int k = 0; k < 5 && slot < 0; ++k) { const int c = (_next + k) % 5; if (!_pending[c].load() && !IOSurfaceIsInUse(_out[c])) slot = c; }
		if (slot >= 0) {
			_next = (slot + 1) % 5; _pending[slot] = true;
			id<MTLCommandBuffer> cb2 = [_commands commandBuffer];
			id<MTLBlitCommandEncoder> blit2 = [cb2 blitCommandEncoder];
			if (!blit2) { [self failFilter:"Cannot create the display copy."]; return; }
			[blit2 copyFromTexture:_ringTex[old] sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:_outTex[slot] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
			[blit2 endEncoding];
			id shown = (__bridge id)_out[slot]; NSView *view = _view; std::atomic<bool> *flag = &_pending[slot];
			[cb2 addCompletedHandler:^(id<MTLCommandBuffer> done) {
				if (done.status != MTLCommandBufferStatusCompleted) { [self failFilter:"Display copy failed."]; return; }
				[self->_lock lock]; self->_gpuBlitOut += (done.GPUEndTime - done.GPUStartTime) * 1000.0; ++self->_gpuBlitOutN; [self->_lock unlock];
				dispatch_async(dispatch_get_main_queue(), ^{ [CATransaction begin]; [CATransaction setDisableActions:YES]; view.layer.contents = shown; [CATransaction commit]; flag->store(false); });
			}];
			[cb2 commit];
			++_statShown;
		} else ++_statDropped;
		}
	}
	_statMs += -[t0 timeIntervalSinceNow] * 1000.0;
	[self dynamicFrame:-[t0 timeIntervalSinceNow] * 1000.0];
	if (_statSince == nil) _statSince = [NSDate date];
	if (-[_statSince timeIntervalSinceNow] >= 10.0 && _statFrames > 0) {
		reshade::log::message(reshade::log::level::info, "Screen filter: last %.0f s: %u frames in, %u shown, %u dropped, %.1f ms per frame (pipelined: wait for copy %.1f + submit %.1f + wait for ReShade %.1f).", -[_statSince timeIntervalSinceNow], _statFrames, _statShown, _statDropped, _statMs / _statFrames, _statIn / _statFrames, _statShade / _statFrames, _statOut / _statFrames);
		[_lock lock]; const double bi = _gpuBlitInN ? _gpuBlitIn / _gpuBlitInN : 0, bo = _gpuBlitOutN ? _gpuBlitOut / _gpuBlitOutN : 0; _gpuBlitIn = _gpuBlitOut = 0; _gpuBlitInN = _gpuBlitOutN = 0; [_lock unlock];
		reshade::log::message(reshade::log::level::info, "Screen filter: GPU time of the Metal copies: in %.3f ms, out %.3f ms per frame.", bi, bo);
		_statFrames = _statShown = _statDropped = 0; _statMs = _statIn = _statShade = _statOut = 0; _statSince = [NSDate date];
	}
}

- (void)render:(CMSampleBufferRef)sampleBuffer
{
	if (_failed) return;
	CVPixelBufferRef pixels = CMSampleBufferGetImageBuffer(sampleBuffer);
	IOSurfaceRef source = pixels ? CVPixelBufferGetIOSurface(pixels) : nullptr;
	if (source == nullptr) return;
	const uint32_t fw = (uint32_t)IOSurfaceGetWidth(source), fh = (uint32_t)IOSurfaceGetHeight(source);
	if (fw < 16 || fh < 16) return;
	// the part of the frame that is the window content (the whole frame unless ScreenCaptureKit reports margins)
	uint32_t cx = 0, cy = 0, w = fw, h = fh;
	[_lock lock]; const CGRect cr = _contentRect; [_lock unlock];
	if (cr.size.width > 0.2 && cr.size.height > 0.2 && (cr.size.width < 0.99 || cr.size.height < 0.99 || cr.origin.x > 0.01 || cr.origin.y > 0.01)) {
		cx = (uint32_t)MAX(0.0, round(cr.origin.x * fw)); cy = (uint32_t)MAX(0.0, round(cr.origin.y * fh));
		w = (uint32_t)round(cr.size.width * fw); h = (uint32_t)round(cr.size.height * fh);
		if (cx + w > fw) w = fw - cx;
		if (cy + h > fh) h = fh - cy;
	}
	if (w < 16 || h < 16) return;
	if (_pipelined) {
		if ((w == _pipeW && h == _pipeH) || [self setupPipelineWidth:w height:h]) {
			[self renderPipelined:source sample:sampleBuffer crop:CGRectMake(cx, cy, w, h) frame:CGSizeMake(fw, fh)];
			return;
		}
		if (_failed) return;   // a failed drain cannot safely recycle the ring
		// Setup drained all previous jobs. Clear the bridge's sticky error and retry
		// this very frame synchronously, even when the game produces no further frames.
		reshade::log::message(reshade::log::level::warning, "Screen filter: pipelined mode failed, using the synchronous path.");
		macshade_bridge_reset();
		_pipelined = false;
		_w = _h = _pipeW = _pipeH = 0;
		for (int i = 0; i < 3; ++i) {
			_ringTex[i] = nil;
			if (_ring[i]) { CFRelease(_ring[i]); _ring[i] = nullptr; }
		}
		dispatch_async(dispatch_get_main_queue(), ^{
			if (!self->_interactive) { [self->_redraw invalidate]; self->_redraw = nil; }
		});
	}
	NSDate *started = [NSDate date];
	if (w != _w || h != _h) {
		NSDictionary *props = @{ (id)kIOSurfaceWidth: @(w), (id)kIOSurfaceHeight: @(h), (id)kIOSurfaceBytesPerElement: @4, (id)kIOSurfaceBytesPerRow: @((w * 4 + 63) & ~63), (id)kIOSurfacePixelFormat: @((uint32_t)'BGRA') };
		MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
		d.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget; d.storageMode = MTLStorageModeShared;
		if (_work) { CFRelease(_work); _work = nullptr; }
		_work = IOSurfaceCreate((__bridge CFDictionaryRef)props);
		_workTex = _work ? [_device newTextureWithDescriptor:d iosurface:_work plane:0] : nil;
		if (!_workTex) { [self failFilter:"Cannot create the work surface."]; return; }
		for (int i = 0; i < 5; ++i) {
			if (_out[i]) { CFRelease(_out[i]); _out[i] = nullptr; }
			_out[i] = IOSurfaceCreate((__bridge CFDictionaryRef)props);
			_outTex[i] = _out[i] ? [_device newTextureWithDescriptor:d iosurface:_out[i] plane:0] : nil;
			if (!_outTex[i]) { [self failFilter:"Cannot create the display surfaces."]; return; }
		}
		_detached = [CAMetalLayer layer]; _detached.device = _device; _detached.pixelFormat = MTLPixelFormatBGRA8Unorm;
		_detached.drawableSize = CGSizeMake(w, h); _detached.frame = CGRectMake(0, 0, w, h);
		NSWindow *window = _window; CAMetalLayer *layer = _detached;
		dispatch_sync(dispatch_get_main_queue(), ^{ macshade_set_window_override((__bridge void *)layer, (__bridge void *)window); });
		_w = w; _h = h;
		reshade::log::message(reshade::log::level::info, "Screen filter: processing %ux%u frames (captured frame %ux%u, content at %u,%u, normalised content rect %.3f,%.3f %.3fx%.3f).", w, h, fw, fh, cx, cy, cr.origin.x, cr.origin.y, cr.size.width, cr.size.height);
	}
	MTLTextureDescriptor *sd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:fw height:fh mipmapped:NO];
	sd.usage = MTLTextureUsageShaderRead; sd.storageMode = MTLStorageModeShared;
	id<MTLTexture> src = [_device newTextureWithDescriptor:sd iosurface:source plane:0];
	if (src == nil) { [self failFilter:"Cannot read a capture surface."]; return; }
	NSDate *tIn = [NSDate date];
	id<MTLCommandBuffer> cb = [_commands commandBuffer];
	id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
	if (!blit) { [self failFilter:"Cannot create the capture copy."]; return; }
	[blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(cx, cy, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:_workTex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
	[blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
	if (cb.status != MTLCommandBufferStatusCompleted) { [self failFilter:"Capture copy failed."]; return; }
	NSDate *tShade = [NSDate date];
	if (!macshade_bridge_process(w, h, (__bridge void *)_detached, _work, "filter-sync")) {
		[self failFilter:"Synchronous ReShade processing failed."];
		return;
	}
	NSDate *tOut = [NSDate date];
	// a display surface the window server is not using (an unfinished frame must never be visible)
	++_statFrames;
	int slot = -1;
	for (int k = 0; k < 5 && slot < 0; ++k) { const int c = (_next + k) % 5; if (!_pending[c].load() && !IOSurfaceIsInUse(_out[c])) slot = c; }
	if (slot >= 0) {
		_next = (slot + 1) % 5;
		_pending[slot] = true;
		id<MTLCommandBuffer> cb2 = [_commands commandBuffer];
		id<MTLBlitCommandEncoder> blit2 = [cb2 blitCommandEncoder];
		if (!blit2) { [self failFilter:"Cannot create the display copy."]; return; }
		[blit2 copyFromTexture:_workTex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(w, h, 1) toTexture:_outTex[slot] destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0, 0, 0)];
		[blit2 endEncoding];
		// the copy runs on the GPU while the next frame is already being processed; the window gets the surface when the copy is done
		id shown = (__bridge id)_out[slot]; NSView *view = _view; std::atomic<bool> *flag = &_pending[slot];
		[cb2 addCompletedHandler:^(id<MTLCommandBuffer> done) {
			if (done.status != MTLCommandBufferStatusCompleted) { [self failFilter:"Display copy failed."]; return; }
			dispatch_async(dispatch_get_main_queue(), ^{ [CATransaction begin]; [CATransaction setDisableActions:YES]; view.layer.contents = shown; [CATransaction commit]; flag->store(false); });
		}];
		[cb2 commit];
		++_statShown;
	} else ++_statDropped;   // all busy: this frame is dropped
	_statIn += [tShade timeIntervalSinceDate:tIn] * 1000.0; _statShade += [tOut timeIntervalSinceDate:tShade] * 1000.0; _statOut += -[tOut timeIntervalSinceNow] * 1000.0;
	_statMs += -[started timeIntervalSinceNow] * 1000.0;
	[self dynamicFrame:-[started timeIntervalSinceNow] * 1000.0];
	if (_statSince == nil) _statSince = [NSDate date];
	if (-[_statSince timeIntervalSinceNow] >= 10.0 && _statFrames > 0) {
		reshade::log::message(reshade::log::level::info, "Screen filter: last %.0f s: %u frames in, %u shown, %u dropped, %.1f ms per frame (copy in %.1f + ReShade %.1f + copy out %.1f).", -[_statSince timeIntervalSinceNow], _statFrames, _statShown, _statDropped, _statMs / _statFrames, _statIn / _statFrames, _statShade / _statFrames, _statOut / _statFrames);
		_statFrames = _statShown = _statDropped = 0; _statMs = _statIn = _statShade = _statOut = 0; _statSince = [NSDate date];
	}
}
@end

/// Entry point called by the MacShadeFilter helper: `--pid <game> [--overlay <key>:<mods>] [--effects <key>:<mods>]`.
extern "C" __attribute__((visibility("default"))) int macshade_filter_main(int argc, char **argv)
{
	@autoreleasepool {
		int pid = 0; double scale = 1.0; bool dynamic = false; const char *overlay = nullptr, *effects = nullptr, *screenshot = nullptr;
		for (int i = 1; i < argc; ++i) {
			if (!std::strcmp(argv[i], "--dynamic")) { dynamic = true; continue; }
			if (i + 1 >= argc) break;
			if (!std::strcmp(argv[i], "--pid")) pid = std::atoi(argv[i + 1]);
			else if (!std::strcmp(argv[i], "--overlay")) overlay = argv[i + 1];
			else if (!std::strcmp(argv[i], "--effects")) effects = argv[i + 1];
			else if (!std::strcmp(argv[i], "--scale")) scale = std::atof(argv[i + 1]);
			else if (!std::strcmp(argv[i], "--screenshot")) screenshot = argv[i + 1];
		}
		if (pid <= 0) { if (macshade::allow_diagnostic_output()) std::fprintf(stderr, "usage: MacShadeFilter --pid <game pid>\n"); return 2; }
		if (!CGPreflightScreenCaptureAccess()) {
			CGRequestScreenCaptureAccess();
			if (macshade::allow_diagnostic_output()) std::fprintf(stderr, "MACSHADE_NEEDS_SCREEN_RECORDING\n");
			return 3;
		}
		[NSApplication sharedApplication];
		[NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
		if (NSRunningApplication *game = [NSRunningApplication runningApplicationWithProcessIdentifier:pid]; game.executableURL) g_target_executable_path = game.executableURL.path.UTF8String;   // screenshots get the game's name, not the helper's
		s_controller = [MSFilterController new];
		s_controller.captureScale = scale; s_controller.dynamicResolution = dynamic && scale >= 0.99; s_controller.pid = pid; s_controller.overlayKey = parse_hotkey(overlay); s_controller.effectsKey = parse_hotkey(effects); s_controller.screenshotKey = parse_hotkey(screenshot);
		[s_controller start];
		[NSApp run];
		return s_controller.exitStatus;
	}
}

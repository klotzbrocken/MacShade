// Standalone test. The bridge's Vulkan entry points are replaced with a tiny fake
// driver. No game, screen recording permission, graphics device or window needed.
#include "../platform/vk_bridge_mac.cpp"
#include "../platform/filter_options_mac.hpp"
#include <cstdio>

namespace
{
	VkResult submit_result, wait_result, reset_result;
	int waits, resets;

	void require(bool ok, const char *description)
	{
		if (!ok) { std::fprintf(stderr, "FAILED: %s\n", description); std::exit(1); }
	}

	VkResult VKAPI_CALL submit(VkQueue, uint32_t, const VkSubmitInfo *info, VkFence fence)
	{
		require(info->pCommandBuffers == (fence ? &s_bridge.cb_out[0] : &s_bridge.cb_in[0]), "only output carries a fence");
		return submit_result;
	}

	VkResult VKAPI_CALL wait_fence(VkDevice, uint32_t, const VkFence *, VkBool32, uint64_t timeout)
	{
		++waits;
		require(timeout > 0 && timeout < UINT64_MAX, "wait is bounded");
		return wait_result;
	}

	VkResult VKAPI_CALL reset(VkDevice, uint32_t, const VkFence *)
	{
		++resets;
		return reset_result;
	}

	void setup()
	{
		waits = resets = 0;
		submit_result = wait_result = reset_result = VK_SUCCESS;
		s_bridge = Bridge{};
		s_bridge.initialized = s_bridge.pipelined = true;
		s_bridge.fence[0] = (VkFence)1;
	}
}

void reshade::log::message(level, const char *, ...) {}
void *macshade_vk_gdpa(void *, const char *name)
{
	if (std::strcmp(name, "vkWaitForFences") == 0) return reinterpret_cast<void *>(&wait_fence);
	if (std::strcmp(name, "vkResetFences") == 0) return reinterpret_cast<void *>(&reset);
	std::abort();
}

int main()
{
	using namespace macshade;
	require(!filter_pipeline_enabled(nullptr, nullptr), "no pipeline flags");
	require(filter_pipeline_enabled(nullptr, "1"), "old launcher compatibility");
	require(!filter_pipeline_enabled("0", "1"), "filter off overrides OpenGL on");
	require(filter_pipeline_enabled("1", nullptr), "filter on independent of OpenGL");
	require(CMTimeCompare(filter_frame_interval(nullptr), kCMTimeZero) == 0, "unlimited");
	require(CMTimeCompare(filter_frame_interval("0"), kCMTimeZero) == 0, "zero limit");
	for (const int rate : {30, 60, 120, 144}) {
		const auto interval = filter_frame_interval(std::to_string(rate).c_str());
		require(CMTimeCompare(interval, CMTimeMake(1, rate)) == 0, "exact integer frame interval");
	}

	setup();
	require(submit_copy(submit, 0, false) && !s_bridge.pending[0], "input alone does not arm a fence");
	require(submit_copy(submit, 0, true) && s_bridge.pending[0], "successful output arms fence");
	require(macshade_bridge_pipeline_drain() && !s_bridge.pending[0] && waits == 1 && resets == 1, "successful completion retires slot");

	for (bool output : {false, true}) {
		setup();
		if (output) require(submit_copy(submit, 0, false), "accepted input before output failure");
		submit_result = VK_ERROR_OUT_OF_DEVICE_MEMORY;
		require(!submit_copy(submit, 0, output) && !s_bridge.pending[0], "rejected submission leaves fence unarmed");
		require(!macshade_bridge_pipeline_drain() && waits == 0 && resets == 0, "no wait for rejected work");
	}
	for (VkResult failure : {VK_TIMEOUT, VK_ERROR_DEVICE_LOST}) {
		setup();
		require(submit_copy(submit, 0, true), "output submitted");
		wait_result = failure;
		require(!macshade_bridge_pipeline_wait(0) && resets == 0 && s_bridge.pending[0], "failed wait never recycles the slot");
	}
	setup();
	require(submit_copy(submit, 0, true), "output submitted");
	reset_result = VK_ERROR_DEVICE_LOST;
	require(!macshade_bridge_pipeline_wait(0) && s_bridge.failed && s_bridge.pending[0], "failed reset stops the ring");
	std::puts("Bridge and filter checks passed.");
}

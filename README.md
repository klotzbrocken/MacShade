<p align="center"><img src="App/Resources/AppIcon-1024.png" width="128" alt="MacShade icon"></p>

# MacShade

**The real [ReShade](https://reshade.me) 6.8 for macOS.** Same overlay, hotkeys, presets, screenshots, effects (`.fx`) and languages as on Windows —
packaged as a library that is injected into games, plus a SwiftUI launcher app that makes it easy to use.

> **Credit where it is due.** All the hard work — the shader compiler, the effect runtime, the overlay, the whole of ReShade — is by
> **Patrick Mours ([crosire](https://github.com/crosire))** and the ReShade contributors. MacShade only adds a thin macOS platform layer
> underneath the unmodified ReShade core and a launcher on top. It is an independent project, **not affiliated with or endorsed by ReShade**.
> If you like it, please support the original: <https://reshade.me> · <https://github.com/crosire/reshade>

![status](https://img.shields.io/badge/platform-macOS%2013%2B%20(Apple%20Silicon)-lightgrey) ![license](https://img.shields.io/badge/license-BSD--3--Clause-blue)

## What it does

- Runs ReShade in **native macOS games** (Apple Silicon): Vulkan (MoltenVK), OpenGL and Metal.
- **Launcher app**: add games by drag & drop or "Find games", pick a look (preset) per game, set start parameters, hotkeys, frame-rate limit — then press *Start with ReShade*.
- **Game Hub**: 25 recommended source ports (Quake, UT, Doom, OpenMW, ...) with one-click download of the port for those that publish macOS releases on GitHub (you confirm file name, size and source first), or a link to the project page. Only ports, never game data.
- **Your game stays untouched.** The launcher makes an ad-hoc signed copy of the game (macOS' hardened runtime would block injection into the original) and starts that.
- **Presets per game**, each with an explanation of the active filters: *Mix* (fast), *Plus* (real bloom), *Max* (everything), *Retro* (CRT look) and more.
- **Good performance**: pipelined OpenGL/Metal bridge, idle bypass (no cost when no effect is active), own FPS counter, optional frame limiter.
- Optional **depth buffer** for effects like SSAO/DoF (Vulkan games; experimental for OpenGL/Metal).
- Launcher UI in 8 languages (en, de, fr, es, it, pt, ja, zh-Hans).

## How games are supported

| Graphics API of the game | How ReShade gets the frames | Depth buffer |
|---|---|---|
| Vulkan via MoltenVK (e.g. vkQuake, UZDoom, Yamagi Quake II `ref_vk`) | ReShade hooks in directly (Vulkan loader emulation, dyld interposing) | yes |
| OpenGL (e.g. UT2004, UT99, ioquake3) | Bridge: frame → IOSurface → ReShade on a private Vulkan device → back | experimental |
| Metal (e.g. Quetoo / SDL_GPU) | Same bridge, tapped at `presentDrawable:` | experimental |

**Screen filter mode (opt-in, per game, off by default):** for games MacShade cannot hook at all (Metal titles from the Mac App Store, copy-protected or hardened games, Intel-only games under Rosetta) there is a second way. The game starts completely unchanged (no copy, no injection). A helper (`MacShadeFilter`) captures the game window with ScreenCaptureKit, runs every frame through the same ReShade bridge and shows the result in a borderless window right above the game; mouse input passes through. The ReShade menu and the effect toggle are opened with global hotkeys. Costs one or two frames of delay, has no depth buffer and needs the Screen Recording permission (requested when you switch the option on). Works with windows, macOS full screen and borderless full-screen windows; exclusive full screen is untested. The menu, effects and screenshot keys are system-wide hotkeys that are only active while the game is in front. With the effects switched off the filter stops capturing and the game runs unfiltered. Select *Screen filter* under *Start & performance*. Its buffering switch is independent of the OpenGL and Metal switches. Capture defaults to original resolution.

**Direct launch limitations.** Direct injection requires an arm64 game and a supported graphics path. For Intel games running under Rosetta or statically linked MoltenVK, try the screen filter. Direct3D, 32-bit games and VR remain unsupported.

**How do I know whether a game works?** When you add a game, the launcher inspects its executable (architectures, linked graphics libraries) and shows the graphics path or why it cannot work.
That is only a prediction. The status bar shows the graphics path and effect status once the game starts. A first Metal present call alone does not confirm that effects are active.
`work/check_games.sh` starts every game in the list and writes a report (`GAMES.md`).

Vulkan games that load their functions through the instance (volk-style) or ask the loader for `VK_KHR_portability_enumeration` work too: MacShade emulates those parts of the Vulkan loader. For such a game put MoltenVK in place of its `libvulkan.1.dylib`.

Tested so far: vkQuake, UZDoom (Vulkan), UT2004, UT99, Quake II (Yamagi, gl1 renderer) (OpenGL), Quetoo (Metal) — see [GAMES.md](GAMES.md).

## Using it

1. Build or download `MacShade.app` and start it.
2. Add a game (`.app`) with **+**, drag & drop, or **Find games**.
3. Select a look by clicking its row. Open the right sidebar to change the launch mode, frame limit, effect order or MacLook strength. The first edit to a built-in look creates a personal copy. Use the arrows or drag effects to reorder them. Undo is available until you switch looks or launch the game.
4. Choose **Start with ReShade** or **Start with screen filter**. **Start without effects** opens the original game.
5. In the game, press the overlay key (default `Home`, i.e. Fn + ←) to open the ReShade overlay. Toggle effects in the same scene with the configured comparison key (default End, Fn + →).
6. Your own effects: put a folder with `Shaders/` and `Textures/` into `~/Library/Application Support/MacShade/Collections/` (or use *Settings → Effect packages*).
   Per game, configuration, presets, log and screenshots live in `~/Library/Application Support/MacShade/Instances/<id>/`.

Removing a game from the list keeps its files. Adding the same path again offers to reuse the saved profile. Uninstall only moves explicitly selected items to the Trash. Launch arguments never supply deletion targets.

### Reporting a problem

1. Select the affected game and enable **Diagnostic logging** under **Start & performance**. The switch is off by default, including for existing profiles.
2. Launch with ReShade or the screen filter, reproduce the problem, then quit the game. With the screen filter, the recorded process is the filter helper. **Start without effects** opens the original game outside this recording flow.
3. Choose **Review report**. Check the recipient, subject and diagnostic summary, then add a short note if you like. **Open email draft** opens your default email app. Send the message there yourself. **Copy report** works even if no email client is configured.

The draft includes the game title, versions, supported Apple GPU name, mode, frame limit, effect status, elapsed time, exit reason and selected events. It excludes raw logs, file paths and launch arguments. Review custom profile names and any notes before sharing.

Full logs may contain private data. They stay local. **Advanced → Log** shows the current recorded run and offers **Show in Finder**. Under `~/Library/Application Support/MacShade`, the game or helper log and latest report are in `Logs/<id>.log` and `Logs/<id>.json`. ReShade writes to `Instances/<id>/ReShade.log` and keeps one previous log. Turning off recording preserves these files and the dated report. Future unrecorded launches only update live status in memory.

For release builds, set `MACSHADE_SUPPORT_EMAIL` or put a single support address in the ignored file `App/.support-email` before running `App/build_app.sh`. The address is visible in the signed app. Builds without a valid address offer **Copy report** only.

### Presets and costs

Historical measurements before these changes, per frame of ReShade work on Apple Silicon (OpenGL bridge, UT2004 at about 2048×1280; larger windows cost more):

| Preset | What it does | Cost |
|---|---|---|
| *Look* (default), *Look-…* | MacLook: sharpening, bloom, vibrance, vignette with **one** full-resolution pass (plus a small quarter-resolution bloom) | ~1–2 ms |
| *<Game>-Mix* | MacLook + CAS sharpening | ~2.5–4 ms |
| *<Game>-Plus* | Vibrance + qUINT bloom + CAS | ~4.5–8 ms |
| *<Game>-Max* | prod80 colour + bloom + Smart Sharp | ~8–16 ms |
| *<Game>-Retro* | pale colours, vignette, CRT scanlines | ~5–9 ms |

The built-in *Sharp-Only* look normally omits the three reduced-resolution bloom passes. On the base Apple M5, uncapped ioquake3 with the OpenGL pipeline ran faster with the original four passes. MacShade uses that path only for the unedited template in this configuration and shows the actual pass count. Setting a MacShade FPS limit selects the lower GPU-time variant. Five *Mix* presets skip the four MacLook neighbor reads because CAS already supplies sharpening. Choose *Enable all MacLook controls* under *Intensity* to restore the full shader in your personal copy. The default look and Max quality settings stay unchanged.

The build generates Techniques.json from the packaged shaders at 3840 × 2160 with default definitions. Full-resolution pass counts and depth bindings describe shader work. Actual GPU time depends on the device, resolution, settings and game. Additional user shaders are discovered without estimating their pass counts.

### Fullscreen and frame pacing

* For vkQuake, choose *Display mode → Fullscreen*. This uses the current display mode and replaces conflicting window flags. Profiles with just `-fullscreen` get the same behavior on the next launch.
* For ioquake3, leave `baseq3` next to the original app. If it contains a readable `pak0.pk3`, MacShade passes that parent directory to the game copy without changing a custom `fs_basepath`. The desktop fullscreen option sets both resolution variables.
* For Duke Nukem 3D, *Find games* pairs Raze with `DUKE3D.GRP` in a scanned folder or Raze's configured search directories. Select *Duke Nukem 3D (Raze)* in the screen filter group. Quit any other Raze game first. Use the screen filter with Screen Recording permission or start without effects.
* On the base Apple M5, Unreal 227 with Metal delivered steadier frame intervals with a 120 FPS limit. The performance settings offer a shortcut to try this. Existing limits stay unchanged.
* For Quetoo, choose *Exclusive fullscreen* to use the whole screen. *Disable in-game FPS limit* is a separate launch option. Neither option changes VSync.
* On the base M5, vkQuake in immediate presentation mode without a MacShade FPS limit requests a third drawable when the surface supports it. At 2940 × 1912 this costs about 21.4 MiB for the extra BGRA8 image and may queue one more frame. Set `MACSHADE_KEEP_IMAGE_COUNT=1` for the original count.
* The synchronous Metal path presents the current frame with its final copy. Set `MACSHADE_LEGACY_METAL_SYNC=1` to compare with the previous synchronization path.

## Building

Requirements: Xcode (Swift 5.9+), CMake, Python 3, [MoltenVK](https://github.com/KhronosGroup/MoltenVK) (`brew install molten-vk`).

```bash
# 1. third-party inputs (not part of this repo)
mkdir -p third_party && cd third_party
git clone --depth 1 https://github.com/KhronosGroup/Vulkan-Headers
git clone --depth 1 -b slim   https://github.com/crosire/reshade-shaders
git clone --depth 1 -b legacy https://github.com/crosire/reshade-shaders reshade-shaders-legacy
git clone --depth 1 https://github.com/martymcmodding/qUINT
git clone --depth 1 https://github.com/CeeJayDK/SweetFX
cd ..

# 2. the injected library
python3 -m venv mac/build/venv
mac/build/venv/bin/pip install -r reshade/deps/glad/requirements.txt
mac/build/venv/bin/python mac/generate_glad.py
cmake -S mac -B mac/build
cmake --build mac/build --parallel 10

# 3. the launcher app (bundles the dylib, MoltenVK and the effect collections)
cd App && ./build_app.sh                                      # MacShade.app
```

### Local checks

From the repository root, run `swift test --package-path App --scratch-path "$(mktemp -d)"` for isolated launcher tests and `bash mac/tests/check_logging.sh` for native logging tests. Run `bash mac/tests/check_bridge.sh --metal` for the simulated failure paths with a synthetic Metal surface. `bash work/check_maclook.sh` checks both editing and performance modes with SPIRV-Tools. None of these checks launches a game.

For a signed local ZIP in a cloud-synced workspace, set `MACSHADE_BUILD_ZIP` to an absolute output filename when running `App/build_app.sh`. The script signs in a temporary directory to keep file-provider metadata out of the archive.

### Signing and DMG

`App/sign_and_package.sh` signs the app with your *Developer ID Application* certificate (hardened runtime), builds `MacShade-<version>.dmg`, and — if a `notarytool`
keychain profile exists — notarizes and staples it. One-time setup: `xcrun notarytool store-credentials MacShade --apple-id <id> --team-id <team>`.

## Repository layout

- `reshade/` – the ReShade 6.8 sources (BSD-3-Clause) with a few macOS patches, vendored without Git history. See `reshade/LICENSE.md`.
- `mac/platform/` – the macOS layer: start-up and paths, Vulkan loader emulation, input (NSEvent), OpenGL/Metal bridge, resources, localisation.
- `mac/compat/` – Win32 shims so the unmodified ReShade code compiles on macOS.
- `App/` – SwiftUI launcher (`Sources/`), presets, effect collections, translations (`gen_strings.py`).
- `work/` – developer scripts (`check_games.sh`, `winid2.swift` for window screenshots). They are tied to the author's setup (paths, game list) and are shown for reference.
- [NOTES.md](NOTES.md) – architecture notes and pitfalls.

## Debug environment variables

`MACSHADE_BASE`, `MACSHADE_TRACE`, `MACSHADE_LOG_STDERR`, `MACSHADE_TEST_KEYS=frame:vk,…`, `MACSHADE_CRASH_TRACE`, `MACSHADE_BRIDGE_DEBUG`, `MACSHADE_BRIDGE_STATS=1`,
`MACSHADE_FILTER_DEBUG=1`, `MACSHADE_FILTER_OPEN_OVERLAY=1` (screen filter helper: open ReShade's menu after 4 s), `MACSHADE_LIB`, `MACSHADE_DISABLE_GL_BRIDGE`, `MACSHADE_DISABLE_METAL_BRIDGE`, `MACSHADE_PIPELINE`, `MACSHADE_PIPELINE_METAL`, `MACSHADE_PIPELINE_FILTER`, `MACSHADE_FPS_LIMIT`, `MACSHADE_NO_DEPTH`.

## Credits and licenses

MacShade stands on the work of many people. Thank you!

- **[ReShade](https://github.com/crosire/reshade)** by Patrick Mours (crosire) and contributors — the heart of everything here. BSD-3-Clause.
- **[reshade-shaders](https://github.com/crosire/reshade-shaders)** (standard and legacy effects) — crosire and the shader authors.
- **[qUINT](https://github.com/martymcmodding/qUINT)** — Marty McFly.
- **[SweetFX](https://github.com/CeeJayDK/SweetFX)** (CAS port, LumaSharpen, Vibrance, CRT, …) — CeeJay.dk and contributors.
- **[prod80 ReShade Repository](https://github.com/prod80/prod80-ReShade-Repository)** — prod80.
- **[AstrayFX](https://github.com/BlueSkyDefender/AstrayFX)** — BlueSkyDefender (shaders under CC BY-ND 4.0, shipped unmodified).
- **[OtisFX](https://github.com/FransBouma/OtisFX)** — Frans Bouma (Otis_Inf).
- **[MoltenVK](https://github.com/KhronosGroup/MoltenVK)** and **[Vulkan-Headers](https://github.com/KhronosGroup/Vulkan-Headers)** — Khronos Group / The Brenwill Workshop (Apache-2.0).
- Dear ImGui, stb, glad, fpng, and the other libraries under `reshade/deps/` — see their own licenses.

The effect collections shipped in `App/Resources/Collections/` keep their authors' licenses (see the `LICENSE` files in the respective folders, where the authors provide one).
The game icons shown in the launcher are read from the games installed on your Mac.

MacShade's own code (`mac/`, `App/Sources`, scripts) is released under the [BSD 3-Clause license](LICENSE), like ReShade itself.

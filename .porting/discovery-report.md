# Discovery report: Shinobi (PS2) Recomp to macOS Metal 4

## Overview

Target codebase: `enkelm/Shinobi-PS2-Recomp` on branch `macos-metal`, forked from `TheRealAfsan/Shinobi-PS2-Recomp` (GPL-3.0).
Host environment verified: Apple Silicon (`arm64`), macOS 27.2, Xcode 27 / Apple Clang 21.0.0, CMake 4.5.1, Homebrew FFmpeg (`libavcodec` 63, `libavformat` 63, `libavutil` 61, `libswresample` 7, `libswscale` 10), `pkg-config`, `sdl2`, `/usr/bin/gpucapture`, and `/usr/bin/gpudebug`.

Apple Game Porting Toolkit 4 skills loaded into `.agents/skills` (git-excluded). `porting-methodology` and `translating-to-metal4-api` reviewed before analysis.

## Game Porting Toolkit evaluation findings

Not evaluated under GPTK Windows evaluation environment yet. This repo is an open-source C++20 static recompilation runtime where we have full source code for the runtime, recompiler, SPU2 audio core, and PCSX2 GS bridge, so native macOS porting proceeds directly from source.

## Trace analysis

No reference `.gputrace` or RenderDoc XML collected yet. Once the macOS runtime boots with a local `SLUS-20459` disc image, we will capture `.gputrace` baselines directly via `/usr/bin/gpucapture` and inspect them via `/usr/bin/gpudebug`.

## Platform readiness

| Area | Status | Notes |
|---|---|---|
| macOS build | Partial | `devilkings-fork/CMakeLists.txt` already detects `APPLE` + `arm64` and fetches `sse2neon` v1.9.1. `ps2xRuntime` has 13 Windows-dependent source files and `ShinobiLauncher` is gated behind `if(WIN32)`. |
| Platform layer (windowing) | Partial | Runtime currently uses raylib (OpenGL 4.1 on macOS) for windowing, presentation, audio output, and input. `third_party/pcsx2-gs-bridge/metal_surface_adapter.mm` already validates `NSView` + `CAMetalLayer`. |
| Content pipeline | BYOD | `devilkings-fork/ps2xRuntime/src/runner/` is generated locally from a legal *Shinobi* USA `SLUS-20459` ISO/CHD via `ps2xAnalyzer`, `ps2xRecomp`, `scripts/runner_patches.py`, and `devilkings-fork/ps2xRuntime/tools/vu1rec.py`. |
| Required libraries | Ready | FFmpeg, `pkg-config`, CMake, and Apple Clang are installed. `libjuice`, `raylib`, `imgui`, `sse2neon` use CMake `FetchContent`. `libchdr` is vendored in `third_party/libchdr`. `pcsx2` 2.8.2 (`fd9d310ccbb6b8b62c976da8886a3c8fd3a10ff3`) must be fetched at build time to compile `librrv-pcsx2-gs-bridge.dylib` and its `.metallib` shaders. |
| Deployment target | Compatible | macOS 27.2 supports Metal 4 (`MTLGPUFamilyMetal4`), `CAMetalDisplayLink`, MetalFX, `WKWebView`, `GCController`, and `CoreHaptics`. |

## Graphics backend analysis

| # | Category | Finding | Metal 4 impact |
|---|---|---|---|
| 1 | Existing backends | Three GS paths exist: `gs_cpu_backend.cpp` (software), `gs_pgs.cpp` (paraLLEl-GS Vulkan compute, excluded on `APPLE`), and `gs_pcsx2.cpp` (loads `rrv-pcsx2-gs-bridge` at runtime, supporting D3D11, Vulkan, Metal, and SW). Host window/compositor uses raylib OpenGL + custom GLSL 330 shaders in `ps2_framegen.cpp`. | Replace raylib OpenGL presentation and GLSL 330 framegen with a native Metal 4 presenter (`MTL4CommandQueue`, `CAMetalLayer`, `CAMetalDisplayLink`, MetalFX) paired with in-process `GSDeviceMTL` from `pcsx2-gs-bridge`. |
| 2 | API abstraction | Clean separation between `gs_frontend.cpp` (GIF packet parsing, registers, VRAM state) and backend dispatch (`gs_pcsx2.cpp` / `gs_cpu_backend.cpp`). Host presentation in `ps2_runtime.cpp` calls raylib directly (`BeginDrawing`, `UpdateTexture`, `DrawTexturePro`, `EndDrawing`) with no presentation abstraction. | Introduce a thin macOS presentation host interface so `ps2_runtime.cpp` renders through native Metal 4 on macOS while keeping Windows/Linux/Android/Vita builds mergeable. |
| 3 | Shader language | GLSL 330 inline strings in `ps2_framegen.cpp` (optical-flow framegen). PCSX2 GS shaders are native MSL compiled into `default.metallib`, `Metal22.metallib`, and `Metal23.metallib`. | Port screen filters (Sharp, Smooth, Scanlines, CRT), subtitle/HD movie compositing, and ImGui to MSL compiled with `MTL4Compiler`, and replace GLSL optical flow with `MTLFXFrameInterpolator` or Metal 4 compute. |
| 4 | Shader pipeline | PCSX2 builds `.metallib` files from MSL at build time. Raylib compiles inline GLSL at runtime. | Precompile our presenter MSL into `.metallib` via `xcrun metal` / `metallib` or compile via `MTL4Compiler`. |
| 5 | Existing Metal backend | `third_party/pcsx2-gs-bridge/bridge.cpp` and `metal_surface_adapter.mm` already support `RRV_PCSX2_GS_RENDERER_METAL` and `RRV_PCSX2_GS_SURFACE_MACOS_VIEW_METAL_LAYER` (Metal 3 `GSDeviceMTL`). Zero Metal code in `ps2xRuntime` yet. | Metal 3 `GSDeviceMTL` can coexist cleanly with our Metal 4 presenter queue (`MTL4CommandQueue`) on the same `MTLDevice` via shared `MTLTexture` / `IOSurface` or direct `CAMetalLayer` presentation. |
| 6 | Binding model | Raylib uses legacy OpenGL uniform/texture slots. | Metal 4 presenter uses `MTL4ArgumentTable` + transient shared ring buffer (no `set*Bytes`) and `MTLResidencySet`. |
| 7 | Render graph | Flat per-frame pass list: GS render -> optional framegen -> optional HD movie + subtitle composite -> screen filter -> debug/ImGui overlay -> present. | Simple 2 to 4 pass `MTL4CommandBuffer` pipeline with explicit `MTL4RenderPassDescriptor` and `MTLStoreActionDontCare` for transient targets. |
| 8 | Synchronization | Currently synchronous CPU readback (`snapshot()`) from GS bridge followed by `UpdateTexture()` into OpenGL. | Replace with GPU-only `MTLSharedEvent` / `MTLEvent` sync between GS output texture and Metal 4 presenter, eliminating per-frame CPU readback. |
| 9 | Threading | Dedicated GS worker thread in `gs_pcsx2.cpp` + VIF1/VU1 thread + SPU2 audio thread + main window thread. | Follow macOS AppKit rules: `NSWindow` / `CAMetalLayer` / `WKWebView` lifecycle on main thread; `@autoreleasepool` on every worker thread touching Metal/ObjC; one `MTL4CommandAllocator` per in-flight frame. |
| 10 | Memory management | Standard C++20 STL (`std::vector`, `std::deque`, `std::mutex`) across runtime. | Use Objective-C++ with ARC (`.mm`) for Apple platform and Metal 4 layers, matching `metal_surface_adapter.mm`. |
| 11 | Language conventions | C++20 with STL, CMake, `LOCAL PATCH:` comments marking Shinobi-specific modifications over upstream `PS2Recomp`. | Keep `LOCAL PATCH (macOS Metal):` markers and platform `#ifdef __APPLE__` guards so upstream changes stay mergeable. |
| 12 | ObjC / ARC | `metal_surface_adapter.mm` uses Objective-C++ with ARC (`__bridge`, `@autoreleasepool`, `SKIP_PRECOMPILE_HEADERS ON`). | Enable `-fobjc-arc` and `SKIP_PRECOMPILE_HEADERS ON` on all new `.mm` files in `ps2xRuntime` and `ShinobiLauncher`. |

## Platform gap analysis

Catalog of all 13 Windows-dependent runtime files in `devilkings-fork/ps2xRuntime/src/lib/` plus the launcher:

- **Dynamic GS bridge (`src/lib/gs/gs_pcsx2.cpp`):** Replace `LoadLibraryExA` / `GetProcAddress` with `dlopen` / `dlsym` loading `librrv-pcsx2-gs-bridge.dylib`. Select `RRV_PCSX2_GS_RENDERER_METAL` by default on macOS. Support zero-copy GPU texture / direct Metal presentation instead of CPU snapshot readback.
- **Windowing and presentation (`src/lib/ps2_runtime.cpp`, `src/lib/ps2_framegen.cpp`, `src/lib/ps2_pacing.cpp`):** Replace Win32 window hooks, raylib OpenGL presentation, and GLSL 330 framegen with native AppKit `NSWindow` + `CAMetalLayer` + `CAMetalDisplayLink` + Metal 4 presenter + MetalFX (skills: `setting-up-macos-window`, `presenting-metal-drawables`, `translating-to-metal4-api`, `using-metalfx-frame-interpolation`).
- **Launcher (`src/launcher/launcher_webview.cpp`, `launcher_win.cpp`, `launcher_manual.cpp`, `launcher_update.cpp`, `launcher_pads.cpp`, `launcher_dualsense.cpp`):** Port WebView2 launcher to native macOS `NSWindow` + `WKWebView` reusing `launcher_assets/launcher.html`, PDFKit for `launcher_manual.cpp`, `NSURLSession` for `launcher_update.cpp`, and `GCController` for `launcher_pads.cpp` / `launcher_dualsense.cpp`. `launcher_iso.cpp`, `launcher_ini.cpp`, `launcher_pack.cpp`, `launcher_settings_map.cpp`, and `libchdr` are already portable C++ with minor path/Win32 cleanup.
- **In-game F1 menu (`src/lib/ps2_ingame_menu.cpp`):** Port WebView2 child window to a child `WKWebView` overlay attached to the game `NSWindow` (reusing the same HTML/JS bridge protocol).
- **DualSense haptics and adaptive triggers (`src/lib/ps2_dualsense.cpp`, `src/lib/ps2_dualsense_audio.cpp`):** Port Windows HID / WASAPI voice-coil audio to `GameController.framework` (`GCDualSenseGamepad`, `GCDualSenseAdaptiveTrigger`) + `CoreHaptics` (`CHHapticEngine`) for both USB and Bluetooth (skill: `using-game-controller`).
- **Intro video (`src/lib/ps2_intro_video.cpp`):** Port Windows Media Foundation decoder to `AVFoundation` (`AVAssetReader`) or reuse the already-linked FFmpeg path.
- **Networking and online co-op (`src/lib/net/ps2_net_http.cpp`, `ps2_net_crypto.cpp`, `ps2_netplay_hash.cpp`, `ps2_lockstep.cpp`):** `libjuice` already builds natively on macOS. Replace WinHTTP (`ps2_net_http.cpp`) with `NSURLSession` / POSIX sockets, replace BCrypt (`ps2_net_crypto.cpp`) with `CommonCrypto` / `Security.framework`, and replace Win32 timers/headers in `ps2_lockstep.cpp` and `ps2_netplay_hash.cpp` with `std::chrono` / POSIX.
- **Audio (`src/lib/ps2_audio.cpp`, `ps2xIOP` SPU2):** PCSX2 SPU2 core in `third_party/pcsx2/pcsx2/SPU2` is portable C++. Host audio playback can use `AVAudioEngine` / CoreAudio `AudioQueue` (or miniaudio via raylib audio initially if desired, then CoreAudio for full raylib removal).
- **Profiling and sysstats (`src/lib/ps2_profiler.cpp`, `src/lib/ps2_sysstats.cpp`):** Replace Win32 `QueryPerformanceCounter` / `DbgHelp` with `mach_absolute_time`, `task_info`, and `dladdr` / `backtrace`.

## Quick wins

- `devilkings-fork/CMakeLists.txt` already handles `APPLE` + `arm64` + `sse2neon`.
- `ps2xAnalyzer`, `ps2xRecomp`, `ps2xIOP` (including PCSX2 SPU2), and `libchdr` are almost entirely portable C++20.
- `third_party/pcsx2-gs-bridge` already has `metal_surface_adapter.mm` and macOS Metal CMake targets.
- `launcher_assets/launcher.html` is pure HTML/CSS/JS and drops straight into `WKWebView` with a thin message handler swap (`window.chrome.webview.postMessage` shim to `window.webkit.messageHandlers`).

## Risk assessment

1. **PCSX2 2.8.2 bridge build dependencies on macOS:** Building `librrv-pcsx2-gs-bridge.dylib` requires fetching PCSX2 at pinned revision `fd9d310ccbb6b8b62c976da8886a3c8fd3a10ff3`, applying the two local patches in `third_party/pcsx2-gs-bridge/patches/`, and compiling `default.metallib`, `Metal22.metallib`, and `Metal23.metallib`.
2. **Eliminating CPU readback while preserving Shinobi features:** Split-screen co-op, online guest video encoding (`ps2_netplay_video.cpp`), HD movie + subtitle overlay, and save-state thumbnails read the game frame. A zero-copy `MTLTexture` / `IOSurface` path between `GSDeviceMTL` and our Metal 4 presenter preserves GPU speed while still allowing on-demand readback only when recording, netplay encoding, or saving thumbnails.
3. **BYOD runner generation:** Recompiling `SLUS-20459` requires Ghidra + `scripts/ExportPS2Functions.java` (or `ps2xAnalyzer` + existing patch scripts) and `scripts/runner_patches.py` + `vu1rec.py`. On ARM64, `vu1rec.py` outputs SSE intrinsics, which `sse2neon` translates to NEON, so we must verify bit-identical VU1 checksums using `PS2X_VU1_BENCH` once an ISO is available.
4. **Raylib coupling:** `ps2_runtime.cpp`, `ps2_pad.cpp`, `ps2_audio.cpp`, and `ps2_debug_panel.cpp` call raylib directly. We should decouple presentation, windowing, and input behind a macOS Metal host backend cleanly so ImGui renders through `imgui_impl_metal` + `imgui_impl_osx` with zero OpenGL.

## Key files

- `devilkings-fork/CMakeLists.txt`
- `devilkings-fork/ps2xRuntime/CMakeLists.txt`
- `devilkings-fork/ps2xRuntime/src/lib/gs/gs_pcsx2.cpp`
- `devilkings-fork/ps2xRuntime/src/lib/ps2_runtime.cpp`
- `devilkings-fork/ps2xRuntime/src/lib/ps2_framegen.cpp`
- `devilkings-fork/ps2xRuntime/src/lib/ps2_ingame_menu.cpp`
- `devilkings-fork/ps2xRuntime/src/lib/ps2_dualsense.cpp`
- `devilkings-fork/ps2xRuntime/src/launcher/launcher_webview.cpp`
- `third_party/pcsx2-gs-bridge/CMakeLists.txt`
- `third_party/pcsx2-gs-bridge/bridge.cpp`
- `third_party/pcsx2-gs-bridge/metal_surface_adapter.mm`

## Scope decisions (from user)

- **Language:** Objective-C++ with ARC (`.mm`), matching `metal_surface_adapter.mm`, AppKit, `WKWebView`, and `GCController`.
- **Feature scope:** Full feature parity, including native `WKWebView` macOS launcher, in-game menu, DualSense haptics/triggers, audio, and netplay.
- **Rendering strategy:** Pending user confirmation on in-process PCSX2 Metal GS + zero-copy Metal 4 presenter/MetalFX vs custom pure-Metal 4 GS from scratch.
- **Disc image:** User will place a *Shinobi* USA `SLUS-20459` image in `~/Downloads` later; proceed with everything buildable and verifiable without the disc image in the meantime.

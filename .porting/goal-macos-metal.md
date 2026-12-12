# Goal 1: Native macOS Apple Silicon Metal 4 port of Shinobi (PS2) Recomp

## Target

Deliver a fully native macOS ARM64 port of `Shinobi-PS2-Recomp` on branch `macos-metal` with:
- Zero OpenGL, zero MoltenVK, zero Rosetta, zero Wine.
- Native ARM64 C++20 recompiler, IOP, PCSX2 SPU2 audio core, and `ps2_runtime` using `sse2neon`.
- In-process native Metal PS2 Graphics Synthesizer via `librrv-pcsx2-gs-bridge.dylib` (`GSDeviceMTL` + compiled `.metallib` shaders from pinned PCSX2 2.8.2).
- Native Metal 4 presenter (`MTL4CommandQueue`, `CAMetalLayer`, `CAMetalDisplayLink`, Metal 4 MSL shaders for screen filters and HD movie/subtitle compositing, `MTLFXFrameInterpolator` replacing OpenGL 3.3 GLSL frame generation, and Metal ImGui overlay) in Objective-C++ with ARC (`.mm`).
- Full macOS feature parity: native `WKWebView` launcher and F1 in-game menu (`launcher_assets/launcher.html`), `PDFKit` manual viewer, `GCController` + `CoreHaptics` DualSense adaptive triggers and haptics, FFmpeg / `AVFoundation` intro video, `NSURLSession` + `CommonCrypto` + `libjuice` online co-op, and `mach_absolute_time` / `task_info` diagnostics.

## Key decisions

- **Metal language:** Objective-C++ with ARC (`.mm`), `SKIP_PRECOMPILE_HEADERS ON`.
- **GS rendering:** Option 1 — in-process PCSX2 2.8.2 Metal GS (`GSDeviceMTL`) with zero-copy GPU presentation / texture handoff into our native Metal 4 presenter.
- **Upstream mergeability:** Guard macOS additions cleanly with `if(APPLE)` in CMake and `#if defined(__APPLE__)` in C++ so Windows builds remain intact.
- **Git hygiene:** Commit incrementally per milestone on `macos-metal` and push to `origin` (`enkelm/Shinobi-PS2-Recomp`). Never commit game disc images, generated `src/runner/` game code, or `.agents/` Apple skill files.

## Milestones

- **M1: Core macOS ARM64 toolchain and runtime.** Port the 13 Windows-dependent runtime files in `ps2xRuntime/src/lib/` to native macOS APIs, make `devilkings-fork` configure and build cleanly (`ps2xAnalyzer`, `ps2xRecomp`, `ps2xIOP`, `ps2xTest`, `ps2_runtime`), and pass unit tests.
- **M2: Native Metal GS bridge.** Add a reproducible macOS build script for `librrv-pcsx2-gs-bridge.dylib` (pinned PCSX2 2.8.2 `fd9d310ccbb6b8b62c976da8886a3c8fd3a10ff3` + local patches + Metal `.metallib` compilation), wire `dlopen`/`dlsym` + `RRV_PCSX2_GS_RENDERER_METAL` in `gs_pcsx2.cpp`, and verify bridge load and Metal device init at runtime.
- **M3: Native Metal 4 presenter, window shell, and MetalFX frame interpolation.** Build an Objective-C++ ARC `NSWindow` + `CAMetalLayer` + `MTL4CommandQueue` presenter with `CAMetalDisplayLink`, MSL screen filters (Sharp/Smooth/Scanlines/CRT), HD movie/subtitle compositing, `MTLFXFrameInterpolator`, and Metal ImGui, replacing raylib OpenGL and GLSL 330 framegen on macOS.
- **M4: Native `WKWebView` macOS launcher and F1 in-game menu.** Port `ShinobiLauncher` (`launcher_webview.cpp`, `launcher_manual.cpp`, `launcher_update.cpp`, `launcher_pads.cpp`, `launcher_dualsense.cpp`) and `ps2_ingame_menu.cpp` to AppKit + `WKWebView` + `PDFKit` + `GCController` + `libchdr`.
- **M5: BYOD `SLUS-20459` recompilation and GPU trace validation.** Once the local disc image is available, recompile `SLUS-20459`, run `scripts/runner_patches.py` and `vu1rec.py`, verify `PS2X_VU1_BENCH` checksums, and validate frames with `gpucapture` and `gpudebug`.

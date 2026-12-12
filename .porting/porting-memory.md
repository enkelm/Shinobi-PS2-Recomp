# Porting memory: Shinobi-PS2-Recomp (macOS Metal 4)

## Current state

- **Branch:** `macos-metal` on `enkelm/Shinobi-PS2-Recomp` (`upstream` -> `TheRealAfsan/Shinobi-PS2-Recomp`)
- **Phase:** M1, M2, M3, and M4 complete and verified on Apple M4 Pro; moving to M5 (BYOD recompilation of `SLUS_204.59` and live Metal 4 boot)
- **Host:** Apple Silicon (`arm64`), macOS 27.2, Xcode 27 / Clang 21.0.0, Metal Toolchain 27B47, CMake 4.5.1, `gpucapture` and `gpudebug` available

## Locked decisions

- **Metal API language:** Objective-C++ with ARC (`.mm`, `-fobjc-arc`, `SKIP_PRECOMPILE_HEADERS ON`)
- **Target parity:** Full macOS native parity (native Metal 4 presentation with zero OpenGL and zero GLFW, native `WKWebView` launcher and F1 in-game menu, `PDFKit` manual renderer, `GCController` + `CoreHaptics` DualSense haptics/triggers, FFmpeg intro video, CoreAudio/SPU2, macOS netplay)
- **Git hygiene:** `.agents/` excluded via `.git/info/exclude`; Apple GPTK 4 skills stay out of the GPL-3.0 git history

## Feature status

| Subsystem | Status | Native macOS tech |
|---|---|---|
| Recompiler (`ps2_analyzer`, `ps2_recomp`) | Done (M1) | C++20 + `sse2neon` |
| IOP + PCSX2 SPU2 audio core | Done (M1) | C++20 + `raudio.c` (CoreAudio/miniaudio, zero GLFW/OpenGL) |
| GS rasterizer (`pcsx2-gs-bridge`) | Done & verified (M2) | PCSX2 2.8.2 `GSDeviceMTL` (`.metallib` + `librrv-pcsx2-gs-bridge.dylib`) |
| Metal 4 presenter & MSL filters | Done & verified (M2/M3) | `MTL4CommandQueue`, `MTL4Compiler`, `MTL4ArgumentTable`, `MTLResidencySet`, CAS/FXAA/Scanlines/CRT |
| Pure AppKit window shell & HUD overlay | Done & verified (M3) | `NSWindow` + `CAMetalLayer` + `NSEvent` + `GCController` + CoreGraphics/CoreText Retina HUD (zero `OpenGL.framework`) |
| Optical-flow frame generation | Done & verified (M3) | Metal 4 compute kernels (`shinobi_fg_downsample`, `shinobi_fg_search`, `shinobi_fg_interp`) |
| F1 in-game menu & F4 manual | Done (M1) | `WKWebView` (`launcher_assets/launcher.html`) |
| Standalone `ShinobiLauncher.app` | Done & smoke-tested (M4) | AppKit + `WKWebView` + `PDFKit` + `libchdr` + `GCController` + `CoreHaptics` + `NSURLSession` |
| Controller & DualSense haptics | Done (M1/M3) | `GCController` + `GCDualSenseAdaptiveTrigger` + `CoreHaptics` |
| Intro video | Done (M1/M3) | FFmpeg (`PS2X_HAS_FFMPEG`) -> Metal 4 presenter |
| Online co-op & HTTP/crypto | Done (M1) | `libjuice` + `NSURLSession` + `CommonCrypto` |
| Profiler & sysstats | Done (M1) | `mach_absolute_time` + `task_info` + `dladdr` + `MTLDevice` |

## Verification checkpoints

- `otool -L ps2x_tests` confirms zero `OpenGL.framework`, zero `MoltenVK`, zero `GLFW`, 100% native `arm64` Apple frameworks.
- `MTL_DEBUG_LAYER=1 ShinobiMetal4SmokeTest --bridge build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib` passed with zero validation warnings (PCSX2 `GSDeviceMTL` + 4 MiB VRAM snapshot/restore + Metal 4 optical-flow compute + CAS/FXAA/Scanlines/CRT + HUD overlay).
- `scripts/macos/build_all.sh` + `ShinobiLauncher.app/Contents/MacOS/ShinobiLauncher --smoke` passed end-to-end.

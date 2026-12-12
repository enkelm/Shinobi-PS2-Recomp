# Porting memory: Shinobi-PS2-Recomp (macOS Metal 4)

## Current state

- **Branch:** `macos-metal` on `enkelm/Shinobi-PS2-Recomp` (`upstream` -> `TheRealAfsan/Shinobi-PS2-Recomp`)
- **Phase:** M1 complete (`ps2_recomp`, `ps2_analyzer`, `ps2_iop`, `ps2_runtime`, `ps2x_tests` all build and link on macOS ARM64; 419/459 `ps2x_tests` and 3/4 `ps2xIOP` tests pass); starting M2 (PCSX2 2.8.2 native Metal GS bridge `.dylib` + `.metallib`)
- **Host:** Apple Silicon (`arm64`), macOS 27.2, Xcode 27 / Clang 21.0.0, CMake 4.5.1, `gpucapture` and `gpudebug` available
- **Disc image:** Not yet placed in `~/Downloads` (sandbox also needs permission or copy into workspace when ready)

## Locked decisions

- **Metal API language:** Objective-C++ with ARC (`.mm`)
- **Target parity:** Full macOS native parity (native Metal 4 presentation with zero OpenGL, native `WKWebView` launcher and F1 in-game menu, `GCController` + `CoreHaptics` DualSense haptics/triggers, `AVFoundation`/FFmpeg intro video, CoreAudio/SPU2, macOS netplay)
- **Git hygiene:** `.agents/` excluded via `.git/info/exclude`; Apple GPTK 4 skills stay out of the GPL-3.0 git history

## Feature status

| Subsystem | Status | Target macOS tech |
|---|---|---|
| Recompiler (`ps2xAnalyzer`, `ps2xRecomp`) | Not built yet | C++20 + `sse2neon` |
| IOP + PCSX2 SPU2 audio core | Not built yet | C++20 + CoreAudio / `AVAudioEngine` |
| GS rasterizer (`pcsx2-gs-bridge`) | Not built yet | PCSX2 2.8.2 `GSDeviceMTL` (`.metallib`) |
| Windowing & Metal 4 presenter | Not started | AppKit `NSWindow` + `CAMetalLayer` + `MTL4CommandQueue` + `CAMetalDisplayLink` |
| Frame generation & screen filters | Not started | Metal 4 MSL shaders + `MTLFXFrameInterpolator` |
| Launcher & F1 in-game menu | Not started | AppKit + `WKWebView` (`launcher_assets/launcher.html`) + `PDFKit` |
| Controller & DualSense haptics | Not started | `GCController` + `GCDualSenseAdaptiveTrigger` + `CoreHaptics` |
| Intro video | Not started | FFmpeg or `AVFoundation` |
| Online co-op & HTTP/crypto | Not started | `libjuice` + `NSURLSession` + `CommonCrypto` |
| Profiler & sysstats | Not started | `mach_absolute_time` + `task_info` + `dladdr` |

## Watch list

- Verify `vu1rec.py` generated SSE intrinsics compile cleanly through `sse2neon` and pass `PS2X_VU1_BENCH` bit-identical checksums on Apple Silicon.
- `third_party/pcsx2` in this repo only vendors `SPU2` and core headers, not `pcsx2/GS/Renderers/Metal`; building `librrv-pcsx2-gs-bridge.dylib` requires checking out PCSX2 at `PINNED_REVISION` (`fd9d310ccbb6b8b62c976da8886a3c8fd3a10ff3`).
- Keep all macOS changes behind clean `#ifdef __APPLE__` / CMake `if(APPLE)` guards so Windows builds stay mergeable with upstream.

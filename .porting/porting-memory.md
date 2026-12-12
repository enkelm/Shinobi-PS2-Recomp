# Porting memory: Shinobi-PS2-Recomp (macOS Metal 4)

## Current state

- **Branch:** `macos-metal` on `enkelm/Shinobi-PS2-Recomp` (`upstream` -> `TheRealAfsan/Shinobi-PS2-Recomp`)
- **Phase:** M1 and M2 complete and verified on Apple M4 Pro with `MTL_DEBUG_LAYER=1`; M3 in progress (Metal 4 presenter verified; AppKit window shell, optical-flow framegen, and runtime integration next)
- **Host:** Apple Silicon (`arm64`), macOS 27.2, Xcode 27 / Clang 21.0.0, Metal Toolchain 27B47, CMake 4.5.1, `gpucapture` and `gpudebug` available
- **Disc image:** `Shinobi (USA) (En,Ja).7z` downloading to `~/Downloads`

## Locked decisions

- **Metal API language:** Objective-C++ with ARC (`.mm`, `-fobjc-arc`, `SKIP_PRECOMPILE_HEADERS ON`)
- **Target parity:** Full macOS native parity (native Metal 4 presentation with zero OpenGL, native `WKWebView` launcher and F1 in-game menu, `GCController` + `CoreHaptics` DualSense haptics/triggers, FFmpeg intro video, CoreAudio/SPU2, macOS netplay)
- **Git hygiene:** `.agents/` excluded via `.git/info/exclude`; Apple GPTK 4 skills stay out of the GPL-3.0 git history

## Feature status

| Subsystem | Status | Target macOS tech |
|---|---|---|
| Recompiler (`ps2xAnalyzer`, `ps2xRecomp`) | Done (M1) | C++20 + `sse2neon` |
| IOP + PCSX2 SPU2 audio core | Done (M1) | C++20 + CoreAudio / miniaudio |
| GS rasterizer (`pcsx2-gs-bridge`) | Done & verified (M2) | PCSX2 2.8.2 `GSDeviceMTL` (`.metallib` + `librrv-pcsx2-gs-bridge.dylib`) |
| Metal 4 presenter & MSL filters | Verified (M2/M3) | `MTL4CommandQueue`, `MTL4Compiler`, `MTL4ArgumentTable`, `MTLResidencySet`, CAS/FXAA/Scanlines/CRT |
| AppKit window shell & runtime present loop | In progress (M3) | `NSWindow` + `CAMetalLayer` + `CAMetalDisplayLink` + Metal ImGui |
| Optical-flow frame generation | Shaders written, wiring in progress (M3) | Metal 4 compute kernels (`shinobi_fg_*`) |
| F1 in-game menu & F4 manual | Implemented (M1) | `WKWebView` (`launcher_assets/launcher.html`) |
| Standalone `ShinobiLauncher.app` | Pending (M4) | AppKit + `WKWebView` + `PDFKit` + `libchdr` |
| Controller & DualSense haptics | Implemented (M1) | `GCController` + `GCDualSenseAdaptiveTrigger` + `CoreHaptics` |
| Intro video | Implemented (M1) | FFmpeg (`PS2X_HAS_FFMPEG`) |
| Online co-op & HTTP/crypto | Implemented (M1) | `libjuice` + `NSURLSession` + `CommonCrypto` |
| Profiler & sysstats | Implemented (M1) | `mach_absolute_time` + `task_info` + `dladdr` + `MTLDevice` |

## Key lessons learned

- PCSX2 2.8.2 compiles cleanly on ARM64 with `-DCMAKE_DISABLE_FIND_PACKAGE_FFMPEG=TRUE` (avoiding Homebrew FFmpeg 9.1 `AVCodec::pix_fmts` removal by falling back to PCSX2's bundled FFmpeg headers).
- `third_party/pcsx2-gs-bridge/patches/GS-bridge-localmem-and-tc.patch` adds `GSReadLocalMemoryChecked`, `GSSnapshotLocalMemory`, `GSRestoreLocalMemory`, and `GSRendererHW` `g_texture_cache` null checks.
- `ShinobiMetal4SmokeTest --bridge build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib` passed with `MTL_DEBUG_LAYER=1` on Apple M4 Pro: real `GSDeviceMTL` hardware Metal GS + 4 MiB VRAM snapshot/restore + GPU snapshot readback + `MTL4CommandQueue` presentation with zero validation warnings.

# macOS Apple Silicon native Metal 4 port

This branch (`macos-metal`) ports Shinobi (PS2, USA, `SLUS-20459`) to native macOS Apple Silicon (`arm64`) using Apple's Metal and Metal 4 APIs with zero OpenGL, zero MoltenVK, zero GLFW, and zero Rosetta.

## Architecture

- **CPU / VU execution:** Recompiled PS2 EE MIPS R5900 C++20 code and VU0/VU1 SIMD executed natively on Apple Silicon ARM64 via `sse2neon` with strict `-ffp-contract=off` floating-point semantics.
- **GS rasterizer:** PCSX2 2.8.2 hardware Metal backend (`GSDeviceMTL`) compiled as an in-process ARM64 shared library (`librrv-pcsx2-gs-bridge.dylib`) with compiled `.metallib` shaders (`default.metallib`, `Metal22.metallib`, `Metal23.metallib`).
- **Metal 4 presenter (`ps2_metal4_presenter.mm`, `ps2_metal4_shaders.metal`):** Objective-C++ ARC presenter using `MTL4CommandQueue`, reusable `MTL4CommandBuffer`, triple-buffered `MTL4CommandAllocator`, `MTL4Compiler`, `MTL4ArgumentTable`, `MTLResidencySet`, and GPU-private textures uploaded through `MTL4ComputeCommandEncoder`. Includes AMD FidelityFX CAS sharpening, FXAA, Scanlines, CRT curvature and phosphor triads, HD FMV compositing, IMAX subtitle max-blending, and a 3-pass Metal 4 optical-flow compute frame generator (`shinobi_fg_downsample`, `shinobi_fg_search`, `shinobi_fg_interp`).
- **Window, input, and HUD (`ps2_metal4_window.mm`):** Pure AppKit `NSWindow` + `CAMetalLayer`, native `NSEvent` keyboard and mouse capture, `GCController` gamepad input, and a CoreGraphics/CoreText Retina 2D HUD overlay. Zero `OpenGL.framework` or GLFW linkage.
- **Audio:** PCSX2 SPU2 core and jukebox routed through CoreAudio (`raudio.c` standalone module, zero graphics dependencies).
- **DualSense haptics and triggers (`ps2_dualsense_macos.mm`):** `GCController`, `GCDualSenseAdaptiveTrigger`, and `CoreHaptics`.
- **Launcher and F1 menu (`ShinobiLauncher.app`, `ps2_ingame_menu_macos.mm`):** Native AppKit `WKWebView` hosting `launcher_assets/launcher.html`, `PDFKit` manual renderer with automatic two-page spread splitting, `libchdr` `.chd`/`.iso`/`.bin` disc extraction, and `NSURLSession` update checks.
- **Online co-op:** `libjuice` ICE/STUN/TURN, `NSURLSession` lobby client, and `Security`/`CommonCrypto` AES-256-GCM + SHA-256.

## Prerequisites

- Apple Silicon Mac (`arm64`) with macOS and Xcode Metal Toolchain installed (`xcodebuild -downloadComponent MetalToolchain`).
- Homebrew packages: `cmake`, `ffmpeg`, `sdl3`, `freetype`, `libpng`, `jpeg-turbo`, `webp`, `lz4`, `zstd`, `plutovg`, `plutosvg`, `rapidyaml`, `p7zip`.
- Your own legal copy of **Shinobi (PS2, USA, `SLUS-20459`)** disc image (`.iso`, `.bin`/`.img`, or `.chd`). No game files are included in this repository.

## Build and run

1. Build the PCSX2 Metal GS bridge, recompiler toolchain, zero-OpenGL Metal 4 runtime, and `ShinobiLauncher.app`:

```bash
./scripts/macos/build_all.sh
```

2. Validate the Metal 4 presenter and PCSX2 native Metal GS bridge with Metal API validation enabled:

```bash
MTL_DEBUG_LAYER=1 ./devilkings-fork/out/build-macos/ps2xRuntime/ShinobiMetal4SmokeTest \
  --bridge ./build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib
```

3. Extract your own Shinobi disc into the gitignored `game/` folder (via `ShinobiLauncher.app` or `7z`), then recompile `game/SLUS_204.59` into the native ARM64 Metal 4 game binary:

```bash
./scripts/macos/recomp_shinobi.sh game/SLUS_204.59
```

4. Launch through `ShinobiLauncher.app`, or run the game directly:

```bash
PS2X_PCSX2_GS_BRIDGE="$PWD/build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib" \
  ./devilkings-fork/out/build-macos/ps2xRuntime/ps2EntryRunner ./game/SLUS_204.59
```

# Porting memory: Shinobi-PS2-Recomp (macOS Metal 4)

## Current state

- **Branch:** `macos-metal` on `enkelm/Shinobi-PS2-Recomp` (`upstream` -> `TheRealAfsan/Shinobi-PS2-Recomp`)
- **Phase:** All 5 milestones (M1 through M5) complete and verified live on Apple M4 Pro with zero OpenGL and `MTL_DEBUG_LAYER=1`
- **Host:** Apple Silicon (`arm64`), macOS 27.2, Xcode 27 / Clang 21.0.0, Metal Toolchain 27B47, CMake 4.5.1

## Locked decisions

- **Metal API language:** Objective-C++ with ARC (`.mm`, `-fobjc-arc`, `SKIP_PRECOMPILE_HEADERS ON`)
- **Target parity:** Full macOS native parity (native Metal 4 presentation with zero OpenGL and zero GLFW, native `WKWebView` launcher and F1 in-game menu, `PDFKit` manual renderer, `GCController` + `CoreHaptics` DualSense haptics/triggers, FFmpeg intro video, CoreAudio/SPU2, macOS netplay)
- **Git hygiene:** `.agents/`, `game/`, `build/`, and `devilkings-fork/ps2xRuntime/src/runner/` stay out of git history

## Verification summary

- **Zero-OpenGL linkage:** `otool -L ps2EntryRunner` and `otool -L ps2x_tests` link only native Apple frameworks (`Metal`, `AppKit`, `QuartzCore`, `CoreAudio`, `AudioToolbox`, `CoreGraphics`, `CoreText`, `ImageIO`, `WebKit`, `GameController`, `CoreHaptics`, `Security`) with zero `OpenGL.framework`, zero `MoltenVK`, and zero `GLFW`.
- **PCSX2 Metal GS bridge + Metal 4 presenter:** `MTL_DEBUG_LAYER=1 ShinobiMetal4SmokeTest --bridge build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib` passed with zero validation warnings.
- **Native launcher:** `ShinobiLauncher.app/Contents/MacOS/ShinobiLauncher --smoke` passed end-to-end with `launcher_assets/launcher.html`, `librrv-pcsx2-gs-bridge.dylib`, and `ps2EntryRunner` staged inside the app bundle.
- **Live Shinobi boot (SLUS-20459):** Recompiled all 12,050 EE functions, applied all `scripts/runner_patches.py` hooks, linked the 85 MB ARM64 `ps2EntryRunner`, and booted *Shinobi* live on PCSX2 hardware Metal GS (`UpscaleMultiplier=3`, `1920x1344`) + Metal 4 presenter with `MTL_DEBUG_LAYER=1`: locked 60 FPS, 1.7 ms CPU frame work, 0.0 ms average swap lag (0.1 ms max), all 13 IOP IRX modules loaded, and crisp 1920x1344 RGBA frames verified visually.

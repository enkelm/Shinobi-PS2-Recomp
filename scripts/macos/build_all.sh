#!/usr/bin/env bash
# LOCAL PATCH (macOS Metal 4): One-command build for Shinobi-PS2-Recomp on macOS Apple Silicon (ARM64).
# Builds:
#   1. Recompiler toolchain (ps2_analyzer, ps2_recomp)
#   2. Zero-OpenGL Metal 4 runtime (ps2_runtime, ps2_iop, ps2x_spu2_pcsx2) + tests
#   3. PCSX2 2.8.2 native Metal GS bridge (librrv-pcsx2-gs-bridge.dylib + .metallib shaders)
#   4. Native AppKit + WKWebView ShinobiLauncher.app bundle
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_DIR="$ROOT/devilkings-fork/out/build-macos"
NCPU="$(sysctl -n hw.ncpu)"

echo "==> Step 1/3: Building PCSX2 2.8.2 native Metal GS bridge"
"$ROOT/scripts/macos/build_pcsx2_gs_bridge.sh"

echo "==> Step 2/3: Configuring and building macOS ARM64 toolchain, Metal 4 runtime, and ShinobiLauncher.app"
CMAKE_EXTRA=()
if [ -d "$BUILD_DIR/_deps" ]; then
    CMAKE_EXTRA+=(-DFETCHCONTENT_FULLY_DISCONNECTED=ON)
fi
cmake -S "$ROOT/devilkings-fork" -B "$BUILD_DIR" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    "${CMAKE_EXTRA[@]}"

cmake --build "$BUILD_DIR" --target \
    ps2_analyzer ps2_recomp ps2_runtime ps2x_tests ShinobiMetal4SmokeTest ShinobiLauncher \
    -j "$NCPU"

echo "==> Step 3/3: Staging PCSX2 Metal GS bridge and launcher_assets into ShinobiLauncher.app"
APP_DIR="$BUILD_DIR/ps2xRuntime/ShinobiLauncher.app"
mkdir -p "$APP_DIR/Contents/Frameworks" "$APP_DIR/Contents/Resources"
cp -f "$ROOT/build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib" "$APP_DIR/Contents/Frameworks/"
rm -rf "$APP_DIR/Contents/Frameworks/resources"
cp -R "$ROOT/build/macos/pcsx2-gs-bridge/resources" "$APP_DIR/Contents/Frameworks/resources"
rm -rf "$APP_DIR/Contents/Resources/launcher_assets"
cp -R "$ROOT/launcher_assets" "$APP_DIR/Contents/Resources/launcher_assets"

echo "==> Build complete!"
echo "    Launcher app: $APP_DIR"
echo "    Metal GS dylib: $ROOT/build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib"
echo "    Smoke test:     MTL_DEBUG_LAYER=1 $BUILD_DIR/ps2xRuntime/ShinobiMetal4SmokeTest --bridge $ROOT/build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib"

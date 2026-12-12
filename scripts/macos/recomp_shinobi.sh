#!/usr/bin/env bash
# LOCAL PATCH (macOS Metal 4): BYOD Shinobi (PS2, USA, SLUS-20459) recompilation pipeline for Apple Silicon.
# Given a path to your own Shinobi (USA) disc image (.iso/.7z) or extracted game/SLUS_204.59 ELF:
#   1. Runs ps2_analyzer on game/SLUS_204.59 -> build/shinobi.toml
#   2. Runs ps2_recomp -> devilkings-fork/ps2xRuntime/src/runner/ (gitignored)
#   3. Applies Shinobi hooks (scripts/runner_patches.py, patch_mmi_shuffles.py, patch_vu0_mac.py)
#   4. Compiles ps2EntryRunner natively for Apple Silicon ARM64 with zero OpenGL (Metal 4 + PCSX2 Metal GS)
#   5. Stages ps2EntryRunner into ShinobiLauncher.app/Contents/MacOS/
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD_DIR="$ROOT/devilkings-fork/out/build-macos"
RUNNER_DIR="$ROOT/devilkings-fork/ps2xRuntime/src/runner"
ELF_PATH="${1:-$ROOT/game/SLUS_204.59}"
TOML_PATH="$ROOT/build/shinobi.toml"
NCPU="$(sysctl -n hw.ncpu)"

if [ ! -f "$ELF_PATH" ]; then
    echo "ERROR: SLUS_204.59 not found at: $ELF_PATH" >&2
    echo "Usage: $0 [path/to/SLUS_204.59]" >&2
    exit 1
fi

echo "==> Step 1/5: Analyzing $ELF_PATH"
mkdir -p "$ROOT/build" "$RUNNER_DIR"
"$BUILD_DIR/ps2xAnalyzer/ps2_analyzer" "$ELF_PATH" "$TOML_PATH"
sed -i '' "s|output = \".*\"|output = \"$RUNNER_DIR/\"|" "$TOML_PATH"

echo "==> Step 2/5: Recompiling PS2 MIPS R5900 -> C++ into $RUNNER_DIR"
"$BUILD_DIR/ps2xRecomp/ps2_recomp" "$TOML_PATH"

echo "==> Step 3/5: Applying Shinobi runner patches"
python3 "$ROOT/scripts/patch_mmi_shuffles.py" "$RUNNER_DIR"
python3 "$ROOT/scripts/patch_vu0_mac.py" "$RUNNER_DIR"
python3 "$ROOT/scripts/runner_patches.py" "$RUNNER_DIR"

VU1_CAPTURE_DIR="${PS2X_VU1_CAPTURE:-$ROOT/build/vu1_capture}"
if [ -d "$VU1_CAPTURE_DIR" ] && compgen -G "$VU1_CAPTURE_DIR/*.bin" > /dev/null; then
    echo "==> Step 3b/5: Translating captured VU1 microprograms from $VU1_CAPTURE_DIR"
    python3 "$ROOT/devilkings-fork/ps2xRuntime/tools/vu1rec.py" --prune "$RUNNER_DIR/vu1" "$VU1_CAPTURE_DIR"/*.bin
fi

echo "==> Step 4/5: Building native ARM64 Metal 4 ps2EntryRunner (unity batching, -j $NCPU)"
cmake -S "$ROOT/devilkings-fork" -B "$BUILD_DIR" \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON \
    -DPS2X_ENABLE_RUNNER_UNITY_BUILD=ON \
    -DPS2X_RUNNER_UNITY_BUILD_BATCH_SIZE=64
cmake --build "$BUILD_DIR" --target ps2EntryRunner -j "$NCPU"

echo "==> Step 5/5: Staging ps2EntryRunner into ShinobiLauncher.app"
APP_MACOS="$BUILD_DIR/ps2xRuntime/ShinobiLauncher.app/Contents/MacOS"
if [ -d "$APP_MACOS" ]; then
    cp -f "$BUILD_DIR/ps2xRuntime/ps2EntryRunner" "$APP_MACOS/ps2EntryRunner"
fi

echo "==> Done! Launch with:"
echo "    PS2X_RENDERER=pcsx2 PS2X_PCSX2_RENDERER=metal PS2X_PCSX2_SCALE=3 \\"
echo "    PS2X_PCSX2_GS_BRIDGE=\"$ROOT/build/macos/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib\" \\"
echo "      \"$BUILD_DIR/ps2xRuntime/ps2EntryRunner\" \"$ELF_PATH\""

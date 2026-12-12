#!/usr/bin/env bash
# LOCAL PATCH (macOS Metal): Build librrv-pcsx2-gs-bridge.dylib + Metal .metallib shaders natively for macOS ARM64.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BRIDGE_DIR="$ROOT/third_party/pcsx2-gs-bridge"
PINNED_REV="$(tr -d ' \r\n' < "$BRIDGE_DIR/PINNED_REVISION")"
PCSX2_SRC="${PCSX2_SRC:-$ROOT/build/pcsx2-2.8.2}"
PCSX2_BUILD="${PCSX2_BUILD:-$ROOT/build/pcsx2-gs-bridge-macos}"
METAL_RES_DIR="$PCSX2_BUILD/metal-resources"
STAGE_DIR="$ROOT/build/macos/pcsx2-gs-bridge"

echo "==> PCSX2 pinned revision: $PINNED_REV"

if [ ! -d "$PCSX2_SRC/.git" ]; then
    mkdir -p "$PCSX2_SRC"
    git -C "$PCSX2_SRC" init
    git -C "$PCSX2_SRC" remote add origin https://github.com/PCSX2/pcsx2.git
    git -C "$PCSX2_SRC" fetch --depth 1 origin "$PINNED_REV"
    git -C "$PCSX2_SRC" checkout FETCH_HEAD
fi

echo "==> Ensuring Shinobi GS bridge patches are applied"
for patch in \
    "$BRIDGE_DIR/patches/GSRenderer-snapshot-4k8k.patch" \
    "$BRIDGE_DIR/patches/GSTextureReplacements-bridge-serial.patch" \
    "$BRIDGE_DIR/patches/GS-bridge-localmem-and-tc.patch"; do
    if git -C "$PCSX2_SRC" apply --check "$patch" 2>/dev/null; then
        git -C "$PCSX2_SRC" apply "$patch"
        echo "    Applied $(basename "$patch")"
    else
        echo "    Already applied: $(basename "$patch")"
    fi
done

echo "==> Compiling PCSX2 native Metal shaders (.metallib)"
mkdir -p "$METAL_RES_DIR"
METAL_DIR="$PCSX2_SRC/pcsx2/GS/Renderers/Metal"
SHADERS=(
    cas.metal
    convert.metal
    fxaa.metal
    interlace.metal
    merge.metal
    misc.metal
    present.metal
    tfx.metal
)

compile_metallib() {
    local std="$1"
    local triple="$2"
    local name="$3"
    if [ "${FORCE_REBUILD_METALLIB:-0}" != "1" ] && [ -s "$METAL_RES_DIR/${name}.metallib" ]; then
        echo "    Up-to-date: ${name}.metallib"
        return 0
    fi
    local air_dir="$METAL_RES_DIR/air-$name"
    mkdir -p "$air_dir"
    local airs=()
    for s in "${SHADERS[@]}"; do
        local out="$air_dir/${s}.air"
        xcrun metal -ffast-math -std="$std" -target "$triple" -I "$METAL_DIR" -o "$out" -c "$METAL_DIR/$s"
        airs+=("$out")
    done
    xcrun metallib -o "$METAL_RES_DIR/${name}.metallib" "${airs[@]}"
    echo "    Built ${name}.metallib"
}

compile_metallib macos-metal2.0 air64-apple-macos10.13 default
compile_metallib macos-metal2.2 air64-apple-macos10.15 Metal22
compile_metallib macos-metal2.3 air64-apple-macos11.0  Metal23

# Append bridge subdirectory to a clean local CMakeLists hook if not already present.
if ! grep -q "RRV_PCSX2_GS_BRIDGE_DIR" "$PCSX2_SRC/CMakeLists.txt"; then
    cat >> "$PCSX2_SRC/CMakeLists.txt" <<'EOF'

if(RRV_PCSX2_GS_BRIDGE_DIR)
	add_subdirectory("${RRV_PCSX2_GS_BRIDGE_DIR}" pcsx2-gs-bridge)
endif()
EOF
fi

BREW_PREFIX="$(brew --prefix 2>/dev/null || echo /opt/homebrew)"
echo "==> Configuring PCSX2 GS bridge (Metal-only, ARM64)"
cmake -S "$PCSX2_SRC" -B "$PCSX2_BUILD" \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_OSX_ARCHITECTURES=arm64 \
    -DCMAKE_PREFIX_PATH="$BREW_PREFIX" \
    -DCMAKE_DISABLE_FIND_PACKAGE_FFMPEG=TRUE \
    -UFFMPEG_INCLUDE_DIRS \
    -UFFMPEG_FOUND \
    -DENABLE_QT_UI=OFF \
    -DENABLE_TESTS=OFF \
    -DENABLE_GSRUNNER=OFF \
    -DUSE_VULKAN=OFF \
    -DUSE_OPENGL=OFF \
    -DDISABLE_ADVANCE_SIMD=ON \
    -DRRV_PCSX2_GS_BRIDGE_DIR="$BRIDGE_DIR" \
    -DRRV_PCSX2_GS_METAL_RESOURCE_DIR="$METAL_RES_DIR"

echo "==> Building librrv-pcsx2-gs-bridge.dylib"
cmake --build "$PCSX2_BUILD" --target rrv-pcsx2-gs-bridge -j "$(sysctl -n hw.ncpu)"

mkdir -p "$STAGE_DIR"
cp -f "$PCSX2_BUILD/pcsx2-gs-bridge/librrv-pcsx2-gs-bridge.dylib" "$STAGE_DIR/"
rm -rf "$STAGE_DIR/resources"
cp -R "$PCSX2_BUILD/pcsx2-gs-bridge/resources" "$STAGE_DIR/resources"

echo "==> Done! Staged at: $STAGE_DIR/librrv-pcsx2-gs-bridge.dylib"
ls -lh "$STAGE_DIR/librrv-pcsx2-gs-bridge.dylib" "$STAGE_DIR/resources/"*.metallib

// LOCAL PATCH (macOS Metal 4): Standalone Metal 4 presenter + PCSX2 native Metal GS bridge validation smoke test.
// Verifies:
//   1. MTL4Compiler MSL compilation, MTL4RenderPipelineDescriptor, MTL4ComputePipelineDescriptor,
//      MTL4ArgumentTable, MTLResidencySet, staging buffer -> private texture copy, and CAMetalLayer presentation
//      with Metal API validation enabled (MTL_DEBUG_LAYER=1).
//   2. Optional (--bridge <dylib> or PS2X_PCSX2_GS_BRIDGE): dlopen of librrv-pcsx2-gs-bridge.dylib, ABI v5 check,
//      PCSX2 native GSDeviceMTL initialization, Metal shader library load, VSync, GPU snapshot readback,
//      4 MiB VRAM snapshot/restore, and presentation of the PCSX2 Metal frame through the Metal 4 presenter.
#import <AppKit/AppKit.h>
#import <QuartzCore/CAMetalLayer.h>

#include "runtime/macos/ps2_metal4_presenter.h"
#include "rrv_pcsx2_gs_bridge.h"

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <string>
#include <vector>

static int testPcsx2MetalBridge(const char *dylibPath, ps2x::metal4::Metal4Presenter &presenter)
{
    std::fprintf(stderr, "[metal4-smoke] Loading PCSX2 Metal GS bridge: %s\n", dylibPath);
    void *lib = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL);
    if (!lib)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: dlopen failed: %s\n", dlerror());
        return 10;
    }

    auto fnVersion = reinterpret_cast<uint32_t (*)()>(dlsym(lib, "rrv_pcsx2_gs_bridge_version"));
    auto fnCreate = reinterpret_cast<RrvPcsx2GsBridge *(*)(const RrvPcsx2GsBridgeConfig *, RrvPcsx2GsBridgeCapabilities *, char *, uint32_t)>(
        dlsym(lib, "rrv_pcsx2_gs_bridge_create"));
    auto fnDestroy = reinterpret_cast<void (*)(RrvPcsx2GsBridge *)>(dlsym(lib, "rrv_pcsx2_gs_bridge_destroy"));
    auto fnVsync = reinterpret_cast<int (*)(RrvPcsx2GsBridge *, const RrvPcsx2GsPrivRegs, uint64_t, uint32_t, char *, uint32_t)>(
        dlsym(lib, "rrv_pcsx2_gs_bridge_vsync"));
    auto fnSnapshot = reinterpret_cast<int (*)(RrvPcsx2GsBridge *, RrvPcsx2GsBridgeFrame *, char *, uint32_t)>(
        dlsym(lib, "rrv_pcsx2_gs_bridge_snapshot"));
    auto fnSnapVram = reinterpret_cast<int (*)(RrvPcsx2GsBridge *, uint8_t *, uint32_t, char *, uint32_t)>(
        dlsym(lib, "rrv_pcsx2_gs_bridge_snapshot_local_memory"));
    auto fnRestoreVram = reinterpret_cast<int (*)(RrvPcsx2GsBridge *, const uint8_t *, uint32_t, char *, uint32_t)>(
        dlsym(lib, "rrv_pcsx2_gs_bridge_restore_local_memory"));

    if (!fnVersion || !fnCreate || !fnDestroy || !fnVsync || !fnSnapshot || !fnSnapVram || !fnRestoreVram)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: missing required ABI v5 bridge symbols\n");
        dlclose(lib);
        return 11;
    }

    const uint32_t ver = fnVersion();
    if (ver != RRV_PCSX2_GS_BRIDGE_ABI_VERSION)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: ABI version %u != expected %u\n", ver, RRV_PCSX2_GS_BRIDGE_ABI_VERSION);
        dlclose(lib);
        return 12;
    }

    // Match Shinobi's hardware GS settings (RR5-specific hacks off, native Metal).
    setenv("RRV_PCSX2_GS_METAL_TEXTURE_INSIDE_RT", "0", 1);
    setenv("RRV_PCSX2_GS_CPU_SPRITE_BW", "0", 1);
    setenv("RRV_PCSX2_GS_PALTEX", "0", 1);
    setenv("RRV_PCSX2_GS_FULL_DOF_NATIVE", "0", 1);
    setenv("RRV_PCSX2_GS_FULL_LARGE_ST", "0", 1);
    setenv("RRV_PCSX2_GS_FULL_SCALE", "2", 1);

    RrvPcsx2GsBridgeConfig cfg{};
    cfg.struct_size = sizeof(cfg);
    cfg.snapshot_width = 640;
    cfg.snapshot_height = 448;
    cfg.gs_render_mode = RRV_PCSX2_GS_RENDER_MODE_FULL_FRAME;
    cfg.presentation_mode = RRV_PCSX2_GS_PRESENTATION_LEGACY_CPU_SNAPSHOT;
    cfg.renderer_kind = RRV_PCSX2_GS_RENDERER_METAL;

    RrvPcsx2GsBridgeCapabilities caps{};
    caps.struct_size = sizeof(caps);

    char err[512] = {};
    RrvPcsx2GsBridge *bridge = fnCreate(&cfg, &caps, err, sizeof(err));
    if (!bridge)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: bridge create failed: %s\n", err);
        dlclose(lib);
        return 13;
    }

    std::fprintf(stderr, "[metal4-smoke] Bridge active: renderer=%s kind=%u caps=0x%x\n",
                 caps.renderer_name ? caps.renderer_name : "unknown", caps.renderer_kind, caps.capability_flags);

    if (caps.renderer_kind != RRV_PCSX2_GS_RENDERER_METAL)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: expected Metal renderer (%u), got %u\n",
                     RRV_PCSX2_GS_RENDERER_METAL, caps.renderer_kind);
        fnDestroy(bridge);
        dlclose(lib);
        return 14;
    }

    // Verify 4 MiB GS local memory snapshot & restore round-trip.
    std::vector<uint8_t> vram(RRV_PCSX2_GS_BRIDGE_LOCAL_MEMORY_BYTES, 0u);
    if (!fnSnapVram(bridge, vram.data(), static_cast<uint32_t>(vram.size()), err, sizeof(err)))
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: snapshot_local_memory failed: %s\n", err);
        fnDestroy(bridge);
        dlclose(lib);
        return 15;
    }
    if (!fnRestoreVram(bridge, vram.data(), static_cast<uint32_t>(vram.size()), err, sizeof(err)))
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: restore_local_memory failed: %s\n", err);
        fnDestroy(bridge);
        dlclose(lib);
        return 16;
    }

    // Submit 2 VSync fields with standard 640x448 NTSC display registers and crimson BGCOLOR.
    RrvPcsx2GsPrivRegs regs{};
    regs[0] = 0x0000000000000061ull; // PMODE: EN1=1, CRTMD=1, ALP=0
    regs[2] = 0x0000000000000001ull; // SMODE2: INT=1
    regs[7] = (10ull << 9);          // DISPFB1: FBP=0, FBW=10 (640px), PSM=0 (CT32)
    regs[8] = (static_cast<uint64_t>(640 * 4 - 1) << 32) | (static_cast<uint64_t>(447) << 44) | (3ull << 23); // DISPLAY1
    regs[14] = 0x00000000002010A0ull; // BGCOLOR: R=0xA0, G=0x10, B=0x20

    for (uint64_t field = 1; field <= 2; ++field)
    {
        if (!fnVsync(bridge, regs, field, static_cast<uint32_t>(field & 1u), err, sizeof(err)))
        {
            std::fprintf(stderr, "[metal4-smoke] FAIL: vsync(%llu) failed: %s\n",
                         static_cast<unsigned long long>(field), err);
            fnDestroy(bridge);
            dlclose(lib);
            return 17;
        }
    }

    RrvPcsx2GsBridgeFrame snap{};
    snap.struct_size = sizeof(snap);
    if (!fnSnapshot(bridge, &snap, err, sizeof(err)) || !snap.rgba || snap.width == 0 || snap.height == 0)
    {
        std::fprintf(stderr, "[metal4-smoke] FAIL: snapshot failed: %s\n", err);
        fnDestroy(bridge);
        dlclose(lib);
        return 18;
    }

    std::fprintf(stderr, "[metal4-smoke] PCSX2 Metal GS snapshot OK: %ux%u (seq=%llu)\n",
                 snap.width, snap.height, static_cast<unsigned long long>(snap.sequence));

    // Present the real PCSX2 Metal GS frame through our Metal 4 presenter!
    ps2x::metal4::PresentParams p{};
    p.rgba = snap.rgba;
    p.width = snap.width;
    p.height = snap.height;
    p.frameFresh = true;
    p.filterMode = 0;
    p.fxaa = true;
    p.sharpen = 0.35f;
    p.vsync = false;
    presenter.present(p);

    fnDestroy(bridge);
    dlclose(lib);
    std::fprintf(stderr, "[metal4-smoke] PASS: PCSX2 native Metal GS bridge -> Metal 4 presenter round-trip succeeded.\n");
    return 0;
}

int main(int argc, char **argv)
{
    @autoreleasepool
    {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];

        const char *bridgePath = std::getenv("PS2X_PCSX2_GS_BRIDGE");
        for (int i = 1; i + 1 < argc; ++i)
        {
            if (std::strcmp(argv[i], "--bridge") == 0)
                bridgePath = argv[i + 1];
        }

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.bounds = CGRectMake(0, 0, 640, 448);

        ps2x::metal4::Metal4Presenter presenter;
        if (!presenter.initialize((__bridge void *)layer, 640, 448))
        {
            std::fprintf(stderr, "[metal4-smoke] FAIL: presenter.initialize returned false\n");
            return 1;
        }
        if (!presenter.supportsMetal4())
        {
            std::fprintf(stderr, "[metal4-smoke] FAIL: Metal 4 not active\n");
            return 2;
        }

        // Synthesize a 640x448 test checkerboard frame and exercise Plain, Scanlines, and CRT modes.
        std::vector<uint8_t> frame(640u * 448u * 4u, 255u);
        for (uint32_t y = 0; y < 448; ++y)
        {
            for (uint32_t x = 0; x < 640; ++x)
            {
                const size_t idx = (static_cast<size_t>(y) * 640u + x) * 4u;
                const bool chk = ((x / 32u) ^ (y / 32u)) & 1u;
                frame[idx + 0] = chk ? 220 : 30;
                frame[idx + 1] = chk ? 40 : 45;
                frame[idx + 2] = chk ? 50 : 180;
                frame[idx + 3] = 255;
            }
        }

        for (int mode = 0; mode <= 2; ++mode)
        {
            ps2x::metal4::PresentParams p{};
            p.rgba = frame.data();
            p.width = 640;
            p.height = 448;
            p.frameFresh = (mode == 0);
            p.filterMode = mode;
            p.fxaa = (mode == 0);
            p.sharpen = (mode == 0) ? 0.5f : 0.0f;
            p.vsync = false;
            presenter.present(p);
        }

        // Exercise Metal 4 optical-flow compute frame generation (2 shifted frames -> interpolated t=0.5 + HUD overlay)
        std::vector<uint8_t> frame2(640u * 448u * 4u, 255u);
        for (uint32_t y = 0; y < 448; ++y)
        {
            for (uint32_t x = 0; x < 640; ++x)
            {
                const size_t idx = (static_cast<size_t>(y) * 640u + x) * 4u;
                const bool chk = (((x + 8u) / 32u) ^ (y / 32u)) & 1u;
                frame2[idx + 0] = chk ? 220 : 30;
                frame2[idx + 1] = chk ? 40 : 45;
                frame2[idx + 2] = chk ? 50 : 180;
                frame2[idx + 3] = 255;
            }
        }
        std::vector<uint8_t> overlay(640u * 448u * 4u, 0u);
        for (uint32_t y = 8; y < 32; ++y)
            for (uint32_t x = 8; x < 160; ++x)
            {
                const size_t idx = (static_cast<size_t>(y) * 640u + x) * 4u;
                overlay[idx + 0] = 0;
                overlay[idx + 1] = 180;
                overlay[idx + 2] = 0;
                overlay[idx + 3] = 180;
            }
        {
            ps2x::metal4::PresentParams p{};
            p.rgba = frame.data();
            p.width = 640;
            p.height = 448;
            p.frameFresh = true;
            p.frameGen = true;
            p.frameGenCut = true;
            p.frameGenT = 1.0f;
            p.vsync = false;
            presenter.present(p);

            p.rgba = frame2.data();
            p.frameGenCut = false;
            p.frameGenT = 0.5f;
            p.overlayRgba = overlay.data();
            p.overlayWidth = 640;
            p.overlayHeight = 448;
            p.overlayVisible = true;
            presenter.present(p);
        }

        int rc = 0;
        if (bridgePath && *bridgePath)
            rc = testPcsx2MetalBridge(bridgePath, presenter);

        presenter.shutdown();
        if (rc == 0)
            std::fprintf(stderr, "[metal4-smoke] PASS: Metal 4 presenter compiled MSL, built PSOs, uploaded private texture, and presented frames cleanly.\n");
        return rc;
    }
}

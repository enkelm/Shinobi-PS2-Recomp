// SPDX-License-Identifier: GPL-3.0-or-later
//
// macOS-only validation for the portable bridge ABI. This is intentionally the
// only bridge source that validates Objective-C/Metal types; callers pass the
// SDL-created view/layer as opaque handles and retain them through bridge
// destruction. This adapter creates no application, window, or view.

#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "rrv_pcsx2_gs_bridge.h"

#include "GS/GS.h"
#include "GS/Renderers/Common/GSDevice.h"
#include "GS/Renderers/Common/GSRenderer.h"
#include "GS/Renderers/Metal/GSDeviceMTL.h"
#include "GS/Renderers/Metal/GSTextureMTL.h"

#include <algorithm>
#include <array>
#include <cstdarg>
#include <cstdio>
#include <mutex>
#include <optional>

namespace
{
// PCSX2 exposes one process-global GS. Keep one pending preparation receipt;
// the flag alone must not let a caller bypass main-thread validation.
std::mutex s_preparation_mutex;
std::optional<RrvPcsx2GsBridgeSurface> s_prepared_surface;

void SetError(char* destination, uint32_t capacity, const char* format, ...)
{
    if (!destination || capacity == 0u)
        return;
    va_list args;
    va_start(args, format);
    std::vsnprintf(destination, capacity, format, args);
    va_end(args);
    destination[capacity - 1u] = '\0';
}
}

extern "C" int rrv_pcsx2_gs_bridge_validate_macos_surface(
    void* native_view, void* native_layer, char* error, uint32_t error_capacity)
{
    @autoreleasepool
    {
        id view = (__bridge id)native_view;
        id layer = (__bridge id)native_layer;
        if (!view || ![view isKindOfClass:[NSView class]])
        {
            SetError(error, error_capacity, "direct presentation native_view is not an NSView");
            return 0;
        }
        if (!layer || ![layer isKindOfClass:[CAMetalLayer class]])
        {
            SetError(error, error_capacity,
                     "direct presentation native_layer is not a CAMetalLayer");
            return 0;
        }
        return 1;
    }
}

extern "C" int rrv_pcsx2_gs_bridge_is_macos_main_thread()
{
    return [NSThread isMainThread] ? 1 : 0;
}

extern "C" int rrv_pcsx2_gs_bridge_prepare_owner_surface(
    RrvPcsx2GsBridgeSurface* surface, char* error, uint32_t error_capacity)
{
    @autoreleasepool
    {
        if (![NSThread isMainThread] || !surface ||
            surface->struct_size < sizeof(*surface) ||
            surface->kind != RRV_PCSX2_GS_SURFACE_MACOS_VIEW_METAL_LAYER ||
            (surface->flags & (RRV_PCSX2_GS_SURFACE_FLAG_CALLER_OWNS_HANDLES |
                               RRV_PCSX2_GS_SURFACE_FLAG_MAIN_THREAD_PREPARED)) !=
                (RRV_PCSX2_GS_SURFACE_FLAG_CALLER_OWNS_HANDLES |
                 RRV_PCSX2_GS_SURFACE_FLAG_MAIN_THREAD_PREPARED))
        {
            SetError(error, error_capacity, "GS owner surface requires SDL preparation on main");
            return 0;
        }
        if (!rrv_pcsx2_gs_bridge_validate_macos_surface(
                surface->native_view, surface->native_layer, error, error_capacity))
            return 0;
        NSView* view = (__bridge NSView*)surface->native_view;
        if ([view layer] != (__bridge CAMetalLayer*)surface->native_layer)
        {
            SetError(error, error_capacity, "GS owner surface layer is not attached to the SDL view");
            return 0;
        }
        surface->flags |= RRV_PCSX2_GS_SURFACE_FLAG_OWNER_THREAD;
        std::lock_guard<std::mutex> lock(s_preparation_mutex);
        s_prepared_surface = *surface;
        return 1;
    }
}

extern "C" int rrv_pcsx2_gs_bridge_consume_owner_surface(
    const RrvPcsx2GsBridgeSurface* surface, char* error, uint32_t error_capacity)
{
    std::lock_guard<std::mutex> lock(s_preparation_mutex);
    if (!s_prepared_surface ||
        s_prepared_surface->native_view != surface->native_view ||
        s_prepared_surface->native_layer != surface->native_layer ||
        s_prepared_surface->width_pixels != surface->width_pixels ||
        s_prepared_surface->height_pixels != surface->height_pixels ||
        s_prepared_surface->backing_scale != surface->backing_scale)
    {
        SetError(error, error_capacity, "GS owner surface has no matching main-thread preparation");
        return 0;
    }
    s_prepared_surface.reset();
    return 1;
}

extern "C" void rrv_pcsx2_gs_bridge_owner_command(
    RrvPcsx2GsBridgeOwnerCommand command, void* context)
{
    @autoreleasepool
    {
        if (command)
            command(context);
    }
}

extern "C" int rrv_pcsx2_gs_bridge_pump_main_thread()
{
    if (![NSThread isMainThread])
        return 0;
    @autoreleasepool
    {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.001, true);
    }
    return 1;
}

namespace
{
// Zero-copy GPU-to-GPU Metal texture ring shared with Metal4Presenter on the same Apple Silicon MTLDevice.
// 6 slots ensures PCSX2's GS worker never overwrites a slot still referenced by the presenter or frame generator.
constexpr size_t kZeroCopyRingSize = 6u;

struct ZeroCopyMetalRing
{
    id<MTLDevice> device = nil;
    id<MTLSharedEvent> sharedEvent = nil;
    std::array<id<MTLTexture>, kZeroCopyRingSize> textures = {nil, nil, nil, nil, nil, nil};
    uint32_t width = 0;
    uint32_t height = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    uint64_t sequence = 0;

    void releaseAll()
    {
        for (size_t i = 0; i < kZeroCopyRingSize; ++i)
        {
            if (textures[i])
            {
                [textures[i] release];
                textures[i] = nil;
            }
        }
        width = 0;
        height = 0;
        format = MTLPixelFormatInvalid;
    }

    void resetDevice(id<MTLDevice> newDev)
    {
        releaseAll();
        if (sharedEvent)
        {
            [sharedEvent release];
            sharedEvent = nil;
        }
        if (device)
        {
            [device release];
            device = nil;
        }
        if (newDev)
        {
            device = [newDev retain];
            sharedEvent = [newDev newSharedEvent];
            sharedEvent.label = @"ShinobiZeroCopyGSBridgeEvent";
        }
    }

    id<MTLTexture> acquireSlot(id<MTLDevice> dev, uint32_t w, uint32_t h, MTLPixelFormat fmt, size_t &outSlot)
    {
        if (dev != device || !sharedEvent)
            resetDevice(dev);
        if (!device || !sharedEvent)
            return nil;
        if (width != w || height != h || format != fmt)
        {
            releaseAll();
            MTLTextureDescriptor* desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                                            width:w
                                                                                           height:h
                                                                                        mipmapped:NO];
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead;
            for (size_t i = 0; i < kZeroCopyRingSize; ++i)
            {
                textures[i] = [device newTextureWithDescriptor:desc];
                textures[i].label = [NSString stringWithFormat:@"ShinobiZeroCopyGS_%zu", i];
                if (!textures[i])
                {
                    releaseAll();
                    return nil;
                }
            }
            width = w;
            height = h;
            format = fmt;
        }
        outSlot = static_cast<size_t>(sequence % kZeroCopyRingSize);
        return textures[outSlot];
    }
};

ZeroCopyMetalRing& zeroCopyRing()
{
    static ZeroCopyMetalRing* s_ring = new ZeroCopyMetalRing();
    return *s_ring;
}
}

extern "C" int rrv_pcsx2_gs_bridge_snapshot_metal(
    RrvPcsx2GsBridge* bridge, RrvPcsx2GsBridgeMetalFrame* frame,
    char* error, uint32_t error_capacity)
{
    if (!bridge || !frame || frame->struct_size < sizeof(RrvPcsx2GsBridgeMetalFrame))
    {
        SetError(error, error_capacity, "bridge/frame is null or metal frame struct is too small");
        return 0;
    }
    if (!g_gs_device || g_gs_device->GetRenderAPI() != RenderAPI::Metal)
    {
        SetError(error, error_capacity, "PCSX2 GS device is not Metal");
        return 0;
    }
    GSTexture* const current = g_gs_device->GetCurrent();
    if (!current)
    {
        SetError(error, error_capacity, "PCSX2 Metal GS has no current merged target yet");
        return 0;
    }

    @autoreleasepool
    {
        GSDeviceMTL* const mtlDev = static_cast<GSDeviceMTL*>(g_gs_device.get());
        GSTextureMTL* const srcGsTex = static_cast<GSTextureMTL*>(current);
        id<MTLTexture> srcTex = srcGsTex->GetTexture();
        if (!srcTex || !mtlDev->m_dev.dev || !mtlDev->m_queue)
        {
            SetError(error, error_capacity, "PCSX2 Metal GS texture or command queue is null");
            return 0;
        }

        const uint32_t w = std::min<uint32_t>(static_cast<uint32_t>(current->GetWidth()),
                                              static_cast<uint32_t>(srcTex.width));
        const uint32_t h = std::min<uint32_t>(static_cast<uint32_t>(current->GetHeight()),
                                              static_cast<uint32_t>(srcTex.height));
        if (w == 0u || h == 0u)
        {
            SetError(error, error_capacity, "PCSX2 Metal GS current target has zero size");
            return 0;
        }

        // Commit PCSX2's pending render command buffer cleanly without waiting on the CPU.
        mtlDev->FlushEncoders();

        auto& ring = zeroCopyRing();
        size_t slot = 0;
        id<MTLTexture> dstTex = ring.acquireSlot(mtlDev->m_dev.dev, w, h, srcTex.pixelFormat, slot);
        if (!dstTex || !ring.sharedEvent)
        {
            SetError(error, error_capacity, "failed to allocate zero-copy Metal ring texture");
            return 0;
        }

        // Submit a tiny GPU-only blit on the exact same MTLCommandQueue (strict FIFO after PCSX2's render pass)
        // and signal the MTLSharedEvent for Metal4Presenter's MTL4CommandQueue to wait on with zero CPU stall.
        id<MTLCommandBuffer> blitCmd = [mtlDev->m_queue commandBuffer];
        if (!blitCmd)
        {
            SetError(error, error_capacity, "failed to allocate Metal blit command buffer");
            return 0;
        }
        blitCmd.label = @"ShinobiZeroCopyGSBlit";
        id<MTLBlitCommandEncoder> blit = [blitCmd blitCommandEncoder];
        blit.label = @"ShinobiZeroCopyGSCopy";
        [blit copyFromTexture:srcTex
                  sourceSlice:0
                  sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0)
                   sourceSize:MTLSizeMake(w, h, 1)
                    toTexture:dstTex
             destinationSlice:0
             destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit endEncoding];

        const uint64_t nextVal = ++ring.sequence;
        [blitCmd encodeSignalEvent:ring.sharedEvent value:nextVal];
        [blitCmd commit];

        frame->width = w;
        frame->height = h;
        frame->sequence = nextVal;
        frame->mtl_texture = (void*)dstTex;
        frame->mtl_shared_event = (void*)ring.sharedEvent;
        frame->signal_value = nextVal;
        return 1;
    }
}

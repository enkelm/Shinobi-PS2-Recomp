// LOCAL PATCH (macOS Metal 4): Native Metal 4 presenter implementing Shinobi's presentation pipeline
// (AMD CAS sharpening, FXAA, Scanlines, CRT curvature + phosphor triads, HD movie composite, IMAX subtitle max-blend,
// and optical-flow frame generation) with zero OpenGL.
// Follows Apple GPTK 4 Metal 4 best practices:
//   - MTL4CommandQueue + reusable MTL4CommandBuffer + per-frame MTL4CommandAllocator (3 in-flight)
//   - MTLStorageModePrivate textures updated via staging buffer + MTL4ComputeCommandEncoder copyFromBuffer:toTexture:
//   - MTL4ArgumentTable + per-frame transient uniform ring buffer (no set*Bytes)
//   - Explicit MTLResidencySet attached to queue
//   - Queue-level presentation: waitForDrawable -> commit -> signalDrawable -> present
//   - Early debug labels on all Metal objects for gpucapture / gpudebug inspection
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>

#include "runtime/macos/ps2_metal4_presenter.h"

#include <algorithm>
#include <array>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>

namespace ps2x::metal4
{
    namespace
    {
        constexpr uint32_t kMaxInFlight = 3u;
        constexpr size_t kUniformRingBytes = 65536u;

        struct alignas(16) PresentUniforms
        {
            float srcRectUv[4];
            float dstRectNdc[4];
            float textureSize[2];
            float pictureUv[2];
            float screenStep[2];
            float sharpen;
            float dimAlpha;
            int32_t mode;
            int32_t fxaa;
            int32_t useBilinear;
            int32_t isSubtitlePass;
            float movieTexSize[2];
            int32_t isMovie;
            int32_t pad0;
        };

        struct alignas(16) FlowSearchUniforms
        {
            float outSize[2];
            float fullSize[2];
            int32_t hasCoarse;
            int32_t radius;
            float levelScale;
            float pad;
        };

        struct alignas(16) FlowInterpUniforms
        {
            float outSize[2];
            float t;
            float pad;
        };

        std::string loadShaderSource()
        {
            const char *candidates[] = {
                "ps2_metal4_shaders.metal",
                "devilkings-fork/ps2xRuntime/src/lib/macos/ps2_metal4_shaders.metal",
                "ps2xRuntime/src/lib/macos/ps2_metal4_shaders.metal",
                "../ps2xRuntime/src/lib/macos/ps2_metal4_shaders.metal",
                "../../devilkings-fork/ps2xRuntime/src/lib/macos/ps2_metal4_shaders.metal",
            };
            std::error_code ec;
            for (const char *path : candidates)
            {
                if (std::filesystem::exists(path, ec))
                {
                    std::ifstream f(path, std::ios::binary);
                    std::ostringstream ss;
                    ss << f.rdbuf();
                    if (!ss.str().empty())
                        return ss.str();
                }
            }
            // Fallback: check absolute compile-time path so development builds always locate the MSL source.
#ifdef PS2X_METAL4_SHADER_PATH
            if (std::filesystem::exists(PS2X_METAL4_SHADER_PATH, ec))
            {
                std::ifstream f(PS2X_METAL4_SHADER_PATH, std::ios::binary);
                std::ostringstream ss;
                ss << f.rdbuf();
                if (!ss.str().empty())
                    return ss.str();
            }
#endif
            return {};
        }

        id<MTLTexture> makePrivateTexture(id<MTLDevice> device, MTLPixelFormat fmt, uint32_t w, uint32_t h, NSString *label)
        {
            MTLTextureDescriptor *desc =
                [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt
                                                                   width:std::max(1u, w)
                                                                  height:std::max(1u, h)
                                                               mipmapped:NO];
            desc.storageMode = MTLStorageModePrivate;
            desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> tex = [device newTextureWithDescriptor:desc];
            tex.label = label;
            return tex;
        }

        id<MTLTexture> makePrivateRgbaTexture(id<MTLDevice> device, uint32_t w, uint32_t h, NSString *label)
        {
            return makePrivateTexture(device, MTLPixelFormatRGBA8Unorm, w, h, label);
        }
    }

    struct Metal4Presenter::Impl
    {
        id<MTLDevice> device = nil;
        CAMetalLayer *layer = nil;
        bool metal4 = false;

        // Metal 4 core objects
        id<MTL4CommandQueue> queue4 = nil;
        id<MTL4CommandBuffer> cmd4 = nil;
        id<MTL4Compiler> compiler4 = nil;
        id<MTL4ArgumentTable> argTable4 = nil;
        id<MTLResidencySet> residencySet = nil;
        std::array<id<MTL4CommandAllocator>, kMaxInFlight> allocators4 = {nil, nil, nil};
        std::array<id<MTLBuffer>, kMaxInFlight> uniformBuffers = {nil, nil, nil};
        std::array<id<MTLBuffer>, kMaxInFlight> stagingBuffers = {nil, nil, nil};
        std::array<size_t, kMaxInFlight> stagingCapacities = {0, 0, 0};

        // Synchronization (CPU <-> GPU frame pacing)
        id<MTLSharedEvent> frameEvent = nil;
        uint64_t frameCounter = 0;

        // Pipelines & samplers
        id<MTLLibrary> library = nil;
        id<MTLRenderPipelineState> presentPso = nil;
        id<MTLRenderPipelineState> subtitleMaxPso = nil;
        id<MTLRenderPipelineState> overlayPso = nil;
        id<MTLComputePipelineState> fgDownsamplePso = nil;
        id<MTLComputePipelineState> fgSearchPso = nil;
        id<MTLComputePipelineState> fgMedianPso = nil;
        id<MTLComputePipelineState> fgInterpPso = nil;
        id<MTLSamplerState> linearSampler = nil;
        id<MTLSamplerState> pointSampler = nil;

        // GPU-private textures
        id<MTLTexture> gameTex = nil;
        id<MTLTexture> gameTexPrev = nil;
        uint32_t gameW = 0, gameH = 0;
        std::vector<id<MTLTexture>> externalResidentTex;
        id<MTLTexture> movieTex = nil;
        uint32_t movieW = 0, movieH = 0;
        id<MTLTexture> overlayTex = nil;
        uint32_t overlayW = 0, overlayH = 0;

        // Optical-flow frame generation pyramid & flow buffers (Metal 4 compute)
        std::array<id<MTLTexture>, 4> fgLumaA = {nil, nil, nil, nil}; // 1/2, 1/4, 1/8, 1/16
        std::array<id<MTLTexture>, 4> fgLumaB = {nil, nil, nil, nil}; // 1/2, 1/4, 1/8, 1/16
        id<MTLTexture> fgFlowCoarse16 = nil; // 1/16 RGBA16Float
        id<MTLTexture> fgFlowCoarse = nil;   // 1/8 RGBA16Float
        id<MTLTexture> fgFlowFine = nil;     // 1/4 RGBA16Float
        id<MTLTexture> fgFlowSmooth = nil;   // 1/4 RGBA16Float (3x3 median filtered)
        id<MTLTexture> fgOutTex = nil;       // full-res interpolated RGBA8Unorm
        uint32_t fgW = 0, fgH = 0;
        bool fgHasPrev = false;
        bool fgHasPair = false;
        int lastDisplaySync = -1;

        uint32_t drawableW = 1280;
        uint32_t drawableH = 720;

        void rebuildResidencySet()
        {
            if (!residencySet || !queue4)
                return;
            [residencySet removeAllAllocations];
            for (uint32_t i = 0; i < kMaxInFlight; ++i)
            {
                if (uniformBuffers[i])
                    [residencySet addAllocation:uniformBuffers[i]];
                if (stagingBuffers[i])
                    [residencySet addAllocation:stagingBuffers[i]];
            }
            auto addTex = [&](id<MTLTexture> t) {
                if (t)
                    [residencySet addAllocation:t];
            };
            addTex(gameTex);
            addTex(gameTexPrev);
            for (id<MTLTexture> ext : externalResidentTex)
                addTex(ext);
            addTex(movieTex);
            addTex(overlayTex);
            for (int l = 0; l < 4; ++l)
            {
                addTex(fgLumaA[l]);
                addTex(fgLumaB[l]);
            }
            addTex(fgFlowCoarse16);
            addTex(fgFlowCoarse);
            addTex(fgFlowFine);
            addTex(fgFlowSmooth);
            addTex(fgOutTex);
            [residencySet commit];
        }

        void ensureExternalResident(id<MTLTexture> tex)
        {
            if (!tex)
                return;
            for (id<MTLTexture> existing : externalResidentTex)
            {
                if (existing == tex)
                    return;
            }
            if (externalResidentTex.size() >= 16u)
                externalResidentTex.clear();
            externalResidentTex.push_back(tex);
            rebuildResidencySet();
        }

        id<MTLBuffer> ensureStagingBuffer(uint32_t slot, size_t bytesNeeded)
        {
            if (stagingBuffers[slot] && stagingCapacities[slot] >= bytesNeeded)
                return stagingBuffers[slot];
            const size_t allocSize = std::max<size_t>(bytesNeeded, 4u * 1024u * 1024u);
            stagingBuffers[slot] = [device newBufferWithLength:allocSize options:MTLResourceStorageModeShared];
            stagingBuffers[slot].label = [NSString stringWithFormat:@"ShinobiStaging_%u", slot];
            stagingCapacities[slot] = allocSize;
            rebuildResidencySet();
            return stagingBuffers[slot];
        }

        bool ensureGameTexture(uint32_t w, uint32_t h)
        {
            if (w == 0 || h == 0)
                return false;
            if (gameTex && gameTexPrev && gameW == w && gameH == h)
                return true;
            gameTex = makePrivateRgbaTexture(device, w, h, @"ShinobiGameFrameB");
            gameTexPrev = makePrivateRgbaTexture(device, w, h, @"ShinobiGameFrameA");
            gameW = w;
            gameH = h;
            fgHasPrev = false;
            fgHasPair = false;
            rebuildResidencySet();
            return gameTex != nil && gameTexPrev != nil;
        }

        bool ensureFrameGenTextures(uint32_t w, uint32_t h)
        {
            if (w < 16 || h < 16)
                return false;
            if (fgOutTex && fgW == w && fgH == h)
                return true;
            const uint32_t w2 = std::max(1u, w / 2u), h2 = std::max(1u, h / 2u);
            const uint32_t w4 = std::max(1u, w / 4u), h4 = std::max(1u, h / 4u);
            const uint32_t w8 = std::max(1u, w / 8u), h8 = std::max(1u, h / 8u);
            const uint32_t w16 = std::max(1u, w / 16u), h16 = std::max(1u, h / 16u);
            const uint32_t lw[4] = {w2, w4, w8, w16};
            const uint32_t lh[4] = {h2, h4, h8, h16};
            for (int i = 0; i < 4; ++i)
            {
                fgLumaA[i] = makePrivateTexture(device, MTLPixelFormatRGBA16Float, lw[i], lh[i],
                                                [NSString stringWithFormat:@"ShinobiFGLumaA_%d", i]);
                fgLumaB[i] = makePrivateTexture(device, MTLPixelFormatRGBA16Float, lw[i], lh[i],
                                                [NSString stringWithFormat:@"ShinobiFGLumaB_%d", i]);
            }
            fgFlowCoarse16 = makePrivateTexture(device, MTLPixelFormatRGBA16Float, w16, h16, @"ShinobiFGFlowCoarse16");
            fgFlowCoarse = makePrivateTexture(device, MTLPixelFormatRGBA16Float, w8, h8, @"ShinobiFGFlowCoarse");
            fgFlowFine = makePrivateTexture(device, MTLPixelFormatRGBA16Float, w4, h4, @"ShinobiFGFlowFine");
            fgFlowSmooth = makePrivateTexture(device, MTLPixelFormatRGBA16Float, w4, h4, @"ShinobiFGFlowSmooth");
            fgOutTex = makePrivateRgbaTexture(device, w, h, @"ShinobiFGOutput");
            fgW = w;
            fgH = h;
            fgHasPrev = false;
            fgHasPair = false;
            rebuildResidencySet();
            return fgOutTex != nil && fgFlowCoarse16 != nil && fgFlowCoarse != nil && fgFlowFine != nil && fgFlowSmooth != nil;
        }

        bool ensureOverlayTexture(uint32_t w, uint32_t h)
        {
            if (w == 0 || h == 0)
                return false;
            if (overlayTex && overlayW == w && overlayH == h)
                return true;
            overlayTex = makePrivateRgbaTexture(device, w, h, @"ShinobiHudOverlay");
            overlayW = w;
            overlayH = h;
            rebuildResidencySet();
            return overlayTex != nil;
        }

        bool ensureMovieTexture(uint32_t w, uint32_t h)
        {
            if (w == 0 || h == 0)
                return false;
            if (movieTex && movieW == w && movieH == h)
                return true;
            movieTex = makePrivateRgbaTexture(device, w, h, @"ShinobiHDMovieFrame");
            movieW = w;
            movieH = h;
            rebuildResidencySet();
            return movieTex != nil;
        }

        bool buildMetal4Pipelines()
        {
            NSError *error = nil;
            MTL4CompilerDescriptor *compDesc = [[MTL4CompilerDescriptor alloc] init];
            compDesc.label = @"ShinobiMetal4Compiler";
            compiler4 = [device newCompilerWithDescriptor:compDesc error:&error];
            if (!compiler4)
            {
                std::fprintf(stderr, "[metal4] newCompilerWithDescriptor failed: %s\n",
                             error ? error.localizedDescription.UTF8String : "unknown");
                return false;
            }

            const std::string source = loadShaderSource();
            if (source.empty())
            {
                std::fprintf(stderr, "[metal4] could not locate ps2_metal4_shaders.metal\n");
                return false;
            }

            MTL4LibraryDescriptor *libDesc = [[MTL4LibraryDescriptor alloc] init];
            libDesc.name = @"ShinobiMetal4Shaders";
            libDesc.source = [NSString stringWithUTF8String:source.c_str()];
            library = [compiler4 newLibraryWithDescriptor:libDesc error:&error];
            if (!library)
            {
                std::fprintf(stderr, "[metal4] MSL compile failed: %s\n",
                             error ? error.localizedDescription.UTF8String : "unknown");
                return false;
            }

            auto makeFn = [&](NSString *name) -> MTL4LibraryFunctionDescriptor * {
                MTL4LibraryFunctionDescriptor *fn = [[MTL4LibraryFunctionDescriptor alloc] init];
                fn.library = library;
                fn.name = name;
                return fn;
            };

            // Main presentation PSO (BGRA8Unorm drawable, no blending)
            {
                MTL4RenderPipelineDescriptor *rp = [[MTL4RenderPipelineDescriptor alloc] init];
                rp.label = @"ShinobiPresentPSO";
                rp.vertexFunctionDescriptor = makeFn(@"shinobi_present_vs");
                rp.fragmentFunctionDescriptor = makeFn(@"shinobi_present_fs");
                rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                rp.colorAttachments[0].blendingState = MTL4BlendStateDisabled;
                presentPso = [compiler4 newRenderPipelineStateWithDescriptor:rp compilerTaskOptions:nil error:&error];
                if (!presentPso)
                {
                    std::fprintf(stderr, "[metal4] present PSO failed: %s\n",
                                 error ? error.localizedDescription.UTF8String : "unknown");
                    return false;
                }
            }

            // IMAX subtitle max-blend PSO (exact replacement for GL_MAX)
            {
                MTL4RenderPipelineDescriptor *rp = [[MTL4RenderPipelineDescriptor alloc] init];
                rp.label = @"ShinobiSubtitleMaxPSO";
                rp.vertexFunctionDescriptor = makeFn(@"shinobi_present_vs");
                rp.fragmentFunctionDescriptor = makeFn(@"shinobi_present_fs");
                rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                rp.colorAttachments[0].blendingState = MTL4BlendStateEnabled;
                rp.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
                rp.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOne;
                rp.colorAttachments[0].rgbBlendOperation = MTLBlendOperationMax;
                rp.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                rp.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorZero;
                rp.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                subtitleMaxPso = [compiler4 newRenderPipelineStateWithDescriptor:rp compilerTaskOptions:nil error:&error];
                if (!subtitleMaxPso)
                {
                    std::fprintf(stderr, "[metal4] subtitle PSO failed: %s\n",
                                 error ? error.localizedDescription.UTF8String : "unknown");
                    return false;
                }
            }

            // Premultiplied-alpha 2D HUD overlay PSO
            {
                MTL4RenderPipelineDescriptor *rp = [[MTL4RenderPipelineDescriptor alloc] init];
                rp.label = @"ShinobiHudOverlayPSO";
                rp.vertexFunctionDescriptor = makeFn(@"shinobi_present_vs");
                rp.fragmentFunctionDescriptor = makeFn(@"shinobi_overlay_fs");
                rp.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
                rp.colorAttachments[0].blendingState = MTL4BlendStateEnabled;
                rp.colorAttachments[0].sourceRGBBlendFactor = MTLBlendFactorOne;
                rp.colorAttachments[0].destinationRGBBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                rp.colorAttachments[0].rgbBlendOperation = MTLBlendOperationAdd;
                rp.colorAttachments[0].sourceAlphaBlendFactor = MTLBlendFactorOne;
                rp.colorAttachments[0].destinationAlphaBlendFactor = MTLBlendFactorOneMinusSourceAlpha;
                rp.colorAttachments[0].alphaBlendOperation = MTLBlendOperationAdd;
                overlayPso = [compiler4 newRenderPipelineStateWithDescriptor:rp compilerTaskOptions:nil error:&error];
                if (!overlayPso)
                {
                    std::fprintf(stderr, "[metal4] overlay PSO failed: %s\n",
                                 error ? error.localizedDescription.UTF8String : "unknown");
                    return false;
                }
            }

            // Optical-flow frame generation compute PSOs
            auto makeComputePso = [&](NSString *fnName, NSString *label) -> id<MTLComputePipelineState> {
                MTL4ComputePipelineDescriptor *cp = [[MTL4ComputePipelineDescriptor alloc] init];
                cp.label = label;
                cp.computeFunctionDescriptor = makeFn(fnName);
                NSError *cerr = nil;
                id<MTLComputePipelineState> pso =
                    [compiler4 newComputePipelineStateWithDescriptor:cp compilerTaskOptions:nil error:&cerr];
                if (!pso)
                {
                    std::fprintf(stderr, "[metal4] compute PSO %s failed: %s\n", fnName.UTF8String,
                                 cerr ? cerr.localizedDescription.UTF8String : "unknown");
                }
                return pso;
            };
            fgDownsamplePso = makeComputePso(@"shinobi_fg_downsample", @"ShinobiFGDownsamplePSO");
            fgSearchPso = makeComputePso(@"shinobi_fg_search", @"ShinobiFGSearchPSO");
            fgMedianPso = makeComputePso(@"shinobi_fg_median", @"ShinobiFGMedianPSO");
            fgInterpPso = makeComputePso(@"shinobi_fg_interp", @"ShinobiFGInterpPSO");

            // Argument table for buffers, textures, and samplers (Metal 4 replaces set*Bytes / setFragmentTexture)
            MTL4ArgumentTableDescriptor *atDesc = [[MTL4ArgumentTableDescriptor alloc] init];
            atDesc.maxBufferBindCount = 4;
            atDesc.maxTextureBindCount = 4;
            atDesc.maxSamplerStateBindCount = 4;
            argTable4 = [device newArgumentTableWithDescriptor:atDesc error:&error];
            if (!argTable4)
            {
                std::fprintf(stderr, "[metal4] newArgumentTableWithDescriptor failed: %s\n",
                             error ? error.localizedDescription.UTF8String : "unknown");
                return false;
            }

            // Samplers
            MTLSamplerDescriptor *linDesc = [[MTLSamplerDescriptor alloc] init];
            linDesc.minFilter = MTLSamplerMinMagFilterLinear;
            linDesc.magFilter = MTLSamplerMinMagFilterLinear;
            linDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
            linDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
            linDesc.supportArgumentBuffers = YES;
            linDesc.label = @"ShinobiLinearSampler";
            linearSampler = [device newSamplerStateWithDescriptor:linDesc];

            MTLSamplerDescriptor *ptDesc = [[MTLSamplerDescriptor alloc] init];
            ptDesc.minFilter = MTLSamplerMinMagFilterNearest;
            ptDesc.magFilter = MTLSamplerMinMagFilterNearest;
            ptDesc.sAddressMode = MTLSamplerAddressModeClampToEdge;
            ptDesc.tAddressMode = MTLSamplerAddressModeClampToEdge;
            ptDesc.supportArgumentBuffers = YES;
            ptDesc.label = @"ShinobiPointSampler";
            pointSampler = [device newSamplerStateWithDescriptor:ptDesc];

            // Queue, reusable command buffer, per-frame allocators, uniform rings, residency set
            MTL4CommandQueueDescriptor *qDesc = [[MTL4CommandQueueDescriptor alloc] init];
            qDesc.label = @"ShinobiMetal4Queue";
            queue4 = [device newMTL4CommandQueueWithDescriptor:qDesc error:&error];
            cmd4 = [device newCommandBuffer];
            cmd4.label = @"ShinobiMetal4CommandBuffer";
            frameEvent = [device newSharedEvent];
            frameEvent.label = @"ShinobiFrameSyncEvent";

            for (uint32_t i = 0; i < kMaxInFlight; ++i)
            {
                MTL4CommandAllocatorDescriptor *aDesc = [[MTL4CommandAllocatorDescriptor alloc] init];
                aDesc.label = [NSString stringWithFormat:@"ShinobiAllocator_%u", i];
                allocators4[i] = [device newCommandAllocatorWithDescriptor:aDesc error:&error];
                uniformBuffers[i] = [device newBufferWithLength:kUniformRingBytes options:MTLResourceStorageModeShared];
                uniformBuffers[i].label = [NSString stringWithFormat:@"ShinobiUniforms_%u", i];
            }

            MTLResidencySetDescriptor *rsDesc = [[MTLResidencySetDescriptor alloc] init];
            rsDesc.label = @"ShinobiMetal4ResidencySet";
            rsDesc.initialCapacity = 32;
            residencySet = [device newResidencySetWithDescriptor:rsDesc error:&error];
            if (residencySet)
            {
                [queue4 addResidencySet:residencySet];
                if (layer && [layer respondsToSelector:@selector(residencySet)])
                    [queue4 addResidencySet:layer.residencySet];
                rebuildResidencySet();
            }

            return queue4 != nil && cmd4 != nil && linearSampler != nil && pointSampler != nil;
        }
    };

    Metal4Presenter::Metal4Presenter() : m_impl(new Impl()) {}

    Metal4Presenter::~Metal4Presenter()
    {
        shutdown();
        delete m_impl;
        m_impl = nullptr;
    }

    bool Metal4Presenter::initialize(void *nsViewOrLayer, uint32_t drawableWidth, uint32_t drawableHeight)
    {
        @autoreleasepool
        {
            if (!m_impl)
                return false;
            m_impl->device = MTLCreateSystemDefaultDevice();
            if (!m_impl->device)
            {
                std::fprintf(stderr, "[metal4] no Metal device available\n");
                return false;
            }
            m_impl->metal4 = [m_impl->device supportsFamily:MTLGPUFamilyMetal4];
            if (!m_impl->metal4)
            {
                std::fprintf(stderr, "[metal4] device %s does not support MTLGPUFamilyMetal4\n",
                             m_impl->device.name.UTF8String);
                return false;
            }

            if (nsViewOrLayer)
            {
                id obj = (__bridge id)nsViewOrLayer;
                if ([obj isKindOfClass:[CAMetalLayer class]])
                {
                    m_impl->layer = (CAMetalLayer *)obj;
                }
                else if ([obj isKindOfClass:[NSView class]])
                {
                    NSView *view = (NSView *)obj;
                    view.wantsLayer = YES;
                    if (![view.layer isKindOfClass:[CAMetalLayer class]])
                        view.layer = [CAMetalLayer layer];
                    m_impl->layer = (CAMetalLayer *)view.layer;
                }
            }

            m_impl->drawableW = std::max(1u, drawableWidth);
            m_impl->drawableH = std::max(1u, drawableHeight);

            if (m_impl->layer)
            {
                m_impl->layer.device = m_impl->device;
                m_impl->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
                m_impl->layer.framebufferOnly = YES;
                m_impl->layer.opaque = YES;
                m_impl->layer.maximumDrawableCount = kMaxInFlight;
                m_impl->layer.drawableSize = CGSizeMake(m_impl->drawableW, m_impl->drawableH);
                m_impl->layer.displaySyncEnabled = YES;
            }

            if (!m_impl->buildMetal4Pipelines())
                return false;

            std::fprintf(stderr, "[metal4] initialized on %s (Metal 4 active, %ux%u)\n",
                         m_impl->device.name.UTF8String, m_impl->drawableW, m_impl->drawableH);
            return true;
        }
    }

    void Metal4Presenter::resize(uint32_t drawableWidth, uint32_t drawableHeight)
    {
        if (!m_impl || drawableWidth == 0 || drawableHeight == 0)
            return;
        @autoreleasepool
        {
            m_impl->drawableW = drawableWidth;
            m_impl->drawableH = drawableHeight;
            if (m_impl->layer)
                m_impl->layer.drawableSize = CGSizeMake(drawableWidth, drawableHeight);
        }
    }

    void Metal4Presenter::present(const PresentParams &params)
    {
        if (!m_impl || !m_impl->queue4 || !m_impl->layer)
            return;
        @autoreleasepool
        {
            const int wantSync = params.vsync ? 1 : 0;
            if (m_impl->lastDisplaySync != wantSync)
            {
                m_impl->layer.displaySyncEnabled = params.vsync ? YES : NO;
                m_impl->lastDisplaySync = wantSync;
            }

            // Wait for the oldest in-flight frame slot before resetting its allocator and staging buffer.
            if (m_impl->frameCounter >= kMaxInFlight)
            {
                const uint64_t waitVal = m_impl->frameCounter - kMaxInFlight + 1u;
                while (m_impl->frameEvent.signaledValue < waitVal)
                    [m_impl->frameEvent waitUntilSignaledValue:waitVal timeoutMS:100];
            }

            const uint32_t slot = static_cast<uint32_t>(m_impl->frameCounter % kMaxInFlight);
            id<CAMetalDrawable> drawable = [m_impl->layer nextDrawable];
            if (!drawable)
                return;

            id<MTL4CommandAllocator> allocator = m_impl->allocators4[slot];
            [allocator reset];
            id<MTL4CommandBuffer> cmd = m_impl->cmd4;
            [cmd beginCommandBufferWithAllocator:allocator];

            // 1. Upload fresh RGBA8 game / HD movie / HUD overlay pixels via staging buffer -> GPU-private texture,
            //    or bind zero-copy PCSX2 Metal GS texture directly on the same Apple Silicon MTLDevice.
            id<MTLTexture> extTex = params.externalMtlTexture ? (__bridge id<MTLTexture>)params.externalMtlTexture : nil;
            id<MTLSharedEvent> extEvent =
                params.externalMtlSharedEvent ? (__bridge id<MTLSharedEvent>)params.externalMtlSharedEvent : nil;
            if (extTex)
                m_impl->ensureExternalResident(extTex);

            const uint32_t extW = extTex ? static_cast<uint32_t>(extTex.width) : 0u;
            const uint32_t extH = extTex ? static_cast<uint32_t>(extTex.height) : 0u;

            const bool wantFgBase = params.frameGen && m_impl->fgDownsamplePso && m_impl->fgSearchPso &&
                                    m_impl->fgInterpPso;
            const bool copyExtForFg = extTex != nil && wantFgBase &&
                                      (params.frameFresh || !m_impl->gameTex || m_impl->gameW != extW || m_impl->gameH != extH) &&
                                      m_impl->ensureGameTexture(extW, extH);
            const bool uploadGame = !extTex && params.rgba && params.width > 0 && params.height > 0 &&
                                    (params.frameFresh || !m_impl->gameTex) &&
                                    m_impl->ensureGameTexture(params.width, params.height);
            const bool ingestGame = uploadGame || copyExtForFg;
            const bool uploadMovie = params.hdMovieRgba && params.hdMovieWidth > 0 && params.hdMovieHeight > 0 &&
                                     (params.hdMovieFresh || !m_impl->movieTex) &&
                                     m_impl->ensureMovieTexture(params.hdMovieWidth, params.hdMovieHeight);
            const bool overlaySizeChanged = !m_impl->overlayTex ||
                                            m_impl->overlayW != params.overlayWidth ||
                                            m_impl->overlayH != params.overlayHeight;
            const bool uploadOverlay = params.overlayVisible && params.overlayRgba &&
                                       params.overlayWidth > 0 && params.overlayHeight > 0 &&
                                       (params.overlayFresh || overlaySizeChanged) &&
                                       m_impl->ensureOverlayTexture(params.overlayWidth, params.overlayHeight);
            const bool wantFg = wantFgBase && m_impl->gameTex &&
                                m_impl->ensureFrameGenTextures(m_impl->gameW, m_impl->gameH);

            if (ingestGame && wantFg)
            {
                if (params.frameGenCut)
                {
                    m_impl->fgHasPrev = false;
                    m_impl->fgHasPair = false;
                }
                else if (m_impl->fgHasPrev)
                {
                    std::swap(m_impl->gameTex, m_impl->gameTexPrev);
                    std::swap(m_impl->fgLumaA, m_impl->fgLumaB);
                }
            }
            else if (!wantFg)
            {
                m_impl->fgHasPrev = false;
                m_impl->fgHasPair = false;
            }

            uint8_t *uniformBase = static_cast<uint8_t *>(m_impl->uniformBuffers[slot].contents);
            const MTLGPUAddress uniformGpuBase = m_impl->uniformBuffers[slot].gpuAddress;
            size_t uniformOffset = 0;

            auto writeStructUniform = [&](const void *data, size_t sz) -> MTLGPUAddress {
                uniformOffset = (uniformOffset + 255u) & ~size_t(255u);
                std::memcpy(uniformBase + uniformOffset, data, sz);
                const MTLGPUAddress addr = uniformGpuBase + uniformOffset;
                uniformOffset += sz;
                return addr;
            };

            bool ranCompute = false;
            bool fgInterpolated = false;

            if (ingestGame || uploadMovie || uploadOverlay || (wantFg && m_impl->fgHasPair))
            {
                const size_t gameBytes = uploadGame ? static_cast<size_t>(params.width) * params.height * 4u : 0u;
                const size_t movieOffset = (gameBytes + 255u) & ~size_t(255u);
                const size_t movieBytes = uploadMovie ? static_cast<size_t>(params.hdMovieWidth) * params.hdMovieHeight * 4u : 0u;
                const size_t overlayOffset = (movieOffset + movieBytes + 255u) & ~size_t(255u);
                const size_t overlayBytes = uploadOverlay ? static_cast<size_t>(params.overlayWidth) * params.overlayHeight * 4u : 0u;
                const size_t totalStaging = overlayOffset + overlayBytes;

                id<MTL4ComputeCommandEncoder> compEnc = [cmd computeCommandEncoder];
                compEnc.label = @"ShinobiUploadAndFrameGen";

                if (copyExtForFg)
                {
                    [compEnc copyFromTexture:extTex
                                 sourceSlice:0
                                 sourceLevel:0
                                sourceOrigin:MTLOriginMake(0, 0, 0)
                                  sourceSize:MTLSizeMake(extW, extH, 1)
                                   toTexture:m_impl->gameTex
                            destinationSlice:0
                            destinationLevel:0
                           destinationOrigin:MTLOriginMake(0, 0, 0)];
                }

                if (totalStaging > 0)
                {
                    id<MTLBuffer> staging = m_impl->ensureStagingBuffer(slot, totalStaging);
                    uint8_t *dstPtr = static_cast<uint8_t *>(staging.contents);
                    if (uploadGame)
                    {
                        std::memcpy(dstPtr, params.rgba, gameBytes);
                        [compEnc copyFromBuffer:staging
                                   sourceOffset:0
                              sourceBytesPerRow:params.width * 4u
                            sourceBytesPerImage:gameBytes
                                     sourceSize:MTLSizeMake(params.width, params.height, 1)
                                      toTexture:m_impl->gameTex
                               destinationSlice:0
                               destinationLevel:0
                              destinationOrigin:MTLOriginMake(0, 0, 0)];
                    }
                    if (uploadMovie)
                    {
                        std::memcpy(dstPtr + movieOffset, params.hdMovieRgba, movieBytes);
                        [compEnc copyFromBuffer:staging
                                   sourceOffset:movieOffset
                              sourceBytesPerRow:params.hdMovieWidth * 4u
                            sourceBytesPerImage:movieBytes
                                     sourceSize:MTLSizeMake(params.hdMovieWidth, params.hdMovieHeight, 1)
                                      toTexture:m_impl->movieTex
                               destinationSlice:0
                               destinationLevel:0
                              destinationOrigin:MTLOriginMake(0, 0, 0)];
                    }
                    if (uploadOverlay)
                    {
                        std::memcpy(dstPtr + overlayOffset, params.overlayRgba, overlayBytes);
                        [compEnc copyFromBuffer:staging
                                   sourceOffset:overlayOffset
                              sourceBytesPerRow:params.overlayWidth * 4u
                            sourceBytesPerImage:overlayBytes
                                     sourceSize:MTLSizeMake(params.overlayWidth, params.overlayHeight, 1)
                                      toTexture:m_impl->overlayTex
                               destinationSlice:0
                               destinationLevel:0
                              destinationOrigin:MTLOriginMake(0, 0, 0)];
                    }
                }

                // Optical-flow frame generation compute pipeline (Metal 4)
                if (wantFg)
                {
                    auto dispatch2d = [&](id<MTLComputePipelineState> pso, uint32_t w, uint32_t h) {
                        [compEnc setComputePipelineState:pso];
                        [compEnc setArgumentTable:m_impl->argTable4];
                        const MTLSize tg = MTLSizeMake(16, 16, 1);
                        const MTLSize grid = MTLSizeMake((w + 15u) / 16u, (h + 15u) / 16u, 1);
                        [compEnc dispatchThreadgroups:grid threadsPerThreadgroup:tg];
                    };

                    if (ingestGame)
                    {
                        [compEnc barrierAfterEncoderStages:MTLStageBlit
                                       beforeEncoderStages:MTLStageDispatch
                                         visibilityOptions:MTL4VisibilityOptionDevice];

                        // Build 4-level luma pyramid for B (1/2, 1/4, 1/8, 1/16)
                        id<MTLTexture> prevSrc = m_impl->gameTex;
                        for (int lvl = 0; lvl < 4; ++lvl)
                        {
                            id<MTLTexture> dst = m_impl->fgLumaB[lvl];
                            [m_impl->argTable4 setTexture:prevSrc.gpuResourceID atIndex:0];
                            [m_impl->argTable4 setTexture:dst.gpuResourceID atIndex:1];
                            dispatch2d(m_impl->fgDownsamplePso, static_cast<uint32_t>(dst.width),
                                       static_cast<uint32_t>(dst.height));
                            [compEnc barrierAfterEncoderStages:MTLStageDispatch
                                           beforeEncoderStages:MTLStageDispatch
                                             visibilityOptions:MTL4VisibilityOptionDevice];
                            prevSrc = dst;
                        }

                        if (m_impl->fgHasPrev)
                        {
                            // Level 3: 1/16 coarse optical-flow search (captures fast dashes / camera pans up to ~64+ px)
                            FlowSearchUniforms su16{};
                            su16.outSize[0] = static_cast<float>(m_impl->fgFlowCoarse16.width);
                            su16.outSize[1] = static_cast<float>(m_impl->fgFlowCoarse16.height);
                            su16.fullSize[0] = static_cast<float>(m_impl->gameW);
                            su16.fullSize[1] = static_cast<float>(m_impl->gameH);
                            su16.hasCoarse = 0;
                            su16.radius = 3;
                            su16.levelScale = 16.0f;
                            [m_impl->argTable4 setAddress:writeStructUniform(&su16, sizeof(su16)) atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaA[3].gpuResourceID atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaB[3].gpuResourceID atIndex:1];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaA[3].gpuResourceID atIndex:2];
                            [m_impl->argTable4 setTexture:m_impl->fgFlowCoarse16.gpuResourceID atIndex:3];
                            dispatch2d(m_impl->fgSearchPso, static_cast<uint32_t>(m_impl->fgFlowCoarse16.width),
                                       static_cast<uint32_t>(m_impl->fgFlowCoarse16.height));
                            [compEnc barrierAfterEncoderStages:MTLStageDispatch
                                           beforeEncoderStages:MTLStageDispatch
                                             visibilityOptions:MTL4VisibilityOptionDevice];

                            // Level 2: 1/8 optical-flow refinement seeded by 1/16 coarse field
                            FlowSearchUniforms suCoarse{};
                            suCoarse.outSize[0] = static_cast<float>(m_impl->fgFlowCoarse.width);
                            suCoarse.outSize[1] = static_cast<float>(m_impl->fgFlowCoarse.height);
                            suCoarse.fullSize[0] = static_cast<float>(m_impl->gameW);
                            suCoarse.fullSize[1] = static_cast<float>(m_impl->gameH);
                            suCoarse.hasCoarse = 1;
                            suCoarse.radius = 2;
                            suCoarse.levelScale = 8.0f;
                            [m_impl->argTable4 setAddress:writeStructUniform(&suCoarse, sizeof(suCoarse)) atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaA[2].gpuResourceID atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaB[2].gpuResourceID atIndex:1];
                            [m_impl->argTable4 setTexture:m_impl->fgFlowCoarse16.gpuResourceID atIndex:2];
                            [m_impl->argTable4 setTexture:m_impl->fgFlowCoarse.gpuResourceID atIndex:3];
                            dispatch2d(m_impl->fgSearchPso, static_cast<uint32_t>(m_impl->fgFlowCoarse.width),
                                       static_cast<uint32_t>(m_impl->fgFlowCoarse.height));
                            [compEnc barrierAfterEncoderStages:MTLStageDispatch
                                           beforeEncoderStages:MTLStageDispatch
                                             visibilityOptions:MTL4VisibilityOptionDevice];

                            // Level 1: 1/4 fine optical-flow search seeded by 1/8 field
                            FlowSearchUniforms suFine{};
                            suFine.outSize[0] = static_cast<float>(m_impl->fgFlowFine.width);
                            suFine.outSize[1] = static_cast<float>(m_impl->fgFlowFine.height);
                            suFine.fullSize[0] = static_cast<float>(m_impl->gameW);
                            suFine.fullSize[1] = static_cast<float>(m_impl->gameH);
                            suFine.hasCoarse = 1;
                            suFine.radius = 2;
                            suFine.levelScale = 4.0f;
                            [m_impl->argTable4 setAddress:writeStructUniform(&suFine, sizeof(suFine)) atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaA[1].gpuResourceID atIndex:0];
                            [m_impl->argTable4 setTexture:m_impl->fgLumaB[1].gpuResourceID atIndex:1];
                            [m_impl->argTable4 setTexture:m_impl->fgFlowCoarse.gpuResourceID atIndex:2];
                            [m_impl->argTable4 setTexture:m_impl->fgFlowFine.gpuResourceID atIndex:3];
                            dispatch2d(m_impl->fgSearchPso, static_cast<uint32_t>(m_impl->fgFlowFine.width),
                                       static_cast<uint32_t>(m_impl->fgFlowFine.height));
                            [compEnc barrierAfterEncoderStages:MTLStageDispatch
                                           beforeEncoderStages:MTLStageDispatch
                                             visibilityOptions:MTL4VisibilityOptionDevice];

                            // 3x3 median filter to eliminate stray motion vectors without blurring object edges
                            if (m_impl->fgMedianPso && m_impl->fgFlowSmooth)
                            {
                                [m_impl->argTable4 setTexture:m_impl->fgFlowFine.gpuResourceID atIndex:0];
                                [m_impl->argTable4 setTexture:m_impl->fgFlowSmooth.gpuResourceID atIndex:1];
                                dispatch2d(m_impl->fgMedianPso, static_cast<uint32_t>(m_impl->fgFlowSmooth.width),
                                           static_cast<uint32_t>(m_impl->fgFlowSmooth.height));
                                [compEnc barrierAfterEncoderStages:MTLStageDispatch
                                               beforeEncoderStages:MTLStageDispatch
                                                 visibilityOptions:MTL4VisibilityOptionDevice];
                            }
                            m_impl->fgHasPair = true;
                        }
                        m_impl->fgHasPrev = true;
                        ranCompute = true;
                    }

                    if (m_impl->fgHasPair && params.frameGenT > 0.01f && params.frameGenT < 0.99f)
                    {
                        id<MTLTexture> flowTex = (m_impl->fgMedianPso && m_impl->fgFlowSmooth) ? m_impl->fgFlowSmooth : m_impl->fgFlowFine;
                        FlowInterpUniforms iu{};
                        iu.outSize[0] = static_cast<float>(m_impl->gameW);
                        iu.outSize[1] = static_cast<float>(m_impl->gameH);
                        iu.t = std::clamp(params.frameGenT, 0.0f, 1.0f);
                        [m_impl->argTable4 setAddress:writeStructUniform(&iu, sizeof(iu)) atIndex:0];
                        [m_impl->argTable4 setTexture:m_impl->gameTexPrev.gpuResourceID atIndex:0];
                        [m_impl->argTable4 setTexture:m_impl->gameTex.gpuResourceID atIndex:1];
                        [m_impl->argTable4 setTexture:flowTex.gpuResourceID atIndex:2];
                        [m_impl->argTable4 setTexture:m_impl->fgOutTex.gpuResourceID atIndex:3];
                        dispatch2d(m_impl->fgInterpPso, m_impl->gameW, m_impl->gameH);
                        ranCompute = true;
                        fgInterpolated = true;
                    }
                }

                [compEnc endEncoding];
            }

            // 2. Render pass targeting the CAMetalDrawable
            MTL4RenderPassDescriptor *rp = [[MTL4RenderPassDescriptor alloc] init];
            MTLRenderPassColorAttachmentDescriptor *ca0 = rp.colorAttachments[0];
            ca0.texture = drawable.texture;
            const bool coversFullViewport = (params.dstX <= 0.001f && params.dstY <= 0.001f &&
                                             params.dstW >= 0.999f && params.dstH >= 0.999f &&
                                             params.filterMode != 2);
            ca0.loadAction = coversFullViewport ? MTLLoadActionDontCare : MTLLoadActionClear;
            ca0.storeAction = MTLStoreActionStore;
            ca0.clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

            id<MTL4RenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rp];
            enc.label = @"ShinobiMetal4PresentPass";

            // Ensure copy uploads and compute framegen finish before fragment reads.
            if (ingestGame || uploadMovie || uploadOverlay || ranCompute)
            {
                const MTLStages srcStages = (ingestGame || uploadMovie || uploadOverlay ? MTLStageBlit : 0) |
                                            (ranCompute ? MTLStageDispatch : 0);
                [enc barrierAfterQueueStages:srcStages beforeStages:MTLStageFragment visibilityOptions:MTL4VisibilityOptionDevice];
            }

            const uint32_t vpW = static_cast<uint32_t>(drawable.texture.width);
            const uint32_t vpH = static_cast<uint32_t>(drawable.texture.height);
            [enc setViewport:(MTLViewport){0.0, 0.0, static_cast<double>(vpW), static_cast<double>(vpH), 0.0, 1.0}];

            auto writeUniforms = [&](const PresentUniforms &u) -> MTLGPUAddress {
                return writeStructUniform(&u, sizeof(u));
            };

            id<MTLTexture> baseGameTex = (extTex && !wantFg) ? extTex : m_impl->gameTex;
            id<MTLTexture> shownGameTex = (fgInterpolated && m_impl->fgOutTex) ? m_impl->fgOutTex : baseGameTex;

            // Main game quad
            if (shownGameTex)
            {
                const float gw = static_cast<float>(shownGameTex.width);
                const float gh = static_cast<float>(shownGameTex.height);
                const float sx = params.srcW > 0.0f ? params.srcX / gw : 0.0f;
                const float sy = params.srcH > 0.0f ? params.srcY / gh : 0.0f;
                const float sw = params.srcW > 0.0f ? params.srcW / gw : 1.0f;
                const float sh = params.srcH > 0.0f ? params.srcH / gh : 1.0f;

                PresentUniforms u{};
                u.srcRectUv[0] = sx;
                u.srcRectUv[1] = sy;
                u.srcRectUv[2] = sw;
                u.srcRectUv[3] = sh;
                u.dstRectNdc[0] = params.dstX * 2.0f - 1.0f;
                u.dstRectNdc[1] = (1.0f - (params.dstY + params.dstH)) * 2.0f - 1.0f;
                u.dstRectNdc[2] = (params.dstX + params.dstW) * 2.0f - 1.0f;
                u.dstRectNdc[3] = (1.0f - params.dstY) * 2.0f - 1.0f;
                u.textureSize[0] = gw;
                u.textureSize[1] = gh;
                u.pictureUv[0] = sw;
                u.pictureUv[1] = sh;
                u.screenStep[0] = sw / std::max(1.0f, params.dstW * static_cast<float>(vpW));
                u.screenStep[1] = sh / std::max(1.0f, params.dstH * static_cast<float>(vpH));
                u.sharpen = params.sharpen;
                u.dimAlpha = params.dimForMenu ? 0.6f : 0.0f;
                u.mode = params.filterMode;
                u.fxaa = params.fxaa ? 1 : 0;
                u.useBilinear = params.bilinear ? 1 : 0;
                u.isSubtitlePass = 0;
                u.movieTexSize[0] = params.movieSrcW >= 160u ? static_cast<float>(params.movieSrcW) : 640.0f;
                u.movieTexSize[1] = 448.0f;
                // Skip expensive bicubic PS2 FMV upscaling when a 1920px HD replacement movie covers the frame.
                u.isMovie = (params.isMovie && !params.hdMovieRgba) ? 1 : 0;
                u.pad0 = 0;

                const MTLGPUAddress uAddr = writeUniforms(u);
                [m_impl->argTable4 setAddress:uAddr atIndex:0];
                [m_impl->argTable4 setTexture:shownGameTex.gpuResourceID atIndex:0];
                [m_impl->argTable4 setSamplerState:m_impl->linearSampler.gpuResourceID atIndex:0];
                [m_impl->argTable4 setSamplerState:m_impl->pointSampler.gpuResourceID atIndex:1];

                [enc setRenderPipelineState:m_impl->presentPso];
                [enc setArgumentTable:m_impl->argTable4 atStages:MTLRenderStageVertex | MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }

            // Optional HD movie quad
            if (m_impl->movieTex && params.hdMovieRgba && params.hdMovieDstW > 0.0f && params.hdMovieDstH > 0.0f)
            {
                PresentUniforms u{};
                u.srcRectUv[0] = 0.0f;
                u.srcRectUv[1] = 0.0f;
                u.srcRectUv[2] = 1.0f;
                u.srcRectUv[3] = 1.0f;
                u.dstRectNdc[0] = params.hdMovieDstX * 2.0f - 1.0f;
                u.dstRectNdc[1] = (1.0f - (params.hdMovieDstY + params.hdMovieDstH)) * 2.0f - 1.0f;
                u.dstRectNdc[2] = (params.hdMovieDstX + params.hdMovieDstW) * 2.0f - 1.0f;
                u.dstRectNdc[3] = (1.0f - params.hdMovieDstY) * 2.0f - 1.0f;
                u.textureSize[0] = static_cast<float>(m_impl->movieW);
                u.textureSize[1] = static_cast<float>(m_impl->movieH);
                u.pictureUv[0] = 1.0f;
                u.pictureUv[1] = 1.0f;
                u.screenStep[0] = 1.0f / std::max(1.0f, params.hdMovieDstW * static_cast<float>(vpW));
                u.screenStep[1] = 1.0f / std::max(1.0f, params.hdMovieDstH * static_cast<float>(vpH));
                u.sharpen = params.sharpen;
                u.useBilinear = 1;
                u.dimAlpha = params.dimForMenu ? 0.6f : 0.0f;

                const MTLGPUAddress uAddr = writeUniforms(u);
                [m_impl->argTable4 setAddress:uAddr atIndex:0];
                [m_impl->argTable4 setTexture:m_impl->movieTex.gpuResourceID atIndex:0];
                [enc setRenderPipelineState:m_impl->presentPso];
                [enc setArgumentTable:m_impl->argTable4 atStages:MTLRenderStageVertex | MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }

            // Optional IMAX subtitle max-blend pass
            if (baseGameTex && params.hasSubtitles && params.subSrcW > 0.0f && params.subSrcH > 0.0f)
            {
                const float gw = static_cast<float>(baseGameTex.width);
                const float gh = static_cast<float>(baseGameTex.height);
                PresentUniforms u{};
                u.srcRectUv[0] = params.subSrcX / gw;
                u.srcRectUv[1] = params.subSrcY / gh;
                u.srcRectUv[2] = params.subSrcW / gw;
                u.srcRectUv[3] = params.subSrcH / gh;
                u.dstRectNdc[0] = params.subDstX * 2.0f - 1.0f;
                u.dstRectNdc[1] = (1.0f - (params.subDstY + params.subDstH)) * 2.0f - 1.0f;
                u.dstRectNdc[2] = (params.subDstX + params.subDstW) * 2.0f - 1.0f;
                u.dstRectNdc[3] = (1.0f - params.subDstY) * 2.0f - 1.0f;
                u.useBilinear = 1;
                u.isSubtitlePass = 1;

                const MTLGPUAddress uAddr = writeUniforms(u);
                [m_impl->argTable4 setAddress:uAddr atIndex:0];
                [m_impl->argTable4 setTexture:baseGameTex.gpuResourceID atIndex:0];
                [enc setRenderPipelineState:m_impl->subtitleMaxPso];
                [enc setArgumentTable:m_impl->argTable4 atStages:MTLRenderStageVertex | MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }

            // Optional 2D Retina HUD overlay pass (tight bounding quad for FPS telemetry, room code, hotkey toast)
            if (params.overlayVisible && m_impl->overlayTex && m_impl->overlayPso &&
                params.overlayDstW > 0.0f && params.overlayDstH > 0.0f)
            {
                PresentUniforms u{};
                u.srcRectUv[0] = 0.0f;
                u.srcRectUv[1] = 0.0f;
                u.srcRectUv[2] = 1.0f;
                u.srcRectUv[3] = 1.0f;
                u.dstRectNdc[0] = params.overlayDstX * 2.0f - 1.0f;
                u.dstRectNdc[1] = (1.0f - (params.overlayDstY + params.overlayDstH)) * 2.0f - 1.0f;
                u.dstRectNdc[2] = (params.overlayDstX + params.overlayDstW) * 2.0f - 1.0f;
                u.dstRectNdc[3] = (1.0f - params.overlayDstY) * 2.0f - 1.0f;
                u.useBilinear = 1;

                const MTLGPUAddress uAddr = writeUniforms(u);
                [m_impl->argTable4 setAddress:uAddr atIndex:0];
                [m_impl->argTable4 setTexture:m_impl->overlayTex.gpuResourceID atIndex:0];
                [m_impl->argTable4 setSamplerState:m_impl->linearSampler.gpuResourceID atIndex:0];
                [enc setRenderPipelineState:m_impl->overlayPso];
                [enc setArgumentTable:m_impl->argTable4 atStages:MTLRenderStageVertex | MTLRenderStageFragment];
                [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }

            [enc endEncoding];
            [cmd endCommandBuffer];

            // Metal 4 queue-level presentation contract
            const uint64_t nextSignal = ++m_impl->frameCounter;
            if (extTex && extEvent && params.externalSignalValue > 0u)
                [m_impl->queue4 waitForEvent:extEvent value:params.externalSignalValue];
            [m_impl->queue4 waitForDrawable:drawable];
            id<MTL4CommandBuffer> cmds[1] = {cmd};
            [m_impl->queue4 commit:cmds count:1];
            [m_impl->queue4 signalEvent:m_impl->frameEvent value:nextSignal];
            [m_impl->queue4 signalDrawable:drawable];
            [drawable present];
        }
    }

    void Metal4Presenter::shutdown()
    {
        if (!m_impl)
            return;
        @autoreleasepool
        {
            if (m_impl->frameEvent && m_impl->frameCounter > 0)
                [m_impl->frameEvent waitUntilSignaledValue:m_impl->frameCounter timeoutMS:500];
            if (m_impl->queue4 && m_impl->residencySet)
                [m_impl->queue4 removeResidencySet:m_impl->residencySet];
            m_impl->residencySet = nil;
            m_impl->gameTex = nil;
            m_impl->gameTexPrev = nil;
            m_impl->externalResidentTex.clear();
            m_impl->movieTex = nil;
            m_impl->overlayTex = nil;
            for (int l = 0; l < 4; ++l)
            {
                m_impl->fgLumaA[l] = nil;
                m_impl->fgLumaB[l] = nil;
            }
            m_impl->fgFlowCoarse16 = nil;
            m_impl->fgFlowCoarse = nil;
            m_impl->fgFlowFine = nil;
            m_impl->fgFlowSmooth = nil;
            m_impl->fgOutTex = nil;
            m_impl->fgHasPrev = false;
            m_impl->fgHasPair = false;
            m_impl->lastDisplaySync = -1;
            for (uint32_t i = 0; i < kMaxInFlight; ++i)
            {
                m_impl->allocators4[i] = nil;
                m_impl->uniformBuffers[i] = nil;
                m_impl->stagingBuffers[i] = nil;
                m_impl->stagingCapacities[i] = 0;
            }
            m_impl->argTable4 = nil;
            m_impl->presentPso = nil;
            m_impl->subtitleMaxPso = nil;
            m_impl->overlayPso = nil;
            m_impl->fgDownsamplePso = nil;
            m_impl->fgSearchPso = nil;
            m_impl->fgMedianPso = nil;
            m_impl->fgInterpPso = nil;
            m_impl->library = nil;
            m_impl->compiler4 = nil;
            m_impl->cmd4 = nil;
            m_impl->queue4 = nil;
            m_impl->frameEvent = nil;
            m_impl->layer = nil;
            m_impl->device = nil;
            m_impl->metal4 = false;
        }
    }

    bool Metal4Presenter::isInitialized() const { return m_impl && m_impl->queue4 != nil; }
    bool Metal4Presenter::supportsMetal4() const { return m_impl && m_impl->metal4; }
    void *Metal4Presenter::metalDevice() const { return m_impl ? (__bridge void *)m_impl->device : nullptr; }
    void *Metal4Presenter::metalLayer() const { return m_impl ? (__bridge void *)m_impl->layer : nullptr; }
}

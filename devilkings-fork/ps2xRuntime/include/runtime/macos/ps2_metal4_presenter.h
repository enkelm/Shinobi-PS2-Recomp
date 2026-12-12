// LOCAL PATCH (macOS Metal 4): Native Metal 4 presentation, screen filters (FXAA, AMD CAS sharpening, Scanlines,
// CRT curvature + phosphor mask), HD movie + IMAX subtitle compositing, and optical-flow frame generation.
// Uses Objective-C++ with ARC, MTL4CommandQueue, MTL4CommandBuffer, MTL4CommandAllocator, MTL4Compiler,
// MTL4ArgumentTable, MTLResidencySet, CAMetalLayer, and CAMetalDisplayLink — zero OpenGL.
#pragma once

#include <cstdint>

namespace ps2x::metal4
{
    struct PresentParams
    {
        // Source RGBA8 frame (width x height, tightly packed) — used when externalMtlTexture is null
        const uint8_t *rgba = nullptr;
        uint32_t width = 0;
        uint32_t height = 0;
        bool frameFresh = false;

        // Zero-copy Metal texture from PCSX2 Metal GS bridge (same MTLDevice, zero CPU readback)
        void *externalMtlTexture = nullptr;      // borrowed id<MTLTexture>
        void *externalMtlSharedEvent = nullptr;  // borrowed id<MTLSharedEvent>
        uint64_t externalSignalValue = 0;        // GPU fence value to wait before sampling

        // Optional HD movie replacement RGBA8 frame
        const uint8_t *hdMovieRgba = nullptr;
        uint32_t hdMovieWidth = 0;
        uint32_t hdMovieHeight = 0;
        bool hdMovieFresh = false;
        float hdMovieDstX = 0.0f, hdMovieDstY = 0.0f, hdMovieDstW = 0.0f, hdMovieDstH = 0.0f;

        // Source crop rectangle in source pixels (for IMAX cinema bar cropping)
        float srcX = 0.0f, srcY = 0.0f, srcW = 0.0f, srcH = 0.0f;
        // Destination rectangle in normalized viewport coords (0..1)
        float dstX = 0.0f, dstY = 0.0f, dstW = 1.0f, dstH = 1.0f;

        // Optional IMAX subtitle strip (blended with max() over bottom of movie)
        bool hasSubtitles = false;
        float subSrcX = 0.0f, subSrcY = 0.0f, subSrcW = 0.0f, subSrcH = 0.0f;
        float subDstX = 0.0f, subDstY = 0.0f, subDstW = 0.0f, subDstH = 0.0f;

        // Optional 2D Retina HUD overlay (premultiplied RGBA8, tight bounding rect)
        const uint8_t *overlayRgba = nullptr;
        uint32_t overlayWidth = 0;
        uint32_t overlayHeight = 0;
        float overlayDstX = 0.0f, overlayDstY = 0.0f, overlayDstW = 1.0f, overlayDstH = 1.0f;
        bool overlayVisible = false;
        bool overlayFresh = true;

        // Filter & presentation controls
        int filterMode = 0;   // 0 = plain/smooth, 1 = scanlines, 2 = CRT
        bool fxaa = false;
        float sharpen = 0.0f; // 0..1 AMD FidelityFX CAS strength
        bool bilinear = true;
        bool dimForMenu = false;
        bool vsync = true;
        bool frameGen = false;
        bool frameGenCut = false; // scene cut: reset A/B history instead of interpolating
        float frameGenT = 1.0f;   // interpolation factor 0..1 between A and B

        // Cutscene FMV upscaling hint (Catmull-Rom bicubic + source-texel CAS sharpening in Metal 4)
        bool isMovie = false;
        uint32_t movieSrcW = 0;
        uint32_t movieSrcH = 0;
    };

    class Metal4Presenter
    {
    public:
        Metal4Presenter();
        ~Metal4Presenter();
        Metal4Presenter(const Metal4Presenter &) = delete;
        Metal4Presenter &operator=(const Metal4Presenter &) = delete;

        // Attach to an existing NSWindow's CAMetalLayer (or create a CAMetalLayer on an NSView).
        bool initialize(void *nsViewOrLayer, uint32_t drawableWidth, uint32_t drawableHeight);
        void resize(uint32_t drawableWidth, uint32_t drawableHeight);
        void present(const PresentParams &params);
        void shutdown();

        [[nodiscard]] bool isInitialized() const;
        [[nodiscard]] bool supportsMetal4() const;
        [[nodiscard]] void *metalDevice() const;
        [[nodiscard]] void *metalLayer() const;

    private:
        struct Impl;
        Impl *m_impl = nullptr;
    };
}

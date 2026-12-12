// LOCAL PATCH (macOS Metal): Metal GPU memory budget and display bounds queries for ps2_sysstats / gs_pcsx2.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdint>

namespace ps2x::macos
{
    double metalRecommendedMaxWorkingSetBytes()
    {
        @autoreleasepool
        {
            static const double s_bytes = []() -> double {
                id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
                return dev ? static_cast<double>(dev.recommendedMaxWorkingSetSize) : 0.0;
            }();
            return s_bytes;
        }
    }

    double metalCurrentAllocatedBytes()
    {
        @autoreleasepool
        {
            id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
            return dev ? static_cast<double>(dev.currentAllocatedSize) : 0.0;
        }
    }

    void maxDisplayPixelSize(uint32_t &outW, uint32_t &outH)
    {
        outW = 0;
        outH = 0;
        @autoreleasepool
        {
            for (NSScreen *screen in [NSScreen screens])
            {
                const NSRect frame = [screen frame];
                const CGFloat scale = screen.backingScaleFactor > 0.0 ? screen.backingScaleFactor : 1.0;
                const uint32_t pw = static_cast<uint32_t>(frame.size.width * scale);
                const uint32_t ph = static_cast<uint32_t>(frame.size.height * scale);
                outW = std::max(outW, pw);
                outH = std::max(outH, ph);
            }
        }
    }
}

// LOCAL PATCH (macOS Metal): Metal GPU memory budget, GPU utilization (IOAccelerator), and display bounds queries.
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <cstdint>

namespace ps2x::macos
{
    namespace
    {
        id<MTLDevice> sharedMetalDevice()
        {
            static id<MTLDevice> s_dev = MTLCreateSystemDefaultDevice();
            return s_dev;
        }
    }

    double metalRecommendedMaxWorkingSetBytes()
    {
        @autoreleasepool
        {
            static const double s_bytes = []() -> double {
                id<MTLDevice> dev = sharedMetalDevice();
                return dev ? static_cast<double>(dev.recommendedMaxWorkingSetSize) : 0.0;
            }();
            return s_bytes;
        }
    }

    double metalCurrentAllocatedBytes()
    {
        @autoreleasepool
        {
            id<MTLDevice> dev = sharedMetalDevice();
            return dev ? static_cast<double>(dev.currentAllocatedSize) : 0.0;
        }
    }

    // Query Apple Silicon / macOS GPU utilization (0..100%) from IOAccelerator PerformanceStatistics.
    // Returns -1.0 if unavailable (for example, inside a restricted sandbox).
    double metalGpuUtilizationPercent()
    {
        @autoreleasepool
        {
            io_iterator_t iter = IO_OBJECT_NULL;
            CFMutableDictionaryRef match = IOServiceMatching("IOAccelerator");
            if (!match)
                return -1.0;
            mach_port_t mainPort = 0;
#if defined(__MAC_OS_X_VERSION_MAX_ALLOWED) && __MAC_OS_X_VERSION_MAX_ALLOWED >= 120000
            if (@available(macOS 12.0, *))
                mainPort = kIOMainPortDefault;
#endif
            if (IOServiceGetMatchingServices(mainPort, match, &iter) != KERN_SUCCESS)
                return -1.0;

            double bestUtil = -1.0;
            io_object_t service = IO_OBJECT_NULL;
            while ((service = IOIteratorNext(iter)) != IO_OBJECT_NULL)
            {
                CFMutableDictionaryRef props = nullptr;
                if (IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS && props)
                {
                    NSDictionary *dict = (__bridge_transfer NSDictionary *)props;
                    NSDictionary *perf = dict[@"PerformanceStatistics"];
                    if ([perf isKindOfClass:[NSDictionary class]])
                    {
                        NSNumber *devUtil = perf[@"Device Utilization %"];
                        if (!devUtil)
                            devUtil = perf[@"Renderer Utilization %"];
                        if (!devUtil)
                            devUtil = perf[@"GPU Core Utilization"];
                        if ([devUtil isKindOfClass:[NSNumber class]])
                        {
                            double val = devUtil.doubleValue;
                            if (val > 100.0 && val <= 1000000000.0)
                                val = val / 10000000.0; // some counters are scaled
                            bestUtil = std::max(bestUtil, std::clamp(val, 0.0, 100.0));
                        }
                    }
                }
                IOObjectRelease(service);
            }
            IOObjectRelease(iter);
            return bestUtil;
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

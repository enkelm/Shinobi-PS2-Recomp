// LOCAL PATCH (macOS Metal): Native GCController pad-kind detector for launcher glyph labels
// (replaces DirectInput/HID enumeration in launcher_pads.cpp).
#import <GameController/GameController.h>

#include "../launcher_pads.h"

#include <chrono>
#include <string>
#include <thread>

namespace launcher::pads
{
    std::string kind()
    {
        @autoreleasepool
        {
            for (GCController *ctrl in [GCController controllers])
            {
                if (!ctrl.extendedGamepad)
                    continue;
                if (@available(macOS 11.3, *))
                {
                    if ([ctrl.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]] ||
                        [ctrl.extendedGamepad isKindOfClass:[GCDualShockGamepad class]])
                        return "ps";
                }
                if (@available(macOS 11.0, *))
                {
                    if ([ctrl.extendedGamepad isKindOfClass:[GCXboxGamepad class]])
                        return "xbox";
                }
                NSString *cat = ctrl.productCategory ? ctrl.productCategory.lowercaseString : @"";
                NSString *vend = ctrl.vendorName ? ctrl.vendorName.lowercaseString : @"";
                if ([cat containsString:@"dualsense"] || [cat containsString:@"dualshock"] ||
                    [vend containsString:@"sony"] || [vend containsString:@"playstation"])
                    return "ps";
                if ([cat containsString:@"switch"] || [cat containsString:@"joy-con"] ||
                    [vend containsString:@"nintendo"])
                    return "nintendo";
                return "xbox";
            }
            return {};
        }
    }

    void watch(std::function<void(const std::wstring &)> send)
    {
        if (!send)
            return;
        std::thread([send = std::move(send)]() {
            std::string prev = "__init__";
            for (;;)
            {
                const std::string cur = kind();
                if (cur != prev)
                {
                    prev = cur;
                    if (cur == "ps")
                        send(L"pad:kind-ps");
                    else if (cur == "xbox")
                        send(L"pad:kind-xbox");
                    else if (cur == "nintendo")
                        send(L"pad:kind-nintendo");
                    else
                        send(L"pad:kind-none");
                }
                std::this_thread::sleep_for(std::chrono::seconds(2));
            }
        }).detach();
    }
}

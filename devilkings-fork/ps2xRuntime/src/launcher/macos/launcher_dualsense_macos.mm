// LOCAL PATCH (macOS Metal): Native GCController + CoreHaptics menu reader and haptic tap driver for the launcher
// (replaces HID/XInput in launcher_dualsense.cpp).
#import <CoreHaptics/CoreHaptics.h>
#import <GameController/GameController.h>

#include "../launcher_dualsense.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <thread>

namespace launcher::dualsense
{
    namespace
    {
        std::atomic<bool> g_started{false};
    }

    void start(std::function<void(const std::wstring &)> send)
    {
        if (!send || g_started.exchange(true))
            return;
        std::thread([send = std::move(send)]() {
            bool hadPad = false;
            bool pUp = false, pDown = false, pLeft = false, pRight = false;
            bool pA = false, pB = false, pL1 = false, pR1 = false, pStart = false;

            for (;;)
            {
                @autoreleasepool
                {
                    GCController *active = nil;
                    for (GCController *c in [GCController controllers])
                    {
                        if (c.extendedGamepad)
                        {
                            active = c;
                            break;
                        }
                    }
                    if (!active)
                    {
                        if (hadPad)
                        {
                            hadPad = false;
                            send(L"pad:lost");
                        }
                    }
                    else
                    {
                        if (!hadPad)
                        {
                            hadPad = true;
                            send(L"pad:host");
                        }
                        GCExtendedGamepad *gp = active.extendedGamepad;
                        const bool up = gp.dpad.up.isPressed || gp.leftThumbstick.yAxis.value > 0.55f;
                        const bool down = gp.dpad.down.isPressed || gp.leftThumbstick.yAxis.value < -0.55f;
                        const bool left = gp.dpad.left.isPressed || gp.leftThumbstick.xAxis.value < -0.55f;
                        const bool right = gp.dpad.right.isPressed || gp.leftThumbstick.xAxis.value > 0.55f;
                        const bool a = gp.buttonA.isPressed;
                        const bool b = gp.buttonB.isPressed;
                        const bool l1 = gp.leftShoulder.isPressed;
                        const bool r1 = gp.rightShoulder.isPressed;
                        const bool st = gp.buttonMenu.isPressed;

                        if (up && !pUp) send(L"pad:up");
                        if (down && !pDown) send(L"pad:down");
                        if (left && !pLeft) send(L"pad:left");
                        if (right && !pRight) send(L"pad:right");
                        if (a && !pA) send(L"pad:ok");
                        if (b && !pB) send(L"pad:back");
                        if (l1 && !pL1) send(L"pad:l1");
                        if (r1 && !pR1) send(L"pad:r1");
                        if (st && !pStart) send(L"pad:start");

                        pUp = up; pDown = down; pLeft = left; pRight = right;
                        pA = a; pB = b; pL1 = l1; pR1 = r1; pStart = st;
                    }
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(20));
            }
        }).detach();
    }

    void tap(float left, float right, int ms)
    {
        const float strength = std::clamp(std::max(left, right), 0.0f, 1.0f);
        if (strength <= 0.01f || ms <= 0)
            return;
        @autoreleasepool
        {
            GCController *active = nil;
            for (GCController *c in [GCController controllers])
            {
                if (c.haptics)
                {
                    active = c;
                    break;
                }
            }
            if (!active || !active.haptics)
                return;
            CHHapticEngine *engine = [active.haptics createEngineWithLocality:GCHapticsLocalityDefault];
            if (!engine)
                return;
            NSError *err = nil;
            if (![engine startAndReturnError:&err])
                return;
            CHHapticEventParameter *intensity =
                [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity value:strength];
            CHHapticEventParameter *sharpness =
                [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness value:0.5f];
            CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                              parameters:@[intensity, sharpness]
                                                            relativeTime:0.0
                                                                duration:std::clamp(ms / 1000.0, 0.01, 0.5)];
            CHHapticPattern *pat = [[CHHapticPattern alloc] initWithEvents:@[ev] parameters:@[] error:&err];
            if (pat)
            {
                id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pat error:&err];
                [player startAtTime:CHHapticTimeImmediate error:&err];
            }
        }
    }
}

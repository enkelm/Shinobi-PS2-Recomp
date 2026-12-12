// LOCAL PATCH (macOS Metal): native DualSense / DualSense Edge input, HD haptics (CoreHaptics), and L2 adaptive
// trigger resistance via Apple's GameController framework. Follows Apple GPTK 4 using-game-controller best practices:
// checks feature support directly rather than assuming capabilities from productCategory, uses GCDeviceHaptics with
// left/right handle localities falling back to GCHapticsLocalityDefault, and reuses CHHapticEngine instances.
#import <CoreHaptics/CoreHaptics.h>
#import <Foundation/Foundation.h>
#import <GameController/GameController.h>

#include "runtime/ps2_settings.h"

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <mutex>
#include <vector>

struct Ps2xDualSenseInput
{
    uint8_t lx, ly, rx, ry;
    uint8_t l2, r2;
    uint8_t hat;
    bool square, cross, circle, triangle, l1, r1, l2Button, r2Button, create, options, l3, r3, ps;
};

bool ps2xCoopHapticForPad();

namespace
{
    struct MacDualSenseState
    {
        std::mutex mutex;
        GCController *__strong controller = nil;
        CHHapticEngine *__strong leftEngine = nil;
        CHHapticEngine *__strong rightEngine = nil;
        CHHapticEngine *__strong defaultEngine = nil;
        bool lastTriggerResist = false;
        bool initialized = false;
        id __strong connectObs = nil;
        id __strong disconnectObs = nil;

        CHHapticEngine *makeStartedEngine(GCDeviceHaptics *haptics, GCHapticsLocality locality)
        {
            if (!haptics)
                return nil;
            CHHapticEngine *engine = [haptics createEngineWithLocality:locality];
            if (!engine)
                return nil;
            NSError *err = nil;
            if (![engine startAndReturnError:&err])
            {
                std::fprintf(stderr, "[dualsense-macos] CHHapticEngine start failed: %s\n",
                             err ? err.localizedDescription.UTF8String : "unknown");
                return nil;
            }
            __weak CHHapticEngine *weakEngine = engine;
            engine.resetHandler = ^{
                CHHapticEngine *strong = weakEngine;
                if (strong)
                {
                    NSError *restartErr = nil;
                    [strong startAndReturnError:&restartErr];
                }
            };
            return engine;
        }

        void detachLocked()
        {
            if (controller && [controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]])
            {
                GCDualSenseGamepad *ds = (GCDualSenseGamepad *)controller.extendedGamepad;
                [ds.leftTrigger setModeOff];
                [ds.rightTrigger setModeOff];
            }
            if (leftEngine)
                [leftEngine stopWithCompletionHandler:nil];
            if (rightEngine)
                [rightEngine stopWithCompletionHandler:nil];
            if (defaultEngine)
                [defaultEngine stopWithCompletionHandler:nil];
            leftEngine = nil;
            rightEngine = nil;
            defaultEngine = nil;
            controller = nil;
            lastTriggerResist = false;
        }

        void attachLocked(GCController *ctrl)
        {
            if (!ctrl)
                return;
            detachLocked();
            controller = ctrl;
            if (ctrl.haptics)
            {
                leftEngine = makeStartedEngine(ctrl.haptics, GCHapticsLocalityLeftHandle);
                rightEngine = makeStartedEngine(ctrl.haptics, GCHapticsLocalityRightHandle);
                if (!leftEngine && !rightEngine)
                    defaultEngine = makeStartedEngine(ctrl.haptics, GCHapticsLocalityDefault);
            }
            const bool isDualSense = [ctrl.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]];
            std::fprintf(stderr, "[dualsense-macos] connected: %s (DualSense profile: %s, haptics: %s)\n",
                         ctrl.vendorName ? ctrl.vendorName.UTF8String : "Controller",
                         isDualSense ? "yes" : "no",
                         (leftEngine || rightEngine || defaultEngine) ? "on" : "off");
        }

        void ensureInitialized()
        {
            std::lock_guard<std::mutex> lock(mutex);
            if (initialized)
                return;
            initialized = true;

            // Pick an already-connected DualSense (or first extended gamepad with haptics) if present.
            GCController *best = nil;
            for (GCController *c in [GCController controllers])
            {
                if ([c.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]])
                {
                    best = c;
                    break;
                }
                if (!best && c.extendedGamepad)
                    best = c;
            }
            if (best)
                attachLocked(best);

            NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
            connectObs = [nc addObserverForName:GCControllerDidConnectNotification
                                         object:nil
                                          queue:nil
                                     usingBlock:^(NSNotification *note) {
                                         GCController *c = note.object;
                                         std::lock_guard<std::mutex> l(mutex);
                                         if (!controller || [c.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]])
                                             attachLocked(c);
                                     }];
            disconnectObs = [nc addObserverForName:GCControllerDidDisconnectNotification
                                            object:nil
                                             queue:nil
                                        usingBlock:^(NSNotification *note) {
                                            GCController *c = note.object;
                                            std::lock_guard<std::mutex> l(mutex);
                                            if (controller == c)
                                                detachLocked();
                                        }];
        }

        void updateAdaptiveTriggerLocked()
        {
            if (!controller || ![controller.extendedGamepad isKindOfClass:[GCDualSenseGamepad class]])
                return;
            const bool resist = ps2x::settings::getBool("input", "haptics") &&
                                ps2x::settings::getBool("input", "trigger_resistance");
            if (resist == lastTriggerResist)
                return;
            lastTriggerResist = resist;
            GCDualSenseGamepad *ds = (GCDualSenseGamepad *)controller.extendedGamepad;
            if (resist)
            {
                // Firm resistance before ninja magic triggers, matching the Windows HID trigger wall.
                [ds.leftTrigger setModeFeedbackWithStartPosition:0.18f resistiveStrength:0.75f];
            }
            else
            {
                [ds.leftTrigger setModeOff];
            }
        }

        void playOne(CHHapticEngine *engine, float intensity, float sharpness, float durationSec, float delaySec)
        {
            if (!engine || intensity <= 0.001f)
                return;
            CHHapticEventParameter *pInt =
                [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticIntensity
                                                              value:std::clamp(intensity, 0.0f, 1.0f)];
            CHHapticEventParameter *pSharp =
                [[CHHapticEventParameter alloc] initWithParameterID:CHHapticEventParameterIDHapticSharpness
                                                              value:std::clamp(sharpness, 0.0f, 1.0f)];
            CHHapticEvent *ev = [[CHHapticEvent alloc] initWithEventType:CHHapticEventTypeHapticContinuous
                                                              parameters:@[ pInt, pSharp ]
                                                            relativeTime:std::max(0.0f, delaySec)
                                                                duration:std::max(0.015f, durationSec)];
            NSError *err = nil;
            CHHapticPattern *pattern = [[CHHapticPattern alloc] initWithEvents:@[ ev ] parameters:@[] error:&err];
            if (!pattern)
                return;
            id<CHHapticPatternPlayer> player = [engine createPlayerWithPattern:pattern error:&err];
            if (player)
                [player startAtTime:CHHapticTimeImmediate error:&err];
        }
    };

    MacDualSenseState &state()
    {
        static MacDualSenseState s;
        return s;
    }

    uint8_t axisToByte(float v, bool invert)
    {
        const float x = invert ? -v : v;
        const int scaled = static_cast<int>(std::lround((std::clamp(x, -1.0f, 1.0f) + 1.0f) * 127.5f));
        return static_cast<uint8_t>(std::clamp(scaled, 0, 255));
    }

    uint8_t dpadToHat(bool up, bool down, bool left, bool right)
    {
        if (up && right) return 1;
        if (right && down) return 3;
        if (down && left) return 5;
        if (left && up) return 7;
        if (up) return 0;
        if (right) return 2;
        if (down) return 4;
        if (left) return 6;
        return 8;
    }
}

bool ps2xDualSenseRead(Ps2xDualSenseInput &out)
{
    @autoreleasepool
    {
        auto &s = state();
        s.ensureInitialized();
        std::lock_guard<std::mutex> lock(s.mutex);
        if (!s.controller || !s.controller.extendedGamepad)
            return false;
        s.updateAdaptiveTriggerLocked();
        GCExtendedGamepad *gp = s.controller.extendedGamepad;
        out.lx = axisToByte(gp.leftThumbstick.xAxis.value, false);
        out.ly = axisToByte(gp.leftThumbstick.yAxis.value, true);
        out.rx = axisToByte(gp.rightThumbstick.xAxis.value, false);
        out.ry = axisToByte(gp.rightThumbstick.yAxis.value, true);
        out.l2 = static_cast<uint8_t>(std::clamp(static_cast<int>(std::lround(gp.leftTrigger.value * 255.0f)), 0, 255));
        out.r2 = static_cast<uint8_t>(std::clamp(static_cast<int>(std::lround(gp.rightTrigger.value * 255.0f)), 0, 255));
        out.hat = dpadToHat(gp.dpad.up.pressed, gp.dpad.down.pressed, gp.dpad.left.pressed, gp.dpad.right.pressed);
        // PlayStation face mapping on GCExtendedGamepad: A=Cross, B=Circle, X=Square, Y=Triangle.
        out.cross = gp.buttonA.pressed;
        out.circle = gp.buttonB.pressed;
        out.square = gp.buttonX.pressed;
        out.triangle = gp.buttonY.pressed;
        out.l1 = gp.leftShoulder.pressed;
        out.r1 = gp.rightShoulder.pressed;
        out.l2Button = gp.leftTrigger.pressed;
        out.r2Button = gp.rightTrigger.pressed;
        out.create = gp.buttonOptions ? gp.buttonOptions.pressed : false;
        out.options = gp.buttonMenu.pressed;
        out.l3 = gp.leftThumbstickButton ? gp.leftThumbstickButton.pressed : false;
        out.r3 = gp.rightThumbstickButton ? gp.rightThumbstickButton.pressed : false;
        out.ps = gp.buttonHome ? gp.buttonHome.pressed : false;
        return true;
    }
}

void ps2xHapticPulse(float left, float right, float ms, float delayMs)
{
    if (!ps2xCoopHapticForPad())
        return;
    if (!ps2x::settings::getBool("input", "haptics"))
        return;
    const float strength =
        static_cast<float>(std::clamp(ps2x::settings::getNumber("input", "haptic_strength"), 0, 100)) / 100.0f;
    if (strength <= 0.001f)
        return;
    @autoreleasepool
    {
        auto &s = state();
        s.ensureInitialized();
        std::lock_guard<std::mutex> lock(s.mutex);
        const float sharpness = ms < 70.0f ? 0.75f : ms < 150.0f ? 0.45f : 0.2f;
        const float dur = ms / 1000.0f;
        const float del = delayMs / 1000.0f;
        if (s.leftEngine || s.rightEngine)
        {
            s.playOne(s.leftEngine, left * strength, sharpness, dur, del);
            s.playOne(s.rightEngine, right * strength, sharpness, dur, del);
        }
        else if (s.defaultEngine)
        {
            s.playOne(s.defaultEngine, std::max(left, right) * strength, sharpness, dur, del);
        }
    }
}

void ps2xDualSenseShutdown()
{
    @autoreleasepool
    {
        auto &s = state();
        std::lock_guard<std::mutex> lock(s.mutex);
        s.detachLocked();
        if (s.connectObs)
        {
            [[NSNotificationCenter defaultCenter] removeObserver:s.connectObs];
            s.connectObs = nil;
        }
        if (s.disconnectObs)
        {
            [[NSNotificationCenter defaultCenter] removeObserver:s.disconnectObs];
            s.disconnectObs = nil;
        }
    }
}

bool ps2xHapticAudioActive()
{
    @autoreleasepool
    {
        auto &s = state();
        s.ensureInitialized();
        std::lock_guard<std::mutex> lock(s.mutex);
        return s.leftEngine != nil || s.rightEngine != nil || s.defaultEngine != nil;
    }
}

void ps2xHapticAudioPulse(float left, float right, float ms, float delayMs)
{
    ps2xHapticPulse(left, right, ms, delayMs);
}

void ps2xHapticAudioSweep(float left, float right, float freq, float freqEnd, float ms, float delayMs)
{
    if (!ps2x::settings::getBool("input", "haptics"))
        return;
    const float strength =
        static_cast<float>(std::clamp(ps2x::settings::getNumber("input", "haptic_strength"), 0, 100)) / 100.0f;
    if (strength <= 0.001f)
        return;
    @autoreleasepool
    {
        auto &s = state();
        s.ensureInitialized();
        std::lock_guard<std::mutex> lock(s.mutex);
        const float avgFreq = 0.5f * (freq + (freqEnd > 0.0f ? freqEnd : freq));
        const float sharpness = std::clamp((avgFreq - 50.0f) / 200.0f, 0.1f, 0.9f);
        const float dur = ms / 1000.0f;
        const float del = delayMs / 1000.0f;
        if (s.leftEngine || s.rightEngine)
        {
            s.playOne(s.leftEngine, left * strength, sharpness, dur, del);
            s.playOne(s.rightEngine, right * strength, sharpness, dur, del);
        }
        else if (s.defaultEngine)
        {
            s.playOne(s.defaultEngine, std::max(left, right) * strength, sharpness, dur, del);
        }
    }
}

void ps2xHapticBtActive(bool) {}
bool ps2xHapticBtIsActive() { return false; }
void ps2xHapticRenderStereo(float *lr, unsigned frames, double)
{
    if (lr && frames > 0)
        std::fill(lr, lr + frames * 2u, 0.0f);
}

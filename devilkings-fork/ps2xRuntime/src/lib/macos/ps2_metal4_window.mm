// LOCAL PATCH (macOS Metal 4): Pure native AppKit NSWindow + CAMetalLayer + NSEvent + GCController + Retina
// CoreGraphics/CoreText HUD overlay + raudio.c host helpers.
// Replaces GLFW and OpenGL 3.3 completely on macOS Apple Silicon (zero OpenGL.framework, zero NSOpenGLContext).
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreText/CoreText.h>
#import <GameController/GameController.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/CAMetalLayer.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#include "runtime/macos/ps2_metal4_window.h"
#include "raylib.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <mach/mach_time.h>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace
{
    constexpr int kMaxKeys = 512;
    constexpr int kMaxMouseButtons = 8;
    constexpr int kMaxGamepads = 4;
    constexpr int kMaxGamepadButtons = 24;
    constexpr int kMaxGamepadAxes = 6;

    // macOS virtual keycodes -> raylib KEY_* (no Carbon header required)
    int macKeyCodeToRaylib(unsigned short kc)
    {
        switch (kc)
        {
        case 0x00: return KEY_A;
        case 0x0B: return KEY_B;
        case 0x08: return KEY_C;
        case 0x02: return KEY_D;
        case 0x0E: return KEY_E;
        case 0x03: return KEY_F;
        case 0x05: return KEY_G;
        case 0x04: return KEY_H;
        case 0x22: return KEY_I;
        case 0x26: return KEY_J;
        case 0x28: return KEY_K;
        case 0x25: return KEY_L;
        case 0x2E: return KEY_M;
        case 0x2D: return KEY_N;
        case 0x1F: return KEY_O;
        case 0x23: return KEY_P;
        case 0x0C: return KEY_Q;
        case 0x0F: return KEY_R;
        case 0x01: return KEY_S;
        case 0x11: return KEY_T;
        case 0x20: return KEY_U;
        case 0x09: return KEY_V;
        case 0x0D: return KEY_W;
        case 0x07: return KEY_X;
        case 0x10: return KEY_Y;
        case 0x06: return KEY_Z;
        case 0x1D: return KEY_ZERO;
        case 0x12: return KEY_ONE;
        case 0x13: return KEY_TWO;
        case 0x14: return KEY_THREE;
        case 0x15: return KEY_FOUR;
        case 0x17: return KEY_FIVE;
        case 0x16: return KEY_SIX;
        case 0x1A: return KEY_SEVEN;
        case 0x1C: return KEY_EIGHT;
        case 0x19: return KEY_NINE;
        case 0x24: return KEY_ENTER;
        case 0x30: return KEY_TAB;
        case 0x31: return KEY_SPACE;
        case 0x33: return KEY_BACKSPACE;
        case 0x35: return KEY_ESCAPE;
        case 0x75: return KEY_DELETE;
        case 0x73: return KEY_HOME;
        case 0x77: return KEY_END;
        case 0x74: return KEY_PAGE_UP;
        case 0x79: return KEY_PAGE_DOWN;
        case 0x7B: return KEY_LEFT;
        case 0x7C: return KEY_RIGHT;
        case 0x7D: return KEY_DOWN;
        case 0x7E: return KEY_UP;
        case 0x7A: return KEY_F1;
        case 0x78: return KEY_F2;
        case 0x63: return KEY_F3;
        case 0x76: return KEY_F4;
        case 0x60: return KEY_F5;
        case 0x61: return KEY_F6;
        case 0x62: return KEY_F7;
        case 0x64: return KEY_F8;
        case 0x65: return KEY_F9;
        case 0x6D: return KEY_F10;
        case 0x67: return KEY_F11;
        case 0x6F: return KEY_F12;
        case 0x38: return KEY_LEFT_SHIFT;
        case 0x3C: return KEY_RIGHT_SHIFT;
        case 0x3B: return KEY_LEFT_CONTROL;
        case 0x3E: return KEY_RIGHT_CONTROL;
        case 0x3A: return KEY_LEFT_ALT;
        case 0x3D: return KEY_RIGHT_ALT;
        case 0x37: return KEY_LEFT_SUPER;
        case 0x36: return KEY_RIGHT_SUPER;
        case 0x1B: return KEY_MINUS;
        case 0x18: return KEY_EQUAL;
        case 0x21: return KEY_LEFT_BRACKET;
        case 0x1E: return KEY_RIGHT_BRACKET;
        case 0x2A: return KEY_BACKSLASH;
        case 0x29: return KEY_SEMICOLON;
        case 0x27: return KEY_APOSTROPHE;
        case 0x2B: return KEY_COMMA;
        case 0x2F: return KEY_PERIOD;
        case 0x2C: return KEY_SLASH;
        case 0x32: return KEY_GRAVE;
        case 0x52: return KEY_KP_0;
        case 0x53: return KEY_KP_1;
        case 0x54: return KEY_KP_2;
        case 0x55: return KEY_KP_3;
        case 0x56: return KEY_KP_4;
        case 0x57: return KEY_KP_5;
        case 0x58: return KEY_KP_6;
        case 0x59: return KEY_KP_7;
        case 0x5B: return KEY_KP_8;
        case 0x5C: return KEY_KP_9;
        case 0x41: return KEY_KP_DECIMAL;
        case 0x4B: return KEY_KP_DIVIDE;
        case 0x43: return KEY_KP_MULTIPLY;
        case 0x4E: return KEY_KP_SUBTRACT;
        case 0x45: return KEY_KP_ADD;
        case 0x4C: return KEY_KP_ENTER;
        default: return KEY_NULL;
        }
    }

    struct HostState
    {
        NSWindow *window = nil;
        NSView *metalView = nil;
        id<NSWindowDelegate> winDelegate = nil;
        std::unique_ptr<ps2x::metal4::Metal4Presenter> presenter;

        bool ready = false;
        bool shouldClose = false;
        bool focused = true;
        bool fullscreen = false;
        bool cursorDisabled = false;
        bool cursorHidden = false;
        unsigned int configFlags = 0;
        int exitKey = KEY_ESCAPE;
        int width = 1280;
        int height = 720;
        float backingScale = 1.0f;

        // Timing (mach_absolute_time)
        uint64_t startTicks = 0;
        double tickToSec = 0.0;

        // Keyboard state
        std::array<uint8_t, kMaxKeys> keyDown{};
        std::array<uint8_t, kMaxKeys> keyPrev{};
        std::vector<int> keyPressQueue;

        // Mouse state
        std::array<uint8_t, kMaxMouseButtons> mouseDown{};
        std::array<uint8_t, kMaxMouseButtons> mousePrev{};
        float mouseX = 0.0f;
        float mouseY = 0.0f;
        float mouseDeltaX = 0.0f;
        float mouseDeltaY = 0.0f;
        float mouseWheelY = 0.0f;

        // Gamepad state (GCController)
        struct PadSnapshot
        {
            bool connected = false;
            std::string name;
            std::array<uint8_t, kMaxGamepadButtons> down{};
            std::array<uint8_t, kMaxGamepadButtons> prev{};
            std::array<float, kMaxGamepadAxes> axes{};
        };
        std::array<PadSnapshot, kMaxGamepads> pads{};

        // 2D Retina HUD overlay (CoreGraphics + CoreText, premultiplied RGBA8)
        std::vector<uint8_t> hudPixels;
        uint32_t hudW = 0;
        uint32_t hudH = 0;
        CGContextRef hudCtx = nullptr;
        bool hudDirty = false;
        bool hudClearedThisFrame = false;

        void initClock()
        {
            if (tickToSec == 0.0)
            {
                mach_timebase_info_data_t tb{};
                mach_timebase_info(&tb);
                tickToSec = (static_cast<double>(tb.numer) / static_cast<double>(tb.denom)) * 1e-9;
                startTicks = mach_absolute_time();
            }
        }

        double nowSeconds()
        {
            initClock();
            return static_cast<double>(mach_absolute_time() - startTicks) * tickToSec;
        }

        void releaseHudContext()
        {
            if (hudCtx)
            {
                CGContextRelease(hudCtx);
                hudCtx = nullptr;
            }
            hudPixels.clear();
            hudW = hudH = 0;
        }

        CGContextRef ensureHudContextForDraw()
        {
            const uint32_t w = static_cast<uint32_t>(std::max(1, width));
            const uint32_t h = static_cast<uint32_t>(std::max(1, height));
            if (!hudCtx || hudW != w || hudH != h)
            {
                releaseHudContext();
                hudW = w;
                hudH = h;
                hudPixels.assign(static_cast<size_t>(w) * h * 4u, 0u);
                CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
                hudCtx = CGBitmapContextCreate(hudPixels.data(), w, h, 8, w * 4u, cs,
                                               static_cast<uint32_t>(kCGImageAlphaPremultipliedLast) |
                                                   static_cast<uint32_t>(kCGBitmapByteOrder32Big));
                CGColorSpaceRelease(cs);
                if (hudCtx)
                {
                    // Flip to top-left origin matching raylib's 2D screen coordinates
                    CGContextTranslateCTM(hudCtx, 0.0, static_cast<CGFloat>(h));
                    CGContextScaleCTM(hudCtx, 1.0, -1.0);
                }
            }
            if (hudCtx && !hudClearedThisFrame)
            {
                std::memset(hudPixels.data(), 0, hudPixels.size());
                hudClearedThisFrame = true;
            }
            hudDirty = true;
            return hudCtx;
        }

        void syncDrawableSize()
        {
            if (!window || !metalView)
                return;
            const NSRect bounds = metalView.bounds;
            const CGFloat scale = window.backingScaleFactor > 0.0 ? window.backingScaleFactor : 1.0;
            width = std::max(1, static_cast<int>(std::lround(bounds.size.width)));
            height = std::max(1, static_cast<int>(std::lround(bounds.size.height)));
            backingScale = static_cast<float>(scale);
            const uint32_t pxW = static_cast<uint32_t>(std::max<long>(1L, std::lround(bounds.size.width * scale)));
            const uint32_t pxH = static_cast<uint32_t>(std::max<long>(1L, std::lround(bounds.size.height * scale)));
            if (presenter)
                presenter->resize(pxW, pxH);
        }

        void pollGameControllers()
        {
            NSArray<GCController *> *controllers = [GCController controllers];
            for (int i = 0; i < kMaxGamepads; ++i)
            {
                auto &p = pads[i];
                p.prev = p.down;
                p.down.fill(0);
                p.axes.fill(0.0f);
                p.axes[GAMEPAD_AXIS_LEFT_TRIGGER] = -1.0f;
                p.axes[GAMEPAD_AXIS_RIGHT_TRIGGER] = -1.0f;

                if (i >= static_cast<int>(controllers.count))
                {
                    p.connected = false;
                    continue;
                }
                GCController *ctrl = controllers[i];
                GCExtendedGamepad *gp = ctrl.extendedGamepad;
                if (!gp)
                {
                    p.connected = false;
                    continue;
                }
                p.connected = true;
                p.name = ctrl.vendorName ? ctrl.vendorName.UTF8String : "Apple Game Controller";

                // Map GCExtendedGamepad -> raylib GAMEPAD_BUTTON_*
                p.down[GAMEPAD_BUTTON_LEFT_FACE_UP] = gp.dpad.up.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_LEFT_FACE_RIGHT] = gp.dpad.right.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_LEFT_FACE_DOWN] = gp.dpad.down.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_LEFT_FACE_LEFT] = gp.dpad.left.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_FACE_UP] = gp.buttonY.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_FACE_RIGHT] = gp.buttonB.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_FACE_DOWN] = gp.buttonA.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_FACE_LEFT] = gp.buttonX.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_LEFT_TRIGGER_1] = gp.leftShoulder.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_LEFT_TRIGGER_2] = gp.leftTrigger.value > 0.25f ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_TRIGGER_1] = gp.rightShoulder.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_TRIGGER_2] = gp.rightTrigger.value > 0.25f ? 1 : 0;
                p.down[GAMEPAD_BUTTON_MIDDLE_LEFT] = gp.buttonOptions.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_MIDDLE_RIGHT] = gp.buttonMenu.isPressed ? 1 : 0;
                if (@available(macOS 11.0, *))
                {
                    p.down[GAMEPAD_BUTTON_MIDDLE] = gp.buttonHome.isPressed ? 1 : 0;
                }
                p.down[GAMEPAD_BUTTON_LEFT_THUMB] = gp.leftThumbstickButton.isPressed ? 1 : 0;
                p.down[GAMEPAD_BUTTON_RIGHT_THUMB] = gp.rightThumbstickButton.isPressed ? 1 : 0;

                // Axes (raylib Y is inverted relative to GCController: up = -1, down = +1)
                p.axes[GAMEPAD_AXIS_LEFT_X] = gp.leftThumbstick.xAxis.value;
                p.axes[GAMEPAD_AXIS_LEFT_Y] = -gp.leftThumbstick.yAxis.value;
                p.axes[GAMEPAD_AXIS_RIGHT_X] = gp.rightThumbstick.xAxis.value;
                p.axes[GAMEPAD_AXIS_RIGHT_Y] = -gp.rightThumbstick.yAxis.value;
                p.axes[GAMEPAD_AXIS_LEFT_TRIGGER] = gp.leftTrigger.value * 2.0f - 1.0f;
                p.axes[GAMEPAD_AXIS_RIGHT_TRIGGER] = gp.rightTrigger.value * 2.0f - 1.0f;
            }
        }
    };

    HostState &host()
    {
        static HostState s;
        return s;
    }

    void handleModifierKey(NSEventModifierFlags flags, NSEventModifierFlags mask, int rlKey)
    {
        if (rlKey > 0 && rlKey < kMaxKeys)
            host().keyDown[rlKey] = (flags & mask) ? 1 : 0;
    }
}

@interface ShinobiMetalView : NSView
@end

@implementation ShinobiMetalView
- (BOOL)wantsUpdateLayer { return YES; }
- (CALayer *)makeBackingLayer { return [CAMetalLayer layer]; }
- (BOOL)acceptsFirstResponder { return YES; }
- (BOOL)canBecomeKeyView { return YES; }

- (void)viewDidChangeBackingProperties
{
    [super viewDidChangeBackingProperties];
    host().syncDrawableSize();
}

- (void)setFrameSize:(NSSize)newSize
{
    [super setFrameSize:newSize];
    host().syncDrawableSize();
}

- (void)keyDown:(NSEvent *)event
{
    const int k = macKeyCodeToRaylib(event.keyCode);
    if (k > 0 && k < kMaxKeys)
    {
        if (!host().keyDown[k])
            host().keyPressQueue.push_back(k);
        host().keyDown[k] = 1;
        if (host().exitKey != KEY_NULL && k == host().exitKey)
            host().shouldClose = true;
    }
}

- (void)keyUp:(NSEvent *)event
{
    const int k = macKeyCodeToRaylib(event.keyCode);
    if (k > 0 && k < kMaxKeys)
        host().keyDown[k] = 0;
}

- (void)flagsChanged:(NSEvent *)event
{
    const NSEventModifierFlags f = event.modifierFlags;
    handleModifierKey(f, NSEventModifierFlagShift, KEY_LEFT_SHIFT);
    handleModifierKey(f, NSEventModifierFlagControl, KEY_LEFT_CONTROL);
    handleModifierKey(f, NSEventModifierFlagOption, KEY_LEFT_ALT);
    handleModifierKey(f, NSEventModifierFlagCommand, KEY_LEFT_SUPER);
}

- (void)mouseDown:(NSEvent *)event { host().mouseDown[MOUSE_BUTTON_LEFT] = 1; }
- (void)mouseUp:(NSEvent *)event { host().mouseDown[MOUSE_BUTTON_LEFT] = 0; }
- (void)rightMouseDown:(NSEvent *)event { host().mouseDown[MOUSE_BUTTON_RIGHT] = 1; }
- (void)rightMouseUp:(NSEvent *)event { host().mouseDown[MOUSE_BUTTON_RIGHT] = 0; }
- (void)otherMouseDown:(NSEvent *)event
{
    const int b = static_cast<int>(event.buttonNumber);
    if (b >= 0 && b < kMaxMouseButtons)
        host().mouseDown[b] = 1;
}
- (void)otherMouseUp:(NSEvent *)event
{
    const int b = static_cast<int>(event.buttonNumber);
    if (b >= 0 && b < kMaxMouseButtons)
        host().mouseDown[b] = 0;
}

- (void)handleMouseMove:(NSEvent *)event
{
    host().mouseDeltaX += static_cast<float>(event.deltaX);
    host().mouseDeltaY += static_cast<float>(event.deltaY);
    const NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    host().mouseX = static_cast<float>(pt.x);
    host().mouseY = static_cast<float>(self.bounds.size.height - pt.y);
}

- (void)mouseMoved:(NSEvent *)event { [self handleMouseMove:event]; }
- (void)mouseDragged:(NSEvent *)event { [self handleMouseMove:event]; }
- (void)rightMouseDragged:(NSEvent *)event { [self handleMouseMove:event]; }
- (void)otherMouseDragged:(NSEvent *)event { [self handleMouseMove:event]; }

- (void)scrollWheel:(NSEvent *)event
{
    host().mouseWheelY += static_cast<float>(event.scrollingDeltaY);
}
@end

@interface ShinobiWindowDelegate : NSObject <NSWindowDelegate>
@end

@implementation ShinobiWindowDelegate
- (BOOL)windowShouldClose:(NSWindow *)sender
{
    (void)sender;
    host().shouldClose = true;
    return YES;
}
- (void)windowDidResize:(NSNotification *)notification
{
    (void)notification;
    host().syncDrawableSize();
}
- (void)windowDidBecomeKey:(NSNotification *)notification
{
    (void)notification;
    host().focused = true;
}
- (void)windowDidResignKey:(NSNotification *)notification
{
    (void)notification;
    host().focused = false;
    host().keyDown.fill(0);
    host().mouseDown.fill(0);
}
- (void)windowDidEnterFullScreen:(NSNotification *)notification
{
    (void)notification;
    host().fullscreen = true;
    host().syncDrawableSize();
}
- (void)windowDidExitFullScreen:(NSNotification *)notification
{
    (void)notification;
    host().fullscreen = false;
    host().syncDrawableSize();
}
@end

@interface ShinobiWindow : NSWindow
@end

@implementation ShinobiWindow
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return YES; }
- (NSRect)constrainFrameRect:(NSRect)frameRect toScreen:(NSScreen *)screen
{
    if ((self.styleMask & NSWindowStyleMaskTitled) == 0)
        return frameRect;
    return [super constrainFrameRect:frameRect toScreen:screen];
}
@end

namespace ps2x::metal4
{
    void pumpEvents()
    {
        @autoreleasepool
        {
            auto &h = host();
            h.keyPrev = h.keyDown;
            h.mousePrev = h.mouseDown;
            h.mouseDeltaX = 0.0f;
            h.mouseDeltaY = 0.0f;
            h.mouseWheelY = 0.0f;
            h.keyPressQueue.clear();

            for (;;)
            {
                NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                                 untilDate:nil
                                                    inMode:NSDefaultRunLoopMode
                                                   dequeue:YES];
                if (!ev)
                    break;
                [NSApp sendEvent:ev];
            }
            [NSApp updateWindows];
            h.pollGameControllers();
        }
    }

    void beginHudOverlay()
    {
        auto &h = host();
        h.hudDirty = false;
        h.hudClearedThisFrame = false;
    }

    void presentFrame(PresentParams params)
    {
        auto &h = host();
        if (!h.presenter)
            return;
        if (h.hudDirty && !h.hudPixels.empty() && h.hudW > 0 && h.hudH > 0)
        {
            params.overlayRgba = h.hudPixels.data();
            params.overlayWidth = h.hudW;
            params.overlayHeight = h.hudH;
            params.overlayVisible = true;
        }
        h.presenter->present(params);
    }

    Metal4Presenter *windowPresenter()
    {
        return host().presenter.get();
    }
}

// ---- Native AppKit + Metal 4 implementation of raylib C window, input, time, and 2D HUD overlay APIs ----

extern "C"
{

void SetConfigFlags(unsigned int flags) { host().configFlags = flags; }
void SetExitKey(int key) { host().exitKey = key; }
void SetTargetFPS(int fps) { (void)fps; }

void InitWindow(int width, int height, const char *title)
{
    @autoreleasepool
    {
        auto &h = host();
        h.initClock();

        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [NSApp finishLaunching];

        const int w = std::max(320, width);
        const int hgt = std::max(240, height);
        const NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                        NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;

        NSRect rect = NSMakeRect(0, 0, w, hgt);
        NSWindow *win = [[ShinobiWindow alloc] initWithContentRect:rect
                                                         styleMask:style
                                                           backing:NSBackingStoreBuffered
                                                             defer:NO];
        win.releasedWhenClosed = NO;
        win.title = title ? [NSString stringWithUTF8String:title] : @"Shinobi";
        win.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
        win.acceptsMouseMovedEvents = YES;
        [win center];

        ShinobiMetalView *view = [[ShinobiMetalView alloc] initWithFrame:NSMakeRect(0, 0, w, hgt)];
        view.wantsLayer = YES;
        view.layerContentsRedrawPolicy = NSViewLayerContentsRedrawDuringViewResize;
        view.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        win.contentView = view;

        ShinobiWindowDelegate *del = [[ShinobiWindowDelegate alloc] init];
        win.delegate = del;

        h.window = win;
        h.metalView = view;
        h.winDelegate = del;
        h.shouldClose = false;
        h.focused = true;
        h.width = w;
        h.height = hgt;
        h.backingScale = static_cast<float>(win.backingScaleFactor > 0.0 ? win.backingScaleFactor : 1.0);

        const uint32_t pxW = static_cast<uint32_t>(std::lround(w * h.backingScale));
        const uint32_t pxH = static_cast<uint32_t>(std::lround(hgt * h.backingScale));
        h.presenter = std::make_unique<ps2x::metal4::Metal4Presenter>();
        if (!h.presenter->initialize((__bridge void *)view, pxW, pxH))
            std::fprintf(stderr, "[metal4-window] WARNING: Metal4Presenter failed to initialize\n");

        [win makeKeyAndOrderFront:nil];
        [win makeFirstResponder:view];
        [NSApp activateIgnoringOtherApps:YES];

        h.ready = true;
    }
}

void CloseWindow(void)
{
    @autoreleasepool
    {
        auto &h = host();
        if (h.cursorDisabled)
        {
            CGAssociateMouseAndMouseCursorPosition(true);
            [NSCursor unhide];
            h.cursorDisabled = false;
        }
        h.releaseHudContext();
        if (h.presenter)
        {
            h.presenter->shutdown();
            h.presenter.reset();
        }
        if (h.window)
        {
            h.window.delegate = nil;
            [h.window orderOut:nil];
            [h.window close];
            h.window = nil;
        }
        h.metalView = nil;
        h.winDelegate = nil;
        h.ready = false;
    }
}

bool IsWindowReady(void) { return host().ready; }
bool WindowShouldClose(void) { return host().shouldClose; }
bool IsWindowFocused(void) { return host().focused; }
bool IsWindowFullscreen(void) { return host().fullscreen; }
bool IsWindowState(unsigned int flag) { return (host().configFlags & flag) != 0; }
void *GetWindowHandle(void) { return host().window ? (__bridge void *)host().window : nullptr; }
int GetScreenWidth(void) { return host().width; }
int GetScreenHeight(void) { return host().height; }

void SetWindowTitle(const char *title)
{
    @autoreleasepool
    {
        if (host().window && title)
            host().window.title = [NSString stringWithUTF8String:title];
    }
}

void SetWindowSize(int width, int height)
{
    @autoreleasepool
    {
        auto &h = host();
        if (!h.window)
            return;
        const NSRect oldFrame = h.window.frame;
        NSRect newFrame = [h.window frameRectForContentRect:NSMakeRect(0, 0, std::max(1, width), std::max(1, height))];
        newFrame.origin.x = oldFrame.origin.x;
        newFrame.origin.y = NSMaxY(oldFrame) - newFrame.size.height;
        [h.window setFrame:newFrame display:YES];
        h.syncDrawableSize();
    }
}

void SetWindowPosition(int x, int y)
{
    @autoreleasepool
    {
        auto &h = host();
        if (!h.window)
            return;
        NSScreen *scr = h.window.screen ?: [NSScreen mainScreen];
        const CGFloat topY = scr ? NSMaxY(scr.frame) : 1080.0;
        const CGFloat cocoaY = topY - static_cast<CGFloat>(y) - h.window.frame.size.height;
        [h.window setFrameOrigin:NSMakePoint(static_cast<CGFloat>(x), cocoaY)];
    }
}

Vector2 GetWindowPosition(void)
{
    @autoreleasepool
    {
        auto &h = host();
        if (!h.window)
            return Vector2{0.0f, 0.0f};
        NSScreen *scr = h.window.screen ?: [NSScreen mainScreen];
        const CGFloat topY = scr ? NSMaxY(scr.frame) : 1080.0;
        const NSRect fr = h.window.frame;
        return Vector2{static_cast<float>(fr.origin.x), static_cast<float>(topY - NSMaxY(fr))};
    }
}

void SetWindowState(unsigned int flags)
{
    @autoreleasepool
    {
        auto &h = host();
        h.configFlags |= flags;
        if (!h.window)
            return;
        if (flags & FLAG_WINDOW_UNDECORATED)
        {
            h.window.styleMask = NSWindowStyleMaskBorderless;
            [h.window makeKeyAndOrderFront:nil];
            [h.window makeFirstResponder:h.metalView];
            h.focused = true;
            h.syncDrawableSize();
        }
        if (flags & FLAG_WINDOW_TOPMOST)
            h.window.level = NSFloatingWindowLevel;
    }
}

void ClearWindowState(unsigned int flags)
{
    @autoreleasepool
    {
        auto &h = host();
        h.configFlags &= ~flags;
        if (!h.window)
            return;
        if (flags & FLAG_WINDOW_UNDECORATED)
        {
            h.window.styleMask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                 NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable;
            [h.window makeKeyAndOrderFront:nil];
            [h.window makeFirstResponder:h.metalView];
            h.focused = true;
            h.syncDrawableSize();
        }
        if (flags & FLAG_WINDOW_TOPMOST)
            h.window.level = NSNormalWindowLevel;
    }
}

void ToggleFullscreen(void)
{
    @autoreleasepool
    {
        if (host().window)
            [host().window toggleFullScreen:nil];
    }
}

int GetCurrentMonitor(void) { return 0; }

int GetMonitorWidth(int monitor)
{
    @autoreleasepool
    {
        (void)monitor;
        NSScreen *scr = (host().window && host().window.screen) ? host().window.screen : [NSScreen mainScreen];
        return scr ? static_cast<int>(scr.frame.size.width) : 1920;
    }
}

int GetMonitorHeight(int monitor)
{
    @autoreleasepool
    {
        (void)monitor;
        NSScreen *scr = (host().window && host().window.screen) ? host().window.screen : [NSScreen mainScreen];
        return scr ? static_cast<int>(scr.frame.size.height) : 1080;
    }
}

Vector2 GetMonitorPosition(int monitor)
{
    @autoreleasepool
    {
        (void)monitor;
        NSScreen *scr = (host().window && host().window.screen) ? host().window.screen : [NSScreen mainScreen];
        return scr ? Vector2{static_cast<float>(scr.frame.origin.x), 0.0f} : Vector2{0.0f, 0.0f};
    }
}

int GetMonitorRefreshRate(int monitor)
{
    @autoreleasepool
    {
        (void)monitor;
        NSScreen *scr = (host().window && host().window.screen) ? host().window.screen : [NSScreen mainScreen];
        if (@available(macOS 12.0, *))
        {
            if (scr && scr.maximumFramesPerSecond > 0)
                return static_cast<int>(scr.maximumFramesPerSecond);
        }
        return 60;
    }
}

double GetTime(void) { return host().nowSeconds(); }

// Keyboard
bool IsKeyDown(int key) { return key > 0 && key < kMaxKeys && host().keyDown[key] != 0; }
bool IsKeyPressed(int key) { return key > 0 && key < kMaxKeys && host().keyDown[key] != 0 && host().keyPrev[key] == 0; }
bool IsKeyReleased(int key) { return key > 0 && key < kMaxKeys && host().keyDown[key] == 0 && host().keyPrev[key] != 0; }
int GetKeyPressed(void)
{
    auto &q = host().keyPressQueue;
    if (q.empty())
        return 0;
    const int k = q.front();
    q.erase(q.begin());
    return k;
}

// Mouse & cursor
bool IsMouseButtonDown(int button) { return button >= 0 && button < kMaxMouseButtons && host().mouseDown[button] != 0; }
bool IsMouseButtonPressed(int button) { return button >= 0 && button < kMaxMouseButtons && host().mouseDown[button] != 0 && host().mousePrev[button] == 0; }
Vector2 GetMousePosition(void) { return Vector2{host().mouseX, host().mouseY}; }
Vector2 GetMouseDelta(void) { return Vector2{host().mouseDeltaX, host().mouseDeltaY}; }
float GetMouseWheelMove(void) { return host().mouseWheelY; }

void DisableCursor(void)
{
    if (!host().cursorDisabled)
    {
        CGAssociateMouseAndMouseCursorPosition(false);
        [NSCursor hide];
        host().cursorDisabled = true;
        host().cursorHidden = true;
    }
}

void EnableCursor(void)
{
    if (host().cursorDisabled)
    {
        CGAssociateMouseAndMouseCursorPosition(true);
        [NSCursor unhide];
        host().cursorDisabled = false;
        host().cursorHidden = false;
    }
}

void HideCursor(void)
{
    if (!host().cursorHidden)
    {
        [NSCursor hide];
        host().cursorHidden = true;
    }
}

void ShowCursor(void)
{
    if (host().cursorHidden)
    {
        [NSCursor unhide];
        host().cursorHidden = false;
    }
}

bool IsCursorHidden(void) { return host().cursorHidden; }

// Gamepad (GCController)
bool IsGamepadAvailable(int gamepad)
{
    return gamepad >= 0 && gamepad < kMaxGamepads && host().pads[gamepad].connected;
}

const char *GetGamepadName(int gamepad)
{
    if (gamepad < 0 || gamepad >= kMaxGamepads || !host().pads[gamepad].connected)
        return "";
    return host().pads[gamepad].name.c_str();
}

bool IsGamepadButtonDown(int gamepad, int button)
{
    if (gamepad < 0 || gamepad >= kMaxGamepads || button < 0 || button >= kMaxGamepadButtons)
        return false;
    return host().pads[gamepad].down[button] != 0;
}

bool IsGamepadButtonPressed(int gamepad, int button)
{
    if (gamepad < 0 || gamepad >= kMaxGamepads || button < 0 || button >= kMaxGamepadButtons)
        return false;
    const auto &p = host().pads[gamepad];
    return p.down[button] != 0 && p.prev[button] == 0;
}

float GetGamepadAxisMovement(int gamepad, int axis)
{
    if (gamepad < 0 || gamepad >= kMaxGamepads || axis < 0 || axis >= kMaxGamepadAxes)
        return 0.0f;
    return host().pads[gamepad].axes[axis];
}

// ---- 2D Retina HUD overlay (CoreGraphics + CoreText -> Metal 4 overlay texture) ----

Color Fade(Color color, float alpha)
{
    const float a = std::clamp(alpha, 0.0f, 1.0f);
    return Color{color.r, color.g, color.b, static_cast<unsigned char>(std::lround(a * 255.0f))};
}

void DrawRectangle(int posX, int posY, int width, int height, Color color)
{
    DrawRectangleRec(Rectangle{static_cast<float>(posX), static_cast<float>(posY),
                               static_cast<float>(width), static_cast<float>(height)}, color);
}

void DrawRectangleRec(Rectangle rec, Color color)
{
    CGContextRef ctx = host().ensureHudContextForDraw();
    if (!ctx)
        return;
    CGContextSetRGBFillColor(ctx, color.r / 255.0, color.g / 255.0, color.b / 255.0, color.a / 255.0);
    CGContextFillRect(ctx, CGRectMake(rec.x, rec.y, rec.width, rec.height));
}

void DrawRectangleRounded(Rectangle rec, float roundness, int segments, Color color)
{
    (void)segments;
    CGContextRef ctx = host().ensureHudContextForDraw();
    if (!ctx)
        return;
    const CGFloat radius = std::min(rec.width, rec.height) * 0.5 * std::clamp(roundness, 0.0f, 1.0f);
    CGPathRef path = CGPathCreateWithRoundedRect(CGRectMake(rec.x, rec.y, rec.width, rec.height), radius, radius, nullptr);
    CGContextSetRGBFillColor(ctx, color.r / 255.0, color.g / 255.0, color.b / 255.0, color.a / 255.0);
    CGContextAddPath(ctx, path);
    CGContextFillPath(ctx);
    CGPathRelease(path);
}

Font GetFontDefault(void) { return Font{}; }
Font LoadFontEx(const char *fileName, int fontSize, int *codepoints, int codepointCount)
{
    (void)fileName;
    (void)fontSize;
    (void)codepoints;
    (void)codepointCount;
    return Font{};
}
void UnloadFont(Font font) { (void)font; }

static CTFontRef makeHudCtFont(float fontSize)
{
    return CTFontCreateWithName(CFSTR("Menlo-Bold"), std::max(8.0f, fontSize * 0.85f), nullptr);
}

Vector2 MeasureTextEx(Font font, const char *text, float fontSize, float spacing)
{
    (void)font;
    (void)spacing;
    if (!text || !*text)
        return Vector2{0.0f, fontSize};
    @autoreleasepool
    {
        CTFontRef ctFont = makeHudCtFont(fontSize);
        NSString *ns = [NSString stringWithUTF8String:text];
        if (!ns)
            ns = @"";
        NSDictionary *attrs = @{(__bridge id)kCTFontAttributeName : (__bridge id)ctFont};
        NSAttributedString *as = [[NSAttributedString alloc] initWithString:ns attributes:attrs];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
        CGFloat ascent = 0, descent = 0, leading = 0;
        const double w = CTLineGetTypographicBounds(line, &ascent, &descent, &leading);
        CFRelease(line);
        CFRelease(ctFont);
        return Vector2{static_cast<float>(w), static_cast<float>(ascent + descent)};
    }
}

void DrawTextEx(Font font, const char *text, Vector2 position, float fontSize, float spacing, Color tint)
{
    (void)font;
    (void)spacing;
    if (!text || !*text)
        return;
    CGContextRef ctx = host().ensureHudContextForDraw();
    if (!ctx)
        return;
    @autoreleasepool
    {
        CTFontRef ctFont = makeHudCtFont(fontSize);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        const CGFloat comps[4] = {tint.r / 255.0, tint.g / 255.0, tint.b / 255.0, tint.a / 255.0};
        CGColorRef cgColor = CGColorCreate(cs, comps);
        NSString *ns = [NSString stringWithUTF8String:text];
        if (!ns)
            ns = @"";
        NSDictionary *attrs = @{
            (__bridge id)kCTFontAttributeName : (__bridge id)ctFont,
            (__bridge id)kCTForegroundColorAttributeName : (__bridge id)cgColor,
        };
        NSAttributedString *as = [[NSAttributedString alloc] initWithString:ns attributes:attrs];
        CTLineRef line = CTLineCreateWithAttributedString((__bridge CFAttributedStringRef)as);
        CGFloat ascent = 0, descent = 0, leading = 0;
        CTLineGetTypographicBounds(line, &ascent, &descent, &leading);

        CGContextSaveGState(ctx);
        // Flip text matrix upright inside our top-left CTM
        CGContextSetTextMatrix(ctx, CGAffineTransformMakeScale(1.0, -1.0));
        CGContextSetTextPosition(ctx, position.x, position.y + ascent);
        CTLineDraw(line, ctx);
        CGContextRestoreGState(ctx);

        CFRelease(line);
        CGColorRelease(cgColor);
        CGColorSpaceRelease(cs);
        CFRelease(ctFont);
    }
}

// ---- Legacy raylib draw/texture/shader no-op stubs (never executed on macOS Metal 4 path) ----
void BeginDrawing(void) {}
void EndDrawing(void) {}
void ClearBackground(Color c) { (void)c; }
void BeginBlendMode(int mode) { (void)mode; }
void EndBlendMode(void) {}
void BeginShaderMode(Shader s) { (void)s; }
void EndShaderMode(void) {}
void BeginTextureMode(RenderTexture2D t) { (void)t; }
void EndTextureMode(void) {}
void DrawTexturePro(Texture2D t, Rectangle s, Rectangle d, Vector2 o, float r, Color c) { (void)t; (void)s; (void)d; (void)o; (void)r; (void)c; }
Image GenImageColor(int w, int h, Color c) { (void)w; (void)h; (void)c; return Image{}; }
Image LoadImageFromTexture(Texture2D t) { (void)t; return Image{}; }
Image LoadImageFromScreen(void) { return Image{}; }
void UnloadImage(Image img) { if (img.data) std::free(img.data); }
Texture2D LoadTextureFromImage(Image img) { return Texture2D{1u, img.width, img.height, 1, img.format}; }
void UnloadTexture(Texture2D t) { (void)t; }
void UpdateTexture(Texture2D t, const void *p) { (void)t; (void)p; }
void SetTextureFilter(Texture2D t, int f) { (void)t; (void)f; }
void SetTextureWrap(Texture2D t, int w) { (void)t; (void)w; }
RenderTexture2D LoadRenderTexture(int w, int h) { (void)w; (void)h; return RenderTexture2D{}; }
void UnloadRenderTexture(RenderTexture2D t) { (void)t; }
Shader LoadShaderFromMemory(const char *vs, const char *fs) { (void)vs; (void)fs; return Shader{}; }
bool IsShaderValid(Shader s) { (void)s; return false; }
int GetShaderLocation(Shader s, const char *n) { (void)s; (void)n; return -1; }
void SetShaderValue(Shader s, int l, const void *v, int t) { (void)s; (void)l; (void)v; (void)t; }
void SetShaderValueTexture(Shader s, int l, Texture2D t) { (void)s; (void)l; (void)t; }
void rlDrawRenderBatchActive(void) {}
void rlSetBlendFactors(int a, int b, int c) { (void)a; (void)b; (void)c; }
void TakeScreenshot(const char *fileName) { (void)fileName; }

void SetClipboardText(const char *text)
{
    if (!text)
        return;
    @autoreleasepool
    {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:[NSString stringWithUTF8String:text] forType:NSPasteboardTypeString];
    }
}

int SetGamepadMappings(const char *mappings)
{
    (void)mappings;
    return 1;
}

bool ExportImage(Image image, const char *fileName)
{
    if (!image.data || !fileName || image.width <= 0 || image.height <= 0)
        return false;
    @autoreleasepool
    {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        const size_t bytesPerRow = static_cast<size_t>(image.width) * 4u;
        CGDataProviderRef provider = CGDataProviderCreateWithData(
            nullptr, image.data, bytesPerRow * static_cast<size_t>(image.height), nullptr);
        CGImageRef cgImg = CGImageCreate(
            static_cast<size_t>(image.width), static_cast<size_t>(image.height), 8, 32, bytesPerRow, cs,
            static_cast<uint32_t>(kCGImageAlphaLast) | static_cast<uint32_t>(kCGBitmapByteOrder32Big),
            provider, nullptr, false, kCGRenderingIntentDefault);
        CGDataProviderRelease(provider);
        CGColorSpaceRelease(cs);
        if (!cgImg)
            return false;
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:fileName]];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL(
            (__bridge CFURLRef)url, (__bridge CFStringRef)UTTypePNG.identifier, 1, nullptr);
        bool ok = false;
        if (dest)
        {
            CGImageDestinationAddImage(dest, cgImg, nullptr);
            ok = CGImageDestinationFinalize(dest);
            CFRelease(dest);
        }
        CGImageRelease(cgImg);
        return ok;
    }
}

bool SaveFileData(const char *fileName, void *data, int dataSize)
{
    if (!fileName || !data || dataSize <= 0)
        return false;
    FILE *f = std::fopen(fileName, "wb");
    if (!f)
        return false;
    const size_t wrote = std::fwrite(data, 1, static_cast<size_t>(dataSize), f);
    std::fclose(f);
    return wrote == static_cast<size_t>(dataSize);
}

bool SaveFileText(const char *fileName, char *text)
{
    if (!fileName || !text)
        return false;
    return SaveFileData(fileName, text, static_cast<int>(std::strlen(text)));
}

const char *GetFileNameWithoutExt(const char *filePath)
{
    static thread_local char buf[1024];
    if (!filePath)
    {
        buf[0] = '\0';
        return buf;
    }
    const char *slash = std::strrchr(filePath, '/');
    const char *base = slash ? slash + 1 : filePath;
    const char *dot = std::strrchr(base, '.');
    const size_t len = dot ? static_cast<size_t>(dot - base) : std::strlen(base);
    const size_t copyLen = std::min(len, sizeof(buf) - 1u);
    std::memcpy(buf, base, copyLen);
    buf[copyLen] = '\0';
    return buf;
}

// ---- Standalone raudio.c support helpers (replaces rcore.c / utils.c so zero GLFW/OpenGL is linked) ----
void *MemAlloc(unsigned int size) { return std::calloc(1, size); }
void *MemRealloc(void *ptr, unsigned int size) { return std::realloc(ptr, size); }
void MemFree(void *ptr) { std::free(ptr); }

void TraceLog(int logLevel, const char *text, ...)
{
    if (logLevel < LOG_WARNING)
        return;
    va_list args;
    va_start(args, text);
    std::fprintf(stderr, "[raudio] ");
    std::vfprintf(stderr, text, args);
    std::fprintf(stderr, "\n");
    va_end(args);
}

unsigned char *LoadFileData(const char *fileName, int *dataSize)
{
    if (dataSize)
        *dataSize = 0;
    if (!fileName)
        return nullptr;
    FILE *f = std::fopen(fileName, "rb");
    if (!f)
        return nullptr;
    std::fseek(f, 0, SEEK_END);
    const long sz = std::ftell(f);
    std::fseek(f, 0, SEEK_SET);
    if (sz <= 0)
    {
        std::fclose(f);
        return nullptr;
    }
    unsigned char *buf = static_cast<unsigned char *>(std::malloc(static_cast<size_t>(sz)));
    if (!buf)
    {
        std::fclose(f);
        return nullptr;
    }
    const size_t got = std::fread(buf, 1, static_cast<size_t>(sz), f);
    std::fclose(f);
    if (dataSize)
        *dataSize = static_cast<int>(got);
    return buf;
}

void UnloadFileData(unsigned char *data) { std::free(data); }

const char *GetFileExtension(const char *fileName)
{
    if (!fileName)
        return nullptr;
    const char *dot = std::strrchr(fileName, '.');
    return (dot && dot != fileName) ? dot : nullptr;
}

bool TextIsEqual(const char *text1, const char *text2)
{
    if (!text1 || !text2)
        return false;
    return std::strcmp(text1, text2) == 0;
}

const char *TextToLower(const char *text)
{
    static thread_local char buf[1024];
    if (!text)
    {
        buf[0] = '\0';
        return buf;
    }
    size_t i = 0;
    for (; text[i] && i + 1 < sizeof(buf); ++i)
        buf[i] = static_cast<char>(std::tolower(static_cast<unsigned char>(text[i])));
    buf[i] = '\0';
    return buf;
}

bool IsFileExtension(const char *fileName, const char *ext)
{
    const char *fext = GetFileExtension(fileName);
    if (!fext || !ext)
        return false;
    std::string a = TextToLower(fext);
    std::string b = TextToLower(ext);
    return a == b;
}

} // extern "C"

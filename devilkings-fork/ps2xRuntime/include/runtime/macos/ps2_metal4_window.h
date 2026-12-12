// LOCAL PATCH (macOS Metal 4): Pure AppKit NSWindow + CAMetalLayer + NSEvent + GCController + Retina CoreText HUD
// host shell replacing GLFW and OpenGL completely on macOS Apple Silicon.
#pragma once

#include "runtime/macos/ps2_metal4_presenter.h"

#include <cstdint>

namespace ps2x::metal4
{
    // Drain AppKit events, advance keyboard/mouse/gamepad edge states, and handle backing-scale resize.
    void pumpEvents();

    // Reset the transparent 2D Retina HUD overlay before calling drawFps / ps2xDrawRoomCode / ps2xDrawHotkeyToast.
    void beginHudOverlay();

    // Present a frame through the window's native Metal 4 presenter (attaching the 2D HUD overlay if anything drew).
    void presentFrame(PresentParams params);

    // Access the active Metal 4 presenter owned by the native AppKit window.
    Metal4Presenter *windowPresenter();
}

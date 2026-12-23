#pragma once
// Taskbar Widgets protocol v1 (https://github.com/Tsprnay/taskbar-widgets-protocol): lets the strip stand next to
// other taskbar widgets that support it (Barograph, ...) in the order the user picked, without covering them or
// being covered. Each widget writes the width it wants under HKCU\Software\TaskbarWidgets\v1 and all of them run
// the same layout over the same values, so they agree on who goes where without talking to each other.
//
// Only the strip next to the clock on a Windows 11 taskbar takes part. Dragged, far-left, vertical and offset
// strips, and Windows 10 taskbars, keep their own placement and are left out of the layout.
#include <windows.h>

namespace taskbar_protocol {

enum class Spot {
    Unknown,  // not decided by the protocol (yet): place the strip the usual way
    Hidden,   // hidden by the user in the protocol's settings, or no room left for it
    At,       // [left, right) in screen coordinates
};

// Registers BatteryHub on a thread of its own and posts `msg` to `wake` whenever a spot changes.
void Start(HWND wake, UINT msg);
// Unregisters, so the other widgets close the gap.
void Stop();

// The width of the strip on `bar` in physical pixels, or 0 when the protocol does not place it there. False when
// the strip takes no part, also because it is wider than the protocol allows (600 logical pixels).
bool SetWidth(HWND bar, int width);
Spot Place(HWND bar, int& left, int& right);

}  // namespace taskbar_protocol

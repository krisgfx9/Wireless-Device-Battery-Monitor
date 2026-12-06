#pragma once
// Cortex-style top-edge performance HUD: one translucent strip, grey labels, green values.
#include <windows.h>
#include "metrics.h"

namespace overlay {

struct Options {
    bool enabled = false;
    bool showFps = true;
    bool showTime = false;
    bool showPlaytime = false;
    bool showNet = true;
    bool showCpu = true;
    bool showGpu = true;
    bool showRam = false;
    int size = 0;              // 0=small 1=medium 2=large
    COLORREF valueColor = RGB(0x44, 0xFF, 0x00);  // Cortex green
    int corner = 0;            // 0=TL 1=TC 2=TR 3=ML 4=MC 5=MR 6=BL 7=BC 8=BR
};

bool Create(HINSTANCE inst, HWND notifyWnd);
void Destroy();
bool Alive();
void SetOptions(const Options& opt);
Options GetOptions();
void SetVisible(bool on);
bool Visible();
void Toggle();
// Re-sample metrics and repaint. Call ~2–4 times per second while visible.
void Tick();
}

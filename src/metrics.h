#pragma once
// System metrics for the Cortex-style game HUD (FPS via ETW Present).
#include <windows.h>

struct HudMetrics {
    int fps = -1;              // -1 = unknown
    SYSTEMTIME localTime{};
    DWORD playtimeSec = 0;
    double netDownMBps = -1;   // -1 = unknown
    int cpuPct = -1;
    int cpuTempC = -1;
    int gpuPct = -1;
    int gpuTempC = -1;
    int ramUsedMB = -1;
    int ramTotalMB = -1;
};

namespace metrics {
void Init();
void Shutdown();
void ResetPlaytime();
HudMetrics Sample();
}

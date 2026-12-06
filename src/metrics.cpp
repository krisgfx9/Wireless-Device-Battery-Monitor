#include "metrics.h"
#include "metrics_cputemp.h"
#include "metrics_fps.h"

#include <iphlpapi.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace {

ULONGLONG g_playStart = 0;
FILETIME g_prevIdle{}, g_prevKernel{}, g_prevUser{};
bool g_cpuInited = false;
ULONG64 g_prevInOctets = 0;
ULONGLONG g_prevNetQpc = 0;
bool g_netInited = false;

// ---- NVML (optional, delay-loaded) -------------------------------------------------------------

using nvmlReturn_t = int;
constexpr nvmlReturn_t NVML_SUCCESS = 0;
struct nvmlDevice_st;
using nvmlDevice_t = nvmlDevice_st*;

using nvmlInit_t = nvmlReturn_t (*)();
using nvmlShutdown_t = nvmlReturn_t (*)();
using nvmlDeviceGetCount_t = nvmlReturn_t (*)(unsigned int*);
using nvmlDeviceGetHandleByIndex_t = nvmlReturn_t (*)(unsigned int, nvmlDevice_t*);
using nvmlDeviceGetUtilizationRates_t = nvmlReturn_t (*)(nvmlDevice_t, void*);
using nvmlDeviceGetTemperature_t = nvmlReturn_t (*)(nvmlDevice_t, unsigned int, unsigned int*);

struct NvmlUtil {
    unsigned int gpu;
    unsigned int memory;
};

HMODULE g_nvml;
nvmlInit_t p_nvmlInit;
nvmlShutdown_t p_nvmlShutdown;
nvmlDeviceGetCount_t p_nvmlDeviceGetCount;
nvmlDeviceGetHandleByIndex_t p_nvmlDeviceGetHandleByIndex;
nvmlDeviceGetUtilizationRates_t p_nvmlDeviceGetUtilizationRates;
nvmlDeviceGetTemperature_t p_nvmlDeviceGetTemperature;
nvmlDevice_t g_gpu;
bool g_nvmlOk = false;

bool LoadNvml() {
    if (g_nvml) return g_nvmlOk;
    const wchar_t* paths[] = {
        L"nvml.dll",
        L"C:\\Windows\\System32\\nvml.dll",
        L"C:\\Program Files\\NVIDIA Corporation\\NVSMI\\nvml.dll",
    };
    for (auto* p : paths) {
        g_nvml = LoadLibraryW(p);
        if (g_nvml) break;
    }
    if (!g_nvml) return false;
    p_nvmlInit = (nvmlInit_t)GetProcAddress(g_nvml, "nvmlInit_v2");
    if (!p_nvmlInit) p_nvmlInit = (nvmlInit_t)GetProcAddress(g_nvml, "nvmlInit");
    p_nvmlShutdown = (nvmlShutdown_t)GetProcAddress(g_nvml, "nvmlShutdown");
    p_nvmlDeviceGetCount = (nvmlDeviceGetCount_t)GetProcAddress(g_nvml, "nvmlDeviceGetCount_v2");
    if (!p_nvmlDeviceGetCount)
        p_nvmlDeviceGetCount = (nvmlDeviceGetCount_t)GetProcAddress(g_nvml, "nvmlDeviceGetCount");
    p_nvmlDeviceGetHandleByIndex =
        (nvmlDeviceGetHandleByIndex_t)GetProcAddress(g_nvml, "nvmlDeviceGetHandleByIndex_v2");
    if (!p_nvmlDeviceGetHandleByIndex)
        p_nvmlDeviceGetHandleByIndex =
            (nvmlDeviceGetHandleByIndex_t)GetProcAddress(g_nvml, "nvmlDeviceGetHandleByIndex");
    p_nvmlDeviceGetUtilizationRates =
        (nvmlDeviceGetUtilizationRates_t)GetProcAddress(g_nvml, "nvmlDeviceGetUtilizationRates");
    p_nvmlDeviceGetTemperature =
        (nvmlDeviceGetTemperature_t)GetProcAddress(g_nvml, "nvmlDeviceGetTemperature");
    if (!p_nvmlInit || !p_nvmlDeviceGetCount || !p_nvmlDeviceGetHandleByIndex ||
        !p_nvmlDeviceGetUtilizationRates || !p_nvmlDeviceGetTemperature)
        return false;
    if (p_nvmlInit() != NVML_SUCCESS) return false;
    unsigned int count = 0;
    if (p_nvmlDeviceGetCount(&count) != NVML_SUCCESS || count == 0) return false;
    if (p_nvmlDeviceGetHandleByIndex(0, &g_gpu) != NVML_SUCCESS) return false;
    g_nvmlOk = true;
    return true;
}

void SampleGpu(int& pct, int& tempC) {
    pct = -1;
    tempC = -1;
    if (!LoadNvml()) return;
    NvmlUtil util{};
    if (p_nvmlDeviceGetUtilizationRates(g_gpu, &util) == NVML_SUCCESS) pct = (int)util.gpu;
    unsigned int t = 0;
    // NVML_TEMPERATURE_GPU = 0
    if (p_nvmlDeviceGetTemperature(g_gpu, 0, &t) == NVML_SUCCESS) tempC = (int)t;
}

ULONGLONG FileTimeToU64(const FILETIME& ft) {
    return (ULONGLONG(ft.dwHighDateTime) << 32) | ft.dwLowDateTime;
}

int SampleCpu() {
    FILETIME idle, kernel, user;
    if (!GetSystemTimes(&idle, &kernel, &user)) return -1;
    if (!g_cpuInited) {
        g_prevIdle = idle;
        g_prevKernel = kernel;
        g_prevUser = user;
        g_cpuInited = true;
        return -1;
    }
    ULONGLONG di = FileTimeToU64(idle) - FileTimeToU64(g_prevIdle);
    ULONGLONG dk = FileTimeToU64(kernel) - FileTimeToU64(g_prevKernel);
    ULONGLONG du = FileTimeToU64(user) - FileTimeToU64(g_prevUser);
    g_prevIdle = idle;
    g_prevKernel = kernel;
    g_prevUser = user;
    ULONGLONG total = dk + du;
    if (total == 0) return 0;
    int busy = (int)((total - di) * 100 / total);
    if (busy < 0) busy = 0;
    if (busy > 100) busy = 100;
    return busy;
}

void SampleRam(int& usedMB, int& totalMB) {
    MEMORYSTATUSEX ms{ sizeof(ms) };
    if (!GlobalMemoryStatusEx(&ms)) {
        usedMB = totalMB = -1;
        return;
    }
    totalMB = (int)(ms.ullTotalPhys / (1024 * 1024));
    usedMB = (int)((ms.ullTotalPhys - ms.ullAvailPhys) / (1024 * 1024));
}

double SampleNetDownMBps() {
    ULONG size = 0;
    if (GetIfTable(nullptr, &size, FALSE) != ERROR_INSUFFICIENT_BUFFER || size == 0) return -1;
    std::vector<BYTE> buf(size);
    auto* table = reinterpret_cast<MIB_IFTABLE*>(buf.data());
    if (GetIfTable(table, &size, FALSE) != NO_ERROR) return -1;
    ULONG64 sum = 0;
    for (DWORD i = 0; i < table->dwNumEntries; i++) {
        const auto& row = table->table[i];
        if (row.dwType == IF_TYPE_SOFTWARE_LOOPBACK || row.dwType == IF_TYPE_TUNNEL) continue;
        if (row.dwInOctets == 0 && row.dwOutOctets == 0) continue;
        sum += row.dwInOctets;
    }

    LARGE_INTEGER qpc, freq;
    QueryPerformanceCounter(&qpc);
    QueryPerformanceFrequency(&freq);
    ULONGLONG now = (ULONGLONG)qpc.QuadPart;
    if (!g_netInited) {
        g_prevInOctets = sum;
        g_prevNetQpc = now;
        g_netInited = true;
        return -1;
    }
    double dt = double(now - g_prevNetQpc) / double(freq.QuadPart);
    ULONG64 dBytes = sum >= g_prevInOctets ? sum - g_prevInOctets : 0;
    g_prevInOctets = sum;
    g_prevNetQpc = now;
    if (dt <= 0.0) return 0.0;
    return (double)dBytes / dt / (1024.0 * 1024.0);
}

}  // namespace

namespace metrics {

void Init() {
    g_playStart = GetTickCount64();
    g_cpuInited = false;
    g_netInited = false;
    LoadNvml();
    // FPS ETW starts lazily when the Game HUD is enabled (see overlay ApplyHudOptions).
}

void Shutdown() {
    fps::Stop();
    cputemp::Shutdown();
    if (g_nvmlOk && p_nvmlShutdown) p_nvmlShutdown();
    g_nvmlOk = false;
    if (g_nvml) {
        FreeLibrary(g_nvml);
        g_nvml = nullptr;
    }
}

void ResetPlaytime() { g_playStart = GetTickCount64(); }

// Rolling median (window 5) + soft EMA — median kills single-tick spikes (CapFrameX-style).
struct MedianEma {
    static constexpr int kWin = 5;
    int ring[kWin]{};
    int n = 0;
    int i = 0;
    double ema = -1;

    int Push(int cur) {
        if (cur < 0) {
            ema = -1;
            n = 0;
            i = 0;
            return -1;
        }
        ring[i % kWin] = cur;
        i++;
        if (n < kWin) n++;
        int tmp[kWin];
        for (int k = 0; k < n; k++) tmp[k] = ring[k];
        std::sort(tmp, tmp + n);
        int med = tmp[n / 2];
        // Ignore sample far from median this tick (display median instead).
        int lim = std::max(3, med / 3);
        int use = (std::abs(cur - med) > lim) ? med : cur;
        if (ema < 0) ema = use;
        else ema = ema * 0.7 + use * 0.3;
        return (int)(ema + 0.5);
    }
};

struct MedianEmaD {
    static constexpr int kWin = 5;
    double ring[kWin]{};
    int n = 0;
    int i = 0;
    double ema = -1;

    double Push(double cur) {
        if (cur < 0) {
            ema = -1;
            n = 0;
            i = 0;
            return -1;
        }
        ring[i % kWin] = cur;
        i++;
        if (n < kWin) n++;
        double tmp[kWin];
        for (int k = 0; k < n; k++) tmp[k] = ring[k];
        std::sort(tmp, tmp + n);
        double med = tmp[n / 2];
        double lim = std::max(0.05, med * 0.35);
        double use = (std::abs(cur - med) > lim) ? med : cur;
        if (ema < 0) ema = use;
        else ema = ema * 0.7 + use * 0.3;
        return ema;
    }
};

HudMetrics Sample() {
    HudMetrics m;
    GetLocalTime(&m.localTime);
    if (g_playStart) m.playtimeSec = (DWORD)((GetTickCount64() - g_playStart) / 1000);
    m.cpuPct = SampleCpu();
    SampleRam(m.ramUsedMB, m.ramTotalMB);
    m.netDownMBps = SampleNetDownMBps();
    SampleGpu(m.gpuPct, m.gpuTempC);
    m.fps = fps::Current();
    m.cpuTempC = cputemp::Sample();

    static MedianEma fpsF, cpuF, cpuT, gpuF, gpuT, ramF;
    static MedianEmaD netF;
    m.fps = fpsF.Push(m.fps);
    m.cpuPct = cpuF.Push(m.cpuPct);
    m.cpuTempC = cpuT.Push(m.cpuTempC);
    m.gpuPct = gpuF.Push(m.gpuPct);
    m.gpuTempC = gpuT.Push(m.gpuTempC);
    m.ramUsedMB = ramF.Push(m.ramUsedMB);
    m.netDownMBps = netF.Push(m.netDownMBps);
    return m;
}

}

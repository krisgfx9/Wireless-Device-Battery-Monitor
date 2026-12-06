#include "metrics_fps.h"

#include <evntcons.h>
#include <evntrace.h>
#include <shellapi.h>
#include <tlhelp32.h>

#include <atomic>
#include <cstring>
#include <string>
#include <unordered_set>
#include <vector>

namespace {

// GUID pairs: current Windows (logman) + older PresentMon-era — enable both.
constexpr GUID kDxgiGuid = {
    0xCA11C036, 0x0102, 0x4A2D, {0xA6, 0xAD, 0xF0, 0x3C, 0xFE, 0xD5, 0xD3, 0xC9}};
constexpr GUID kDxgiGuidLegacy = {
    0xCA11C036, 0x380E, 0x4B78, {0x83, 0xB1, 0xAE, 0xEB, 0x57, 0x89, 0x6C, 0xDE}};
constexpr GUID kD3d9Guid = {
    0x783ACA0A, 0x790E, 0x4D7F, {0xAE, 0xC1, 0x1F, 0x4C, 0x58, 0xD4, 0xDD, 0x67}};
constexpr GUID kDxgKrnlGuid = {
    0x802EC45A, 0x1E99, 0x4B83, {0x99, 0x20, 0x87, 0xC9, 0x82, 0x77, 0xBA, 0x9D}};
constexpr GUID kDxgKrnlGuidLegacy = {
    0x802EC45A, 0x1E99, 0x4B83, {0x95, 0x98, 0x93, 0xD3, 0x4A, 0xA2, 0xA0, 0x8B}};

constexpr USHORT kDxgiPresentStart = 42;
constexpr USHORT kDxgiPresentMpoStart = 55;
constexpr USHORT kD3d9PresentStart = 1;
constexpr USHORT kDxgKrnlFlip = 168;
constexpr USHORT kDxgKrnlFlipMpo = 252;
constexpr ULONG64 kDxgKrnlKeywordPresent = 0x0000040000000000ULL;

const wchar_t* kMapName = L"Local\\WirelessBatteryHudFps";
const wchar_t* kStopEventName = L"Local\\WirelessBatteryHudFpsStop";
const wchar_t* kSessionName = L"WirelessBatteryHudFps";

#pragma pack(push, 1)
struct FpsShared {
    DWORD magic;       // 'WBFP'
    DWORD targetPid;
    LONG fps;
    DWORD seq;
    DWORD etwStart;    // StartTrace result
    DWORD etwEnable;   // OR of EnableTraceEx2 results
    DWORD eventHits;   // any Present seen
    DWORD matchHits;   // Present matched to target tree
    DWORD lastEventPid;
};
#pragma pack(pop)

constexpr DWORD kMagic = 0x50464257;

std::atomic<ULONG_PTR> g_monitor{0};
std::atomic<bool> g_run{false};
HANDLE g_map = nullptr;
FpsShared* g_view = nullptr;
HANDLE g_brokerProc = nullptr;

DWORD OurPid() {
    static DWORD p = GetCurrentProcessId();
    return p;
}

bool IsIgnoredPid(DWORD pid) {
    if (!pid || pid == OurPid()) return true;
    wchar_t path[MAX_PATH] = {};
    HANDLE h = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid);
    if (!h) return false;
    DWORD n = MAX_PATH;
    bool skip = false;
    if (QueryFullProcessImageNameW(h, 0, path, &n)) {
        const wchar_t* base = wcsrchr(path, L'\\');
        base = base ? base + 1 : path;
        skip = !_wcsicmp(base, L"explorer.exe") || !_wcsicmp(base, L"SearchHost.exe") ||
               !_wcsicmp(base, L"ShellExperienceHost.exe") || !_wcsicmp(base, L"dwm.exe") ||
               !_wcsicmp(base, L"ApplicationFrameHost.exe") || !_wcsicmp(base, L"TextInputHost.exe") ||
               !_wcsicmp(base, L"LockApp.exe") || !_wcsicmp(base, L"StartMenuExperienceHost.exe") ||
               !_wcsicmp(base, L"SystemSettings.exe") || !_wcsicmp(base, L"ShellHost.exe") ||
               !_wcsicmp(base, L"pwsh.exe") || !_wcsicmp(base, L"powershell.exe") ||
               !_wcsicmp(base, L"WindowsTerminal.exe") || !_wcsicmp(base, L"cmd.exe");
    }
    CloseHandle(h);
    return skip;
}

HMONITOR BoundMonitor() {
    ULONG_PTR v = g_monitor.load();
    if (v) return (HMONITOR)v;
    POINT pt{0, 0};
    return MonitorFromPoint(pt, MONITOR_DEFAULTTOPRIMARY);
}

int OverlapArea(const RECT& a, const RECT& b) {
    RECT i{};
    if (!IntersectRect(&i, &a, &b)) return 0;
    return (i.right - i.left) * (i.bottom - i.top);
}

struct FindCtx {
    RECT monRect{};
    int monArea = 0;
    HWND best = nullptr;
    int bestArea = 0;
};

BOOL CALLBACK EnumTopWindows(HWND hwnd, LPARAM lp) {
    auto* c = reinterpret_cast<FindCtx*>(lp);
    if (!IsWindowVisible(hwnd) || GetWindow(hwnd, GW_OWNER)) return TRUE;
    LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
    if (ex & WS_EX_TOOLWINDOW) return TRUE;
    if (hwnd == GetDesktopWindow() || hwnd == GetShellWindow()) return TRUE;
    DWORD pid = 0;
    GetWindowThreadProcessId(hwnd, &pid);
    if (IsIgnoredPid(pid)) return TRUE;
    RECT wr{};
    if (!GetWindowRect(hwnd, &wr)) return TRUE;
    int area = OverlapArea(wr, c->monRect);
    if (area < c->monArea / 4) return TRUE;
    if (area > c->bestArea) {
        c->bestArea = area;
        c->best = hwnd;
    }
    return TRUE;
}

DWORD PidOnBoundMonitor() {
    HMONITOR mon = BoundMonitor();
    MONITORINFO mi{sizeof(mi)};
    if (!GetMonitorInfoW(mon, &mi)) return 0;
    RECT mr = mi.rcMonitor;
    int monArea = (mr.right - mr.left) * (mr.bottom - mr.top);
    if (monArea <= 0) return 0;
    HWND fg = GetForegroundWindow();
    if (fg) {
        DWORD pid = 0;
        GetWindowThreadProcessId(fg, &pid);
        if (!IsIgnoredPid(pid)) {
            RECT wr{};
            if (GetWindowRect(fg, &wr) && OverlapArea(wr, mr) > 0) return pid;
        }
    }
    FindCtx ctx{mr, monArea, nullptr, 0};
    EnumWindows(EnumTopWindows, (LPARAM)&ctx);
    if (!ctx.best) return 0;
    DWORD pid = 0;
    GetWindowThreadProcessId(ctx.best, &pid);
    return IsIgnoredPid(pid) ? 0 : pid;
}

bool OpenShared(bool create) {
    if (g_view) return true;
    if (create)
        g_map = CreateFileMappingW(INVALID_HANDLE_VALUE, nullptr, PAGE_READWRITE, 0, sizeof(FpsShared), kMapName);
    else
        g_map = OpenFileMappingW(FILE_MAP_READ | FILE_MAP_WRITE, FALSE, kMapName);
    if (!g_map) return false;
    g_view = (FpsShared*)MapViewOfFile(g_map, FILE_MAP_READ | FILE_MAP_WRITE, 0, 0, sizeof(FpsShared));
    if (!g_view) {
        CloseHandle(g_map);
        g_map = nullptr;
        return false;
    }
    if (create) {
        ZeroMemory(g_view, sizeof(FpsShared));
        g_view->magic = kMagic;
        g_view->fps = -1;
    }
    return g_view->magic == kMagic || create;
}

void CloseShared() {
    if (g_view) {
        UnmapViewOfFile(g_view);
        g_view = nullptr;
    }
    if (g_map) {
        CloseHandle(g_map);
        g_map = nullptr;
    }
}

bool BrokerAlive() {
    if (!g_brokerProc) return false;
    return WaitForSingleObject(g_brokerProc, 0) == WAIT_TIMEOUT;
}

bool LaunchElevatedBroker() {
    // Signal any previous broker to exit.
    if (HANDLE stop = OpenEventW(EVENT_MODIFY_STATE, FALSE, kStopEventName)) {
        SetEvent(stop);
        CloseHandle(stop);
        Sleep(300);
    }
    CloseShared();

    wchar_t exe[MAX_PATH];
    GetModuleFileNameW(nullptr, exe, MAX_PATH);
    SHELLEXECUTEINFOW sei{sizeof(sei)};
    sei.fMask = SEE_MASK_NOCLOSEPROCESS;
    sei.lpVerb = L"runas";
    sei.lpFile = exe;
    sei.lpParameters = L"--fps-broker";
    sei.nShow = SW_HIDE;
    if (!ShellExecuteExW(&sei)) return false;
    g_brokerProc = sei.hProcess;
    for (int i = 0; i < 150; i++) {
        if (OpenShared(false) && g_view && g_view->magic == kMagic) return true;
        if (g_brokerProc && WaitForSingleObject(g_brokerProc, 0) == WAIT_OBJECT_0) break;
        Sleep(100);
    }
    return OpenShared(false);
}

struct PropBuf {
    EVENT_TRACE_PROPERTIES* p = nullptr;
    std::vector<BYTE> raw;
    explicit PropBuf(const wchar_t* name) {
        size_t nameBytes = (wcslen(name) + 1) * sizeof(wchar_t);
        size_t bytes = sizeof(EVENT_TRACE_PROPERTIES) + nameBytes;
        raw.assign(bytes, 0);
        p = reinterpret_cast<EVENT_TRACE_PROPERTIES*>(raw.data());
        p->Wnode.BufferSize = (ULONG)bytes;
        p->Wnode.Flags = WNODE_FLAG_TRACED_GUID;
        p->Wnode.ClientContext = 1;
        p->BufferSize = 64;
        p->MinimumBuffers = 4;
        p->MaximumBuffers = 32;
        p->FlushTimer = 1;
        p->LogFileMode = EVENT_TRACE_REAL_TIME_MODE;
        p->LoggerNameOffset = sizeof(EVENT_TRACE_PROPERTIES);
        memcpy(raw.data() + p->LoggerNameOffset, name, nameBytes);
    }
};

std::atomic<DWORD> g_brokerTarget{0};
CRITICAL_SECTION g_hitCs;
bool g_hitCsReady = false;
std::unordered_set<DWORD> g_allowPids;
std::unordered_set<DWORD> g_dxgiPids;  // PIDs that already emit DXGI — ignore DxgKrnl for them
constexpr int kRing = 512;
LONGLONG g_frameQpc[kRing]{};
int g_frameHead = 0;
int g_frameFilled = 0;
TRACEHANDLE g_session = 0;
TRACEHANDLE g_consumer = INVALID_PROCESSTRACE_HANDLE;

void RebuildAllowSet(DWORD root) {
    EnterCriticalSection(&g_hitCs);
    g_allowPids.clear();
    if (root) {
        g_allowPids.insert(root);
        HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snap != INVALID_HANDLE_VALUE) {
            PROCESSENTRY32W pe{sizeof(pe)};
            if (Process32FirstW(snap, &pe)) {
                do {
                    if (pe.th32ParentProcessID == root) g_allowPids.insert(pe.th32ProcessID);
                } while (Process32NextW(snap, &pe));
            }
            CloseHandle(snap);
        }
    }
    // Fresh target — reset frame ring so old presents don't skew FPS.
    g_frameHead = 0;
    g_frameFilled = 0;
    g_dxgiPids.clear();
    LeaveCriticalSection(&g_hitCs);
}

void PushFrameQpc(LONGLONG qpc) {
    if (qpc <= 0) {
        LARGE_INTEGER now{};
        QueryPerformanceCounter(&now);
        qpc = now.QuadPart;
    }
    g_frameQpc[g_frameHead % kRing] = qpc;
    g_frameHead++;
    if (g_frameFilled < kRing) g_frameFilled++;
}

// CapFrameX / PresentMon-style: work on frametimes, not on averaged FPS.
// Display FPS = 1 / median(frametimes after spike reject).
int FpsFromRing() {
    LARGE_INTEGER freq{};
    QueryPerformanceFrequency(&freq);
    if (freq.QuadPart <= 0) return -1;

    LONGLONG deltas[256];
    int n = 0;

    EnterCriticalSection(&g_hitCs);
    int filled = g_frameFilled;
    int head = g_frameHead;
    if (filled < 3) {
        LeaveCriticalSection(&g_hitCs);
        return -1;
    }
    LONGLONG newest = g_frameQpc[(head - 1 + kRing * 8) % kRing];
    LONGLONG window = freq.QuadPart;  // ~1s
    LONGLONG prev = newest;
    for (int i = 2; i <= filled && n < 256; i++) {
        LONGLONG t = g_frameQpc[(head - i + kRing * 8) % kRing];
        if (newest - t > window) break;
        LONGLONG d = prev - t;
        if (d > 0) deltas[n++] = d;
        prev = t;
    }
    LeaveCriticalSection(&g_hitCs);
    if (n < 2) return -1;

    // Median frametime (copy + partial sort via selection for odd/even).
    LONGLONG sorted[256];
    memcpy(sorted, deltas, n * sizeof(LONGLONG));
    for (int a = 0; a < n - 1; a++) {
        for (int b = a + 1; b < n; b++) {
            if (sorted[b] < sorted[a]) {
                LONGLONG tmp = sorted[a];
                sorted[a] = sorted[b];
                sorted[b] = tmp;
            }
        }
    }
    LONGLONG med = (n & 1) ? sorted[n / 2] : (sorted[n / 2 - 1] + sorted[n / 2]) / 2;

    // Spike = longer than max(2×median, median+8ms) — same idea as Pulse overlay.
    LONGLONG spikeFloor = med * 2;
    LONGLONG eightMs = freq.QuadPart * 8 / 1000;
    if (med + eightMs > spikeFloor) spikeFloor = med + eightMs;
    // Too-short deltas (duplicate Present / glitch) also drop.
    LONGLONG minOk = med / 4;
    if (minOk < 1) minOk = 1;

    LONGLONG sum = 0;
    int kept = 0;
    for (int i = 0; i < n; i++) {
        if (deltas[i] < minOk || deltas[i] > spikeFloor) continue;
        sum += deltas[i];
        kept++;
    }
    // If everything looked like a spike, fall back to median alone.
    double meanDelta = kept > 0 ? double(sum) / kept : double(med);
    if (meanDelta <= 0) return -1;
    int fps = (int)(double(freq.QuadPart) / meanDelta + 0.5);
    if (fps < 1 || fps > 1000) return -1;
    return fps;
}

void WINAPI OnEvent(PEVENT_RECORD rec) {
    if (!rec || !g_view || !g_hitCsReady) return;
    const GUID& prov = rec->EventHeader.ProviderId;
    USHORT id = rec->EventHeader.EventDescriptor.Id;
    bool isDxgi = IsEqualGUID(prov, kDxgiGuid) || IsEqualGUID(prov, kDxgiGuidLegacy);
    bool isDxgk = IsEqualGUID(prov, kDxgKrnlGuid) || IsEqualGUID(prov, kDxgKrnlGuidLegacy);
    bool isD3d9 = IsEqualGUID(prov, kD3d9Guid);

    // Exactly one event per presented frame:
    // DXGI/D3D9 Present *Start* only (not Stop), else DxgKrnl Flip if no DXGI for that PID.
    bool dxgiStart = isDxgi && (id == kDxgiPresentStart || id == kDxgiPresentMpoStart);
    bool d3d9Start = isD3d9 && id == kD3d9PresentStart;
    bool flip = isDxgk && (id == kDxgKrnlFlip || id == kDxgKrnlFlipMpo ||
                           (rec->EventHeader.EventDescriptor.Task == 14 &&
                            rec->EventHeader.EventDescriptor.Opcode == EVENT_TRACE_TYPE_START));
    if (!dxgiStart && !d3d9Start && !flip) return;

    DWORD pid = rec->EventHeader.ProcessId;
    InterlockedIncrement((LONG*)&g_view->eventHits);
    if (pid) InterlockedExchange((LONG*)&g_view->lastEventPid, (LONG)pid);
    if (!pid) return;

    EnterCriticalSection(&g_hitCs);
    if (dxgiStart || d3d9Start) g_dxgiPids.insert(pid);
    if (flip && g_dxgiPids.count(pid)) {
        LeaveCriticalSection(&g_hitCs);
        return;  // already counted via DXGI — avoid 2× FPS
    }
    bool allow = g_allowPids.count(pid) != 0;
    if (allow) {
        PushFrameQpc(rec->EventHeader.TimeStamp.QuadPart);
        InterlockedIncrement((LONG*)&g_view->matchHits);
    }
    LeaveCriticalSection(&g_hitCs);
}

ULONG WINAPI BufferCb(PEVENT_TRACE_LOGFILE) { return TRUE; }

DWORD WINAPI ConsumerThread(LPVOID) {
    TRACEHANDLE h = g_consumer;
    if (h != INVALID_PROCESSTRACE_HANDLE) ProcessTrace(&h, 1, nullptr, nullptr);
    return 0;
}

}  // namespace

namespace fps {

void SetMonitor(HMONITOR mon) { g_monitor.store((ULONG_PTR)mon); }

void Start() {
    if (OpenShared(false) && (BrokerAlive() || g_view)) {
        // Broker already publishing shared mem (handle may be from a previous launch).
        g_run = true;
        if (!BrokerAlive()) {
            // Try attach-only; if fps stays -1 and etwStart!=0 main can relaunch later.
        }
        return;
    }
    if (g_run.exchange(true)) return;
    if (!LaunchElevatedBroker()) {
        g_run = false;
        return;
    }
}

void Stop() {
    g_run = false;
    HANDLE stop = OpenEventW(EVENT_MODIFY_STATE, FALSE, kStopEventName);
    if (stop) {
        SetEvent(stop);
        CloseHandle(stop);
    }
    if (g_brokerProc) {
        WaitForSingleObject(g_brokerProc, 4000);
        CloseHandle(g_brokerProc);
        g_brokerProc = nullptr;
    }
    CloseShared();
}

int Current() {
    if (!g_view && !OpenShared(false)) return -1;
    if (!g_view || g_view->magic != kMagic) return -1;
    DWORD pid = PidOnBoundMonitor();
    InterlockedExchange((LONG*)&g_view->targetPid, (LONG)pid);
    int fps = (int)InterlockedCompareExchange(&g_view->fps, 0, 0);
    // Hold last good value briefly so the HUD doesn't flicker to "--".
    static int lastGood = -1;
    static ULONGLONG lastGoodMs = 0;
    ULONGLONG now = GetTickCount64();
    if (fps > 0) {
        lastGood = fps;
        lastGoodMs = now;
        return fps;
    }
    if (lastGood > 0 && now - lastGoodMs < 1500) return lastGood;
    return -1;
}

int RunBroker() {
    HANDLE stop = CreateEventW(nullptr, TRUE, FALSE, kStopEventName);
    if (!OpenShared(true)) return 1;
    InitializeCriticalSection(&g_hitCs);
    g_hitCsReady = true;

    PropBuf stopTrace(kSessionName);
    ControlTraceW(0, kSessionName, stopTrace.p, EVENT_TRACE_CONTROL_STOP);

    PropBuf start(kSessionName);
    ULONG st = StartTraceW(&g_session, kSessionName, start.p);
    g_view->etwStart = st;
    if (st != ERROR_SUCCESS) {
        g_view->fps = -1;
        // Keep process alive briefly so the main app can read etwStart.
        Sleep(2000);
        return 2;
    }

    ULONG e1 = EnableTraceEx2(g_session, &kDxgiGuid, EVENT_CONTROL_CODE_ENABLE_PROVIDER, TRACE_LEVEL_INFORMATION, 0, 0,
                              0, nullptr);
    ULONG e1b = EnableTraceEx2(g_session, &kDxgiGuidLegacy, EVENT_CONTROL_CODE_ENABLE_PROVIDER, TRACE_LEVEL_INFORMATION,
                               0, 0, 0, nullptr);
    ULONG e2 = EnableTraceEx2(g_session, &kD3d9Guid, EVENT_CONTROL_CODE_ENABLE_PROVIDER, TRACE_LEVEL_INFORMATION, 0, 0,
                              0, nullptr);
    ULONG e3 = EnableTraceEx2(g_session, &kDxgKrnlGuid, EVENT_CONTROL_CODE_ENABLE_PROVIDER, TRACE_LEVEL_INFORMATION,
                              kDxgKrnlKeywordPresent, 0, 0, nullptr);
    ULONG e3b = EnableTraceEx2(g_session, &kDxgKrnlGuidLegacy, EVENT_CONTROL_CODE_ENABLE_PROVIDER,
                               TRACE_LEVEL_INFORMATION, kDxgKrnlKeywordPresent, 0, 0, nullptr);
    g_view->etwEnable = e1 | e1b | e2 | e3 | e3b;

    // MinGW's EVENT_TRACE_LOGFILEW field offsets can disagree with the Windows x64 ABI.
    // OpenTrace reads LoggerName@8, ProcessTraceMode@28, BufferCallback@400, EventRecordCallback@424.
    alignas(16) BYTE storage[448] = {};
    *reinterpret_cast<LPWSTR*>(storage + 8) = const_cast<wchar_t*>(kSessionName);
    *reinterpret_cast<ULONG*>(storage + 28) =
        PROCESS_TRACE_MODE_REAL_TIME | PROCESS_TRACE_MODE_EVENT_RECORD;
    *reinterpret_cast<PEVENT_TRACE_BUFFER_CALLBACKW*>(storage + 400) = BufferCb;
    *reinterpret_cast<PEVENT_RECORD_CALLBACK*>(storage + 424) = OnEvent;
    g_consumer = OpenTraceW(reinterpret_cast<EVENT_TRACE_LOGFILEW*>(storage));
    if (g_consumer == INVALID_PROCESSTRACE_HANDLE || g_consumer == (TRACEHANDLE)(ULONG_PTR)-1) {
        g_view->etwEnable = 0xFFFFFFFF;
        return 3;
    }

    HANDLE thread = CreateThread(nullptr, 0, ConsumerThread, nullptr, 0, nullptr);
    ULONGLONG lastMs = GetTickCount64();
    DWORD stickyPid = 0;
    ULONGLONG stickySince = 0;
    double ema = -1;
    ULONGLONG lastSampleMs = 0;

    while (WaitForSingleObject(stop ? stop : nullptr, 150) == WAIT_TIMEOUT) {
        DWORD pid = (DWORD)InterlockedCompareExchange((LONG*)&g_view->targetPid, 0, 0);
        // Debounce target PID: ignore brief focus blips (<400ms).
        DWORD prev = g_brokerTarget.load();
        if (pid != prev) {
            if (pid != stickyPid) {
                stickyPid = pid;
                stickySince = GetTickCount64();
            } else if (GetTickCount64() - stickySince >= 400) {
                g_brokerTarget.store(pid);
                RebuildAllowSet(pid);
                ema = -1;
                lastSampleMs = 0;
            }
        } else {
            stickyPid = pid;
            stickySince = GetTickCount64();
        }

        PropBuf flush(kSessionName);
        ControlTraceW(g_session, kSessionName, flush.p, EVENT_TRACE_CONTROL_FLUSH);

        ULONGLONG now = GetTickCount64();
        if (now - lastMs >= 400) {
            int fps = FpsFromRing();
            if (fps > 0) {
                // Soft EMA only after robust frametime filter; reject single-sample wild jumps.
                if (ema < 0) {
                    ema = fps;
                } else if (fps > ema * 1.45 || fps < ema * 0.55) {
                    // One-tick outlier vs EMA — pull gently, don't snap.
                    ema = ema * 0.9 + fps * 0.1;
                } else {
                    ema = ema * 0.75 + fps * 0.25;
                }
                fps = (int)(ema + 0.5);
                lastSampleMs = now;
            } else if (ema > 0 && lastSampleMs && now - lastSampleMs < 1200) {
                fps = (int)(ema + 0.5);  // hold last smooth FPS briefly
            } else {
                ema = -1;
                lastSampleMs = 0;
                fps = -1;
            }
            if (fps <= 0) fps = -1;
            if (fps > 1000) fps = 1000;
            InterlockedExchange(&g_view->fps, (LONG)fps);
            InterlockedIncrement((LONG*)&g_view->seq);
            lastMs = now;
        }
    }

    if (g_session) {
        PropBuf prop(kSessionName);
        ControlTraceW(g_session, kSessionName, prop.p, EVENT_TRACE_CONTROL_STOP);
        g_session = 0;
    }
    if (g_consumer != INVALID_PROCESSTRACE_HANDLE) {
        CloseTrace(g_consumer);
        g_consumer = INVALID_PROCESSTRACE_HANDLE;
    }
    if (thread) {
        WaitForSingleObject(thread, 3000);
        CloseHandle(thread);
    }
    if (stop) CloseHandle(stop);
    if (g_hitCsReady) {
        DeleteCriticalSection(&g_hitCs);
        g_hitCsReady = false;
    }
    CloseShared();
    return 0;
}

}

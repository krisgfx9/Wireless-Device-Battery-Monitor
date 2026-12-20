#define TASKBAR_WIDGETS_IMPLEMENTATION
#include "taskbar_protocol.h"

#include "taskbar_widgets.h"

#include <map>
#include <string>

namespace taskbar_protocol {
namespace {

constexpr char kId[] = "krisgfx9.batteryhub";
constexpr DWORD kTickMs = 1000;         // the tray moves without notice; SPEC.md asks for a look every 2 s
constexpr ULONGLONG kMeasureMs = 5000;  // how often the leader measures the free space (SPEC.md section 7.4)

struct Result {
    Spot spot = Spot::Unknown;
    int left = 0, right = 0;
    bool operator==(const Result& o) const { return spot == o.spot && left == o.left && right == o.right; }
};

struct Want {
    std::string monitor;  // the protocol's name of the bar's monitor
    uint32_t width;       // logical pixels (96 DPI)
};

struct Measured {
    ULONGLONG at = 0;
    int32_t tray = 0;
    uint32_t space = 0, reserved = 0;
};

SRWLOCK g_lock = SRWLOCK_INIT;
HANDLE g_thread = nullptr;
// Stop() does not wait long for a thread that is stuck measuring a hung Explorer; a new Start() may run beside it.
// Each thread keeps going only while the generation it started with is current.
unsigned g_generation = 0;
HWND g_wake = nullptr;
UINT g_msg = 0;
std::map<HWND, Want> g_wants;    // set on the UI thread
std::map<HWND, Result> g_spots;  // set on the protocol thread
// UI thread only: the name comes from QueryDisplayConfig, too slow for every pass. The main taskbar moves to
// another monitor when the main display changes, so the monitor is kept to notice that.
std::map<HWND, std::pair<HMONITOR, std::string>> g_names;

// Registry, layout and UI Automation work stay off the UI thread: measuring waits for Explorer, and Explorer can
// wait for the strip, which is a child of its taskbar.
DWORD WINAPI Run(void* param) {
    const unsigned generation = (unsigned)(UINT_PTR)param;
    tbw_widget w;
    if (tbw_register(&w, kId) != 0) return 0;
    std::map<std::string, uint32_t> given;
    std::map<HWND, Measured> measured;
    for (;;) {
        std::map<std::string, uint32_t> wants;
        AcquireSRWLockShared(&g_lock);
        const bool stop = g_generation != generation;
        for (const auto& [bar, want] : g_wants) wants[want.monitor] = want.width;
        ReleaseSRWLockShared(&g_lock);
        if (stop) break;
        // tbw_set_width writes only what changed, but compares with the registry; skip the reads too.
        for (const auto& [monitor, width] : wants) {
            auto it = given.find(monitor);
            if (it == given.end() || it->second != width) tbw_set_width(&w, monitor.c_str(), width, width);
        }
        for (const auto& [monitor, width] : given)
            if (!wants.count(monitor)) tbw_remove_monitor(&w, monitor.c_str());
        given = wants;

        tbw_snapshot s;
        tbw_snapshot_read(&w, &s);
        tbw_taskbar bars[16];
        const int n = tbw_taskbars(bars, 16);
        std::map<HWND, Result> spots;
        std::map<HWND, Measured> kept;
        for (int i = 0; i < n; i++) {
            const tbw_taskbar& bar = bars[i];
            if (!given.count(bar.monitor)) continue;
            tbw_layout layout;
            tbw_compute(&s.input, bar.monitor, &layout);
            tbw_slot slot;
            const int place = tbw_place(&layout, &s.input, kId, &slot);
            const bool leader = tbw_is_leader(&layout, &s.input, kId) != 0;
            int32_t tray = 0;
            bool hasTray = tbw_tray_left(&bar, &tray) != 0;
            // The leader measures for everyone. Without a TrayNotifyWnd (secondary Windows 11 taskbars) only a
            // measure finds the clock, so the strip needs one there too.
            auto it = measured.find(bar.hwnd);
            if (leader || (!hasTray && place == TBW_AT)) {
                if (it == measured.end() || GetTickCount64() - it->second.at >= kMeasureMs) {
                    Measured m;
                    if (tbw_measure(&bar, &s, &m.tray, &m.space, &m.reserved)) {
                        m.at = GetTickCount64();
                        it = measured.insert_or_assign(bar.hwnd, m).first;
                    }
                }
                if (it != measured.end()) {
                    if (leader) tbw_set_space(&w, bar.monitor, it->second.space, it->second.reserved);
                    if (!hasTray) tray = it->second.tray, hasTray = true;
                    kept.insert(*it);
                }
            }
            Result r;
            if (place == TBW_HIDDEN) {
                r.spot = Spot::Hidden;
            } else if (place == TBW_AT && hasTray) {
                const RECT rc = tbw_rect(&bar, tray, &slot);
                r = Result{ Spot::At, (int)rc.left, (int)rc.right };
            }
            spots[bar.hwnd] = r;
        }
        measured = std::move(kept);

        AcquireSRWLockExclusive(&g_lock);
        const bool changed = g_generation == generation && spots != g_spots;
        if (changed) g_spots = spots;
        const HWND wake = g_wake;
        ReleaseSRWLockExclusive(&g_lock);
        if (changed && wake) PostMessageW(wake, g_msg, 0, 0);
        tbw_wait(&w, &s, kTickMs);
        tbw_snapshot_free(&s);
    }
    tbw_unregister(&w);
    return 0;
}

}  // namespace

void Start(HWND wake, UINT msg) {
    if (g_thread) return;
    AcquireSRWLockExclusive(&g_lock);
    const unsigned generation = ++g_generation;
    g_wake = wake;
    g_msg = msg;
    ReleaseSRWLockExclusive(&g_lock);
    g_thread = CreateThread(nullptr, 0, Run, (void*)(UINT_PTR)generation, 0, nullptr);
}

void Stop() {
    if (!g_thread) return;
    AcquireSRWLockExclusive(&g_lock);
    ++g_generation;
    g_wake = nullptr;
    g_wants.clear();
    g_spots.clear();
    ReleaseSRWLockExclusive(&g_lock);
    // A pass waits up to a second for the registry. If the thread is still measuring after that, it unregisters
    // on its own; a copy started meanwhile registers again (SPEC.md section 5).
    WaitForSingleObject(g_thread, 1500);
    CloseHandle(g_thread);
    g_thread = nullptr;
    g_names.clear();
}

void SetWidth(HWND bar, int width) {
    if (!g_thread) return;
    Want want{};
    if (width > 0) {
        const HMONITOR mon = MonitorFromWindow(bar, MONITOR_DEFAULTTONEAREST);
        auto& name = g_names[bar];
        if (name.first != mon || name.second.empty()) {
            char buf[TBW_MAX_MONITOR + 1];
            tbw_monitor_name(mon, buf);
            name = { mon, buf };
        }
        UINT dpi = GetDpiForWindow(bar);
        if (!dpi) dpi = 96;
        want = Want{ name.second, (uint32_t)((width * 96 + (int)dpi - 1) / (int)dpi) };
    }
    AcquireSRWLockExclusive(&g_lock);
    if (width > 0)
        g_wants[bar] = want;
    else
        g_wants.erase(bar);
    ReleaseSRWLockExclusive(&g_lock);
}

Spot Place(HWND bar, int& left, int& right) {
    AcquireSRWLockShared(&g_lock);
    auto it = g_spots.find(bar);
    const Result r = it == g_spots.end() ? Result{} : it->second;
    ReleaseSRWLockShared(&g_lock);
    left = r.left;
    right = r.right;
    return r.spot;
}

}  // namespace taskbar_protocol

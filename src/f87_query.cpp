// Manual F87 battery read. Only the "Read F87 battery now" menu item calls this.
// It sends the receiver's read-only 0x4A battery query and waits for the matching reply.
// Nothing here runs on a timer, during polling or at startup: the automatic path stays passive.
#include "f87_passive.h"
#include "hid_listener.h"

#include <algorithm>
#include <atomic>
#include <cwchar>

namespace f87 {

namespace {
// The keyboard counts as awake for two minutes after a key pressed on its receiver.
constexpr ULONGLONG kAwakeWindowMs = 120000;
// Never send two automatic queries closer than this (a retried poll must not double-query).
constexpr ULONGLONG kAutoQueryMinGapMs = 30000;
std::atomic<ULONGLONG> g_lastKeyTick{ 0 };

bool ContainsNoCase(const wchar_t* hay, const wchar_t* needle) {
    if (!hay || !needle) return false;
    const size_t n = wcslen(needle);
    for (const wchar_t* p = hay; *p; ++p)
        if (_wcsnicmp(p, needle, n) == 0) return true;
    return false;
}
}  // namespace

void NoteKeyActivityFromRawInput(HANDLE hDevice) {
    if (!hDevice) return;
    wchar_t name[512] = {};
    UINT size = sizeof(name);
    if (GetRawInputDeviceInfoW(hDevice, RIDI_DEVICENAME, name, &size) == (UINT)-1) return;
    // Only the F87 receiver (MI_00 keyboard, or the MI_01 keyboard collection) counts. The key
    // codes themselves are never read, stored or logged.
    if (ContainsNoCase(name, L"VID_3554") && ContainsNoCase(name, L"PID_FA09"))
        g_lastKeyTick.store(GetTickCount64());
}

bool F87AwakeRecently() {
    const ULONGLONG t = g_lastKeyTick.load();
    return t != 0 && GetTickCount64() - t <= kAwakeWindowMs;
}

bool QueryBatteryNow(int& percent, bool& charging) {
    for (const HidColl& col : Channels()) {
        if (!Channel(col) || col.transportId.empty()) continue;
        HidDev dev;
        if (!dev.OpenF87Query(col)) continue;
        dev.Flush();
        int level = -1;
        bool charge = false;
        bool got = false;
        for (int attempt = 0; attempt < 3 && !got; ++attempt) {
            std::vector<BYTE> req(20, 0);
            req[0] = 0x13;
            req[1] = 0x4A;                 // read-only battery level query
            req[2] = (BYTE)(attempt & 1);  // AULA references send 00, M HUB 01; try both on retry
            unsigned sum = 0;
            for (int i = 0; i < 19; ++i) sum += req[i];
            req[19] = (BYTE)(sum & 0xFF);
            if (!dev.Write(req, 500)) break;
            const ULONGLONG until = GetTickCount64() + (attempt == 2 ? 700 : 450);
            for (;;) {
                const LONGLONG left = (LONGLONG)until - (LONGLONG)GetTickCount64();
                if (left <= 0) break;
                std::vector<BYTE> r;
                if (dev.Read(r, (int)left) < 0) break;  // timed out waiting for the reply
                if (DecodeQueryReply(r.data(), r.size(), level, charge)) {
                    got = true;
                    break;
                }
            }
        }
        if (!got) continue;
        if (cache.ReceiveQuery(col.transportId, level, charge)) {
            percent = level;
            charging = charge;
            return true;
        }
    }
    return false;
}

// Automatic read while the F87 has shown key activity recently (run from the poll worker, so it
// follows the user's "Check battery every" interval, default 60 s - the same cadence as the mice).
bool PollAwakeBattery() {
    if (!F87AwakeRecently()) return false;  // asleep: stay listen-only, send nothing
    const ULONGLONG now = GetTickCount64();
    static std::atomic<ULONGLONG> lastQuery{ 0 };
    const ULONGLONG prev = lastQuery.load();
    if (prev != 0 && now - prev < kAutoQueryMinGapMs) return false;
    lastQuery.store(now);
    int pct = -1;
    bool charging = false;
    if (!QueryBatteryNow(pct, charging)) {
        g_lastKeyTick.store(0);  // no reply: it went to sleep; wait for the next key press, do not poke it again
        return false;
    }
    RefreshF87StatusSnapshot();
    return true;
}

}  // namespace f87

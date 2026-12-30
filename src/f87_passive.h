#pragma once
// Local Windows build for a known AULA F87PRO 2.4 GHz receiver. This ID is shared
// with other keyboards. Never query the model to disambiguate it.
#include "hid.h"
#include "drivers/battery_report.h"
#include <mutex>

namespace f87 {
inline constexpr wchar_t ModelName[] = L"AULA F87PRO";
constexpr USHORT Vid = 0x3554, Pid = 0xFA09;
inline bool Receiver(const HidColl& c) { return c.vid == Vid && c.pid == Pid; }
inline bool Channel(const HidColl& c) {
    return Receiver(c) && c.iface == 1 && c.page() == 0xFF02 && c.usage() == 2 && c.inLen() == 20;
}
std::vector<HidColl> Channels();

// Accept only the spontaneous 0x0A / 0x05 battery notification. The
// identically sized link, sleep and command-response packets are not samples.
inline bool Decode(const BYTE* b, size_t n, int& percent, bool& charging) {
    // Byte 3 is the sequence number, not a constant.
    if (!b || n != 20 || b[0] != 0x13 || b[1] != 0x0A || b[2] != 1 ||
        b[4] != 4 || b[5] != 5 || b[6] > 100 || (b[7] != 1 && b[7] != 0x10)) return false;
    unsigned sum = 0;
    for (size_t i = 0; i < 19; ++i) sum += b[i];
    if ((sum & 255) != b[19]) return false;
    percent = b[6];
    charging = b[7] == 0x10;
    return true;
}

// Reply to the manual 0x4A battery query: online, payload length 2, level at [5], state at [6].
// Kept separate from Decode(): a 0x4A answer is only accepted while we are waiting for one.
inline bool DecodeQueryReply(const BYTE* b, size_t n, int& percent, bool& charging) {
    if (!b || n != 20 || b[0] != 0x13 || (b[1] & 0x7F) != 0x4A || b[2] != 1 || b[4] != 2) return false;
    if (b[5] > 100 || (b[6] != 1 && b[6] != 0x10)) return false;
    unsigned sum = 0;
    for (size_t i = 0; i < 19; ++i) sum += b[i];
    if ((sum & 255) != b[19]) return false;
    percent = b[5];
    charging = b[6] == 0x10;
    return true;
}

// The event thread and a manual query write samples. A poll consumes the "new" flag
// exactly once and never turns an old value into a new measurement.
class Cache {
    struct Item {
        DeviceStatus sample;
        bool pending = false;
    };
    std::mutex mutex_;
    std::map<std::wstring, Item> items_;
public:
    void SetListening(const std::set<std::wstring>& ids) {
        std::lock_guard<std::mutex> guard(mutex_);
        for (auto i = items_.begin(); i != items_.end();)
            if (!ids.count(i->first)) i = items_.erase(i); else ++i;
        for (const auto& id : ids) {
            if (id.empty() || items_.count(id)) continue;
            auto& s = items_[id].sample;
            s.key = s.cacheIdentity = L"aula:f87-passive:" + id;
            s.transportId = id;
            s.rawReportPolicy = true;
            s.name = ModelName;
            s.kind = DeviceKind::Keyboard;
            s.via = L"2.4 GHz receiver";
            s.vid = Vid;
            s.pid = Pid;
            s.chargeKnown = false;
            s.outcome = BatteryOutcome::NotYetRead;
            s.note = L"Listening for F87PRO battery reports";
        }
    }
    bool Receive(const std::wstring& id, const BYTE* frame, size_t size) {
        int level;
        bool charging;
        if (!Decode(frame, size, level, charging)) return false;
        std::lock_guard<std::mutex> guard(mutex_);
        auto it = items_.find(id);
        if (it == items_.end()) return false;
        auto& s = it->second.sample;
        // A repeated frame must not continuously wake the UI or rewrite the file.
        if (s.percent == level && s.charging == charging && GetTickCount64() - s.reportTick < 1000)
            return false;
        s.percent = level;
        s.charging = charging;
        s.chargeKnown = true;
        s.note.clear();
        s.outcome = BatteryOutcome::Reported;
        StampBatteryReport(s);
        it->second.pending = true;
        return true;
    }
    bool ReceiveQuery(const std::wstring& id, int level, bool charging) {
        std::lock_guard<std::mutex> guard(mutex_);
        auto it = items_.find(id);
        if (it == items_.end()) return false;
        auto& s = it->second.sample;
        s.percent = level;
        s.charging = charging;
        s.chargeKnown = true;
        s.note.clear();
        s.outcome = BatteryOutcome::Reported;
        StampBatteryReport(s);
        it->second.pending = true;
        return true;
    }
    std::vector<DeviceStatus> Take(const std::set<std::wstring>& present) {
        std::lock_guard<std::mutex> guard(mutex_);
        std::vector<DeviceStatus> out;
        for (auto& [id, item] : items_) {
            if (!present.count(id)) continue;
            out.push_back(item.sample);
            if (!item.pending && item.sample.reportTick) {
                auto& s = out.back();
                s.outcome = BatteryOutcome::Cached;
                s.percent = -1;
                s.chargeKnown = s.charging = false;
                s.reportTick = s.reportSeconds = 0;
                s.reportUtc.clear();
            }
            item.pending = false;
        }
        return out;
    }
    std::vector<DeviceStatus> Last() {
        std::lock_guard<std::mutex> guard(mutex_);
        std::vector<DeviceStatus> out;
        for (auto& pair : items_) out.push_back(pair.second.sample);
        return out;
    }
};
inline Cache cache;

// Manual, user-triggered read: send a read-only 0x4A battery query on the F87 channel and store
// the reply in the cache. Only the menu action calls this; no timer, poll or startup path does.
bool QueryBatteryNow(int& percent, bool& charging);

// Raw-input key activity from the F87 receiver: while the keyboard has shown key presses in the
// last two minutes it is awake, and the normal poll may send the read-only 0x4A query at the
// same cadence as for the mice. With no key activity for two minutes nothing is sent.
void NoteKeyActivityFromRawInput(HANDLE hDevice);
bool F87AwakeRecently();
bool PollAwakeBattery();
}  // namespace f87

// PlayStation PULSE Explore earbuds and PULSE Elite headset on the PlayStation Link USB adapter (054C:0ECC).
// Read-only: the same feature reports the PlayStation Link PC app polls, on the vendor collection
// with usage page FF01, usage 0020 (64-byte feature reports, interface 3):
//   82: link state, byte 1 = 01 while a device is connected, 00 otherwise
//   A0: name of the connected device, ASCII from byte 1 ("PULSE Explore", "PULSE Elite")
//   B0: device status; fails while nothing is connected. Bytes 1-16 are the device's serial number, the
//       rest depends on the device:
//
//   PULSE Explore: byte 55 holds the earbud levels as two nibbles on a 0-15 scale: low = left, high = right.
//     Decoded from USB captures of the PlayStation Link app (version on Windows, November 2026) and
//     checked on one pair: AE = L 93% R 67%, FF = L 100% R 100%, matching what the app showed. Charging
//     state, the case level and buds-in-case readings are not decoded.
//   PULSE Elite: byte 43 low nibble = battery level on the same 0-15 scale (high nibble: F, 0 while the
//     microphone is muted), byte 39 bits 1-2 = USB cable plugged in, byte 44 = headset volume; byte 55
//     stays 0. Decoded on one headset in December 2026 by watching the reports while it was used: a phone
//     connected over Bluetooth showed 47% at level 7 and 49% at level 8 (the adapter has no 1% value), and
//     the cable bits changed in the same second Windows saw the headset's own USB device (054C:0ECE) come
//     and go. Not seen yet: a full battery on the cable.
//
// Other device names are left alone: their status layout is unknown.
#include "drivers.h"
#include <algorithm>
#include <atomic>

namespace {

constexpr USHORT kVid = 0x054C, kPid = 0x0ECC;
constexpr size_t kExploreLevels = 55;
constexpr size_t kEliteFlags = 39, kEliteLevel = 43;
constexpr BYTE kEliteCable = 0x06;

enum Model { kUnknown, kExplore, kElite };

// The device connected last: while nothing is connected the adapter does not say which one is missing.
std::atomic<int> g_lastModel{ kUnknown };

std::wstring KeyOf(Model m) { return L"pslink:" + Hex4(kPid) + (m == kElite ? L":elite" : L""); }

int NibbleToPercent(int n) { return (n * 100 + 7) / 15; }  // rounded: 14 -> 93, 10 -> 67, 7 -> 47

std::wstring AsciiName(const std::vector<BYTE>& r) {
    std::wstring s;
    for (size_t i = 1; i < r.size() && r[i] >= 0x20 && r[i] < 0x7F; i++) s += (wchar_t)r[i];
    return s;
}

void ReadExplore(const std::vector<BYTE>& status, DeviceStatus& s) {
    BYTE levels = status[kExploreLevels];
    int left = NibbleToPercent(levels & 0x0F);
    int right = NibbleToPercent(levels >> 4);
    s.percent = std::min(left, right);
    s.detail = L"L " + std::to_wstring(left) + L"%, R " + std::to_wstring(right) + L"%";
    s.batteries.push_back({ L"Left", left, false, false });
    s.batteries.push_back({ L"Right", right, false, false });
}

void ReadElite(const std::vector<BYTE>& status, DeviceStatus& s) {
    s.percent = NibbleToPercent(status[kEliteLevel] & 0x0F);
    s.charging = (status[kEliteFlags] & kEliteCable) != 0;
}

}  // namespace

void PollPlayStationLink(PollContext& ctx) {
    if (ctx.IsClaimed(kVid, kPid)) return;
    auto filter = [](const HidColl& c) { return c.page() == 0xFF01 && c.usage() == 0x0020 && c.featLen() >= 64; };
    for (const HidColl* c : ctx.Find(kVid, kPid, filter)) {
        HidDev d;
        if (!d.OpenFeatureOnly(*c)) continue;
        DeviceStatus s;
        s.kind = DeviceKind::Headset;
        s.via = L"PlayStation Link adapter";
        auto add = [&](Model m) {
            s.key = KeyOf(m);
            s.name = m == kElite ? L"PULSE Elite" : L"PULSE Explore";
            ctx.Add(s, kVid, kPid);
        };

        std::vector<BYTE> link, name, status;
        if (!d.GetFeature(0x82, link) || link.size() < 2) continue;
        if (link[1] == 0x00 || !d.GetFeature(0xA0, name) || !d.GetFeature(0xB0, status) ||
            status.size() <= kExploreLevels || status[0] != 0xB0) {
            s.connected = false;  // adapter present, headset off or earbuds in the case: hidden
            Model last = (Model)g_lastModel.load();
            if (last == kUnknown) last = ctx.SeenBefore(KeyOf(kElite)) && !ctx.SeenBefore(KeyOf(kExplore)) ? kElite : kExplore;
            add(last);
            return;
        }
        std::wstring device = AsciiName(name);
        Model model = device == L"PULSE Explore" ? kExplore : device == L"PULSE Elite" ? kElite : kUnknown;
        if (model == kUnknown) return;  // another PlayStation Link device: layout unknown
        g_lastModel = model;
        if (model == kElite) ReadElite(status, s);
        else ReadExplore(status, s);
        add(model);
        return;
    }
}

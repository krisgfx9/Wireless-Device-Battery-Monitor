// Ticktype EVO75s on its 2.4 GHz receiver ("EVO75s 2.4G", 19F5:8F17), hardware-tested on
// Windows with firmware release 0116. Source: the official Ticktype Web Configurator at
// https://driver.qkcfg.com/ (retrieved 2026-12-28):
//   Gcome transport in devices-CGqVFiTj.js: report ID 0, 64-byte send buffer; GET replies
//     start with AA <cmd> <key>, byte 3 is the checksum, byte 4 is the requested length,
//     bytes 5..6 are the address, byte 7 is zero, and the function data starts at byte 8.
//   Wi.getDeviceFuncInfo(0) in the same bundle: custom GET with cmd 5, address 0, length 56.
//   CheckBattery-I7MFI_MS.js: funcBuffer[32], bits 0..6 = percentage, bit 7 = charging.
// The cold getInitDeviceInfo() routine supplies that function buffer. Its query is read-only:
// one GetFunc request covers the battery register; no initialization, writes or vendor app
// are needed. The captured request/reply and the hardware limits are in docs/ticktype_evo75s.md.
// A charging report of 100% is a placeholder, not a usable state-of-charge: the attached keyboard
// returned 0xE4 throughout a read-only sample, even after a much lower non-charging reading.
// Withhold that level and let the app keep the last confirmed reading, as on other devices with
// a charging placeholder. Other charging percentages and a non-charging 100% remain valid.
#include "drivers.h"

namespace {

constexpr USHORT kVid = 0x19F5;
constexpr USHORT kPid = 0x8F17;
constexpr wchar_t kProduct[] = L"EVO75s 2.4G";
constexpr int kInterface = 1;
constexpr size_t kInputLength = 65;   // unnumbered 64-byte payload + report ID byte
constexpr size_t kOutputLength = 65;
constexpr size_t kReplyLength = 64;   // HidDev::Read strips the leading zero report ID
constexpr BYTE kGetFunc = 0x05;
constexpr BYTE kRequestFlag = 0x55;
constexpr BYTE kReplyFlag = 0xAA;
constexpr BYTE kRequestedBytes = 56;  // GetFunc(0): len 56, addr 0, key 0, zero payload
constexpr size_t kFunctionOffset = 8;
constexpr size_t kBatteryRegister = 32;
constexpr size_t kBatteryReplyIndex = kFunctionOffset + kBatteryRegister;
constexpr BYTE kPercentMask = 0x7F;
constexpr BYTE kChargingBit = 0x80;
constexpr int kWriteTimeoutMs = 400;
constexpr int kReplyTimeoutMs = 500;

bool DecodeBatteryReply(const std::vector<BYTE>& r, int& percent, bool& charging) {
    if (r.size() != kReplyLength || r[0] != kReplyFlag || r[1] != kGetFunc || r[2] != 0 ||
        r[4] != kRequestedBytes || r[5] != 0 || r[6] != 0 || r[7] != 0)
        return false;
    unsigned sum = 0;
    for (size_t i = 4; i < r.size(); ++i) sum += r[i];
    if ((sum & 0xFF) != r[3]) return false;
    const BYTE value = r[kBatteryReplyIndex];
    percent = value & kPercentMask;
    if (percent > 100) return false;
    charging = (value & kChargingBit) != 0;
    return true;
}

bool ReadBattery(const HidColl& collection, int& percent, bool& charging) {
    HidDev device;
    if (!device.Open(collection)) return false;
    device.Flush();
    std::vector<BYTE> request(kOutputLength, 0);
    request[0] = 0;              // unnumbered report ID in the Windows HID buffer
    request[1] = kRequestFlag;   // Get request
    request[2] = kGetFunc;
    request[3] = 0;              // key
    request[4] = kRequestedBytes;  // checksum: bytes 5..63 are cmd + zero payload
    request[5] = kRequestedBytes;
    request[6] = 0;              // address low: function block 0, register 0
    request[7] = 0;              // address high
    if (!device.Write(request, kWriteTimeoutMs)) return false;

    const ULONGLONG deadline = GetTickCount64() + kReplyTimeoutMs;
    for (;;) {
        const LONGLONG left = (LONGLONG)deadline - (LONGLONG)GetTickCount64();
        std::vector<BYTE> reply;
        if (left <= 0 || device.Read(reply, (int)left) < 0) return false;
        if (DecodeBatteryReply(reply, percent, charging)) return true;
    }
}

}  // namespace

void PollTicktypeEvo75s(PollContext& ctx) {
    if (ctx.IsClaimed(kVid, kPid)) return;
    for (const HidColl* c : ctx.Find(kVid, kPid, [](const HidColl& c) {
             return c.iface == kInterface && c.page() == 0x0001 && c.usage() == 0x0000 &&
                    c.inLen() == kInputLength && c.outLen() == kOutputLength && c.featLen() == 0;
         })) {
        // The same vendor/protocol IDs serve several Ticktype models and connection modes.
        if (HidProduct(*c) != kProduct) continue;
        int percent = -1;
        bool charging = false;
        if (!ReadBattery(*c, percent, charging)) continue;

        DeviceStatus s;
        s.key = L"ticktype:evo75s:2.4g";
        s.name = kProduct;
        s.kind = DeviceKind::Keyboard;
        s.via = L"2.4 GHz receiver";
        s.percent = charging && percent == 100 ? -1 : percent;
        s.charging = charging;
        // The reply confirms charging, not a charge level or a full-charge flag. The UI can
        // show charging without a level and retain the last confirmed non-charging reading.
        s.chargeKnown = true;
        s.outcome = BatteryOutcome::Reported;
        ctx.Add(s, kVid, kPid);
        return;
    }
}

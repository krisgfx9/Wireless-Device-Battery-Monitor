// AULA X9 Ultra, verified on receiver 320F:22A0, FF1C:0092, 64-byte reports.
// This receiver ID is shared with V9 mice, so do not infer the model from the ID.
// Protocol reference: https://github.com/HeyOkay/HaloBattery/issues/325 and
// https://github.com/ahmedkhursheed23/HaloBattery/blob/main/providers/lofree.py
// Independently verified: START 01, battery 1A, END 02, report ID 04.
// Battery reply byte 8 = percent, byte 9 = 0 battery / 1 charging / 2 full.
// The receiver caches the level. A pushed AA link-down frame marks it asleep;
// lack of a heartbeat is NOT proof of disconnection. Zero is an uninitialised cache.
// Only read-state transactions; no settings, pairing or firmware commands.
// AULA X9 on receiver 320F:22BA ("AULA-X9", same collection and protocol; device request, untested here).
//
// Kunlun L5 Ultra (AULA Hub, 38A6:2F1A) uses a different protocol on interface 2, FFA8:0002.
// Verified on Windows: 0B D0 reads the radio link, 0B 81 reads charge state and level.
// The separate Kunlun X5 Dock (38A6:2915) is not the mouse receiver.
// References: github.com/wushuai0802/myfinder-device-battery (engine/families/builtin/aula_x5.json)
// and github.com/ferloom/Wireless-Device-Battery-Monitor (c9173980, src/drivers/aula_x5.rs).
#include "drivers.h"
#include "aula_mouse_protocol.h"

namespace {
constexpr USHORT kVid = 0x320F;
struct Receiver { USHORT pid; const wchar_t* product; const wchar_t* name; const wchar_t* key; };
constexpr Receiver kReceivers[] = {
    { 0x22A0, L"AULA-8K Dongle", L"AULA wireless mouse (X9 / V9)", L"aula_mouse:320F:22A0" },
    { 0x22BA, L"AULA-X9", L"AULA X9", L"aula_mouse:320F:22BA" },
};

bool WaitReply(HidDev& d, BYTE cmd, ULONGLONG end, std::vector<BYTE>& reply, bool& linkDown) {
    while (GetTickCount64() < end) {
        const LONGLONG left = (LONGLONG)end - (LONGLONG)GetTickCount64();
        if (left <= 0) break;
        std::vector<BYTE> r;
        if (d.Read(r, left > 100 ? 100 : (int)left) < 0) continue;
        if (AulaMouseProtocol::IsHeartbeat(r)) {
            linkDown = r[8] == 0;
            continue;
        }
        if (AulaMouseProtocol::IsReply(r, cmd) && (cmd != 0x1A || r.size() >= 10)) {
            reply = std::move(r);
            return true;
        }
    }
    return false;
}

bool ReadBattery(const HidColl& c, int& percent, bool& charging, bool& linkDown) {
    HidDev d;
    if (!d.Open(c)) return false;
    d.Flush();
    // Entire transaction, including cleanup, is bounded to one second.
    const ULONGLONG end = GetTickCount64() + 1000;
    std::vector<BYTE> reply;
    if (!d.Write(AulaMouseProtocol::Request(1), 150)) return false;
    bool started = WaitReply(d, 1, end - 550, reply, linkDown);
    bool valid = false;
    if (started && d.Write(AulaMouseProtocol::Request(0x1A), 150) &&
        WaitReply(d, 0x1A, end - 200, reply, linkDown)) {
        valid = AulaMouseProtocol::ParseBattery(reply, percent, charging);
    }
    // End even after a missing acknowledgement, to leave no transaction open.
    if (d.Write(AulaMouseProtocol::Request(2), 100))
        WaitReply(d, 2, end, reply, linkDown);
    return valid;
}

BatteryOutcome QueryKunlun(HidDev& d, BYTE cmd, DeviceStatus& s) {
    const ULONGLONG end = GetTickCount64() + 500;
    std::vector<BYTE> request(64, 0);
    request[0] = 0x0B;
    request[1] = cmd;
    if (!d.Write(request, 100)) return BatteryOutcome::QueryFailed;
    std::vector<BYTE> r;
    for (int i = 0; i < 12; ++i) {
        const ULONGLONG now = GetTickCount64();
        if (now >= end) break;
        const int n = d.Read(r, static_cast<int>(end - now));
        if (n < 0) break;
        if (n != 64 || r[0] != 0x0A) continue;
        // A link-down notification supersedes any cached battery reply in the queue.
        if (r[1] == 0xD0 && r[2] == 2 && r[3] == 0 && r[4] == 0) return BatteryOutcome::SleepReported;
        if (r[1] != cmd) continue;
        if (r[3] != 0) return BatteryOutcome::QueryFailed;
        if (cmd == 0xD0)
            return r[2] == 2 && r[4] == 1 ? BatteryOutcome::Reported : BatteryOutcome::InvalidResponse;
        // The payload count includes the status byte and must cover the full flag at byte 19.
        if (r[2] < 17 || r[2] > 61 || r[17] > 1 || r[18] < 1 || r[18] > 100 || r[19] > 1)
            return BatteryOutcome::InvalidResponse;
        s.percent = r[18];
        s.charging = r[17] == 1;
        s.full = r[19] == 1;
        s.chargeKnown = true;
        return BatteryOutcome::Reported;
    }
    return BatteryOutcome::NoResponse;
}

void PollKunlun(PollContext& ctx) {
    constexpr USHORT vid = 0x38A6, pid = 0x2F1A;
    if (ctx.IsClaimed(vid, pid)) return;
    for (const HidColl* c : ctx.Find(vid, pid, [](const HidColl& c) {
             return c.iface == 2 && c.page() == 0xFFA8 && c.usage() == 2 &&
                    c.inLen() == 64 && c.outLen() == 64 && c.featLen() == 0;
         })) {
        if (HidProduct(*c) != L"AULA Receiver") continue;
        DeviceStatus s;
        s.key = L"aula_mouse:38A6:2F1A";
        s.name = L"AULA Kunlun L5 Ultra";
        s.kind = DeviceKind::Mouse;
        s.via = L"2.4 GHz receiver";
        s.graceSec = 1800;
        HidDev d;
        s.outcome = BatteryOutcome::QueryFailed;
        if (d.Open(*c)) {
            d.Flush();
            s.outcome = QueryKunlun(d, 0xD0, s);
            if (s.outcome == BatteryOutcome::Reported) s.outcome = QueryKunlun(d, 0x81, s);
        }
        s.asleep = s.outcome == BatteryOutcome::SleepReported;
        ctx.Add(s, vid, pid);
        break;
    }
}
}  // namespace

void PollAulaMouse(PollContext& ctx) {
    PollKunlun(ctx);
    for (const Receiver& r : kReceivers) {
        if (ctx.IsClaimed(kVid, r.pid)) continue;
        for (const HidColl* c : ctx.Find(kVid, r.pid, [](const HidColl& c) {
                 return c.iface == 1 && c.page() == 0xFF1C && c.usage() == 0x0092 &&
                        c.inLen() == 64 && c.outLen() == 64;
             })) {
            if (HidProduct(*c) != r.product) continue;
            DeviceStatus s;
            s.key = r.key;
            s.name = r.name;
            s.kind = DeviceKind::Mouse;
            s.via = L"2.4 GHz receiver";
            s.graceSec = 1800;
            bool linkDown = false;
            int percent = -1;
            bool charging = false;
            if (ReadBattery(*c, percent, charging, linkDown) && !linkDown) {
                s.percent = percent;
                s.charging = charging;
            } else {
                s.asleep = true;
            }
            ctx.Add(s, kVid, r.pid);
            break;
        }
    }
}

#include "../src/drivers/drivers.h"
#include "../src/drivers/aula_mouse_protocol.h"
#include <cassert>
#include <cstdio>

namespace {
std::vector<std::vector<BYTE>> pending, writes;
std::vector<BYTE> battery;
std::vector<BYTE> kunlunLink(64), kunlunBattery(64);
bool noReply = false, openOk = true, down = false;
int opens = 0;
HidColl Collection() {
    HidColl c;
    c.vid = 0x320F; c.pid = 0x22A0; c.iface = 1;
    c.caps.UsagePage = 0xFF1C; c.caps.Usage = 0x92;
    c.caps.InputReportByteLength = c.caps.OutputReportByteLength = 64;
    return c;
}
HidColl Kunlun() {
    HidColl c = Collection();
    c.vid = 0x38A6; c.pid = 0x2F1A; c.iface = 2;
    c.product = L"AULA Receiver";
    c.caps.UsagePage = 0xFFA8; c.caps.Usage = 2;
    return c;
}
PollContext Poll(HidColl c = Collection()) {
    opens = 0; writes.clear(); pending.clear();
    PollContext ctx; ctx.colls = {c}; PollAulaMouse(ctx); return ctx;
}
}
bool HidDev::Open(const HidColl& c) { ++opens; c_ = c; return openOk; }
void HidDev::Close() {}
void HidDev::Flush() { pending.clear(); }
std::wstring HidProduct(const HidColl& c) { return c.product.empty() ? L"AULA-8K Dongle" : c.product; }
bool HidDev::Write(const std::vector<BYTE>& data, int timeout) {
    assert(timeout > 0 && timeout <= 150);
    if (c_.vid == 0x38A6) {
        assert(data.size() == 64 && data[0] == 0x0B);
        assert(data[1] == (writes.empty() ? 0xD0 : 0x81));
        for (size_t i = 2; i < data.size(); ++i) assert(data[i] == 0);
        writes.push_back(data);
        if (noReply) return true;
        pending.push_back(data);  // echo
        pending.push_back({0x0A, data[1], 2, 0, 1});  // truncated
        if (data[1] == 0xD0) {
            pending.push_back(kunlunLink);
        } else {
            auto other = kunlunLink;
            if (down) other[4] = 0;
            pending.push_back(other);
            pending.push_back(kunlunBattery);
        }
        return true;
    }
    assert(data.size() == 64 && data[0] == 4);
    assert(data[3] == 1 || data[3] == 2 || data[3] == 0x1A);
    writes.push_back(data);
    if (noReply) return true;
    if (data[3] == 0x1A) {
        // Short battery frames must not hide a complete reply queued after them.
        pending.push_back({4, 0, 0, 0x1A});
        pending.push_back({4, 0, 0, 0x1A, 0, 0, 0, 0});
        pending.push_back({4, 0, 0, 0x1A, 0, 0, 0, 0, 86});
        if (down) pending.push_back({4, 0xAA, 0, 0xAA, 0, 0, 0, 0, 0});
        pending.push_back(battery);
    } else pending.push_back(data);
    return true;
}
int HidDev::Read(std::vector<BYTE>& r, int timeout) {
    assert(timeout > 0 && timeout <= (c_.vid == 0x38A6 ? 500 : 100));
    if (pending.empty()) { Sleep(timeout); return -1; }
    r = pending.front(); pending.erase(pending.begin()); return (int)r.size();
}
void TestKunlun() {
    // Windows 38A6:2F1A, linked at 95% on battery. Omit unrelated payload fields.
    kunlunLink[0] = 0x0A; kunlunLink[1] = 0xD0; kunlunLink[2] = 2; kunlunLink[4] = 1;
    kunlunBattery[0] = 0x0A; kunlunBattery[1] = 0x81; kunlunBattery[2] = 0x2F; kunlunBattery[18] = 95;
    auto ctx = Poll(Kunlun());
    assert(ctx.IsClaimed(0x38A6, 0x2F1A) && ctx.out.size() == 1 && writes.size() == 2);
    assert(ctx.out[0].key == L"aula_mouse:38A6:2F1A" && ctx.out[0].kind == DeviceKind::Mouse);
    assert(ctx.out[0].percent == 95 && !ctx.out[0].asleep && !ctx.out[0].OnExternalPower());
    kunlunBattery[17] = 1;
    ctx = Poll(Kunlun());
    assert(ctx.out[0].charging && !ctx.out[0].FullyCharged());
    kunlunBattery[17] = 0; kunlunBattery[18] = 100; kunlunBattery[19] = 1;
    ctx = Poll(Kunlun());
    assert(ctx.out[0].FullyCharged() && ctx.out[0].percent == 100);
    kunlunBattery[18] = 95; kunlunBattery[19] = 0;
    for (BYTE link : {0, 2}) {
        kunlunLink[4] = link;
        ctx = Poll(Kunlun());
        assert(writes.size() == 1 && ctx.out[0].asleep == (link == 0) && ctx.out[0].percent == -1);
    }
    kunlunLink[4] = 1;
    down = true; ctx = Poll(Kunlun()); down = false;
    assert(writes.size() == 2 && ctx.out[0].asleep && ctx.out[0].percent == -1);
    for (auto [index, value] : std::vector<std::pair<int, BYTE>>{
             {0, 0x0B}, {1, 0x80}, {2, 16}, {2, 62}, {3, 1}, {17, 2}, {18, 0}, {18, 101}, {19, 2}}) {
        const BYTE original = kunlunBattery[index];
        kunlunBattery[index] = value;
        ctx = Poll(Kunlun());
        assert(!ctx.out[0].asleep && ctx.out[0].percent == -1 && !ctx.out[0].OnExternalPower());
        assert(ctx.out[0].outcome != BatteryOutcome::Reported);
        kunlunBattery[index] = original;
    }
    for (int i = 0; i < 9; ++i) {
        auto c = Kunlun();
        if (i == 0) ++c.vid;
        if (i == 1) c.pid = 0x2915;  // dock
        if (i == 2) ++c.iface;
        if (i == 3) c.caps.UsagePage = 0xFF02;
        if (i == 4) ++c.caps.Usage;
        if (i == 5) c.caps.InputReportByteLength = 32;
        if (i == 6) c.caps.OutputReportByteLength = 32;
        if (i == 7) c.caps.FeatureReportByteLength = 64;
        if (i == 8) c.product = L"Other Receiver";
        ctx = Poll(c);
        assert(opens == 0 && writes.empty() && ctx.out.empty());
    }
    openOk = false; ctx = Poll(Kunlun()); openOk = true;
    assert(writes.empty() && ctx.out[0].outcome == BatteryOutcome::QueryFailed);
    noReply = true;
    const auto start = GetTickCount64();
    ctx = Poll(Kunlun());
    assert(GetTickCount64() - start < 1000 && writes.size() == 1 && !ctx.out[0].asleep);
    assert(ctx.out[0].outcome == BatteryOutcome::NoResponse);
    noReply = false;
}
int main() {
    TestKunlun();
    battery = AulaMouseProtocol::Request(0x1A); battery[8] = 86;
    auto ctx = Poll();
    assert(ctx.out.size() == 1 && ctx.out[0].percent == 86 && !ctx.out[0].charging);
    assert(ctx.IsClaimed(0x320F, 0x22A0) && ctx.out[0].kind == DeviceKind::Mouse);
    assert(writes.size() == 3 && writes[0][3] == 1 && writes[1][3] == 0x1A && writes[2][3] == 2);
    for (BYTE charge : {1, 2}) {
        battery[9] = charge; ctx = Poll(); assert(ctx.out[0].charging);
    }
    battery[9] = 0;
    for (BYTE level : {0, 101, 255}) {
        battery[8] = level; ctx = Poll(); assert(ctx.out[0].asleep && ctx.out[0].percent == -1);
    }
    battery[8] = 86; battery[9] = 3; ctx = Poll(); assert(ctx.out[0].asleep);
    battery[9] = 0; down = true; ctx = Poll(); assert(ctx.out[0].asleep && ctx.out[0].percent == -1);
    down = false;
    for (int i = 0; i < 6; ++i) {
        auto c = Collection();
        if (i == 0) ++c.vid;
        if (i == 1) ++c.pid;
        if (i == 2) ++c.iface;
        if (i == 3) ++c.caps.UsagePage;
        if (i == 4) ++c.caps.Usage;
        if (i == 5) c.caps.OutputReportByteLength = 32;
        ctx = Poll(c); assert(opens == 0 && writes.empty() && ctx.out.empty());
    }
    openOk = false; ctx = Poll(); assert(writes.empty() && ctx.out[0].asleep); openOk = true;
    noReply = true;
    auto start = GetTickCount64(); ctx = Poll();
    assert(GetTickCount64() - start < 1200 && ctx.out[0].asleep);
    assert(writes.size() == 2 && writes.back()[3] == 2);
    std::puts("AULA mouse driver: battery, charging, invalid replies, link down, matching, timeout OK");
}

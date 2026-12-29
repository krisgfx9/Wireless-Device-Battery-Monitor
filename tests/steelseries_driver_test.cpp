// Exercise the real driver with a simulated transport; no hardware commands are sent.
#include "../src/drivers/drivers.h"
#include "../src/linux/arctis_7p_estimate.h"

#include <cassert>
#include <cstdio>

namespace {
std::vector<BYTE> reply;
int opens = 0, writes = 0, reads = 0;
bool openOk = true, writeOk = true;
BYTE reportId = 0x06;

PollContext Context(USHORT pid = 0x225D) {
    opens = writes = reads = 0;
    openOk = writeOk = true;
    reply.assign(64, 0);
    reply[0] = 0x06;
    reply[1] = 0xB0;
    reply[6] = 4;
    reply[15] = 0x08;
    HidColl c;
    c.vid = 0x1038;
    c.pid = pid;
    c.iface = 4;
    c.caps.UsagePage = 0xFFC0;
    c.caps.Usage = 1;
    c.caps.InputReportByteLength = 64;
    c.caps.OutputReportByteLength = 64;
    c.caps.FeatureReportByteLength = 1024;
    PollContext ctx;
    ctx.colls = { c };
    return ctx;
}

void TestArctis7P() {
    reportId = 0x00;
    auto reading = [](BYTE level, BYTE power = 3, BYTE link = 3, USHORT pid = 0x2212) {
        auto ctx = Context(pid);
        ctx.colls[0].iface = 3;
        reply.assign(64, 0);
        reply[0] = 0xB0;
        reply[1] = link;
        reply[2] = level;
        reply[3] = power;
        PollSteelSeries(ctx);
        assert(ctx.out.size() == 1 && ctx.IsClaimed(0x1038, pid));
        return ctx.out.front();
    };
    const auto active = reading(3);  // 1038:2212 receiver, B0 03 03 03
    const auto charging = reading(3, 1), plugged = reading(3, 2), offline = reading(3, 3, 1);
    assert(active.connected && active.chargeKnown && !active.charging && active.percent == 75);
    assert(charging.charging && !charging.chargeKnown && !plugged.chargeKnown);
    const auto paired = reading(3, 3, 2);
    assert(!offline.connected && !paired.connected && paired.percent == -1);
    assert(!reading(3, 0xFF).chargeKnown && reading(5).percent == -1);
    auto event = Context(0x2212);
    event.colls[0].iface = 3;
    reply[0] = 0xB7;  // unsolicited notification, not the requested status
    PollSteelSeries(event);
    assert(event.out.empty());

    arctis_7p::DischargeEstimate estimate;
    int64_t now = 1000;
    auto expect = [&](const DeviceStatus& raw, int polls, const wchar_t* text) {
        for (int i = 0; i < polls; ++i) {
            std::vector<DeviceStatus> devices{raw};
            now += 60;
            estimate.Apply(devices, now, 60);
            assert(devices[0].percent == raw.percent);  // history and alerts use hardware levels
            if (i == polls - 1) assert(devices[0].levelText == text);
        }
    };
    auto other = reading(3, 3, 3, 0x220E);
    other.chargeKnown = true;
    expect(other, 1, L"");  // other Arctis 7+ models
    expect(reading(0), 1, L"");
    expect(active, 1, L"~75%");
    expect(active, 17, L"~75%");
    expect(active, 1, L"~74%");
    for (const auto& paused : {charging, plugged, offline}) {
        expect(paused, 1, L"");
        expect(active, 18, L"~75%");  // only 17 minutes since reconnect
    }
    std::vector<DeviceStatus> missing;
    now += 60;
    estimate.Apply(missing, now, 60);
    expect(active, 18, L"~75%");
    now += 61;  // next poll is 121 seconds after the last one
    expect(active, 1, L"~75%");
    expect(active, 450, L"~51%");  // stay within the reported 25-point band

    // A rise reanchors. Two adjacent drops five hours apart teach a 12-minute point.
    const auto half = reading(2), low = reading(1);
    expect(reading(4), 1, L"~100%");
    expect(active, 300, L"~59%");
    expect(half, 1, L"~50%");
    expect(half, 11, L"~50%");
    expect(half, 1, L"~49%");
    expect(half, 137, L"~38%");
    expect(low, 1, L"~25%");  // latest full step took 150 minutes
    expect(low, 6, L"~24%");
    expect(low, 144, L"~1%");
    expect(charging, 1, L"");
    expect(reading(4), 300, L"~84%");  // prior rate forgotten
    expect(active, 60, L"~72%");  // first, potentially partial interval cannot teach
    expect(half, 13, L"~50%");  // one-hour step also rejected
}
}  // namespace

bool HidDev::Open(const HidColl& c) {
    c_ = c;
    ++opens;
    return openOk;
}
void HidDev::Close() {}
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& request, int timeoutMs) {
    assert((request == std::vector<BYTE>{ reportId, 0xB0 }));
    assert(timeoutMs > 0 && timeoutMs <= 500);
    ++writes;
    // The 225D base station rejects this report ID on its FF00 collection.
    return writeOk && c_.page() == 0xFFC0;
}
int HidDev::Read(std::vector<BYTE>& out, int timeoutMs) {
    assert(timeoutMs > 0 && timeoutMs <= 1000);
    ++reads;
    out = reply;
    return out.empty() ? -1 : (int)out.size();
}
std::wstring Hex4(USHORT v) {
    wchar_t text[8];
    swprintf(text, 8, L"%04X", v);
    return text;
}
int Clamp100(int v) { return v < 0 ? 0 : (v > 100 ? 100 : v); }
int MapTo100(int v, int lo, int hi) { return Clamp100((v - lo) * 100 / (hi - lo)); }

int main() {
    auto ctx = Context();
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 1 && ctx.IsClaimed(0x1038, 0x225D));
    const auto& s = ctx.out[0];
    assert(s.name == L"SteelSeries Arctis Nova Pro Wireless" && s.key == L"steelseries:225D");
    assert(s.kind == DeviceKind::Headset && s.via == L"2.4 GHz receiver");
    assert(s.percent == 50 && s.connected && !s.charging);
    assert(opens == 1 && writes == 1 && reads == 1);
    ctx = Context(0x12E0);
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 1 && ctx.out[0].key == L"steelseries:12E0" && ctx.out[0].percent == 50);

    ctx = Context();
    ctx.colls.push_back(ctx.colls[0]);
    ctx.colls[1].caps.UsagePage = 0xFF00;
    ctx.colls[1].caps.FeatureReportByteLength = 64;
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 1 && opens == 1 && writes == 1 && reads == 1);
    PollSteelSeries(ctx);
    assert(opens == 1 && writes == 1);  // already claimed

    ctx = Context();
    auto other = ctx.colls[0];
    other.caps.UsagePage = 0xFF00;
    other.caps.FeatureReportByteLength = 64;
    ctx.colls.insert(ctx.colls.begin(), other);
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 1 && ctx.out[0].percent == 50);
    assert(opens == 2 && writes == 2 && reads == 1);  // skip FF00 when it is enumerated first

    for (BYTE level : { BYTE(0), BYTE(8) }) {
        ctx = Context();
        reply[6] = level;
        reply[15] = 0x02;
        PollSteelSeries(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == (level == 0 ? 0 : 100));
        assert(ctx.out[0].connected && ctx.out[0].charging);
    }

    ctx = Context();
    reply[15] = 0x01;
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 1 && !ctx.out[0].connected && !ctx.out[0].charging && ctx.out[0].percent == -1);

    for (size_t length : { size_t(0), size_t(15) }) {
        ctx = Context();
        reply.resize(length);
        PollSteelSeries(ctx);
        assert(ctx.out.empty() && ctx.claimed.empty() && reads == 1);
    }

    ctx = Context();
    writeOk = false;
    PollSteelSeries(ctx);
    assert(ctx.out.empty() && ctx.claimed.empty() && writes == 1 && reads == 0);
    ctx = Context();
    openOk = false;
    PollSteelSeries(ctx);
    assert(ctx.out.empty() && ctx.claimed.empty() && opens == 1 && writes == 0);

    for (int invalid = 0; invalid < 4; ++invalid) {
        ctx = Context();
        if (invalid == 0) ctx.colls[0].vid = 0x1039;
        if (invalid == 1) ctx.colls[0].pid = 0x225E;
        if (invalid == 2) ctx.colls[0].iface = 3;
        if (invalid == 3) ctx.colls[0].caps.OutputReportByteLength = 0;
        PollSteelSeries(ctx);
        assert(ctx.out.empty() && ctx.claimed.empty() && opens == 0 && writes == 0);
    }
    // Nova 5 / 5X on interface 3: [1] == 02 offline, [3] percent, [4] == 01 charging.
    reportId = 0x00;
    auto nova5 = [](USHORT pid, BYTE link, BYTE level, BYTE charge) {
        auto c = Context(pid);
        c.colls[0].iface = 3;
        // The layout users reported for 2264: FF00:0001 and FFC0:0001, only the latter takes the request.
        c.colls.insert(c.colls.begin(), c.colls[0]);
        c.colls[0].iface = 5;
        c.colls[0].caps.UsagePage = 0xFF00;
        reply.assign(64, 0);
        reply[0] = 0xB0;
        reply[1] = link;
        reply[3] = level;
        reply[4] = charge;
        PollSteelSeries(c);
        assert(opens == 1 && writes == 1 && c.out.size() == 1 && c.IsClaimed(0x1038, pid));
        return c.out[0];
    };
    for (USHORT pid : { 0x2232, 0x2253, 0x2255, 0x2264 }) {
        auto on = nova5(pid, 0x03, 73, 0);
        assert(on.name == (pid == 0x2232 ? L"SteelSeries Arctis Nova 5" : L"SteelSeries Arctis Nova 5X"));
        assert(on.kind == DeviceKind::Headset && on.connected && on.percent == 73 && !on.charging);
        assert(nova5(pid, 0x03, 40, 1).charging);
        auto off = nova5(pid, 0x02, 73, 0);
        assert(!off.connected && off.percent == -1);
    }
    assert(nova5(0x2269, 0x03, 50, 0).name == L"SteelSeries Arctis Nova 3P Wireless");
    TestArctis7P();
    puts("SteelSeries driver tests passed (Arctis 7P+ estimates, Nova 5 / 5X, Nova Pro PIDs, collections, "
         "battery, charging, offline, failures, filtering)");
}

// Exercise the real driver with a simulated transport; no hardware commands are sent.
#include "../src/drivers/drivers.h"

#include <cassert>
#include <cstdio>
#include <map>

namespace {
std::vector<BYTE> reply;
int opens = 0, writes = 0, reads = 0;
bool openOk = true, writeOk = true;
BYTE reportId = 0x06;
// GameBuds: replies by (product, command); a missing entry stays silent.
bool gameBuds = false;
BYTE lastCommand = 0;
std::map<std::pair<USHORT, BYTE>, std::vector<BYTE>> gameBudsReplies;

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
}  // namespace

bool HidDev::Open(const HidColl& c) {
    c_ = c;
    ++opens;
    return openOk;
}
void HidDev::Close() {}
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& request, int timeoutMs) {
    if (gameBuds) {
        assert(request.size() == 2 && request[0] == 0x00);
        assert(request[1] == 0xB0 || request[1] == 0xB7 || request[1] == 0xB8);  // read-only queries
        lastCommand = request[1];
        return true;
    }
    assert((request == std::vector<BYTE>{ reportId, 0xB0 }));
    assert(timeoutMs > 0 && timeoutMs <= 500);
    ++writes;
    // The 225D base station rejects this report ID on its FF00 collection.
    return writeOk && c_.page() == 0xFFC0;
}
int HidDev::Read(std::vector<BYTE>& out, int timeoutMs) {
    if (gameBuds) {
        const auto it = gameBudsReplies.find({ c_.pid, lastCommand });
        if (it == gameBudsReplies.end()) return -1;
        out = it->second;
        return (int)out.size();
    }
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

// GameBuds X: dongle 2317 and charging case 231A are read into one entry.
void TestGameBuds() {
    gameBuds = true;
    auto poll = [](bool dongle, bool chargingCase) {
        PollContext ctx;
        for (USHORT pid : { USHORT(0x2317), USHORT(0x231A) }) {
            if (pid == 0x2317 ? !dongle : !chargingCase) continue;
            HidColl c = Context(pid).colls[0];
            c.iface = pid == 0x2317 ? 3 : 0;
            ctx.colls.push_back(c);
        }
        PollSteelSeries(ctx);
        return ctx;
    };
    auto level = [](const DeviceStatus& s, const wchar_t* name) {
        for (const auto& b : s.batteries)
            if (b.name == name) return b.percent;
        return -1;
    };

    // Left docked and charging, right in the ear (the dongle reports 0 for a docked bud).
    gameBudsReplies = {
        { { 0x2317, 0xB0 }, { 0xB0, 1, 1, 0x02, 0x03, 0, 33 } },
        { { 0x231A, 0xB7 }, { 0xB7, 46, 0, 100, 1, 0, 1 } },
        { { 0x231A, 0xB8 }, { 0xB8, 1, 0 } },
    };
    auto ctx = poll(true, true);
    assert(ctx.out.size() == 1 && ctx.IsClaimed(0x1038, 0x2317) && ctx.IsClaimed(0x1038, 0x231A));
    auto s = ctx.out[0];
    assert(s.key == L"steelseries:2317" && s.name == L"SteelSeries Arctis GameBuds X");
    assert(s.connected && s.percent == 33 && !s.charging && s.batteries.size() == 3);
    assert(level(s, L"Left") == 46 && level(s, L"Right") == 33 && level(s, L"Case") == 100);
    assert(s.batteries[0].charging && !s.batteries[1].charging && s.batteries[2].full);
    assert(s.detail == L"L 46% \x26A1, R 33%, case 100% \x26A1");

    // Both docked: the lower docked bud is the headline.
    gameBudsReplies[{ 0x2317, 0xB0 }] = { 0xB0, 1, 1, 0x02, 0x02, 0, 0 };
    gameBudsReplies[{ 0x231A, 0xB7 }] = { 0xB7, 80, 60, 90, 1, 1, 0 };
    gameBudsReplies[{ 0x231A, 0xB8 }] = { 0xB8, 1, 1 };
    s = poll(true, true).out.at(0);
    assert(s.connected && s.percent == 60 && s.charging && s.via == L"2.4 GHz receiver");

    // Case only (no dongle).
    s = poll(false, true).out.at(0);
    assert(s.key == L"steelseries:2317" && s.percent == 60 && s.via == L"USB cable");

    // Dongle only: the previous behaviour.
    gameBudsReplies = { { { 0x2317, 0xB0 }, { 0xB0, 1, 1, 0x03, 0x03, 70, 55 } } };
    s = poll(true, false).out.at(0);
    assert(s.percent == 55 && s.batteries.size() == 2);
    // One bud unreachable: it stays listed as unknown, so the taskbar can still split the pair.
    gameBudsReplies = { { { 0x2317, 0xB0 }, { 0xB0, 1, 1, 0x02, 0x03, 0, 55 } } };
    s = poll(true, false).out.at(0);
    assert(s.percent == 55 && s.batteries.size() == 2 && level(s, L"Left") == -1 && s.detail == L"L ?, R 55%");
    gameBudsReplies = { { { 0x2317, 0xB0 }, { 0xB0, 1, 1, 0x02, 0x02, 0, 0 } } };
    s = poll(true, false).out.at(0);
    assert(!s.connected && s.percent == -1 && s.batteries.empty());

    // A case that does not say which buds are seated contributes only its own level.
    gameBudsReplies[{ 0x231A, 0xB7 }] = { 0xB7, 46, 47, 90, 1, 1, 0 };
    s = poll(true, true).out.at(0);
    assert(s.connected && s.percent == -1 && s.batteries.size() == 3 && level(s, L"Case") == 90);
    assert(level(s, L"Left") == -1 && level(s, L"Right") == -1);

    // Case plugged in, both buds away from it and from the dongle.
    gameBudsReplies[{ 0x2317, 0xB0 }] = { 0xB0, 1, 1, 0x02, 0x02, 0, 0 };
    gameBudsReplies[{ 0x231A, 0xB8 }] = { 0xB8, 0, 0 };
    s = poll(true, true).out.at(0);
    assert(s.connected && s.percent == -1 && !s.charging && s.detail == L"L ?, R ?, case 90%");

    // Nothing answers: no entry, nothing claimed.
    gameBudsReplies.clear();
    ctx = poll(true, true);
    assert(ctx.out.empty() && ctx.claimed.empty());
    gameBuds = false;
}

int main() {
    TestGameBuds();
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
    puts("SteelSeries driver tests passed (Nova 5 / 5X, Nova Pro PIDs, collections, battery, charging, offline, failures, filtering)");
}

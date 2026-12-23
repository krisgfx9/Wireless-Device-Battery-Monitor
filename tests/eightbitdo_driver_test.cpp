// Exercise the 8BitDo driver's D-input path for 2DC8:3106 and the Ultimate 2C's patched 2.4 GHz dongle
// (2DC8:310A) with a simulated HID transport.
#include "../src/drivers/drivers.h"

#include <algorithm>
#include <cassert>
#include <cstdio>

namespace {
std::vector<std::vector<BYTE>> pending;
int writes = 0;
std::vector<std::vector<BYTE>> sent;

HidColl Gamepad(USHORT pid) {
    HidColl c;
    c.path = L"8bitdo";
    c.vid = 0x2DC8;
    c.pid = pid;
    c.caps.UsagePage = 0x01;
    c.caps.Usage = 0x05;
    c.caps.InputReportByteLength = 34;
    return c;
}
std::vector<BYTE> State(BYTE battery) {
    std::vector<BYTE> r(34, 0);
    r[0] = 0x01;
    r[14] = battery;
    return r;
}
PollContext Poll(const HidColl& c, std::vector<std::vector<BYTE>> reports) {
    pending = std::move(reports);
    writes = 0;
    sent.clear();
    PollContext ctx;
    ctx.colls = { c };
    Poll8BitDo(ctx);
    return ctx;
}
HidColl Vendor(USHORT pid) {
    HidColl c = Gamepad(pid);
    c.caps.UsagePage = 0xFF7A;
    c.caps.Usage = 0x01;
    c.caps.InputReportByteLength = 64;
    c.caps.OutputReportByteLength = 64;
    return c;
}
// The dongle's answer to the flash read: 8 bytes at 0x8368.
std::vector<BYTE> Flash(std::vector<BYTE> data) {
    std::vector<BYTE> r(64, 0);
    r[0] = 0x02; r[1] = 0x05; r[4] = 0x05; r[6] = 0x08; r[14] = 0x68; r[15] = 0x83;
    std::copy(data.begin(), data.end(), r.begin() + 18);
    return r;
}
std::vector<BYTE> Level(BYTE pct) {
    std::vector<BYTE> r(64, 0);
    r[0] = 0x02; r[1] = 0x05; r[4] = 0xB0; r[18] = pct;
    return r;
}
bool SentLevelQuery() {
    for (const auto& w : sent)
        if (w.size() > 2 && w[1] == 0x05 && w[2] == 0xB0) return true;
    return false;
}
}  // namespace

bool HidDev::Open(const HidColl& c) { c_ = c; h_ = reinterpret_cast<HANDLE>(1); overlapped_ = true; return true; }
bool HidDev::OpenReadOnly(const HidColl& c) { return Open(c); }
void HidDev::Close() { h_ = INVALID_HANDLE_VALUE; }
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& data, int) { ++writes; sent.push_back(data); return true; }
bool HidDev::GetFeature(BYTE, std::vector<BYTE>&) { return false; }
int HidDev::Read(std::vector<BYTE>& out, int) {
    if (pending.empty()) return -1;
    out = pending.front();
    pending.erase(pending.begin());
    return (int)out.size();
}
std::wstring HidProduct(const HidColl&) { return L"8BitDo Ultimate Wireless"; }
std::wstring Hex4(USHORT v) { wchar_t t[8]; swprintf(t, 8, L"%04X", v); return t; }

int main() {
    // 3106 is read from its gamepad report (byte 14: level, bit 7 charging), named by its USB product name.
    auto ctx = Poll(Gamepad(0x3106), { State(0x80 | 60) });
    assert(ctx.out.size() == 1 && ctx.out[0].key == L"8bitdo:3106");
    assert(ctx.out[0].name == L"8BitDo Ultimate Wireless" && ctx.out[0].kind == DeviceKind::Gamepad);
    assert(ctx.out[0].percent == 60 && ctx.out[0].charging && writes == 0);  // read only

    // Known models keep their table name; unknown ids are not read through the gamepad report.
    ctx = Poll(Gamepad(0x6009), { State(40) });
    assert(ctx.out.size() == 1 && ctx.out[0].name == L"8BitDo Pro 3" && ctx.out[0].percent == 40);
    ctx = Poll(Gamepad(0x3199), { State(40) });
    assert(ctx.out.empty());

    // Ultimate 2C dongle with the battery patch: the flash read finds it, then the level is asked for.
    const std::vector<BYTE> patch = { 0x30, 0x65, 0x04, 0xEC, 0x23, 0x48, 0x81, 0xAB };
    ctx = Poll(Vendor(0x310A), { Flash(patch), Level(72) });
    assert(ctx.out.size() == 1 && ctx.out[0].key == L"8bitdo:310A" && ctx.out[0].percent == 72);
    assert(ctx.out[0].name == L"8BitDo Ultimate 2C Wireless" && ctx.out[0].via == L"2.4 GHz dongle");
    assert(!ctx.out[0].charging && ctx.IsClaimed(0x2DC8, 0x310A));
    assert(sent.size() == 2);
    assert((sent[0] == std::vector<BYTE>{ 0x81, 0x05, 0x05, 0, 0, 0, 0x08, 0, 0, 0, 0, 0, 0, 0, 0x68, 0x83, 0, 0 }));
    assert((sent[1] == std::vector<BYTE>{ 0x81, 0x05, 0xB0, 0x00 }));

    // 0 = the controller has not reported yet; anything above 100 is not a level.
    for (BYTE pct : { (BYTE)0, (BYTE)101 }) {
        ctx = Poll(Vendor(0x310A), { Flash(patch), Level(pct) });
        assert(ctx.out.empty() && !ctx.IsClaimed(0x2DC8, 0x310A) && sent.size() == 2);
    }

    // Stock firmware (zeros), another address or no answer: the level query is never sent.
    ctx = Poll(Vendor(0x310A), { Flash(std::vector<BYTE>(8, 0)) });
    assert(ctx.out.empty() && !SentLevelQuery());
    auto elsewhere = Flash(patch);
    elsewhere[15] = 0x84;
    ctx = Poll(Vendor(0x310A), { elsewhere });
    assert(ctx.out.empty() && !SentLevelQuery());
    ctx = Poll(Vendor(0x310A), {});
    assert(ctx.out.empty() && !SentLevelQuery());

    // Other 8BitDo pads with the same collection get neither request.
    ctx = Poll(Vendor(0x310B), {});
    for (const auto& w : sent) assert(w[1] != 0x05);
    std::puts("8BitDo driver tests passed (3106 detection, model names, unknown ids, patched 2C dongle).");
}

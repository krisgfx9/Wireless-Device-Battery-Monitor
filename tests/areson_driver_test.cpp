// Exercise the real Areson driver with a simulated transport; no hardware commands are sent.
#include "../src/drivers/drivers.h"

#include <cassert>
#include <cstdio>
#include <deque>

namespace {
std::deque<std::vector<BYTE>> replies;
int opens = 0, sends = 0, reads = 0, flushes = 0;
bool sendOk = true;

HidColl Collection(bool input, USHORT pid = 0xFA48) {
    HidColl c;
    c.vid = 0x25A7;
    c.pid = pid;
    c.iface = 1;
    c.path = input ? L"input" : L"feature";
    c.caps.UsagePage = input ? 0xFF01 : 0xFF02;
    c.caps.Usage = input ? 0 : 2;
    c.caps.InputReportByteLength = input ? 17 : 0;
    c.caps.FeatureReportByteLength = input ? 0 : 17;
    return c;
}

// The header/checksum layout of the captured 25A7:FA48 reply from an Xtrfy M8W receiver.
std::vector<BYTE> Reply(BYTE level, BYTE charging = 0) {
    std::vector<BYTE> r(17, 0);
    r[0] = 0x09;
    r[1] = 0x04;
    r[5] = 0x02;
    r[6] = level;
    r[7] = charging;
    unsigned sum = 0;
    for (int i = 0; i < 16; ++i) sum += r[i];
    r[16] = (BYTE)(0x55 - sum);
    return r;
}

PollContext Context(USHORT pid = 0xFA48) {
    opens = sends = reads = flushes = 0;
    sendOk = true;
    replies.clear();
    PollContext ctx;
    ctx.colls = { Collection(true, pid), Collection(false, pid) };
    return ctx;
}
}  // namespace

bool HidDev::Open(const HidColl& c) {
    assert(c.path == L"input");
    c_ = c;
    ++opens;
    return true;
}
bool HidDev::OpenFeatureOnly(const HidColl& c) {
    assert(c.path == L"feature");
    c_ = c;
    ++opens;
    return true;
}
void HidDev::Close() {}
void HidDev::Flush() {
    assert(c_.path == L"input");
    ++flushes;
}
bool HidDev::SetFeature(const std::vector<BYTE>& request) {
    assert(c_.path == L"feature");
    std::vector<BYTE> expected(17, 0);
    expected[0] = 0x08;
    expected[1] = 0x04;
    expected[16] = 0x49;
    assert(request == expected);
    ++sends;
    return sendOk;
}
int HidDev::Read(std::vector<BYTE>& out, int timeoutMs) {
    assert(c_.path == L"input");
    assert(timeoutMs == 1800);
    ++reads;
    if (replies.empty()) return -1;
    out = replies.front();
    replies.pop_front();
    return (int)out.size();
}
std::wstring Hex4(USHORT v) {
    wchar_t text[8];
    swprintf(text, 8, L"%04X", v);
    return text;
}
int Clamp100(int v) { return v < 0 ? 0 : v > 100 ? 100 : v; }

int main() {
    // The live capture 09 04 00 00 00 02 37 ... 0F is a whole percentage (55), not tens.
    {
        auto ctx = Context();
        replies = { Reply(0x37) };
        assert(replies.front() == std::vector<BYTE>({ 0x09, 0x04, 0x00, 0x00, 0x00, 0x02, 0x37, 0x00,
                                                       0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x0F }));
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.IsClaimed(0x25A7, 0xFA48));
        const auto& s = ctx.out[0];
        assert(s.key == L"areson:25A7:FA48" && s.name == L"Xtrfy M8W Wireless");
        assert(s.kind == DeviceKind::Mouse && s.via == L"2.4 GHz receiver");
        assert(s.percent == 55 && !s.charging && s.connected && !s.asleep && s.graceSec == 1800);
        assert(opens == 2 && sends == 1 && reads == 1 && flushes == 1);
    }

    // Values at or below the old 0..10 tens range must not be multiplied by ten.
    for (BYTE level : { BYTE(0), BYTE(1), BYTE(8), BYTE(10), BYTE(37), BYTE(99), BYTE(100) }) {
        auto ctx = Context();
        replies = { Reply(level) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == level && !ctx.out[0].charging);
    }
    {
        auto ctx = Context();
        replies = { Reply(8, 1) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == 8 && ctx.out[0].charging);
    }

    // Out-of-range levels are rejected after both attempts, so no stale percentage is overwritten.
    for (BYTE level : { BYTE(101), BYTE(255) }) {
        auto ctx = Context();
        replies = { Reply(level) };
        PollAreson(ctx);
        assert(ctx.out.empty() && !ctx.IsClaimed(0x25A7, 0xFA48));
        assert(opens == 2 && sends == 2 && reads == 2 && flushes == 2);
    }

    // Bad checksum: retry, then accept a valid reply on the second attempt.
    {
        auto ctx = Context();
        auto bad = Reply(55);
        bad[16] ^= 0x01;
        replies = { bad, Reply(42) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == 42 && sends == 2 && reads == 2);
    }

    // Wrong report header, even with a valid checksum.
    for (int byte : { 0, 1, 2 }) {
        auto ctx = Context();
        auto bad = Reply(55);
        bad[byte] = 0x05;
        unsigned sum = 0;
        for (int i = 0; i < 16; ++i) sum += bad[i];
        bad[16] = (BYTE)(0x55 - sum);
        replies = { bad };
        PollAreson(ctx);
        assert(ctx.out.empty() && sends == 2 && reads == 2);
    }

    // Short input reports are ignored and retried.
    {
        auto ctx = Context();
        auto shortReply = Reply(55);
        shortReply.resize(16);
        replies = { shortReply, Reply(67) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == 67 && sends == 2 && reads == 2);
    }

    // Silence: two requests, no claimed device.
    {
        auto ctx = Context();
        PollAreson(ctx);
        assert(ctx.out.empty() && !ctx.IsClaimed(0x25A7, 0xFA48));
        assert(opens == 2 && sends == 2 && reads == 2 && flushes == 2);
    }

    // A failed feature write is not retried.
    {
        auto ctx = Context();
        sendOk = false;
        replies = { Reply(55) };
        PollAreson(ctx);
        assert(ctx.out.empty() && sends == 1 && reads == 0 && flushes == 1);
    }

    // Other Areson product ids keep their original tens decoding and generic name.
    {
        auto ctx = Context(0xFA07);
        replies = { Reply(8) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].key == L"areson:25A7:FA07");
        assert(ctx.out[0].name == L"Redragon wireless mouse");
        assert(ctx.out[0].percent == 80 && !ctx.out[0].charging);
    }

    // FA99 still accepts both the older tens reply and the sibling percentage layouts.
    {
        auto ctx = Context(0xFA99);
        replies = { Reply(8, 1) };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].name == L"Xtrfy M4 RGB Wireless");
        assert(ctx.out[0].percent == 80 && ctx.out[0].charging);
    }
    {
        auto ctx = Context(0xFA99);
        std::vector<BYTE> fantech(17, 0);
        fantech[0] = 0x04;
        fantech[5] = 64;
        fantech[6] = 1;
        replies = { fantech };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == 64 && ctx.out[0].charging);
    }
    {
        auto ctx = Context(0xFA99);
        std::vector<BYTE> fantech(17, 0);
        fantech[1] = 0x04;
        fantech[6] = 37;
        fantech[7] = 0;
        replies = { fantech };
        PollAreson(ctx);
        assert(ctx.out.size() == 1 && ctx.out[0].percent == 37 && !ctx.out[0].charging);
    }

    // A mis-typed collection must not be opened or written to.
    {
        auto ctx = Context();
        ctx.colls[1].iface = 0;
        replies = { Reply(55) };
        PollAreson(ctx);
        assert(ctx.out.empty() && opens == 0 && sends == 0 && reads == 0);
    }

    std::puts("areson_driver_test: all assertions passed");
    return 0;
}

// AULA SC580 part of the production AULA poller with a simulated HID transport. Replies captured from an
// SC580 (firmware 1.6.01) on its 089D:062F receiver and 088D:062E cable.
#include "../src/drivers/drivers.h"

#include <cstdio>

void PollAula(PollContext& ctx);

namespace {
// First bytes of a 32-byte payload (zero padded) and its last byte, the checksum.
std::vector<BYTE> Reply(std::initializer_list<BYTE> head, BYTE checksum = 0) {
    std::vector<BYTE> r(head);
    r.resize(32, 0);
    r[31] = checksum;
    return r;
}
// Receiver, mouse awake on battery: 90%.
const std::vector<BYTE> kAwake = Reply({ 0x30, 0x00, 0x01, 0x0B, 0x4D, 0x31, 0x33, 0x37, 0x01, 0x16, 0x11, 0xAA,
                                         0x00, 0x5A, 0x01 }, 0x15);
// Receiver, mouse dozing or switched off.
const std::vector<BYTE> kAsleep = Reply({ 0x30, 0x02, 0x01 });
// Cable while charging: always level 100, whatever the real charge.
const std::vector<BYTE> kCharging = Reply({ 0x30, 0x00, 0x01, 0x0B, 0x4D, 0x31, 0x33, 0x37, 0x01, 0x16, 0x11, 0xAA,
                                            0x01, 0x64, 0x01 }, 0x20);
// Pushed by the receiver when the link comes back.
const std::vector<BYTE> kPush = Reply({ 0xD1, 0x01, 0x5A, 0x00, 0x01, 0x11, 0x01 });

std::vector<BYTE> WithChecksum(std::vector<BYTE> r) {
    unsigned s = 0;
    for (int i = 4; i < 31; i++) s += r[i];
    r[31] = (BYTE)s;
    return r;
}

int failures = 0, opens = 0, writes = 0;
bool openOk = true, writeOk = true, ioError = false;
std::vector<std::vector<BYTE>> replies;
std::vector<std::vector<BYTE>> writtenFrames;
std::vector<std::wstring> opened;
std::wstring productName = L"Wireless-Receiver";
const char* current = "";

void Check(bool result, const char* expression, int line) {
    if (!result) {
        std::printf("FAIL %s:%d %s\n", current, line, expression);
        ++failures;
    }
}
#define CHECK(x) Check((x), #x, __LINE__)

HidColl Collection(bool cable) {
    HidColl c;
    c.vid = cable ? 0x088D : 0x089D;
    c.pid = cable ? 0x062E : 0x062F;
    c.iface = 2;
    c.path = cable ? L"cable" : L"receiver";
    c.caps.UsagePage = 0xFF02;
    c.caps.Usage = 0x0000;
    c.caps.InputReportByteLength = c.caps.OutputReportByteLength = 33;
    return c;
}

PollContext Context(std::initializer_list<bool> cables) {
    opens = writes = 0;
    openOk = writeOk = true;
    ioError = false;
    replies.clear();
    writtenFrames.clear();
    opened.clear();
    PollContext ctx;
    for (bool cable : cables) ctx.colls.push_back(Collection(cable));
    return ctx;
}

const DeviceStatus* Only(const PollContext& ctx) { return ctx.out.size() == 1 ? &ctx.out[0] : nullptr; }
}  // namespace

bool HidDev::Open(const HidColl& c) {
    c_ = c;
    ++opens;
    opened.push_back(c.path);
    return openOk;
}
void HidDev::Close() {}
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& data, int) {
    if (data.size() == 20 && data[0] == 0x13 && (data[1] == 0x05 || data[1] == 0x4A)) {  // BY receiver read-only requests
        ++writes;
        writtenFrames.push_back(data);
        return writeOk;
    }
    // 30 00 01 00 behind report id 0, zero data, zero checksum: the read-only device-info request.
    std::vector<BYTE> expected(33, 0);
    expected[1] = 0x30;
    expected[3] = 0x01;
    CHECK(data == expected);
    ++writes;
    return writeOk;
}
int HidDev::Read(std::vector<BYTE>& buf, int timeoutMs) {
    if (ioError) return -1;  // fails at once, like an unplugged device
    if (replies.empty()) {
        Sleep((DWORD)timeoutMs);  // a real timeout
        return -1;
    }
    buf = replies.front();
    replies.erase(replies.begin());
    return (int)buf.size();
}
std::wstring HidProduct(const HidColl&) { return productName; }
std::wstring Hex4(USHORT v) {
    wchar_t b[8];
    swprintf(b, 8, L"%04X", v);
    return b;
}

int main() {
    current = "captured receiver reply, awake on battery";
    auto ctx = Context({ false });
    replies = { kAwake };
    PollAula(ctx);
    const DeviceStatus* s = Only(ctx);
    CHECK(s != nullptr);
    if (s) {
        CHECK(s->percent == 90 && !s->charging && !s->asleep && s->connected);
        CHECK(s->name == L"AULA SC580" && s->kind == DeviceKind::Mouse && s->via == L"2.4 GHz receiver");
        CHECK(s->key == L"aula:sc580");
    }
    CHECK(ctx.IsClaimed(0x089D, 0x062F) && writes == 1);

    current = "receiver says offline: listed as asleep without a level, so the tray keeps the last one";
    ctx = Context({ false });
    replies = { kAsleep };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s != nullptr);
    if (s) CHECK(s->asleep && s->connected && s->percent == -1 && !s->charging);
    CHECK(ctx.IsClaimed(0x089D, 0x062F));

    current = "charging on the cable: the fixed 100 is not shown";
    ctx = Context({ true });
    replies = { kCharging };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s != nullptr);
    if (s) CHECK(s->charging && s->percent == -1 && !s->asleep && s->via == L"USB cable");

    current = "charge state 2 (full) is a real 100";
    ctx = Context({ true });
    auto full = kCharging;
    full[12] = 0x02;
    replies = { WithChecksum(full) };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s != nullptr);
    if (s) CHECK(s->percent == 100 && !s->charging);

    current = "cable and receiver present: one entry from the cable, receiver claimed and left alone";
    ctx = Context({ false, true });
    replies = { kCharging };
    PollAula(ctx);
    CHECK(ctx.out.size() == 1 && opens == 1 && opened[0] == L"cable");
    CHECK(ctx.IsClaimed(0x088D, 0x062E) && ctx.IsClaimed(0x089D, 0x062F));

    current = "pushed notification skipped, stale reply resent, busy retried";
    ctx = Context({ false });
    replies = { kPush, Reply({ 0x13, 0x00, 0x01 }), kAwake };
    PollAula(ctx);
    CHECK(Only(ctx) && Only(ctx)->percent == 90 && writes == 2);
    ctx = Context({ false });
    replies = { Reply({ 0x30, 0x01, 0x01 }), kAwake };
    PollAula(ctx);
    CHECK(Only(ctx) && Only(ctx)->percent == 90 && writes == 2);

    current = "bad checksum and level above 100 rejected";
    ctx = Context({ false });
    auto damaged = kAwake;
    damaged[31] ^= 0xFF;
    replies = { damaged };
    PollAula(ctx);
    CHECK(ctx.out.empty() && !ctx.IsClaimed(0x089D, 0x062F));
    ctx = Context({ false });
    auto over = kAwake;
    over[13] = 101;
    replies = { WithChecksum(over) };
    PollAula(ctx);
    CHECK(ctx.out.empty());

    current = "strict collection matching, nothing opened otherwise";
    for (int field = 0; field < 5; ++field) {
        ctx = Context({ false });
        auto& c = ctx.colls[0];
        switch (field) {
        case 0: c.vid = 0x088E; break;
        case 1: c.pid = 0x0630; break;
        case 2: c.caps.UsagePage = 0xFF01; break;
        case 3: c.caps.Usage = 0x0002; break;
        case 4: c.caps.InputReportByteLength = 20; break;
        }
        replies = { kAwake };
        PollAula(ctx);
        CHECK(ctx.out.empty() && opens == 0 && writes == 0);
    }

    current = "silent device, I/O error and failed write: bounded, not claimed";
    ctx = Context({ false });
    ULONGLONG start = GetTickCount64();
    PollAula(ctx);
    ULONGLONG took = GetTickCount64() - start;
    CHECK(ctx.out.empty() && !ctx.IsClaimed(0x089D, 0x062F) && took < 1300 && writes >= 2);
    ctx = Context({ false });
    ioError = true;
    start = GetTickCount64();
    PollAula(ctx);
    CHECK(ctx.out.empty() && GetTickCount64() - start < 200 && writes == 1);
    ctx = Context({ false });
    writeOk = false;
    PollAula(ctx);
    CHECK(ctx.out.empty() && writes == 1);

    // BY keyboard receiver (3554:FA09): reply 13 4A, level at byte 5, state at byte 6 (0x10 = cable in).
    auto byReply = [](BYTE level, BYTE state) {
        std::vector<BYTE> r(20, 0);
        r[0] = 0x13;
        r[1] = 0x4A;
        r[5] = level;
        r[6] = state;
        unsigned sum = 0;
        for (int i = 0; i < 19; i++) sum += r[i];
        r[19] = (BYTE)sum;
        return r;
    };
    auto byPoll = [&](std::vector<BYTE> reply) {
        PollContext c = Context({});
        HidColl rx;
        rx.vid = 0x3554;
        rx.pid = 0xFA09;
        rx.iface = 1;
        rx.path = L"by";
        rx.caps.UsagePage = 0xFF02;
        rx.caps.Usage = 0x0002;
        rx.caps.InputReportByteLength = rx.caps.OutputReportByteLength = 20;
        c.colls.push_back(rx);
        replies = { reply };
        PollAula(c);
        return c;
    };
    current = "AULA keyboard on battery: its level";
    ctx = byPoll(byReply(64, 0x01));
    s = Only(ctx);
    CHECK(s && s->percent == 64 && !s->charging && s->kind == DeviceKind::Keyboard);
    current = "AULA keyboard wired and charging: the frozen 17% is not shown";
    ctx = byPoll(byReply(17, 0x10));
    s = Only(ctx);
    CHECK(s && s->charging && s->percent == -1 && s->connected);
    current = "AULA keyboard wired at 100%: fully charged";
    ctx = byPoll(byReply(100, 0x10));
    s = Only(ctx);
    CHECK(s && s->charging && s->full && s->percent == 100);

    // KZZI K98 on the shared 3554:FA09 "2.4G Wireless Receiver": identified via 13 05 01,
    // queried with 13 4A 01, then cached so follow-up polls do not trigger the ~500 ms key pause.
    auto kzziModelReply = [] {
        std::vector<BYTE> r = { 0x13, 0x05, 0x01, 0x00, 0x0A, 0x03, 0x00, 0x00, 0x00, 0x01,
                                0x0A, 0x00, 0x00, 0x20, 0x16, 0x00, 0x00, 0x00, 0x00, 0x67 };
        return r;
    };
    auto kzziPoll = [&](std::vector<std::vector<BYTE>> rxReplies) {
        PollContext c = Context({});
        HidColl rx;
        rx.vid = 0x3554;
        rx.pid = 0xFA09;
        rx.iface = 1;
        rx.path = L"by";
        rx.caps.UsagePage = 0xFF02;
        rx.caps.Usage = 0x0002;
        rx.caps.InputReportByteLength = rx.caps.OutputReportByteLength = 20;
        c.colls.push_back(rx);
        replies = std::move(rxReplies);
        PollAula(c);
        return c;
    };
    auto resetBy = [&] {
        PollContext empty = Context({});
        PollAula(empty);
    };

    productName = L"2.4G Wireless Receiver";
    resetBy();
    current = "KZZI K98 first poll: sends 0x05 (p=1) and 0x4A (p=1), reports KZZI K98 at 68%";
    ctx = kzziPoll({ kzziModelReply(), byReply(68, 0x01) });
    s = Only(ctx);
    CHECK(s && s->name == L"KZZI K98" && s->percent == 68 && !s->charging && s->kind == DeviceKind::Keyboard);
    CHECK(writtenFrames.size() == 2);
    if (writtenFrames.size() == 2) {
        CHECK(writtenFrames[0][1] == 0x05 && writtenFrames[0][2] == 0x01);
        CHECK(writtenFrames[1][1] == 0x4A && writtenFrames[1][2] == 0x01);
    }

    current = "KZZI K98 immediate follow-up poll: cached model and battery, zero HID opens or writes";
    ctx = kzziPoll({});
    s = Only(ctx);
    CHECK(s && s->name == L"KZZI K98" && s->percent == 68 && !s->charging);
    CHECK(opens == 0 && writes == 0 && ctx.IsClaimed(0x3554, 0xFA09));

    current = "KZZI K98 manual refresh bypasses cooldown and idle gate without re-sending 0x05";
    {
        PollContext c = Context({});
        c.manualRefresh = true;
        HidColl rx;
        rx.vid = 0x3554;
        rx.pid = 0xFA09;
        rx.iface = 1;
        rx.path = L"by";
        rx.caps.UsagePage = 0xFF02;
        rx.caps.Usage = 0x0002;
        rx.caps.InputReportByteLength = rx.caps.OutputReportByteLength = 20;
        c.colls.push_back(rx);
        replies = { byReply(100, 0x10) };
        PollAula(c);
        s = Only(c);
        CHECK(s && s->name == L"KZZI K98" && s->charging && s->full && s->percent == 100);
        CHECK(writtenFrames.size() == 1 && writtenFrames[0][1] == 0x4A && writtenFrames[0][2] == 0x01);
    }

    current = "KZZI K98 unplug resets state; charging reply hides voltage-inflated level";
    resetBy();
    ctx = kzziPoll({ kzziModelReply(), byReply(85, 0x10) });
    s = Only(ctx);
    CHECK(s && s->name == L"KZZI K98" && s->charging && s->percent == -1 && s->connected);
    CHECK(writtenFrames.size() == 2);

    current = "KZZI K98 timeout applies cooldown and claims receiver so PollWithRetry does not double-send 0x4A";
    resetBy();
    ctx = kzziPoll({ kzziModelReply() });  // 0x05 succeeds, 0x4A times out (sleeping board)
    CHECK(ctx.out.empty() && ctx.IsClaimed(0x3554, 0xFA09));
    CHECK(writtenFrames.size() == 2 && writtenFrames[1][1] == 0x4A);
    ctx = kzziPoll({});  // immediate retry (e.g. PollWithRetry 250 ms later)
    CHECK(ctx.out.empty() && opens == 0 && writes == 0 && ctx.IsClaimed(0x3554, 0xFA09));
    productName = L"Wireless-Receiver";

    if (failures) {
        std::printf("AULA SC580: %d failed checks\n", failures);
        return 1;
    }
    std::puts("AULA SC580 driver tests passed (captured replies, asleep, charging, full, dedup, retries, matching, deadline).");
}

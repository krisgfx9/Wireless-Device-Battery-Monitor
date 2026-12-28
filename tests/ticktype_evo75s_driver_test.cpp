#include "../src/drivers/drivers.h"
#include <cstdlib>
#include <cstdio>
#include <string>
#include <vector>

namespace {
[[noreturn]] void CheckFailed(const char* expression, int line) {
    std::fprintf(stderr, "ticktype_evo75s_driver_test: check failed at line %d: %s\n", line, expression);
    std::exit(1);
}
#define CHECK(expression) ((expression) ? (void)0 : CheckFailed(#expression, __LINE__))

std::vector<std::vector<BYTE>> replies;
std::vector<std::vector<BYTE>> writes;
int opens = 0, reads = 0;
bool openOk = true, writeOk = true;

HidColl Collection() {
    HidColl c;
    c.vid = 0x19F5;
    c.pid = 0x8F17;
    c.iface = 1;
    c.product = L"EVO75s 2.4G";
    c.caps.UsagePage = 1;
    c.caps.Usage = 0;
    c.caps.InputReportByteLength = c.caps.OutputReportByteLength = 65;
    return c;
}

// One actual 64-byte payload from the connected EVO75s receiver, after HidDev::Read has
// removed the leading zero report ID. The function data starts at index 8, and battery
// is function offset 32, i.e. payload byte 40. At capture time it was 0x39 = 57%.
std::vector<BYTE> Captured() {
    return {
        0xaa, 0x05, 0x00, 0x47, 0x38, 0x00, 0x00, 0x00, 0x50, 0x00, 0xaa, 0xbb, 0x01, 0x01, 0x00, 0x01,
        0x13, 0x64, 0x01, 0x00, 0x00, 0x00, 0x39, 0xc5, 0xbb, 0x00, 0x00, 0xaa, 0xff, 0x01, 0x01, 0x00,
        0x00, 0x64, 0x02, 0x01, 0x01, 0xff, 0x00, 0x00, 0x39, 0x00, 0x02, 0x0a, 0x00, 0x01, 0x01, 0x00,
        0xff, 0xff, 0xff, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x10
    };
}

void Reseal(std::vector<BYTE>& r) {
    unsigned sum = 0;
    for (size_t i = 4; i < r.size(); ++i) sum += r[i];
    r[3] = (BYTE)sum;
}

std::vector<BYTE> Reply(BYTE value) {
    auto r = Captured();
    r[40] = value;
    Reseal(r);
    return r;
}

PollContext Poll(std::vector<std::vector<BYTE>> input, HidColl c = Collection(), bool open = true,
                 bool write = true) {
    replies = std::move(input);
    writes.clear();
    opens = reads = 0;
    openOk = open;
    writeOk = write;
    PollContext ctx;
    ctx.colls = {c};
    PollTicktypeEvo75s(ctx);
    return ctx;
}
}  // namespace

bool HidDev::Open(const HidColl&) {
    ++opens;
    return openOk;
}
void HidDev::Close() {}
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& request, int timeoutMs) {
    CHECK(timeoutMs == 400);
    writes.push_back(request);
    return writeOk;
}
int HidDev::Read(std::vector<BYTE>& reply, int timeoutMs) {
    CHECK(timeoutMs > 0 && timeoutMs <= 500);
    ++reads;
    if (replies.empty()) return -1;
    reply = replies.front();
    replies.erase(replies.begin());
    return (int)reply.size();
}
std::wstring HidProduct(const HidColl& c) { return c.product; }

int main() {
    const auto captured = Captured();
    CHECK(captured.size() == 64 && captured[3] == 0x47 && captured[40] == 0x39);
    std::vector<BYTE> expected(65, 0);
    expected[1] = 0x55;
    expected[2] = 0x05;
    expected[4] = 0x38;
    expected[5] = 0x38;
    // The real reply contains 57%, not charging; only this one GET is sent.
    for (BYTE value : {BYTE(0x00), BYTE(0x01), BYTE(0x39), BYTE(0x64), BYTE(0x80), BYTE(0xe4)}) {
        auto ctx = Poll({Reply(value)});
        CHECK(ctx.out.size() == 1 && opens == 1 && reads == 1);
        const auto& s = ctx.out[0];
        CHECK(s.key == L"ticktype:evo75s:2.4g" && s.name == L"EVO75s 2.4G");
        CHECK(s.kind == DeviceKind::Keyboard && s.via == L"2.4 GHz receiver");
        CHECK(s.percent == (value & 0x7f));
        CHECK(s.charging == ((value & 0x80) != 0));
        CHECK(s.chargeKnown && !s.full && s.outcome == BatteryOutcome::Reported);
        CHECK(s.connected && !s.asleep);
        CHECK(s.FullyCharged() == false);  // 100% while charging is still charging, not explicitly full
        CHECK(s.vid == 0x19F5 && s.pid == 0x8F17);
        CHECK(ctx.IsClaimed(0x19F5, 0x8F17));
        CHECK(writes == std::vector<std::vector<BYTE>>({expected}));
    }

    // Frame fields are checked independently, not only through the checksum.
    for (int index : {0, 1, 2, 4, 5, 6, 7}) {
        auto bad = Captured();
        bad[index] ^= 1;
        Reseal(bad);
        CHECK(Poll({bad}).out.empty() && !Poll({bad}).IsClaimed(0x19F5, 0x8F17));
        CHECK(Poll({bad, Reply(50)}).out.size() == 1 && Poll({bad, Reply(50)}).out[0].percent == 50);
    }
    auto damaged = Captured();
    damaged[3] ^= 1;
    CHECK(Poll({damaged}).out.empty());
    CHECK(Poll({damaged, Captured()}).out.size() == 1);
    // Non-battery function bytes still participate in the checksum but are not fixed values.
    auto otherData = Captured();
    otherData[8] ^= 0x55;
    otherData[63] ^= 0x20;
    Reseal(otherData);
    CHECK(Poll({otherData}).out.size() == 1 && Poll({otherData}).out[0].percent == 57);
    auto truncated = Captured();
    truncated.pop_back();
    CHECK(Poll({truncated}).out.empty());
    auto tooLong = Captured();
    tooLong.push_back(0);
    CHECK(Poll({tooLong}).out.empty());
    auto zeroCheck = Captured();
    zeroCheck[40] = 0;
    CHECK(Poll({zeroCheck}).out.empty());  // response was changed without a matching checksum

    // 7-bit levels above 100 must not wrap or be clamped. Bit 7 is the charging flag.
    for (int value = 0; value <= 0xff; ++value) {
        const int percent = value & 0x7f;
        auto ctx = Poll({Reply(static_cast<BYTE>(value))});
        if (percent > 100) {
            CHECK(ctx.out.empty() && !ctx.IsClaimed(0x19F5, 0x8F17));
            CHECK(writes == std::vector<std::vector<BYTE>>({expected}));
        } else {
            CHECK(ctx.out.size() == 1 && ctx.out[0].percent == percent);
            CHECK(ctx.out[0].charging == ((value & 0x80) != 0));
        }
    }

    // Unrelated/unsolicited traffic and damaged replies do not consume the answer.
    CHECK(Poll({}).out.empty());
    CHECK(Poll({std::vector<BYTE>(64, 0), Reply(101), Reply(80)}).out.size() == 1);
    CHECK(Poll({std::vector<BYTE>(64, 0), Reply(101)}).out.empty());

    // Exact product and transport gate. Do not send this query to another Ticktype model,
    // another transport mode, a Bluetooth instance, or any differently-shaped collection.
    for (const auto& wrong : {L"", L"EVO75s", L"evo75s 2.4G", L" EVO75s 2.4G", L"EVO75s 2.4G ",
                              L"EVO75s 2.4G USB", L"NAJA 68", L"QK 60 HE", L"OW Aira80"}) {
        auto c = Collection();
        c.product = wrong;
        CHECK(Poll({Captured()}, c).out.empty() && opens == 0 && writes.empty());
    }
    for (int field = 0; field < 8; ++field) {
        auto c = Collection();
        if (field == 0) ++c.vid;
        if (field == 1) c.pid = 0xA037;
        if (field == 2) c.iface = 2;
        if (field == 3) c.caps.UsagePage = 0xFF31;
        if (field == 4) c.caps.Usage = 0x0001;
        if (field == 5) --c.caps.InputReportByteLength;
        if (field == 6) --c.caps.OutputReportByteLength;
        if (field == 7) c.caps.FeatureReportByteLength = 1;
        CHECK(Poll({Captured()}, c).out.empty() && opens == 0 && writes.empty());
    }

    // Open/write/read failures yield no confirmation or invented battery value.
    CHECK(Poll({Captured()}, Collection(), false).out.empty() && writes.empty());
    CHECK(Poll({Captured()}, Collection(), true, false).out.empty() && reads == 0);
    {
        PollContext claimed;
        claimed.colls = {Collection()};
        claimed.Claim(0x19F5, 0x8F17);
        opens = reads = 0;
        PollTicktypeEvo75s(claimed);
        CHECK(opens == reads && opens == 0);
        CHECK(claimed.out.empty());
    }
    {
        PollContext ctx;
        auto c = Collection();
        c.product = L"OW Aira80";
        ctx.colls = {c, Collection()};
        replies = {Captured()};
        writes.clear();
        opens = reads = 0;
        openOk = writeOk = true;
        PollTicktypeEvo75s(ctx);
        CHECK(ctx.out.size() == 1 && opens == 1);
        CHECK(writes == std::vector<std::vector<BYTE>>({expected}));
    }
    std::puts("ticktype_evo75s_driver_test: ok");
}

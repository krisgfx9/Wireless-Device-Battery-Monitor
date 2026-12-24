// Redragon K707 part of the production AULA poller with a simulated HID transport. Replies captured from a K707
// on its 3554:FA09 receiver; the charging frames are the captured one with the state byte its firmware writes on
// the cable (0x10 charging, 0x11 charged).
#include "../src/drivers/drivers.h"

#include <cstdio>

void PollAula(PollContext& ctx);

namespace {
std::vector<BYTE> Frame(std::initializer_list<BYTE> head) {
    std::vector<BYTE> r(head);
    r.resize(20, 0);
    unsigned s = 0;
    for (int i = 0; i < 19; i++) s += r[i];
    r[19] = (BYTE)s;
    return r;
}
// 0x05 reply: model code 03 00 00 00 01 62 in bytes 5..10.
const std::vector<BYTE> kModel = Frame({ 0x13, 0x05, 0x01, 0x00, 0x0A, 0x03, 0x00, 0x00, 0x00, 0x01, 0x62, 0x00, 0x00,
                                         0x10 });
// 0x4A reply: level 92, on battery.
const std::vector<BYTE> kBattery = Frame({ 0x13, 0x4A, 0x01, 0x00, 0x02, 0x5C, 0x01 });
const std::vector<BYTE> kCharging = Frame({ 0x13, 0x4A, 0x01, 0x00, 0x02, 0x14, 0x10 });  // 20%
const std::vector<BYTE> kCharged = Frame({ 0x13, 0x4A, 0x01, 0x00, 0x02, 0x64, 0x11 });   // 100%

int failures = 0;
std::vector<std::vector<BYTE>> replies;
std::vector<BYTE> requests;  // the command byte of each request
const char* current = "";

void Check(bool result, const char* expression, int line) {
    if (!result) {
        std::printf("FAIL %s:%d %s\n", current, line, expression);
        ++failures;
    }
}
#define CHECK(x) Check((x), #x, __LINE__)

PollContext Context(bool plugged = true) {
    replies.clear();
    requests.clear();
    PollContext ctx;
    if (plugged) {
        HidColl c;
        c.vid = 0x3554;
        c.pid = 0xFA09;
        c.iface = 1;
        c.path = L"receiver";
        c.caps.UsagePage = 0xFF02;
        c.caps.Usage = 0x0002;
        c.caps.InputReportByteLength = c.caps.OutputReportByteLength = 20;
        ctx.colls.push_back(c);
    }
    return ctx;
}

const DeviceStatus* Only(const PollContext& ctx) { return ctx.out.size() == 1 ? &ctx.out[0] : nullptr; }
}  // namespace

bool HidDev::Open(const HidColl& c) {
    c_ = c;
    return true;
}
void HidDev::Close() {}
void HidDev::Flush() {}
bool HidDev::Write(const std::vector<BYTE>& data, int) {
    CHECK(data.size() == 20 && data[0] == 0x13 && (data[1] == 0x05 || data[1] == 0x4A));  // read-only requests
    requests.push_back(data[1]);
    return true;
}
int HidDev::Read(std::vector<BYTE>& buf, int timeoutMs) {
    if (replies.empty()) {
        Sleep((DWORD)timeoutMs);  // a real timeout
        return -1;
    }
    buf = replies.front();
    replies.erase(replies.begin());
    return (int)buf.size();
}
std::wstring HidProduct(const HidColl&) { return L"2.4G Wireless Receiver"; }
std::wstring Hex4(USHORT v) {
    wchar_t b[8];
    swprintf(b, 8, L"%04X", v);
    return b;
}

int main() {
    current = "captured replies, on battery";
    auto ctx = Context();
    replies = { kModel, kBattery };
    PollAula(ctx);
    const DeviceStatus* s = Only(ctx);
    CHECK(s && s->name == L"Redragon K707" && s->percent == 92 && !s->charging && !s->full);

    current = "charging: the level is shown, the model is not asked again";
    ctx = Context();
    replies = { kCharging };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s && s->name == L"Redragon K707" && s->percent == 20 && s->charging && !s->full);
    CHECK(requests == std::vector<BYTE>{ 0x4A });

    current = "charged on the cable";
    ctx = Context();
    replies = { kCharged };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s && s->percent == 100 && !s->charging && s->full);

    current = "after the receiver is unplugged the model is asked again";
    ctx = Context(false);
    PollAula(ctx);
    ctx = Context();
    replies = { kModel, kBattery };
    PollAula(ctx);
    CHECK((requests == std::vector<BYTE>{ 0x05, 0x4A }));

    current = "another keyboard on the same receiver keeps hiding its level while it charges";
    ctx = Context(false);
    PollAula(ctx);
    ctx = Context();
    replies = { Frame({ 0x13, 0x05, 0x01, 0x00, 0x0A, 0x03, 0x00, 0x00, 0x00, 0x09, 0x99 }), kCharging };
    PollAula(ctx);
    s = Only(ctx);
    CHECK(s && s->name == L"AULA wireless keyboard" && s->percent == -1 && s->charging);

    if (failures) return 1;
    std::printf("aula_k707_test: all passed\n");
    return 0;
}

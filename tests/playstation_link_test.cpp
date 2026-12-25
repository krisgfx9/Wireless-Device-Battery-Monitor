// Production PlayStation Link poller with a simulated adapter (no hardware required). The PULSE Elite status
// reports were captured from one headset; its serial number (bytes 1-16) is zeroed.
#include "../src/drivers/drivers.h"

#include <cstdio>
#include <map>

namespace {
int failures = 0, writes = 0, writableOpens = 0;
std::map<int, std::vector<BYTE>> features;  // a report id that is missing fails, like on the adapter
const char* current = "";

void Check(bool ok, const char* expression, int line) {
    if (!ok) { std::printf("FAIL %s:%d %s\n", current, line, expression); ++failures; }
}
#define CHECK(x) Check((x), #x, __LINE__)

std::vector<BYTE> Sized(std::vector<BYTE> r) { r.resize(64, 0); return r; }
std::vector<BYTE> Link(bool connected) { return Sized({ 0x82, (BYTE)(connected ? 1 : 0), 0x10, 0x07 }); }
std::vector<BYTE> Name(BYTE id, const char* text) {
    std::vector<BYTE> r{ id };
    for (; *text; ++text) r.push_back((BYTE)*text);
    return Sized(r);
}
std::vector<BYTE> EliteStatus(BYTE flags, BYTE level, BYTE volume = 0x0A) {
    std::vector<BYTE> r = Sized({ 0xB0 });
    const BYTE fixed[] = { 0x01, 0x52, 0x05, 0xCE, 0x0E, 0x4C, 0x05, 0x43, 0x01, 0x00, 0x01, 0x10, 0x00, 0xDB, 0x30 };
    for (size_t i = 0; i < sizeof(fixed); i++) r[18 + i] = fixed[i];
    r[39] = flags; r[40] = 0x98; r[41] = 0x3D; r[42] = 0x21; r[43] = level; r[44] = volume;
    r[48] = 0x80; r[49] = 0x8D; r[50] = 0x5B; r[53] = 0x01;
    return r;
}
std::vector<BYTE> ExploreStatus(BYTE levels) {
    std::vector<BYTE> r = Sized({ 0xB0 });
    r[55] = levels;
    return r;
}

PollContext Run(const char* name, std::map<int, std::vector<BYTE>> answers,
                const std::set<std::wstring>* seenBefore = nullptr) {
    current = name;
    features = std::move(answers);
    writes = writableOpens = 0;
    HidColl c;
    c.vid = 0x054C; c.pid = 0x0ECC; c.path = L"pslink";
    c.caps.UsagePage = 0xFF01; c.caps.Usage = 0x0020; c.caps.FeatureReportByteLength = 64;
    PollContext ctx;
    ctx.colls = { c };
    ctx.seenBefore = seenBefore;
    PollPlayStationLink(ctx);
    CHECK(writes == 0 && writableOpens == 0);  // read-only
    return ctx;
}
PollContext Elite(const char* name, BYTE flags, BYTE level, BYTE volume = 0x0A) {
    return Run(name, { { 0x82, Link(true) }, { 0xA0, Name(0xA0, "PULSE Elite") }, { 0xB0, EliteStatus(flags, level, volume) } });
}
}  // namespace

bool HidDev::Open(const HidColl& c) { c_ = c; ++writableOpens; return true; }
bool HidDev::OpenFeatureOnly(const HidColl& c) { c_ = c; return true; }
void HidDev::Close() {}
bool HidDev::SetFeature(const std::vector<BYTE>&) { ++writes; return true; }
bool HidDev::GetFeature(BYTE id, std::vector<BYTE>& out) {
    auto it = features.find(id);
    if (it == features.end()) return false;
    out = it->second;
    return true;
}
std::wstring Hex4(USHORT v) { wchar_t b[8]; std::swprintf(b, 8, L"%04X", v); return b; }

int main() {
    // These two run first: they need the state before any device was seen.
    {
        PollContext ctx = Run("off at start", { { 0x82, Link(false) } });
        CHECK(ctx.out.size() == 1);
        if (!ctx.out.empty()) CHECK(!ctx.out[0].connected && ctx.out[0].key == L"pslink:0ECC");
    }
    {
        std::set<std::wstring> seen{ L"pslink:0ECC:elite" };
        PollContext ctx = Run("elite in history, off at start", { { 0x82, Link(false) } }, &seen);
        CHECK(ctx.out.size() == 1);
        if (!ctx.out.empty()) CHECK(!ctx.out[0].connected && ctx.out[0].key == L"pslink:0ECC:elite" && ctx.out[0].name == L"PULSE Elite");
    }
    {
        PollContext ctx = Elite("elite on battery", 0x01, 0xF7);
        CHECK(ctx.out.size() == 1);
        if (!ctx.out.empty()) {
            const DeviceStatus& s = ctx.out[0];
            CHECK(s.key == L"pslink:0ECC:elite" && s.name == L"PULSE Elite" && s.kind == DeviceKind::Headset);
            CHECK(s.connected && s.percent == 47 && !s.charging);
            CHECK(s.batteries.empty() && s.detail.empty());
        }
        CHECK(ctx.IsClaimed(0x054C, 0x0ECC));
    }
    {
        PollContext ctx = Elite("elite on the cable", 0x07, 0xF7);
        CHECK(ctx.out.size() == 1 && ctx.out[0].percent == 47 && ctx.out[0].charging);
    }
    {
        CHECK(Elite("elite full", 0x01, 0xFF).out.at(0).percent == 100);
        CHECK(Elite("elite empty", 0x01, 0xF0).out.at(0).percent == 0);
    }
    {
        // Mute, the volume keys and the volume must not look like a level or a charger.
        PollContext muted = Elite("elite muted", 0x01, 0x07);
        CHECK(muted.out.size() == 1 && muted.out[0].percent == 47 && !muted.out[0].charging);
        for (BYTE flags : { BYTE(0x09), BYTE(0x11), BYTE(0x21) }) {
            PollContext key = Elite("elite button", flags, 0xF8, 0x05);
            CHECK(key.out.size() == 1 && key.out[0].percent == 53 && !key.out[0].charging);
        }
    }
    {
        PollContext ctx = Run("elite switched off", { { 0x82, Link(false) }, { 0xA0, Name(0xA0, "") } });
        CHECK(ctx.out.size() == 1);
        if (!ctx.out.empty()) CHECK(!ctx.out[0].connected && ctx.out[0].key == L"pslink:0ECC:elite" && ctx.out[0].percent == -1);
    }
    {
        PollContext ctx = Run("explore", { { 0x82, Link(true) }, { 0xA0, Name(0xA0, "PULSE Explore") }, { 0xB0, ExploreStatus(0xAE) } });
        CHECK(ctx.out.size() == 1);
        if (!ctx.out.empty()) {
            const DeviceStatus& s = ctx.out[0];
            CHECK(s.key == L"pslink:0ECC" && s.name == L"PULSE Explore" && s.percent == 67 && !s.charging);
            CHECK(s.detail == L"L 93%, R 67%" && s.batteries.size() == 2);
        }
    }
    {
        PollContext ctx = Run("explore in the case", { { 0x82, Link(true) }, { 0xA0, Name(0xA0, "PULSE Explore") } });
        CHECK(ctx.out.size() == 1 && !ctx.out[0].connected && ctx.out[0].key == L"pslink:0ECC");
    }
    {
        PollContext ctx = Run("another device", { { 0x82, Link(true) }, { 0xA0, Name(0xA0, "PULSE Other") }, { 0xB0, EliteStatus(0x01, 0xF7) } });
        CHECK(ctx.out.empty() && !ctx.IsClaimed(0x054C, 0x0ECC));
    }
    if (failures) return 1;
    std::puts("playstation_link_test: ok");
    return 0;
}

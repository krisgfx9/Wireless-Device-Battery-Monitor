// Mocked integration tests linking directly against all macOS-supported HID drivers listed
// in SPEC.md §6.3, using a simulated HidDev + HidColl transport that verifies Windows/macOS
// HidColl::path token matching, report framing, battery/charging/asleep/disconnected states,
// multi-battery detail formatting, PollContext claiming / StableKey deduplication, and error resilience.
#include "../src/drivers/drivers.h"

#include <algorithm>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <deque>
#include <functional>
#include <map>
#include <string>
#include <vector>

namespace {

struct MockEndpoint {
    bool openOk = true;
    std::deque<std::vector<BYTE>> pendingReads;
    std::vector<std::vector<BYTE>> writes;
    std::vector<std::vector<BYTE>> featureWrites;
    std::function<void(const std::vector<BYTE>&, MockEndpoint&)> onWrite;
    std::function<void(const std::vector<BYTE>&, MockEndpoint&)> onSetFeature;
    std::function<bool(BYTE, std::vector<BYTE>&, MockEndpoint&)> onGetFeature;
    std::function<bool(BYTE, std::vector<BYTE>&, MockEndpoint&)> onGetInputReport;
};

std::map<std::wstring, MockEndpoint> g_endpoints;
std::map<const HidDev*, std::wstring> g_openPaths;
std::map<std::wstring, std::wstring> g_products;
bool g_fastTimeouts = false;

void ResetMocks() {
    g_endpoints.clear();
    g_openPaths.clear();
    g_products.clear();
    g_fastTimeouts = false;
}

std::wstring UsbPath(USHORT vid, USHORT pid, int iface, int colIdx, const wchar_t* loc = L"14200000") {
    wchar_t buf[160];
    if (iface >= 0) {
        std::swprintf(buf, 160,
                      L"\\\\?\\hid#vid_%04x&pid_%04x&mi_%02x&col%02d#%ls&%04x#{4d1e55b2-f16f-11cf-88cb-001111000030}",
                      vid, pid, iface & 0xFF, colIdx, loc, colIdx - 1);
    } else {
        std::swprintf(buf, 160,
                      L"\\\\?\\hid#vid_%04x&pid_%04x&col%02d#%ls&%04x#{4d1e55b2-f16f-11cf-88cb-001111000030}",
                      vid, pid, colIdx, loc, colIdx - 1);
    }
    return buf;
}

std::wstring BtPath(USHORT vid, USHORT pid, int colIdx, const wchar_t* mac12, bool ble = true) {
    wchar_t buf[160];
    const wchar_t* uuid = ble ? L"00001812-0000-1000-8000-00805f9b34fb" : L"00001124-0000-1000-8000-00805f9b34fb";
    std::swprintf(buf, 160, L"\\\\?\\hid#vid_%04x&pid_%04x&col%02d#%ls&%04x#{%ls}",
                  vid, pid, colIdx, mac12, colIdx - 1, uuid);
    return buf;
}

HidColl MakeColl(USHORT vid, USHORT pid, const std::wstring& path, USHORT page, USHORT usage,
                 USHORT inLen, USHORT outLen, USHORT featLen = 0, int iface = -1,
                 const std::wstring& prod = L"", USHORT version = 0) {
    HidColl c;
    c.vid = vid;
    c.pid = pid;
    c.version = version;
    c.iface = iface;
    c.path = path;
    c.product = prod;
    c.caps.UsagePage = page;
    c.caps.Usage = usage;
    c.caps.InputReportByteLength = inLen;
    c.caps.OutputReportByteLength = outLen;
    c.caps.FeatureReportByteLength = featLen;
    if (!prod.empty()) g_products[path] = prod;
    return c;
}

bool OpenMock(HidDev* self, const HidColl& c, HidColl& outColl, int& fd) {
    auto it = g_endpoints.find(c.path);
    if (it != g_endpoints.end() && !it->second.openOk) return false;
    outColl = c;
    fd = 1;
    g_openPaths[self] = c.path;
    return true;
}

BYTE XorRange(const std::vector<BYTE>& v, size_t lo, size_t hi) {
    BYTE x = 0;
    for (size_t i = lo; i <= hi; ++i) x ^= v[i];
    return x;
}

}  // namespace

// ---- Mock HID transport + shared helpers (hid.h contract) -------------------------------------

std::vector<HidColl> EnumHid() { return {}; }

bool HidDev::Open(const HidColl& c) { Close(); return OpenMock(this, c, c_, fd_); }
bool HidDev::OpenReadOnly(const HidColl& c) { Close(); return OpenMock(this, c, c_, fd_); }
bool HidDev::OpenFeatureOnly(const HidColl& c) { Close(); return OpenMock(this, c, c_, fd_); }
void HidDev::Close() {
    fd_ = -1;
    g_openPaths.erase(this);
}

bool HidDev::Write(const std::vector<BYTE>& data, int) {
    if (!ok() || data.empty() || !c_.outLen()) return false;
    auto& ep = g_endpoints[c_.path];
    ep.writes.push_back(data);
    if (ep.onWrite) ep.onWrite(data, ep);
    return true;
}

int HidDev::Read(std::vector<BYTE>& buf, int timeoutMs) {
    if (!ok() || !c_.inLen()) return -1;
    auto& ep = g_endpoints[c_.path];
    if (ep.pendingReads.empty()) {
        if (!g_fastTimeouts && timeoutMs > 0) Sleep((DWORD)std::min(timeoutMs, 5));
        return -1;
    }
    buf = std::move(ep.pendingReads.front());
    ep.pendingReads.pop_front();
    return (int)buf.size();
}

int HidDev::WriteAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs,
                         bool* writeSucceeded) {
    if (writeSucceeded) *writeSucceeded = false;
    if (!Write(data, timeoutMs)) return -1;
    if (writeSucceeded) *writeSucceeded = true;
    return Read(buf, timeoutMs);
}

int HidDev::SetOutputAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs) {
    if (!Write(data, timeoutMs)) return -1;
    return Read(buf, timeoutMs);
}

void HidDev::Flush() {
    if (!ok()) return;
    g_endpoints[c_.path].pendingReads.clear();
}

bool HidDev::SetFeature(const std::vector<BYTE>& data) {
    if (!ok() || data.empty() || !c_.featLen()) return false;
    auto& ep = g_endpoints[c_.path];
    ep.featureWrites.push_back(data);
    if (ep.onSetFeature) ep.onSetFeature(data, ep);
    return true;
}

bool HidDev::GetFeature(BYTE reportId, std::vector<BYTE>& out) {
    if (!ok() || !c_.featLen()) return false;
    auto& ep = g_endpoints[c_.path];
    if (ep.onGetFeature) return ep.onGetFeature(reportId, out, ep);
    return false;
}

bool HidDev::GetFeatureByte(BYTE reportId, BYTE& value) {
    std::vector<BYTE> out;
    if (!GetFeature(reportId, out) || out.size() < 2 || out[0] != reportId) return false;
    value = out[1];
    return true;
}

bool HidDev::GetInputReport(BYTE reportId, std::vector<BYTE>& out) {
    if (!ok() || !c_.inLen()) return false;
    auto& ep = g_endpoints[c_.path];
    if (ep.onGetInputReport) return ep.onGetInputReport(reportId, out, ep);
    return false;
}

std::wstring HidProduct(const HidColl& c) {
    if (!c.product.empty()) return c.product;
    auto it = g_products.find(c.path);
    return it == g_products.end() ? L"" : it->second;
}

std::wstring Hex4(USHORT v) {
    wchar_t b[8];
    std::swprintf(b, 8, L"%04X", v);
    return b;
}

int Clamp100(int v) { return v < 0 ? 0 : (v > 100 ? 100 : v); }
int MapTo100(int v, int lo, int hi) { return hi <= lo ? Clamp100(v) : Clamp100((v - lo) * 100 / (hi - lo)); }
int Interpolate(int mv, const int* mvTable, const int* pctTable, int n) {
    if (mv >= mvTable[0]) return pctTable[0];
    for (int i = 1; i < n; ++i) {
        if (mv >= mvTable[i]) {
            int span = mvTable[i - 1] - mvTable[i];
            return pctTable[i] + (pctTable[i - 1] - pctTable[i]) * (mv - mvTable[i]) / (span ? span : 1);
        }
    }
    return pctTable[n - 1];
}

DeviceKind GuessKind(const std::wstring& name) {
    std::wstring n = name;
    for (auto& ch : n) ch = (wchar_t)std::towlower(ch);
    auto has = [&](const wchar_t* s) { return n.find(s) != std::wstring::npos; };
    if (has(L"mouse") || has(L"mice") || has(L"trackball")) return DeviceKind::Mouse;
    if (has(L"keyboard") || has(L"keys")) return DeviceKind::Keyboard;
    if (has(L"controller") || has(L"gamepad") || has(L"xbox") || has(L"dualsense") || has(L"dualshock"))
        return DeviceKind::Gamepad;
    if (has(L"head") || has(L"buds") || has(L"pods") || has(L"arctis") || has(L"void"))
        return DeviceKind::Headset;
    return DeviceKind::Other;
}

DeviceKind KindFromCollections(const std::vector<HidColl>& all, USHORT vid, USHORT pid) {
    bool mouse = false, pad = false, kbd = false;
    for (const auto& c : all) {
        if (c.vid != vid || c.pid != pid || c.page() != 0x01) continue;
        mouse |= c.usage() == 0x02;
        pad |= c.usage() == 0x04 || c.usage() == 0x05;
        kbd |= c.usage() == 0x06;
    }
    if (mouse) return DeviceKind::Mouse;
    if (pad) return DeviceKind::Gamepad;
    if (kbd) return DeviceKind::Keyboard;
    return DeviceKind::Other;
}

std::wstring HidContainer(const std::wstring& path) {
    std::wstring p = path;
    for (auto& ch : p) ch = (wchar_t)std::towlower(ch);
    size_t a = p.find(L'#');
    size_t b = a == std::wstring::npos ? std::wstring::npos : p.find(L'#', a + 1);
    size_t e = b == std::wstring::npos ? std::wstring::npos : p.find(L'#', b + 1);
    if (e == std::wstring::npos) return p;
    std::wstring inst = p.substr(b + 1, e - b - 1);
    size_t amp = inst.rfind(L'&');
    if (amp != std::wstring::npos) inst.erase(amp);
    std::wstring guid = p.substr(e + 1);
    if (guid.find(L"{00001812-") == 0 || guid.find(L"{00001124-") == 0) {
        if (!inst.empty()) return L"bt:" + inst;
    } else if (!inst.empty()) {
        return L"usb:" + inst;
    }
    return p;
}

// ---- Individual driver test cases -------------------------------------------------------------

namespace {

void TestAlienware() {
    ResetMocks();
    const auto p = UsbPath(0x413C, 0xA515, 5, 1);
    auto& ep = g_endpoints[p];
    ep.onSetFeature = [](const std::vector<BYTE>&, MockEndpoint&) {};
    ep.onWrite = [](const std::vector<BYTE>& req, MockEndpoint& e) {
        assert(req.size() == 62 && req[0] == 0x06 && req[1] == 0xC0 && req[2] == 0x0A);
        std::vector<BYTE> rep(62, 0);
        rep[0] = 0x07; rep[1] = 0xC0; rep[2] = 0x0A; rep[3] = 0x09;
        rep[5] = 1; rep[6] = 72; rep[7] = 1; rep[8] = 0; rep[11] = 72;
        rep[13] = XorRange(rep, 3, 12);
        e.pendingReads.push_back(rep);
    };
    PollContext ctx;
    ctx.colls = { MakeColl(0x413C, 0xA515, p, 0xFF13, 0x0001, 62, 62, 0, 5) };
    PollAlienware(ctx);
    assert(ctx.out.size() == 1 && ctx.out[0].percent == 72 && ctx.out[0].charging);
    assert(ctx.out[0].kind == DeviceKind::Headset && ctx.IsClaimed(0x413C, 0xA515));

    // Critical flag (r[8] == 1) takes r[11]; bad checksum / offline leaves out empty yet claims VID:PID.
    ep.onWrite = [](const std::vector<BYTE>&, MockEndpoint& e) {
        std::vector<BYTE> rep(62, 0);
        rep[0] = 0x07; rep[1] = 0xC0; rep[2] = 0x0A; rep[3] = 0x09;
        rep[6] = 15; rep[7] = 0; rep[8] = 1; rep[11] = 7;
        rep[13] = XorRange(rep, 3, 12);
        e.pendingReads.push_back(rep);
    };
    PollContext ctx2;
    ctx2.colls = ctx.colls;
    PollAlienware(ctx2);
    assert(ctx2.out.size() == 1 && ctx2.out[0].percent == 7 && !ctx2.out[0].charging);
}

void TestCorsair() {
    ResetMocks();
    // 1. Bragi receiver with paired Dark Core RGB Pro SE (0x1B7E) + full charge state (3).
    const auto bragiPath = UsbPath(0x1B1C, 0x1BDC, 4, 1);
    g_endpoints[bragiPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        // Expect plain framing: 00 <target> 02 <prop>
        if (req.size() >= 4 && req[0] == 0x00 && req[2] == 0x02) {
            BYTE target = req[1], prop = req[3];
            BYTE src = target & 0x07;
            std::vector<BYTE> rep(64, 0);
            rep[0] = src; rep[1] = 0x02; rep[2] = 0x00;
            uint32_t val = 0;
            if (target == 0x08 && prop == 0x36) val = 0x02;  // child 1 connected
            else if (target == 0x09 && prop == 0x0F) val = 995;  // rounds to 100%
            else if (target == 0x09 && prop == 0x12) val = 0x1B7E;
            else if (target == 0x09 && prop == 0x10) val = 3;  // full
            else rep[2] = 0x05;
            rep[3] = (BYTE)(val & 0xFF);
            rep[4] = (BYTE)((val >> 8) & 0xFF);
            rep[5] = (BYTE)((val >> 16) & 0xFF);
            rep[6] = (BYTE)((val >> 24) & 0xFF);
            ep.pendingReads.push_back(rep);
        }
    };
    // 2. Void Pro headset (0x1B27) offline (status = 0).
    const auto voidPath = UsbPath(0x1B1C, 0x1B27, 3, 1);
    g_endpoints[voidPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req.size() >= 2 && req[0] == 0xC9 && req[1] == 0x64)
            ep.pendingReads.push_back({ 0xC9, 0x00, 0x50, 0x00, 0x00 });
    };
    // 3. Corsair Sabre V2 Pro Compx (0x2B2A).
    const auto compxPath = UsbPath(0x1B1C, 0x2B2A, 1, 1);
    g_endpoints[compxPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() == 17 && req[0] == 0x08);
        std::vector<BYTE> rep(17, 0);
        rep[0] = 0x08; rep[1] = req[1];
        if (req[1] == 0x03) rep[6] = 1;
        else if (req[1] == 0x04) { rep[6] = 64; rep[7] = 1; rep[8] = 0x0F; rep[9] = 0xA0; }
        unsigned sum = 0;
        for (int i = 0; i < 16; ++i) sum += rep[i];
        rep[16] = (BYTE)(0x55 - sum);
        ep.pendingReads.push_back(rep);
    };

    g_fastTimeouts = true;  // Bragi probes Prefixed framing before Plain framing
    PollContext ctx;
    ctx.colls = {
        MakeColl(0x1B1C, 0x1BDC, bragiPath, 0xFF42, 0x0001, 64, 64, 0, 4, L"Corsair SLIPSTREAM Receiver"),
        MakeColl(0x1B1C, 0x1B27, voidPath, 0xFFC5, 0x0001, 64, 64, 0, 3, L"Corsair VOID PRO"),
        MakeColl(0x1B1C, 0x2B2A, compxPath, 0xFF02, 0x0002, 17, 17, 0, 1),
    };
    PollCorsair(ctx);
    assert(ctx.out.size() == 3);
    // Products() iterates std::set<(vid, pid)> in ascending PID order: 1B27, 1BDC, 2B2A.
    assert(ctx.out[0].key == L"corsair:1B27" && !ctx.out[0].connected);
    assert(ctx.out[1].name == L"Corsair Dark Core RGB Pro SE" && ctx.out[1].percent == 100 && ctx.out[1].full && ctx.out[1].charging);
    assert(ctx.out[2].name == L"Corsair Sabre V2 Pro Ultralight" && ctx.out[2].percent == 64 && ctx.out[2].charging && ctx.out[2].millivolts == 0x0FA0);
}

void TestLogitech() {
    ResetMocks();
    // Two identical 046D:C547 receivers distinguished by PhysicalKey() (loc 11111111 vs 22222222).
    const auto r1s = UsbPath(0x046D, 0xC547, 2, 1, L"11111111");
    const auto r1l = UsbPath(0x046D, 0xC547, 2, 2, L"11111111");
    const auto r2s = UsbPath(0x046D, 0xC547, 2, 1, L"22222222");
    const auto r2l = UsbPath(0x046D, 0xC547, 2, 2, L"22222222");
    const auto btPath = BtPath(0x046D, 0xB034, 1, L"aabbccddeeff", true);

    g_endpoints[r1l].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        BYTE idx = req[1], f = req[2], fnsw = req[3];
        std::vector<BYTE> rep(20, 0);
        rep[0] = 0x11; rep[1] = idx;
        if (idx != 1) {
            rep[2] = 0xFF; rep[3] = f; rep[4] = fnsw; rep[5] = 0x08;
            ep.pendingReads.push_back(rep);
            return;
        }
        rep[2] = f; rep[3] = fnsw;
        if (f == 0x00 && (fnsw & 0xF0) == 0x10) { rep[4] = 4; rep[5] = 5; rep[6] = 0x5A; }
        else if (f == 0x00 && (fnsw & 0xF0) == 0x00) {
            uint16_t fid = (uint16_t)((req[4] << 8) | req[5]);
            rep[4] = fid == 0x0005 ? 1 : fid == 0x1004 ? 2 : fid == 0x0003 ? 3 : 0;
        } else if (f == 1 && (fnsw >> 4) == 0) rep[4] = 16;
        else if (f == 1 && (fnsw >> 4) == 1) std::memcpy(&rep[4], "PRO X Superlight", 16);
        else if (f == 1 && (fnsw >> 4) == 2) rep[4] = 0x03;  // Mouse
        else if (f == 2 && (fnsw >> 4) == 1) { rep[4] = 77; rep[5] = 0; rep[6] = 1; }  // 77% charging
        else if (f == 3 && (fnsw >> 4) == 0) { rep[4] = 1; rep[5] = 0xAA; rep[6] = 0xBB; rep[7] = 0xCC; rep[8] = 0xDD; }
        ep.pendingReads.push_back(rep);
    };

    g_endpoints[r2s].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        BYTE idx = req[1];
        std::vector<BYTE> rep(7, 0);
        rep[0] = 0x10; rep[1] = idx;
        if (idx == 1 && req[2] == 0x81 && req[3] == 0x0D) {
            rep[2] = 0x81; rep[3] = 0x0D; rep[4] = 55; rep[6] = 0x22;
        } else if (idx == 1 && req[2] == 0x00) {
            rep[2] = 0xFF; rep[3] = req[2]; rep[4] = req[3]; rep[5] = 0x01;  // HID++ 1.0
        } else {
            rep[2] = 0xFF; rep[3] = req[2]; rep[4] = req[3]; rep[5] = 0x08;
        }
        ep.pendingReads.push_back(rep);
    };

    g_endpoints[btPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req[1] == 0xFF);  // BLE {00001812-} path must probe direct index 0xFF only
        std::vector<BYTE> rep(20, 0);
        rep[0] = 0x11; rep[1] = 0xFF; rep[2] = req[2]; rep[3] = req[3];
        if (req[2] == 0x00 && (req[3] & 0xF0) == 0x10) { rep[4] = 4; rep[5] = 5; rep[6] = 0x5A; }
        else if (req[2] == 0x00) {
            uint16_t fid = (uint16_t)((req[4] << 8) | req[5]);
            rep[4] = fid == 0x1000 ? 4 : 0;
        } else if (req[2] == 4) { rep[4] = 88; rep[6] = 0; }
        ep.pendingReads.push_back(rep);
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x046D, 0xC547, r1s, 0xFF00, 0x0001, 7, 7, 0, 2, L"USB Receiver"),
        MakeColl(0x046D, 0xC547, r1l, 0xFF00, 0x0002, 20, 20, 0, 2, L"USB Receiver"),
        MakeColl(0x046D, 0xC547, r2s, 0xFF00, 0x0001, 7, 7, 0, 2, L"USB Receiver"),
        MakeColl(0x046D, 0xB034, btPath, 0xFF43, 0x0202, 20, 20, 0, -1, L"MX Master 3S"),
    };
    PollLogitech(ctx);
    assert(ctx.out.size() == 3);
    // Products() iterates ascending PID: 0xB034 before 0xC547.
    assert(ctx.out[0].key == L"logi:B034:255" && ctx.out[0].percent == 88 && ctx.out[0].btContainer == L"bt:aabbccddeeff");
    assert(ctx.out[1].key == L"logi:unit:AABBCCDD" && ctx.out[1].name == L"Logitech PRO X Superlight" && ctx.out[1].percent == 77 && ctx.out[1].charging);
    assert(ctx.out[2].key == L"logi:C547#2:1" && ctx.out[2].percent == 55 && ctx.out[2].charging);
}

void TestLogitechCenturionAndG735() {
    ResetMocks();
    // 1. G325 Centurion (046D:0B21, prefix 50 23) with voltage interpolation while discharging.
    const auto centPath = UsbPath(0x046D, 0x0B21, 3, 1);
    g_endpoints[centPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() == 64 && req[0] == 0x50 && req[1] == 0x23);
        auto pushFrame = [&](std::vector<BYTE> pl) {
            std::vector<BYTE> f(64, 0);
            f[0] = 0x50; f[1] = 0x23; f[2] = (BYTE)(pl.size() + 1);
            std::copy(pl.begin(), pl.end(), f.begin() + 4);
            ep.pendingReads.push_back(f);
        };
        BYTE idx = req[4];
        if (idx == 0x00) {
            pushFrame({ 0x00, 0x01, 0x05 });  // bridge = 0x05
        } else if (idx == 0x05) {
            BYTE hidx = req[9], hfn = req[10] >> 4;
            pushFrame({ 0x05, 0x11 });  // receiver ACK
            if (hidx == 0x00) pushFrame({ 0x05, 0x10, 0x00, 0x00, 0x00, 0x00, hfn, 0x02 });
            else if (hidx == 0x02 && hfn == 0) pushFrame({ 0x05, 0x10, 0x00, 0x00, 0x00, 0x02, 0x00, 40, 0, 0 });
            else if (hidx == 0x02 && hfn == 1) pushFrame({ 0x05, 0x10, 0x00, 0x00, 0x00, 0x02, 0x10, 0x0E, 0xB8 });  // 3768 mV -> ~27%
        }
    };
    // 2. G321 LIGHTSPEED (046D:0B39)
    const auto g321Path = UsbPath(0x046D, 0x0B39, 3, 1);
    g_endpoints[g321Path].onSetFeature = [](const std::vector<BYTE>& f, MockEndpoint& ep) {
        if (f.size() >= 3 && f[0] == 0x24 && f[1] == 0x2B) {
            std::vector<BYTE> r(20, 0);
            r[0] = 0x27; r[1] = 0x2B; r[2] = 0x00; r[3] = 0x0B; r[14] = 84;
            ep.pendingReads.push_back(r);
        }
    };
    // 3. G735 (046D:0AD8)
    const auto g735Path = UsbPath(0x046D, 0x0AD8, 3, 1);
    g_endpoints[g735Path].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() >= 18 && req[0] == 0xF2);
        std::vector<BYTE> r(271, 0);
        r[0] = 0xF2; r[1] = 0x00;
        r[16] = req[16]; r[17] = req[17];
        if (req[16] == 0x00) r[18] = 0x02;
        else { r[18] = 63; r[20] = 0x02; }  // 63%, charging
        ep.pendingReads.push_back(r);
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x046D, 0x0B21, centPath, 0xFFA0, 0x0001, 64, 64, 0, 3),
        MakeColl(0x046D, 0x0B39, g321Path, 0xFF00, 0x0212, 61, 0, 67, 3),
        MakeColl(0x046D, 0x0AD8, g735Path, 0xFF03, 0x0001, 271, 271, 0, 3),
    };
    PollLogitechCenturion(ctx);
    PollLogitechG321(ctx);
    PollLogitechG735(ctx);
    assert(ctx.out.size() == 3);
    assert(ctx.out[0].key == L"logi-centurion:0B21" && ctx.out[0].millivolts == 3768 && ctx.out[0].percent > 20 && ctx.out[0].percent < 40);
    assert(ctx.out[1].key == L"logi-g321:0B39" && ctx.out[1].percent == 84);
    assert(ctx.out[2].key == L"g735:0AD8" && ctx.out[2].percent == 63 && ctx.out[2].charging);
}

void TestPulsar() {
    ResetMocks();
    const auto p5402 = UsbPath(0x3710, 0x5402, 3, 1);
    std::vector<BYTE> lastFeat(65, 0);
    g_endpoints[p5402].onSetFeature = [&](const std::vector<BYTE>& req, MockEndpoint&) {
        assert(req.size() == 65 && req[0] == 0x00);
        lastFeat.assign(65, 0);
        lastFeat[1] = 0x01;
        lastFeat[2] = req[2]; lastFeat[3] = req[3]; lastFeat[4] = req[4];
        if (req[2] == 0x08 && req[3] == 0x81) lastFeat[7] = 74;
        else if (req[2] == 0x08 && req[3] == 0x83) lastFeat[7] = 1;  // charging
        else if (req[2] == 0x01 && req[3] == 0x84) {
            lastFeat[7] = 0x10; lastFeat[8] = 0x37; lastFeat[9] = 0x01; lastFeat[10] = 0x34;  // 3710:3401 Xlite v4
        }
    };
    g_endpoints[p5402].onGetFeature = [&](BYTE id, std::vector<BYTE>& out, MockEndpoint&) {
        if (id != 0x00) return false;
        out = lastFeat;
        return true;
    };

    const auto p5405 = UsbPath(0x3710, 0x5405, 0, 1);
    g_endpoints[p5405].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() == 65 && req[1] == 0xB4);
        ep.pendingReads.push_back({ 0xB4, 91, 0, 0, 0x84, 0x40, 0 });
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x3710, 0x5402, p5402, 0xFFFF, 0x0001, 65, 65, 65, 3),
        MakeColl(0x3710, 0x5405, p5405, 0x0001, 0x0000, 65, 65, 0, 0),
    };
    PollPulsar(ctx);
    assert(ctx.out.size() == 2);
    assert(ctx.out[0].name == L"Pulsar Xlite v4" && ctx.out[0].percent == 74 && ctx.out[0].charging);
    assert(ctx.out[1].key == L"pulsar:5405" && ctx.out[1].percent == 91 && !ctx.out[1].charging);
}

void TestNuphy() {
    ResetMocks();
    const auto p = UsbPath(0x19F5, 0xA011, 1, 1);
    g_endpoints[p].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() >= 9 && req[1] == 0x55 && req[2] == 0x05 && req[5] == 0x01 && req[6] == 0x20);
        std::vector<BYTE> r(64, 0);
        r[0] = 0xAA; r[1] = 0x05; r[2] = 0x00; r[4] = 0x01; r[5] = 0x20;
        r[8] = 0x80 | 70;  // 70% charging
        unsigned sum = 0;
        for (size_t i = 4; i < r.size(); ++i) sum += r[i];
        r[3] = (BYTE)(sum & 0xFF);
        ep.pendingReads.push_back(r);
    };
    PollContext ctx;
    ctx.colls = { MakeColl(0x19F5, 0xA011, p, 0x0001, 0x0000, 65, 65, 0, 1) };
    PollNuphy(ctx);
    assert(ctx.out.size() == 1 && ctx.out[0].key == L"nuphy:WH80" && ctx.out[0].percent == 70 && ctx.out[0].charging);
}

void TestRazerHeadset() {
    ResetMocks();
    // BlackShark V2 HyperSpeed (1532:0565)
    const auto hsPath = UsbPath(0x1532, 0x0565, 3, 1);
    g_endpoints[hsPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        assert(req.size() == 64 && req[0] == 0x02 && req[9] == 0x80);
        std::vector<BYTE> rep(64, 0);
        rep[0] = 0x02; rep[2] = req[2]; rep[10] = req[10]; rep[12] = 1;
        rep[13] = (req[10] == 0x21) ? 79 : 1;
        rep[62] = XorRange(rep, 1, 61);
        ep.pendingReads.push_back(rep);
    };
    // BlackShark V3 X (1532:057D)
    const auto v3xPath = UsbPath(0x1532, 0x057D, 0, 1);
    std::vector<BYTE> v3xFeat(64, 0);
    g_endpoints[v3xPath].onSetFeature = [&](const std::vector<BYTE>& req, MockEndpoint&) {
        assert(req.size() == 64 && req[0] == 0x07 && req[7] == 0x07);
        v3xFeat.assign(64, 0);
        v3xFeat[0] = 0x07; v3xFeat[1] = 0x02; v3xFeat[2] = req[2];
        v3xFeat[6] = 0x02; v3xFeat[7] = 0x07; v3xFeat[8] = req[8];
        v3xFeat[10] = (req[8] == 0x80) ? 55 : 0;
    };
    g_endpoints[v3xPath].onGetFeature = [&](BYTE id, std::vector<BYTE>& out, MockEndpoint&) {
        if (id != 0x07) return false;
        out = v3xFeat;
        return true;
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x1532, 0x0565, hsPath, 0xFF14, 0x0001, 64, 64, 0, 3),
        MakeColl(0x1532, 0x057D, v3xPath, 0xFF00, 0x0001, 64, 64, 64, 0),
    };
    PollRazerHeadsets(ctx);
    assert(ctx.out.size() == 2);
    assert(ctx.out[0].key == L"blackshark:0565" && ctx.out[0].percent == 79 && ctx.out[0].charging);
    assert(ctx.out[1].key == L"blackshark:057D" && ctx.out[1].percent == 55 && !ctx.out[1].charging);
}

void TestSteelSeries() {
    ResetMocks();
    const auto novaPath = UsbPath(0x1038, 0x2202, 3, 1);
    g_endpoints[novaPath].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req.size() >= 2 && req[1] == 0xB0)
            ep.pendingReads.push_back({ 0x00, 0xB0, 3, 1, 0, 0, 0 });
    };
    // Aerox 3 Gen 2 on both receiver (1890) and cable (1892): cable reading must win for same key!
    const auto aeroxRx = UsbPath(0x1038, 0x1890, 3, 1);
    g_endpoints[aeroxRx].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req.size() >= 2 && req[1] == 0xD2) ep.pendingReads.push_back({ 0xD2, 0x00, 42 });
    };
    const auto aeroxUsb = UsbPath(0x1038, 0x1892, 3, 1);
    g_endpoints[aeroxUsb].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req.size() >= 2 && req[1] == 0x92) ep.pendingReads.push_back({ 0x92, 0x01, 45 });
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x1038, 0x2202, novaPath, 0xFFC0, 0x0001, 64, 64, 0, 3),
        MakeColl(0x1038, 0x1890, aeroxRx, 0xFF01, 0x0001, 64, 64, 0, 3),
        MakeColl(0x1038, 0x1892, aeroxUsb, 0xFF01, 0x0001, 64, 64, 0, 3),
    };
    PollSteelSeries(ctx);
    assert(ctx.out.size() == 2);
    // Products() iterates ascending PID: 0x1890, 0x1892 (updates 1890 entry), 0x2202.
    assert(ctx.out[0].key == L"steelseries:1890" && ctx.out[0].via == L"USB cable" && ctx.out[0].percent == 45 && ctx.out[0].charging);
    assert(ctx.out[1].key == L"steelseries:2202" && ctx.out[1].percent == 75 && ctx.out[1].charging);
}

void Test8BitDo() {
    ResetMocks();
    // 1. Retro 87 keyboard (0x202E with 0001:0006 + FFA0:0001)
    const auto kbMain = UsbPath(0x2DC8, 0x202E, 0, 1);
    const auto kbVend = UsbPath(0x2DC8, 0x202E, 1, 2);
    g_endpoints[kbVend].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        std::vector<BYTE> r(64, 0);
        r[0] = 0x02; r[1] = 0x04; r[2] = 0x03; r[3] = req[2];
        r[10] = (req[2] == 0x0B) ? 1 : 96;
        ep.pendingReads.push_back(r);
    };
    // 2. Ultimate 2 Wireless over Bluetooth (0x6012 with {00001812-...} in path)
    const auto btPad = BtPath(0x2DC8, 0x6012, 1, L"001122334455", true);
    {
        std::vector<BYTE> rep(34, 0);
        rep[0] = 0x04; rep[14] = 0x80 | 45;
        g_endpoints[btPad].pendingReads.push_back(rep);
    }
    // 3. Idle Ultimate 2 dongle (0x6013) present alongside live BT Ultimate 2 -> must not overwrite!
    const auto idleDongle = UsbPath(0x2DC8, 0x6013, 2, 1);
    g_endpoints[idleDongle].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        std::vector<BYTE> r(64, 0);
        r[0] = 0x02; r[1] = 0x04; r[4] = req[2]; r[5] = req[3];
        if (req[2] == 0x00) { r[22] = 0x13; r[23] = 0x60; }
        else if (req[2] == 0x20) r[18] = 0;  // not linked
        ep.pendingReads.push_back(r);
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x2DC8, 0x202E, kbMain, 0x0001, 0x0006, 8, 0, 0, 0),
        MakeColl(0x2DC8, 0x202E, kbVend, 0xFFA0, 0x0001, 64, 64, 0, 1),
        MakeColl(0x2DC8, 0x6012, btPad, 0x0001, 0x0005, 34, 0, 0, -1),
        MakeColl(0x2DC8, 0x6013, idleDongle, 0xFF7A, 0x0001, 64, 64, 0, 2),
    };
    Poll8BitDo(ctx);
    assert(ctx.out.size() == 2);
    assert(ctx.out[0].key == L"8bitdo:retro87" && ctx.out[0].kind == DeviceKind::Keyboard && ctx.out[0].percent == 96);
    assert(ctx.out[1].key == L"8bitdo:ultimate2" && ctx.out[1].via == L"Bluetooth" && ctx.out[1].percent == 45 && ctx.out[1].charging);
    assert(ctx.IsClaimed(0x2DC8, 0x6013));

    // When idle dongle is polled alone afterwards, it reports asleep (preserving last reading).
    PollContext ctxIdle;
    ctxIdle.colls = { MakeColl(0x2DC8, 0x6013, idleDongle, 0xFF7A, 0x0001, 64, 64, 0, 2) };
    Poll8BitDo(ctxIdle);
    assert(ctxIdle.out.size() == 1 && ctxIdle.out[0].key == L"8bitdo:ultimate2" && ctxIdle.out[0].asleep);
}

void TestPlayStation() {
    ResetMocks();
    const auto usbDs = UsbPath(0x054C, 0x0CE6, 3, 1);
    {
        std::vector<BYTE> r(64, 0);
        r[0] = 0x01; r[53] = (0x1 << 4) | 6;  // 65%, charging
        g_endpoints[usbDs].pendingReads.push_back(r);
    }
    const auto btDs = BtPath(0x054C, 0x0CE6, 1, L"a1b2c3d4e5f6", false);
    {
        std::vector<BYTE> r(78, 0);
        r[0] = 0x31; r[54] = (0x2 << 4) | 10;  // 100%, full/charging
        g_endpoints[btDs].pendingReads.push_back(r);
    }
    const auto btSilent = BtPath(0x054C, 0x0DF2, 1, L"112233445566", false);
    g_fastTimeouts = true;

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x054C, 0x0CE6, usbDs, 0x0001, 0x0005, 64, 64, 0, 3),
        MakeColl(0x054C, 0x0CE6, btDs, 0x0001, 0x0005, 78, 78, 0, -1),
        MakeColl(0x054C, 0x0DF2, btSilent, 0x0001, 0x0005, 78, 78, 0, -1),
    };
    PollPlayStation(ctx);
    assert(ctx.out.size() == 3);
    assert(ctx.out[0].via == L"USB cable" && ctx.out[0].percent == 65 && ctx.out[0].charging);
    assert(ctx.out[1].via == L"Bluetooth" && ctx.out[1].percent == 100 && ctx.out[1].charging);
    assert(ctx.out[2].name == L"DualSense Edge" && ctx.out[2].percent == -1 && !ctx.out[2].note.empty());
}

void TestKeychron() {
    ResetMocks();
    // 1. Legacy 1K receiver (3434:D030) reporting Keychron M3 (D033)
    const auto legPath = UsbPath(0x3434, 0xD030, 1, 1);
    g_endpoints[legPath].onSetFeature = [](const std::vector<BYTE>& req, MockEndpoint&) {
        assert(req.size() == 2 && req[0] == 0x51 && req[1] == 0x06);
    };
    g_endpoints[legPath].onGetFeature = [](BYTE id, std::vector<BYTE>& out, MockEndpoint&) {
        if (id != 0x51) return false;
        out.assign(1001, 0);
        out[0] = 0x51; out[1] = 0x06; out[2] = 0x01;
        out[4] = 0x34; out[5] = 0x34; out[6] = 0x33; out[7] = 0xD0;
        out[11] = 77; out[12] = 0;
        return true;
    };

    // 2. Ultra-Link 8K (3434:D028) carrying BOTH Q6 Ultra 8K (FF60:61, slot 1260) and M6 mouse (FFC1:01, slot D064)
    const auto ultraMouse = UsbPath(0x3434, 0xD028, 2, 1);
    g_endpoints[ultraMouse].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        std::vector<BYTE> r(64, 0);
        if (req[0] == 0xB5 && req[1] == 0x03) {
            r[0] = 0xB5; r[1] = 0x03;
            r[3] = 0x34; r[4] = 0x34; r[5] = 0x64; r[6] = 0xD0; r[7] = 1;  // mouse in slot 1
            ep.pendingReads.push_back(r);
        } else if (req[0] == 0xB3 && req[1] == 0x06) {
            r[0] = 0xB3; r[1] = 0x06;
            r[20] = 0x80 | 52;  // 52% charging
            ep.pendingReads.push_back(r);
        }
    };
    const auto ultraKb = UsbPath(0x3434, 0xD028, 1, 2);
    g_endpoints[ultraKb].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        std::vector<BYTE> r(32, 0);
        if (req[1] == 0xB2) {
            r[0] = 0xB2; r[1] = 3;
            r[2] = 0x34; r[3] = 0x34; r[4] = 0x60; r[5] = 0x12; r[6] = 1;  // Q6 Ultra 8K
            ep.pendingReads.push_back(r);
        } else if (req[1] == 0xA7 && req[2] == 0x31) {
            r[0] = 0xA7; r[1] = 0x31; r[2] = 84; r[3] = 0;
            ep.pendingReads.push_back(r);
        }
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x3434, 0xD030, legPath, 0x008C, 0x0001, 0, 0, 1001, 1),
        MakeColl(0x3434, 0xD028, ultraMouse, 0xFFC1, 0x0001, 64, 64, 0, 2, L"Keychron Ultra-Link 8K"),
        MakeColl(0x3434, 0xD028, ultraKb, 0xFF60, 0x0061, 33, 33, 0, 1),
    };
    PollKeychron(ctx);
    assert(ctx.out.size() == 3);
    assert(ctx.out[0].key == L"keychron:D033" && ctx.out[0].name == L"Keychron M3" && ctx.out[0].percent == 77);
    assert(ctx.out[1].key == L"keychron:D028" && ctx.out[1].percent == 52 && ctx.out[1].charging);
    assert(ctx.out[2].key == L"keychron-kb:1260" && ctx.out[2].name == L"Keychron Q6 Ultra 8K" && ctx.out[2].percent == 84);
}

void TestRogAtkMercuryAndEndgameWe() {
    ResetMocks();
    // 1. ROG Cetra Open Wireless (multi-battery detail formatting: L/R/case)
    const auto cetra = UsbPath(0x0B05, 0x1CAC, 3, 1);
    g_endpoints[cetra].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req.size() >= 3 && req[0] == 0xCC && req[1] == 0x12 && req[2] == 0x12)
            ep.pendingReads.push_back({ 0xCC, 0x12, 0x12, 0x00, 0x00, 80, 95, 60 });
    };
    // 2. ROG Omni Receiver (0B05:1ACE) requiring exact path tokens (mi_02&col01/02/03)
    const auto omni1 = UsbPath(0x0B05, 0x1ACE, 2, 1, L"abcd1234");
    const auto omni2 = UsbPath(0x0B05, 0x1ACE, 2, 2, L"abcd1234");
    const auto omni3 = UsbPath(0x0B05, 0x1ACE, 2, 3, L"abcd1234");
    g_endpoints[omni1].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req[0] == 0x01 && req[1] == 0xA0) {
            std::vector<BYTE> r(20, 0);
            r[0] = 0x01; r[1] = 0xA0; r[2] = 0x00;
            r[5] = 0x85; r[6] = 0x1A;  // ROG Azoth KB (col02, report 2)
            r[9] = 0x94; r[10] = 0x1A; // ROG Harpe Ace MS (col03, report 3)
            ep.pendingReads.push_back(r);
        }
    };
    g_endpoints[omni2].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req[0] == 0x02 && req[1] == 0x12 && req[2] == 0x01) {
            std::vector<BYTE> r(12, 0);
            r[0] = 0x02; r[1] = 0x12; r[2] = 0x01; r[6] = 66; r[9] = 1;
            ep.pendingReads.push_back(r);
        }
    };
    g_endpoints[omni3].onWrite = [](const std::vector<BYTE>& req, MockEndpoint& ep) {
        if (req[0] == 0x03 && req[1] == 0x12 && req[2] == 0x07) {
            std::vector<BYTE> r(12, 0);
            r[0] = 0x03; r[1] = 0x12; r[2] = 0x07; r[5] = 91; r[10] = 0;
            ep.pendingReads.push_back(r);
        }
    };

    // 3. ATK Mercury I/M1 (requires &mi_00&col02 in path + version 0x0005)
    const auto mercWrongPath = UsbPath(0x373B, 0x107C, 0, 1);  // col01 -> must NOT match
    const auto mercPath = UsbPath(0x373B, 0x107C, 0, 2);       // &mi_00&col02 -> matches
    std::vector<BYTE> mercReply(64, 0);
    g_endpoints[mercPath].onSetFeature = [&](const std::vector<BYTE>& req, MockEndpoint&) {
        mercReply.assign(64, 0);
        mercReply[0] = 0xAA;
        if (req[1] == 0x01) {
            mercReply[1] = 0x01; mercReply[5] = 0x07;
        } else if (req[1] == 0x03) {
            uint32_t addr = ((uint32_t)req[5] << 24) | ((uint32_t)req[6] << 16) | ((uint32_t)req[7] << 8) | req[8];
            uint32_t val = (addr == 0x0100FE94) ? 0x0100FE5C : (addr == 0x0100FE78) ? 68 : 0;
            mercReply[1] = 0x03; mercReply[2] = 0x04;
            mercReply[3] = (BYTE)(val & 0xFF);
            mercReply[4] = (BYTE)((val >> 8) & 0xFF);
            mercReply[5] = (BYTE)((val >> 16) & 0xFF);
            mercReply[6] = (BYTE)((val >> 24) & 0xFF);
        }
    };
    g_endpoints[mercPath].onGetFeature = [&](BYTE id, std::vector<BYTE>& out, MockEndpoint&) {
        if (id != 0xAA) return false;
        out = mercReply;
        return true;
    };

    // 4. Endgame Gear XM2we (3367:1961): split FF02:0002 (col01) + FF01:0000 (col02) paired via ReceiverKey()
    const auto egFeat = UsbPath(0x3367, 0x1961, 1, 1, L"55667788");
    const auto egIn = UsbPath(0x3367, 0x1961, 1, 2, L"55667788");
    g_endpoints[egFeat].onSetFeature = [&](const std::vector<BYTE>& req, MockEndpoint&) {
        assert(req.size() == 17 && req[0] == 0x08);
        std::vector<BYTE> rep(17, 0);
        rep[0] = 0x09; rep[1] = req[1];
        if (req[1] == 0x04) { rep[5] = 2; rep[6] = 73; rep[7] = 0; }
        else if (req[1] == 0x03) { rep[5] = 1; rep[6] = 1; }
        unsigned sum = 0;
        for (int i = 0; i < 16; ++i) sum += rep[i];
        rep[16] = (BYTE)(0x55 - sum);
        g_endpoints[egIn].pendingReads.push_back(rep);
    };

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x0B05, 0x1CAC, cetra, 0xFF00, 0x0001, 64, 64, 0, 3),
        MakeColl(0x0B05, 0x1ACE, omni1, 0xFF00, 0x0001, 64, 64, 0, 2),
        MakeColl(0x0B05, 0x1ACE, omni2, 0xFF00, 0x0002, 64, 64, 0, 2),
        MakeColl(0x0B05, 0x1ACE, omni3, 0xFF00, 0x0003, 64, 64, 0, 2),
        MakeColl(0x373B, 0x107C, mercWrongPath, 0xFF22, 0x0001, 0, 0, 64, 0, L"", 0x0005),
        MakeColl(0x373B, 0x107C, mercPath, 0xFF22, 0x0001, 0, 0, 64, 0, L"", 0x0005),
        MakeColl(0x3367, 0x1961, egFeat, 0xFF02, 0x0002, 0, 0, 17, 1),
        MakeColl(0x3367, 0x1961, egIn, 0xFF01, 0x0000, 17, 0, 0, 1),
    };
    PollRog(ctx);
    PollAtkMercury(ctx);
    PollEndgameWe(ctx);
    assert(ctx.out.size() == 5);
    assert(ctx.out[0].key == L"rog:1CAC:hs" && ctx.out[0].percent == 80 && ctx.out[0].detail == L"L 80%, R 95%, case 60%");
    assert(ctx.out[1].name == L"ROG Azoth" && ctx.out[1].percent == 66 && ctx.out[1].charging);
    assert(ctx.out[2].name == L"ROG Harpe Ace Aim Lab Edition" && ctx.out[2].percent == 91);
    assert(ctx.out[3].key == L"atk_mercury:107C" && ctx.out[3].percent == 68 && g_endpoints[mercWrongPath].featureWrites.empty());
    assert(ctx.out[4].key == L"endgame:1961" && ctx.out[4].percent == 73 && !ctx.out[4].charging);

    // XM2we asleep when link == 0 and charging == 0
    g_endpoints[egFeat].onSetFeature = [&](const std::vector<BYTE>& req, MockEndpoint&) {
        std::vector<BYTE> rep(17, 0);
        rep[0] = 0x09; rep[1] = req[1];
        if (req[1] == 0x04) { rep[5] = 2; rep[6] = 50; rep[7] = 0; }
        else if (req[1] == 0x03) { rep[5] = 1; rep[6] = 0; }
        unsigned sum = 0;
        for (int i = 0; i < 16; ++i) sum += rep[i];
        rep[16] = (BYTE)(0x55 - sum);
        g_endpoints[egIn].pendingReads.push_back(rep);
    };
    PollContext ctxAsleep;
    ctxAsleep.colls = {
        MakeColl(0x3367, 0x1961, egFeat, 0xFF02, 0x0002, 0, 0, 17, 1),
        MakeColl(0x3367, 0x1961, egIn, 0xFF01, 0x0000, 17, 0, 0, 1),
    };
    PollEndgameWe(ctxAsleep);
    assert(ctxAsleep.out.size() == 1 && ctxAsleep.out[0].asleep && ctxAsleep.out[0].percent == -1);
}

void TestUnsupportedDedupeAndResilience() {
    ResetMocks();
    const auto claimedPath = UsbPath(0x1111, 0x0001, 0, 1, L"c001");
    const auto claimedSibling = UsbPath(0x1111, 0x0002, 1, 1, L"c001");  // same container usb:c001
    const auto btPath = BtPath(0x2222, 0x0001, 1, L"998877665544", true);
    const auto wiredPath = UsbPath(0x3333, 0x0001, 0, 1, L"w001");
    const auto unknownWireless = UsbPath(0x4444, 0x0001, 0, 1, L"u001");

    PollContext ctx;
    ctx.colls = {
        MakeColl(0x1111, 0x0001, claimedPath, 0x0001, 0x0002, 8, 0, 0, 0, L"Claimed Wireless Mouse"),
        MakeColl(0x1111, 0x0002, claimedSibling, 0x0001, 0x0002, 8, 0, 0, 1, L"Sibling Wireless Mouse"),
        MakeColl(0x2222, 0x0001, btPath, 0x0001, 0x0006, 8, 0, 0, -1, L"Bluetooth Keyboard"),
        MakeColl(0x3333, 0x0001, wiredPath, 0x0001, 0x0002, 8, 0, 0, 0, L"USB Gaming Mouse"),
        MakeColl(0x4444, 0x0001, unknownWireless, 0x0001, 0x0002, 8, 0, 0, 0, L"2.4G Wireless Mouse"),
    };
    ctx.Claim(0x1111, 0x0001);
    ctx.btContainers.insert(L"bt:998877665544");
    PollUnsupported(ctx);
    assert(ctx.out.size() == 1);
    assert(ctx.out[0].unsupported && ctx.out[0].key == L"unsupported:4444:0001");
    assert(ctx.out[0].kind == DeviceKind::Mouse);

    // StableKey + DedupeByKey
    PollContext sk;
    assert(sk.StableKey(L"dev:1") == L"dev:1");
    DeviceStatus d1; d1.key = L"dev:1"; d1.connected = true; d1.percent = 50;
    sk.Add(d1, 0x1000, 0x0001);
    assert(sk.StableKey(L"dev:1") == L"dev:1#2");
    DeviceStatus d2; d2.key = L"dev:1#2"; d2.connected = true; d2.percent = 60;
    sk.Add(d2, 0x1000, 0x0002);
    assert(sk.StableKey(L"dev:1") == L"dev:1#3");
    DeviceStatus dup = d1; dup.percent = 99;
    sk.out.push_back(dup);
    auto deduped = DedupeByKey(sk.out);
    assert(deduped.size() == 2 && deduped[0].percent == 50);

    // Open failure & timeout resilience across drivers
    ResetMocks();
    g_fastTimeouts = true;
    const auto failAw = UsbPath(0x413C, 0xA515, 5, 1);
    const auto failNu = UsbPath(0x19F5, 0xA011, 1, 1);
    const auto failG735 = UsbPath(0x046D, 0x0AD8, 3, 1);
    g_endpoints[failAw].openOk = false;
    g_endpoints[failNu].openOk = true;   // silent write -> Read returns -1
    g_endpoints[failG735].openOk = true; // silent -> connected = false
    PollContext errCtx;
    errCtx.colls = {
        MakeColl(0x413C, 0xA515, failAw, 0xFF13, 0x0001, 62, 62, 0, 5),
        MakeColl(0x19F5, 0xA011, failNu, 0x0001, 0x0000, 65, 65, 0, 1),
        MakeColl(0x046D, 0x0AD8, failG735, 0xFF03, 0x0001, 271, 271, 0, 3),
    };
    PollAlienware(errCtx);
    PollNuphy(errCtx);
    PollLogitechG735(errCtx);
    assert(errCtx.out.size() == 1 && errCtx.out[0].key == L"g735:0AD8" && !errCtx.out[0].connected);
}

}  // namespace

int main() {
    TestAlienware();
    TestCorsair();
    TestLogitech();
    TestLogitechCenturionAndG735();
    TestPulsar();
    TestNuphy();
    TestRazerHeadset();
    TestSteelSeries();
    Test8BitDo();
    TestPlayStation();
    TestKeychron();
    TestRogAtkMercuryAndEndgameWe();
    TestUnsupportedDedupeAndResilience();
    std::puts("macOS mocked driver integration tests passed (16 drivers: framing, states, detail, claiming, resilience).");
    return 0;
}

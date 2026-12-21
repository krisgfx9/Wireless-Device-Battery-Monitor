// macOS HID backend for the shared vendor drivers, built directly on Apple IOKit.
//
// Report-buffer conventions match Windows HIDP_CAPS / hidapi:
//   * EnumHid() splits each IOHIDDevice's ReportDescriptor into top-level Application Collections
//     and adds +1 byte for the report ID on every non-zero report direction.
//   * Write / SetFeature: data[0] is the report ID (0 when unnumbered), zero-padded to report len.
//   * Read: unnumbered reports (reportID == 0) have no leading 0 byte; numbered reports keep their
//     report ID at data[0].
//   * GetFeature / GetInputReport: out[0] is always the requested reportId (payload shifted right by
//     1 if macOS omitted the report ID byte for reportId != 0).

#ifdef __APPLE__

#include "../hid.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDDevice.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/usb/USBSpec.h>

#include <algorithm>
#include <array>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <deque>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <set>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

// ---- CoreFoundation / IORegistry helpers ------------------------------------------------------

std::string CfStringToUtf8(CFTypeRef ref) {
    if (!ref || CFGetTypeID(ref) != CFStringGetTypeID()) return {};
    CFStringRef s = static_cast<CFStringRef>(ref);
    CFIndex len = CFStringGetLength(s);
    CFIndex maxBytes = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    std::string out((size_t)maxBytes, '\0');
    if (CFStringGetCString(s, out.data(), maxBytes, kCFStringEncodingUTF8)) {
        out.resize(std::strlen(out.c_str()));
        return out;
    }
    return {};
}

bool CfNumberToInt64(CFTypeRef ref, int64_t& out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt64Type, &out);
}

std::string GetStringProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    std::string s = CfStringToUtf8(ref);
    if (ref) CFRelease(ref);
    return s;
}

bool GetIntProp(io_registry_entry_t entry, CFStringRef key, int64_t& out) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    bool ok = CfNumberToInt64(ref, out);
    if (ref) CFRelease(ref);
    return ok;
}

std::string TrimAscii(std::string s) {
    size_t a = 0, b = s.size();
    while (a < b && std::isspace((unsigned char)s[a])) ++a;
    while (b > a && std::isspace((unsigned char)s[b - 1])) --b;
    return s.substr(a, b - a);
}

std::wstring TrimWide(std::wstring s) {
    size_t a = 0, b = s.size();
    while (a < b && std::iswspace(s[a])) ++a;
    while (b > a && std::iswspace(s[b - 1])) --b;
    return s.substr(a, b - a);
}

std::string Hex4Utf8(USHORT v) {
    char b[8];
    std::snprintf(b, sizeof(b), "%04x", (unsigned)v);
    return b;
}

std::string Hex2Utf8(int v) {
    char b[8];
    std::snprintf(b, sizeof(b), "%02x", v & 0xFF);
    return b;
}

std::string NormalizeHex12(const std::string& s) {
    std::string hex;
    hex.reserve(12);
    for (unsigned char ch : s) {
        if (std::isxdigit(ch)) hex.push_back((char)std::tolower(ch));
    }
    return hex.size() == 12 ? hex : std::string{};
}

std::string SanitizeToken(const std::string& s) {
    std::string out;
    out.reserve(s.size());
    for (unsigned char ch : s) {
        if (std::isalnum(ch) || ch == '-' || ch == '_') {
            out.push_back((char)std::tolower(ch));
            if (out.size() >= 32) break;
        }
    }
    return out;
}

int ExtractInterfaceNumber(io_service_t svc) {
    int64_t val = -1;
    if (GetIntProp(svc, CFSTR("bInterfaceNumber"), val)) return (int)val;

    io_registry_entry_t cur = svc;
    IOObjectRetain(cur);
    for (int depth = 0; depth < 6; ++depth) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
        IOObjectRelease(cur);
        if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) break;
        cur = parent;
        if (GetIntProp(cur, CFSTR("bInterfaceNumber"), val)) {
            IOObjectRelease(cur);
            return (int)val;
        }
        if (IOObjectConformsTo(cur, "IOUSBHostDevice") || IOObjectConformsTo(cur, "IOUSBDevice")) {
            IOObjectRelease(cur);
            break;
        }
    }
    return -1;
}

std::string ExtractBtAddrFromEntry(io_registry_entry_t entry) {
    for (CFStringRef key : { CFSTR("BD_ADDR"), CFSTR("DeviceAddress"), CFSTR("Address") }) {
        CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
        if (!ref) continue;
        std::string mac;
        if (CFGetTypeID(ref) == CFDataGetTypeID()) {
            CFDataRef d = static_cast<CFDataRef>(ref);
            if (CFDataGetLength(d) == 6) {
                const uint8_t* p = CFDataGetBytePtr(d);
                char buf[16];
                std::snprintf(buf, sizeof(buf), "%02x%02x%02x%02x%02x%02x",
                              p[0], p[1], p[2], p[3], p[4], p[5]);
                mac = buf;
            }
        } else if (CFGetTypeID(ref) == CFStringGetTypeID()) {
            mac = NormalizeHex12(CfStringToUtf8(ref));
        }
        CFRelease(ref);
        if (!mac.empty()) return mac;
    }
    return {};
}

std::string ExtractBtMac12(io_service_t svc, const std::string& physId, const std::string& serial) {
    if (auto m = NormalizeHex12(physId); !m.empty()) return m;
    if (auto m = NormalizeHex12(serial); !m.empty()) return m;
    if (auto m = ExtractBtAddrFromEntry(svc); !m.empty()) return m;

    io_registry_entry_t cur = svc;
    IOObjectRetain(cur);
    for (int depth = 0; depth < 5; ++depth) {
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
        IOObjectRelease(cur);
        if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) break;
        cur = parent;
        if (auto m = ExtractBtAddrFromEntry(cur); !m.empty()) {
            IOObjectRelease(cur);
            return m;
        }
    }
    return {};
}

// ---- Report descriptor parser -----------------------------------------------------------------

struct ReportInfo {
    int in = 0, out = 0, feat = 0;
    USHORT usagePage = 0, usage = 0;
};
using ReportBits = std::map<int, std::array<int, 3>>;  // report id -> {input, output, feature} bits

struct GlobalState {
    USHORT usagePage = 0;
    int reportSize = 0;
    int reportCount = 0;
    int reportId = 0;
};

uint32_t ItemData(const uint8_t* p, int n) {
    uint32_t v = 0;
    for (int i = 0; i < n; ++i) v |= ((uint32_t)p[i]) << (8 * i);
    return v;
}

void FinalizeCollection(ReportInfo& r, const ReportBits& bits) {
    for (const auto& [id, arr] : bits) {
        (void)id;
        // Drivers in src/drivers/ expect Windows HIDP_CAPS lengths (+1 byte for report ID,
        // including 0 when unnumbered) whenever a report direction has > 0 bits.
        if (arr[0] > 0) r.in = std::max(r.in, (arr[0] + 7) / 8 + 1);
        if (arr[1] > 0) r.out = std::max(r.out, (arr[1] + 7) / 8 + 1);
        if (arr[2] > 0) r.feat = std::max(r.feat, (arr[2] + 7) / 8 + 1);
    }
}

std::vector<ReportInfo> ParseReportDescriptor(const uint8_t* d, size_t n) {
    std::vector<ReportInfo> result;
    if (!d || n == 0) return result;

    GlobalState gs;
    std::vector<GlobalState> stack;
    std::optional<USHORT> pendingUsage;
    std::optional<USHORT> pendingUsagePage;
    ReportInfo cur;
    ReportBits bits;
    bool inApp = false;
    int depth = 0;

    auto flush = [&]() {
        FinalizeCollection(cur, bits);
        if (!bits.empty() || cur.usagePage != 0 || cur.usage != 0)
            result.push_back(cur);
        cur = ReportInfo{};
        bits.clear();
        inApp = false;
    };

    size_t i = 0;
    while (i < n) {
        uint8_t prefix = d[i++];
        if (prefix == 0xFE) {  // Long item
            if (i + 2 > n) break;
            uint8_t dataLen = d[i];
            if (i + 2 + (size_t)dataLen > n) break;
            i += 2 + (size_t)dataLen;
            continue;
        }
        int size = prefix & 0x03;
        if (size == 3) size = 4;
        if (i + (size_t)size > n) break;
        uint32_t data = ItemData(d + i, size);
        i += (size_t)size;

        int type = (prefix >> 2) & 0x03;  // 0 = Main, 1 = Global, 2 = Local
        int tag = (prefix >> 4) & 0x0F;

        if (type == 1) {  // Global
            switch (tag) {
                case 0: gs.usagePage = (USHORT)(data & 0xFFFF); break;
                case 7: gs.reportSize = (int)data; break;
                case 8: gs.reportId = (int)(data & 0xFF); break;
                case 9: gs.reportCount = (int)data; break;
                case 10: stack.push_back(gs); break;  // Push
                case 11:                              // Pop
                    if (!stack.empty()) {
                        gs = stack.back();
                        stack.pop_back();
                    }
                    break;
                default: break;
            }
        } else if (type == 2) {  // Local
            if (tag == 0) {      // Usage
                if (!pendingUsage.has_value()) {
                    pendingUsage = (USHORT)(data & 0xFFFF);
                    if (size == 4) pendingUsagePage = (USHORT)((data >> 16) & 0xFFFF);
                }
            } else if (tag == 1) {  // Usage Minimum
                if (!pendingUsage.has_value()) {
                    pendingUsage = (USHORT)(data & 0xFFFF);
                    if (size == 4) pendingUsagePage = (USHORT)((data >> 16) & 0xFFFF);
                }
            }
        } else if (type == 0) {  // Main
            if (tag == 0x0A) {   // Collection
                if (data == 1 && depth == 0) {
                    if (inApp) flush();
                    inApp = true;
                    cur = ReportInfo{};
                    cur.usagePage = pendingUsagePage.value_or(gs.usagePage);
                    cur.usage = pendingUsage.value_or(0);
                }
                ++depth;
            } else if (tag == 0x0C) {  // End Collection
                if (depth > 0) --depth;
                if (depth == 0 && inApp) flush();
            } else if (tag == 0x08 || tag == 0x09 || tag == 0x0B) {  // Input / Output / Feature
                int idx = (tag == 0x08) ? 0 : (tag == 0x09 ? 1 : 2);
                if (gs.reportSize > 0 && gs.reportCount > 0)
                    bits[gs.reportId][idx] += gs.reportSize * gs.reportCount;
            }
            pendingUsage.reset();
            pendingUsagePage.reset();
        }
    }

    if (inApp || !bits.empty()) flush();
    return result;
}

std::vector<HidColl> BuildCollectionsForService(io_service_t svc) {
    std::vector<HidColl> out;
    int64_t vid = 0, pid = 0, version = 0, locationId = 0;
    GetIntProp(svc, CFSTR(kIOHIDVendorIDKey), vid);
    GetIntProp(svc, CFSTR(kIOHIDProductIDKey), pid);
    GetIntProp(svc, CFSTR(kIOHIDVersionNumberKey), version);
    GetIntProp(svc, CFSTR(kIOHIDLocationIDKey), locationId);
    if (vid == 0 && pid == 0) return out;

    std::string product = TrimAscii(GetStringProp(svc, CFSTR(kIOHIDProductKey)));
    std::string transport = GetStringProp(svc, CFSTR(kIOHIDTransportKey));
    std::string serial = GetStringProp(svc, CFSTR(kIOHIDSerialNumberKey));
    std::string physId = GetStringProp(svc, CFSTR(kIOHIDPhysicalDeviceUniqueIDKey));

    bool isBle = (transport == "BluetoothLowEnergy");
    bool isBtClassic = (transport == "Bluetooth");
    if (!isBle && !isBtClassic && IOObjectConformsTo(svc, "IOBluetoothHIDDriver"))
        isBtClassic = true;
    bool isBt = isBle || isBtClassic;

    int iface = isBt ? -1 : ExtractInterfaceNumber(svc);

    std::string stableInst;
    if (isBt) {
        std::string mac = ExtractBtMac12(svc, physId, serial);
        if (!mac.empty()) stableInst = mac;
    }
    if (stableInst.empty() && locationId != 0) {
        char buf[16];
        std::snprintf(buf, sizeof(buf), "%08x", (uint32_t)locationId);
        stableInst = buf;
    }
    if (stableInst.empty()) stableInst = SanitizeToken(physId);
    if (stableInst.empty()) stableInst = SanitizeToken(serial);
    if (stableInst.empty()) stableInst = Hex4Utf8((USHORT)vid) + Hex4Utf8((USHORT)pid);

    const char* guid = isBle       ? "00001812-0000-1000-8000-00805f9b34fb"
                       : isBtClassic ? "00001124-0000-1000-8000-00805f9b34fb"
                                     : "4d1e55b2-f16f-11cf-88cb-001111000030";

    std::vector<ReportInfo> infos;
    CFTypeRef descRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDReportDescriptorKey), kCFAllocatorDefault, 0);
    if (descRef && CFGetTypeID(descRef) == CFDataGetTypeID()) {
        CFDataRef data = static_cast<CFDataRef>(descRef);
        const uint8_t* bytes = CFDataGetBytePtr(data);
        CFIndex len = CFDataGetLength(data);
        if (bytes && len > 0) infos = ParseReportDescriptor(bytes, (size_t)len);
    }
    if (descRef) CFRelease(descRef);

    if (infos.empty()) {
        ReportInfo fb;
        int64_t up = 0, u = 0, maxIn = 0, maxOut = 0, maxFeat = 0;
        GetIntProp(svc, CFSTR(kIOHIDPrimaryUsagePageKey), up);
        GetIntProp(svc, CFSTR(kIOHIDPrimaryUsageKey), u);
        GetIntProp(svc, CFSTR(kIOHIDMaxInputReportSizeKey), maxIn);
        GetIntProp(svc, CFSTR(kIOHIDMaxOutputReportSizeKey), maxOut);
        GetIntProp(svc, CFSTR(kIOHIDMaxFeatureReportSizeKey), maxFeat);
        fb.usagePage = (USHORT)up;
        fb.usage = (USHORT)u;
        fb.in = maxIn > 0 ? (int)maxIn : 0;
        fb.out = maxOut > 0 ? (int)maxOut : 0;
        fb.feat = maxFeat > 0 ? (int)maxFeat : 0;
        infos.push_back(fb);
    }

    std::wstring wProduct = TrimWide(Utf8ToWide(product));
    std::string hwBase = "vid_" + Hex4Utf8((USHORT)vid) + "&pid_" + Hex4Utf8((USHORT)pid);
    if (!isBt && iface >= 0) hwBase += "&mi_" + Hex2Utf8(iface);

    for (size_t idx = 0; idx < infos.size(); ++idx) {
        const ReportInfo& info = infos[idx];
        HidColl col;
        col.vid = (USHORT)vid;
        col.pid = (USHORT)pid;
        col.version = (USHORT)version;
        col.iface = iface;
        col.product = wProduct;
        col.caps.UsagePage = info.usagePage;
        col.caps.Usage = info.usage;
        col.caps.InputReportByteLength = (USHORT)std::max(0, info.in);
        col.caps.OutputReportByteLength = (USHORT)std::max(0, info.out);
        col.caps.FeatureReportByteLength = (USHORT)std::max(0, info.feat);

        char colTag[16], idxTag[16];
        std::snprintf(colTag, sizeof(colTag), "&col%02zu", idx + 1);
        std::snprintf(idxTag, sizeof(idxTag), "&%04zx", idx);
        std::string path = "\\\\?\\hid#" + hwBase + colTag + "#" + stableInst + idxTag + "#{" + guid + "}";
        col.path = Utf8ToWide(path);
        out.push_back(std::move(col));
    }
    return out;
}

bool EqualPathIgnoreCase(const std::wstring& a, const std::wstring& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        if (std::towlower(a[i]) != std::towlower(b[i])) return false;
    }
    return true;
}

// ---- Shared CFRunLoop with permanent keepalive source -------------------------------------------

class MacHidRunLoop {
public:
    static MacHidRunLoop& Instance() {
        // Intentionally leaked so static driver objects (e.g. nuphy_halo96 Receiver) can close
        // cleanly during process teardown without static-destruction-order issues.
        static MacHidRunLoop* inst = new MacHidRunLoop();
        return *inst;
    }

    CFRunLoopRef Loop() {
        std::unique_lock<std::mutex> lk(mu_);
        cv_.wait(lk, [this] { return ready_; });
        return loop_;
    }

    bool IsOnRunLoopThread() const {
        return std::this_thread::get_id() == tid_;
    }

    template <class Fn>
    void RunSync(Fn&& fn) {
        CFRunLoopRef rl = Loop();
        if (!rl) return;
        if (IsOnRunLoopThread()) {
            fn(rl);
            return;
        }
        struct SyncState {
            std::mutex mu;
            std::condition_variable cv;
            bool done = false;
        } state;
        SyncState* sp = &state;
        CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
            fn(rl);
            std::lock_guard<std::mutex> lk(sp->mu);
            sp->done = true;
            sp->cv.notify_one();
        });
        CFRunLoopWakeUp(rl);
        std::unique_lock<std::mutex> lk(state.mu);
        state.cv.wait(lk, [&] { return state.done; });
    }

private:
    MacHidRunLoop() {
        thread_ = std::thread([this] { ThreadMain(); });
    }

    void ThreadMain() {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRetain(rl);
        CFRunLoopSourceContext ctx{};
        ctx.version = 0;
        CFRunLoopSourceRef keepalive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &ctx);
        CFRunLoopAddSource(rl, keepalive, kCFRunLoopDefaultMode);
        {
            std::lock_guard<std::mutex> lk(mu_);
            loop_ = rl;
            tid_ = std::this_thread::get_id();
            ready_ = true;
        }
        cv_.notify_all();
        CFRunLoopRun();
        CFRunLoopRemoveSource(rl, keepalive, kCFRunLoopDefaultMode);
        CFRelease(keepalive);
        CFRelease(rl);
    }

    std::mutex mu_;
    std::condition_variable cv_;
    bool ready_ = false;
    CFRunLoopRef loop_ = nullptr;
    std::thread::id tid_{};
    std::thread thread_;
};

// ---- HidDev session state ---------------------------------------------------------------------

constexpr size_t kMaxQueuedReports = 256;

struct MacHidSession {
    IOHIDDeviceRef dev = nullptr;
    std::mutex devMu;
    bool featureOnly = false;
    bool scheduled = false;
    std::atomic<bool> closed{ false };

    std::vector<uint8_t> cbBuf;
    std::mutex queueMu;
    std::condition_variable cv;
    std::deque<std::vector<BYTE>> queue;
};

void InputReportCallback(void* context, IOReturn result, void*, IOHIDReportType type,
                         uint32_t reportID, uint8_t* report, CFIndex reportLength) {
    auto* s = static_cast<MacHidSession*>(context);
    if (!s || s->closed.load(std::memory_order_acquire)) return;
    if (result != kIOReturnSuccess || type != kIOHIDReportTypeInput || !report || reportLength <= 0) return;

    std::vector<BYTE> pkt;
    if (reportID == 0) {
        // Unnumbered report: push payload directly without a leading 0 byte.
        pkt.assign(report, report + reportLength);
    } else {
        // Numbered report: ensure pkt[0] == (BYTE)reportID.
        const BYTE rid = (BYTE)(reportID & 0xFF);
        if (report[0] == rid) {
            pkt.assign(report, report + reportLength);
        } else {
            pkt.reserve((size_t)reportLength + 1);
            pkt.push_back(rid);
            pkt.insert(pkt.end(), report, report + reportLength);
        }
    }

    {
        std::lock_guard<std::mutex> lk(s->queueMu);
        if (s->closed.load(std::memory_order_relaxed)) return;
        if (s->queue.size() >= kMaxQueuedReports) s->queue.pop_front();
        s->queue.push_back(std::move(pkt));
    }
    s->cv.notify_one();
}

std::shared_ptr<MacHidSession> AcquireSession(void* impl) {
    if (!impl) return nullptr;
    return *static_cast<std::shared_ptr<MacHidSession>*>(impl);
}

IOHIDDeviceRef FindAndCreateDevice(const HidColl& target) {
    io_iterator_t iter = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iter);
    if (kr != KERN_SUCCESS || iter == IO_OBJECT_NULL) return nullptr;

    io_service_t exactSvc = IO_OBJECT_NULL;
    io_service_t fallbackSvc = IO_OBJECT_NULL;
    io_service_t svc = IO_OBJECT_NULL;

    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        auto cols = BuildCollectionsForService(svc);
        bool matchedExact = false;
        for (const auto& col : cols) {
            if (!target.path.empty() && EqualPathIgnoreCase(col.path, target.path)) {
                exactSvc = svc;
                IOObjectRetain(exactSvc);
                matchedExact = true;
                break;
            }
            if (fallbackSvc == IO_OBJECT_NULL &&
                col.vid == target.vid && col.pid == target.pid &&
                (target.iface < 0 || col.iface == target.iface) &&
                col.page() == target.page() && col.usage() == target.usage()) {
                fallbackSvc = svc;
                IOObjectRetain(fallbackSvc);
            }
        }
        IOObjectRelease(svc);
        if (matchedExact) break;
    }
    IOObjectRelease(iter);

    io_service_t chosen = exactSvc != IO_OBJECT_NULL ? exactSvc : fallbackSvc;
    IOHIDDeviceRef dev = chosen != IO_OBJECT_NULL ? IOHIDDeviceCreate(kCFAllocatorDefault, chosen) : nullptr;
    if (exactSvc != IO_OBJECT_NULL) IOObjectRelease(exactSvc);
    if (fallbackSvc != IO_OBJECT_NULL) IOObjectRelease(fallbackSvc);
    return dev;
}

bool OpenInternal(const HidColl& c, bool featureOnly, HidColl& outColl, void*& outImpl) {
    outColl = c;
    IOHIDDeviceRef dev = FindAndCreateDevice(c);
    if (!dev) return false;

    IOReturn kr = IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone);
    if (kr != kIOReturnSuccess) {
        CFRelease(dev);
        return false;
    }

    auto session = std::make_shared<MacHidSession>();
    session->dev = dev;
    session->featureOnly = featureOnly;

    if (!featureOnly) {
        int64_t maxIn = 0;
        CFTypeRef maxInRef = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDMaxInputReportSizeKey));
        CfNumberToInt64(maxInRef, maxIn);
        size_t bufSize = std::max<size_t>({ (size_t)c.inLen(), (size_t)std::max<int64_t>(0, maxIn), 64 });
        session->cbBuf.assign(bufSize, 0);

        MacHidRunLoop::Instance().RunSync([&](CFRunLoopRef rl) {
            IOHIDDeviceScheduleWithRunLoop(dev, rl, kCFRunLoopDefaultMode);
            IOHIDDeviceRegisterInputReportCallback(
                dev, session->cbBuf.data(), (CFIndex)session->cbBuf.size(), &InputReportCallback, session.get());
            session->scheduled = true;
        });
    }

    outImpl = new std::shared_ptr<MacHidSession>(std::move(session));
    return true;
}

void NormalizeReturnedReport(BYTE reportId, CFIndex returnedLen, std::vector<BYTE>& out) {
    if (out.empty()) return;
    if (reportId == 0) {
        out[0] = 0;
    } else if (returnedLen <= 0 || out[0] != reportId) {
        size_t payloadLen = std::min<size_t>((size_t)std::max<CFIndex>(0, returnedLen), out.size() - 1);
        if (payloadLen > 0) std::memmove(out.data() + 1, out.data(), payloadLen);
        out[0] = reportId;
    }
}

}  // namespace

// ---- EnumHid ----------------------------------------------------------------------------------

std::vector<HidColl> EnumHid() {
    std::vector<HidColl> out;
    io_iterator_t iter = IO_OBJECT_NULL;
    kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iter);
    if (kr != KERN_SUCCESS || iter == IO_OBJECT_NULL) return out;

    io_service_t svc = IO_OBJECT_NULL;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        auto cols = BuildCollectionsForService(svc);
        for (auto& col : cols) out.push_back(std::move(col));
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return out;
}

// ---- HidDev -----------------------------------------------------------------------------------

bool HidDev::Open(const HidColl& c) {
    Close();
    return OpenInternal(c, false, c_, impl_);
}

bool HidDev::OpenReadOnly(const HidColl& c) {
    Close();
    return OpenInternal(c, false, c_, impl_);
}

bool HidDev::OpenFeatureOnly(const HidColl& c) {
    Close();
    return OpenInternal(c, true, c_, impl_);
}

void HidDev::Close() {
    fd_ = -1;
    if (!impl_) return;
    auto* holder = static_cast<std::shared_ptr<MacHidSession>*>(impl_);
    impl_ = nullptr;
    std::shared_ptr<MacHidSession> session = std::move(*holder);
    delete holder;
    if (!session) return;

    session->closed.store(true, std::memory_order_release);
    session->cv.notify_all();

    if (session->scheduled) {
        MacHidRunLoop::Instance().RunSync([&](CFRunLoopRef rl) {
            if (session->dev && session->scheduled) {
                IOHIDDeviceRegisterInputReportCallback(
                    session->dev, session->cbBuf.data(), (CFIndex)session->cbBuf.size(), nullptr, nullptr);
                IOHIDDeviceUnscheduleFromRunLoop(session->dev, rl, kCFRunLoopDefaultMode);
                session->scheduled = false;
            }
        });
    }

    std::lock_guard<std::mutex> lk(session->devMu);
    if (session->dev) {
        IOHIDDeviceClose(session->dev, kIOHIDOptionsTypeNone);
        CFRelease(session->dev);
        session->dev = nullptr;
    }
}

bool HidDev::Write(const std::vector<BYTE>& data, int timeoutMs) {
    (void)timeoutMs;
    auto session = AcquireSession(impl_);
    if (!session || session->featureOnly || !c_.outLen() || data.empty()) return false;

    std::vector<BYTE> buf(c_.outLen(), 0);
    std::memcpy(buf.data(), data.data(), std::min(buf.size(), data.size()));
    BYTE reportId = buf[0];
    const BYTE* ptr = buf.data() + (reportId == 0 ? 1 : 0);
    CFIndex len = (CFIndex)(buf.size() - (reportId == 0 ? 1 : 0));

    std::lock_guard<std::mutex> lk(session->devMu);
    if (!session->dev || session->closed.load(std::memory_order_acquire)) return false;
    IOReturn kr = IOHIDDeviceSetReport(session->dev, kIOHIDReportTypeOutput, reportId, ptr, len);
    return kr == kIOReturnSuccess;
}

int HidDev::Read(std::vector<BYTE>& buf, int timeoutMs) {
    auto session = AcquireSession(impl_);
    if (!session || session->featureOnly || !c_.inLen()) return -1;

    std::unique_lock<std::mutex> lk(session->queueMu);
    if (session->queue.empty() && !session->closed.load(std::memory_order_acquire) && timeoutMs > 0) {
        session->cv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&] {
            return session->closed.load(std::memory_order_acquire) || !session->queue.empty();
        });
    }
    if (session->queue.empty()) return -1;
    buf = std::move(session->queue.front());
    session->queue.pop_front();
    return (int)buf.size();
}

int HidDev::WriteAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs,
                         bool* writeSucceeded) {
    if (writeSucceeded) *writeSucceeded = false;
    if (!ok() || !c_.inLen() || !c_.outLen() || data.empty() || timeoutMs <= 0) return -1;
    if (!Write(data, timeoutMs)) return -1;
    if (writeSucceeded) *writeSucceeded = true;
    return Read(buf, timeoutMs);
}

int HidDev::SetOutputAndRead(const std::vector<BYTE>& data, std::vector<BYTE>& buf, int timeoutMs) {
    if (!ok() || !c_.inLen() || !c_.outLen() || data.empty() || timeoutMs <= 0) return -1;
    if (!Write(data, timeoutMs)) return -1;
    return Read(buf, timeoutMs);
}

void HidDev::Flush() {
    auto session = AcquireSession(impl_);
    if (!session) return;
    std::lock_guard<std::mutex> lk(session->queueMu);
    session->queue.clear();
}

bool HidDev::SetFeature(const std::vector<BYTE>& data) {
    auto session = AcquireSession(impl_);
    if (!session || !c_.featLen() || data.empty()) return false;

    std::vector<BYTE> buf(c_.featLen(), 0);
    std::memcpy(buf.data(), data.data(), std::min(buf.size(), data.size()));
    BYTE reportId = buf[0];
    const BYTE* ptr = buf.data() + (reportId == 0 ? 1 : 0);
    CFIndex len = (CFIndex)(buf.size() - (reportId == 0 ? 1 : 0));

    std::lock_guard<std::mutex> lk(session->devMu);
    if (!session->dev || session->closed.load(std::memory_order_acquire)) return false;
    IOReturn kr = IOHIDDeviceSetReport(session->dev, kIOHIDReportTypeFeature, reportId, ptr, len);
    return kr == kIOReturnSuccess;
}

bool HidDev::GetFeature(BYTE reportId, std::vector<BYTE>& out) {
    auto session = AcquireSession(impl_);
    if (!session || !c_.featLen()) return false;

    out.assign(std::max<size_t>(c_.featLen(), 1), 0);
    BYTE* ptr = out.data() + (reportId == 0 ? 1 : 0);
    CFIndex len = (CFIndex)(out.size() - (reportId == 0 ? 1 : 0));

    {
        std::lock_guard<std::mutex> lk(session->devMu);
        if (!session->dev || session->closed.load(std::memory_order_acquire)) return false;
        IOReturn kr = IOHIDDeviceGetReport(session->dev, kIOHIDReportTypeFeature, reportId, ptr, &len);
        if (kr != kIOReturnSuccess) return false;
    }

    NormalizeReturnedReport(reportId, len, out);
    return true;
}

bool HidDev::GetFeatureByte(BYTE reportId, BYTE& value) {
    if (!ok() || !reportId || c_.featLen() < 2) return false;
    std::vector<BYTE> out;
    if (!GetFeature(reportId, out) || out.size() < 2 || out[0] != reportId) return false;
    value = out[1];
    return true;
}

bool HidDev::GetInputReport(BYTE reportId, std::vector<BYTE>& out) {
    auto session = AcquireSession(impl_);
    if (!session || !c_.inLen()) return false;

    out.assign(std::max<size_t>(c_.inLen(), 1), 0);
    BYTE* ptr = out.data() + (reportId == 0 ? 1 : 0);
    CFIndex len = (CFIndex)(out.size() - (reportId == 0 ? 1 : 0));

    IOReturn kr = kIOReturnError;
    {
        std::lock_guard<std::mutex> lk(session->devMu);
        if (!session->dev || session->closed.load(std::memory_order_acquire)) return false;
        kr = IOHIDDeviceGetReport(session->dev, kIOHIDReportTypeInput, reportId, ptr, &len);
    }
    if (kr == kIOReturnUnsupported) {
        return !session->featureOnly && Read(out, 50) > 0;
    }
    if (kr != kIOReturnSuccess) return false;

    NormalizeReturnedReport(reportId, len, out);
    return true;
}

// ---- Helpers & Container ID -------------------------------------------------------------------

std::wstring HidProduct(const HidColl& c) { return c.product; }

std::wstring Hex4(USHORT v) {
    wchar_t b[8];
    swprintf(b, 8, L"%04X", v);
    return b;
}

int Clamp100(int v) { return v < 0 ? 0 : (v > 100 ? 100 : v); }

int MapTo100(int v, int lo, int hi) {
    if (hi <= lo) return Clamp100(v);
    return Clamp100((v - lo) * 100 / (hi - lo));
}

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
    if (has(L"controller") || has(L"gamepad") || has(L"xbox") || has(L"dualsense") ||
        has(L"dualshock") || has(L"joy-con"))
        return DeviceKind::Gamepad;
    if (has(L"head") || has(L"buds") || has(L"pods") || has(L"ear") || has(L"wh-") || has(L"wf-") ||
        has(L"audio") || has(L"speaker") || has(L"arctis") || has(L"cloud") || has(L"void") ||
        has(L"virtuoso"))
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

    std::wstring hw = p.substr(a + 1, b - a - 1);
    size_t col = hw.find(L"&col");
    if (col != std::wstring::npos) hw.erase(col, 6);
    return hw + L"#" + inst;
}

std::wstring DumpMacosExtras() {
    std::wostringstream out;

    // 1. USB devices via IOKit (including non-HID USB dongles / audio / serial).
    out << L"\nUSB devices (IOKit):\n";
    for (const char* cls : { "IOUSBHostDevice", "IOUSBDevice" }) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) != KERN_SUCCESS ||
            iter == IO_OBJECT_NULL)
            continue;
        std::set<uint64_t> seenReg;
        io_service_t svc = IO_OBJECT_NULL;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            uint64_t regId = 0;
            IORegistryEntryGetRegistryEntryID(svc, &regId);
            if (seenReg.insert(regId).second) {
                int64_t vid = 0, pid = 0, loc = 0;
                GetIntProp(svc, CFSTR("idVendor"), vid);
                GetIntProp(svc, CFSTR("idProduct"), pid);
                GetIntProp(svc, CFSTR("locationID"), loc);
                if (vid || pid) {
                    std::string name = TrimAscii(GetStringProp(svc, CFSTR("USB Product Name")));
                    if (name.empty()) name = TrimAscii(GetStringProp(svc, CFSTR("kUSBProductString")));
                    wchar_t line[128];
                    swprintf(line, 128, L"  %04X:%04X  loc=%08X  ", (unsigned)vid, (unsigned)pid, (unsigned)loc);
                    out << line << Utf8ToWide(name) << L"\n";
                }
            }
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
        if (!seenReg.empty()) break;
    }

    // 2. Serial ports (IOSerialBSDClient).
    out << L"\nSerial ports (IOSerialBSDClient):\n";
    {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOSerialBSDClient"), &iter) == KERN_SUCCESS &&
            iter != IO_OBJECT_NULL) {
            io_service_t svc = IO_OBJECT_NULL;
            while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
                std::string callout = GetStringProp(svc, CFSTR("IOCalloutDevice"));
                std::string ttyName = GetStringProp(svc, CFSTR("IOTTYDevice"));
                if (!callout.empty())
                    out << L"  " << Utf8ToWide(callout) << L" (" << Utf8ToWide(ttyName) << L")\n";
                IOObjectRelease(svc);
            }
            IOObjectRelease(iter);
        }
    }

    return out.str();
}

#endif  // __APPLE__

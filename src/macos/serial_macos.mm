#ifdef __APPLE__

#import "audio_macos.h"
#import "storage_macos.h"
#include "../device_prefs.h"
#include "../drivers/drivers.h"
#include "../drivers/g435_estimate.h"
#include "../drivers/logitech_g435_0acb.h"
#include "../drivers/logitech_g435_0adf.h"
#include "../drivers/sony_inzone_protocol.h"

#import <AppKit/AppKit.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>
#import <IOBluetooth/objc/IOBluetoothHostController.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/ps/IOPSKeys.h>
#import <IOKit/ps/IOPowerSources.h>
#import <IOKit/serial/IOSerialKeys.h>
#import <IOKit/serial/ioss.h>

#include <algorithm>
#include <cctype>
#include <cstring>
#include <ctime>
#include <cwctype>
#include <fcntl.h>
#include <map>
#include <poll.h>
#include <string>
#include <sys/file.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <unistd.h>
#include <vector>

namespace {

// ---- CoreFoundation / IORegistry Helpers ------------------------------------------------------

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

int GetIntProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    int64_t val = -1;
    bool ok = CfNumberToInt64(ref, val);
    if (ref) CFRelease(ref);
    return ok ? (int)val : -1;
}

std::string GetStrProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    std::string s = CfStringToUtf8(ref);
    if (ref) CFRelease(ref);
    return s;
}

bool GetBoolProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    bool val = false;
    if (ref) {
        if (CFGetTypeID(ref) == CFBooleanGetTypeID()) val = CFBooleanGetValue(static_cast<CFBooleanRef>(ref));
        else if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
            int64_t n = 0;
            if (CfNumberToInt64(ref, n)) val = (n != 0);
        }
        CFRelease(ref);
    }
    return val;
}

// ---- IOSerialBSDClient Discovery & POSIX termios Transport ------------------------------------

struct SerialMatch {
    std::string calloutPath;
    USHORT vid = 0;
    USHORT pid = 0;
};

bool FindParentUsbIds(io_service_t svc, USHORT& outVid, USHORT& outPid) {
    io_registry_entry_t cur = svc;
    IOObjectRetain(cur);
    for (int depth = 0; depth < 10; ++depth) {
        int vid = GetIntProp(cur, CFSTR("idVendor"));
        int pid = GetIntProp(cur, CFSTR("idProduct"));
        if (vid > 0 && pid > 0) {
            outVid = (USHORT)vid;
            outPid = (USHORT)pid;
            IOObjectRelease(cur);
            return true;
        }
        io_registry_entry_t parent = IO_OBJECT_NULL;
        kern_return_t kr = IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent);
        IOObjectRelease(cur);
        if (kr != KERN_SUCCESS || parent == IO_OBJECT_NULL) break;
        cur = parent;
    }
    return false;
}

std::vector<SerialMatch> FindUsbSerialPorts(USHORT targetVid, const std::vector<USHORT>& targetPids) {
    std::vector<SerialMatch> out;
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOSerialBSDServiceValue), &iter) != KERN_SUCCESS ||
        iter == IO_OBJECT_NULL)
        return out;

    io_service_t svc = IO_OBJECT_NULL;
    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        std::string callout = GetStrProp(svc, CFSTR(kIOCalloutDeviceKey));
        if (!callout.empty()) {
            USHORT vid = 0, pid = 0;
            if (FindParentUsbIds(svc, vid, pid) && vid == targetVid) {
                if (std::find(targetPids.begin(), targetPids.end(), pid) != targetPids.end()) {
                    out.push_back({ callout, vid, pid });
                }
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);
    return out;
}

class MacSerialPort {
public:
    MacSerialPort(const std::string& path, unsigned baud, bool setDtrRts = true) {
        fd_ = ::open(path.c_str(), O_RDWR | O_NOCTTY | O_NONBLOCK);
        if (fd_ < 0) return;

        // Avoid stepping on a vendor app (ATK HUB, Razer Synapse, Sony INZONE Hub) holding the port.
        if (::flock(fd_, LOCK_EX | LOCK_NB) != 0 || ::ioctl(fd_, TIOCEXCL) != 0) {
            Close();
            return;
        }

        struct termios tio{};
        if (::tcgetattr(fd_, &tio) != 0) {
            Close();
            return;
        }
        ::cfmakeraw(&tio);
        tio.c_cflag |= (CLOCAL | CREAD);
        tio.c_cflag &= ~(PARENB | CSTOPB | CSIZE | CRTSCTS);
        tio.c_cflag |= CS8;
        tio.c_cc[VMIN] = 0;
        tio.c_cc[VTIME] = 0;

        speed_t stdBaud = (baud <= 230400) ? (speed_t)baud : B115200;
        ::cfsetispeed(&tio, stdBaud);
        ::cfsetospeed(&tio, stdBaud);
        if (::tcsetattr(fd_, TCSANOW, &tio) != 0) {
            Close();
            return;
        }
        if (baud > 230400) {
            speed_t custom = (speed_t)baud;
            if (::ioctl(fd_, IOSSIOSPEED, &custom) != 0) {
                Close();
                return;
            }
        }

        if (setDtrRts) {
            int bits = TIOCM_DTR | TIOCM_RTS;
            ::ioctl(fd_, TIOCMBIS, &bits);
        }
        ::tcflush(fd_, TCIOFLUSH);
    }

    ~MacSerialPort() { Close(); }
    MacSerialPort(const MacSerialPort&) = delete;
    MacSerialPort& operator=(const MacSerialPort&) = delete;

    bool ok() const { return fd_ >= 0; }

    bool WriteAll(const BYTE* data, size_t len, int timeoutMs = 300) {
        if (fd_ < 0 || !data || !len) return false;
        size_t off = 0;
        ULONGLONG deadline = GetTickCount64() + (ULONGLONG)timeoutMs;
        while (off < len) {
            ULONGLONG now = GetTickCount64();
            if (now >= deadline) return false;
            struct pollfd pfd{ fd_, POLLOUT, 0 };
            int r = ::poll(&pfd, 1, (int)(deadline - now));
            if (r <= 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) return false;
            ssize_t n = ::write(fd_, data + off, len - off);
            if (n > 0) off += (size_t)n;
            else if (errno != EAGAIN && errno != EWOULDBLOCK) return false;
        }
        return true;
    }

    int ReadChunk(BYTE* buf, size_t cap, int timeoutMs) {
        if (fd_ < 0 || !buf || !cap) return -1;
        struct pollfd pfd{ fd_, POLLIN, 0 };
        int r = ::poll(&pfd, 1, std::max(0, timeoutMs));
        if (r < 0 || (pfd.revents & (POLLERR | POLLHUP | POLLNVAL))) return -1;
        if (r == 0) return 0;
        ssize_t n = ::read(fd_, buf, cap);
        if (n < 0) return (errno == EAGAIN || errno == EWOULDBLOCK) ? 0 : -1;
        return (int)n;
    }

    void Close() {
        if (fd_ >= 0) {
            ::ioctl(fd_, TIOCNXCL);
            ::flock(fd_, LOCK_UN);
            ::close(fd_);
            fd_ = -1;
        }
    }

private:
    int fd_ = -1;
};

// ---- Razer Synapse Check ----------------------------------------------------------------------

bool SynapseRunning() {
    @autoreleasepool {
        for (NSRunningApplication* app in [[NSWorkspace sharedWorkspace] runningApplications]) {
            NSString* name = app.localizedName;
            NSString* bid = app.bundleIdentifier;
            if (name && [[name lowercaseString] hasPrefix:@"razer synapse"]) return true;
            if (bid && [[bid lowercaseString] containsString:@"com.razer.synapse"]) return true;
        }
    }
    return false;
}

bool FindKrakenStatus(const std::vector<BYTE>& buf, int& level, bool& charging) {
    size_t i = 0;
    while (i < buf.size()) {
        if (buf[i] != 0x04) { ++i; continue; }
        if (i + 2 >= buf.size()) return false;
        size_t end = i + 3 + buf[i + 2];
        if (end > buf.size()) return false;
        const BYTE* p = buf.data() + i;
        if (end - i >= 14 && p[1] == 0x0E && p[2] == 0x1C && p[3] == 0x01 && p[4] == 0xF3 && p[5] == 0xFF &&
            p[7] == 0x02 && p[8] == 0x20 && p[9] == 0x24 && p[13] <= 100) {
            level = p[13];
            charging = (p[10] & 0x04) != 0;
            return true;
        }
        i = end;
    }
    return false;
}

// ---- Sony INZONE Helpers ----------------------------------------------------------------------

USHORT NextInzoneTid() {
    static USHORT tid = 1;
    if (++tid <= 1) tid = 2;
    return tid;
}

bool IsInzoneBatteryReply(const SonyHci::Event& e, USHORT tid) {
    if (e.id != SonyHci::kBatteryInfo || e.tid != tid || e.payload.size() < 2) return false;
    return e.type == SonyHci::kRet || e.type == SonyHci::kNotifyActive;
}

// ---- Logitech G435 (046D:0ACB) Helpers --------------------------------------------------------

int WaitG435Ack(HidDev& d) {
    ULONGLONG end = GetTickCount64() + 800;
    std::vector<BYTE> r;
    for (;;) {
        int left = (int)((LONGLONG)end - (LONGLONG)GetTickCount64());
        if (left <= 0) return -1;
        if (d.Read(r, std::min(left, 100)) < 0) continue;
        int ack = G435Acb::ParseAck(r.data(), r.size());
        if (ack >= 0) return ack;
    }
}

bool BridgeG435(HidDev& d, const std::vector<BYTE>& msg) {
    d.Flush();
    return d.Write(msg) && WaitG435Ack(d) >= 0;
}

struct G435Session {
    HidDev& d;
    BYTE seq = 1;
    ~G435Session() { BridgeG435(d, G435Acb::Leave()); }

    template <class Parse>
    int Query(BYTE cat, BYTE len, std::initializer_list<BYTE> payload, Parse parse) {
        auto pa = G435Acb::Pa(cat, seq, len, payload);
        seq = G435Acb::NextSeq(seq);
        if (!BridgeG435(d, G435Acb::Send(pa))) return -1;
        ULONGLONG end = GetTickCount64() + 1500;
        std::vector<BYTE> r;
        while (GetTickCount64() < end) {
            if (!d.GetFeature(G435Acb::kReportId, r)) return -1;
            if (G435Acb::IsEmpty(r.data(), r.size())) {
                Sleep(30);
                continue;
            }
            int v = parse(r);
            if (v >= 0) return v;
        }
        return -1;
    }

    int Battery() {
        return Query(G435Acb::kCatOta, 1, { 0x00, 0x31 },
                     [](const std::vector<BYTE>& r) { return G435Acb::ParseBatteryRaw(r.data(), r.size()); });
    }
};

enum class G435Result { Ok, Off, Failed };

G435Result ReadG435Millivolts(HidDev& d, int& mv) {
    d.Flush();
    if (!d.Write(G435Acb::Enter())) return G435Result::Failed;
    G435Session s{ d };
    if (WaitG435Ack(d) < 0) return G435Result::Failed;
    std::vector<BYTE> r;
    for (int i = 0; i < 16 && d.GetFeature(G435Acb::kReportId, r) && !G435Acb::IsEmpty(r.data(), r.size()); ++i) {}

    int connected = s.Query(G435Acb::kCatWireless, 1, { G435Acb::kGetConnect }, [](const std::vector<BYTE>& rep) {
        return G435Acb::ParseRemoteValue(rep.data(), rep.size(), G435Acb::kGetConnect);
    });
    if (connected == 0) return G435Result::Off;

    mv = s.Battery();
    if (G435Acb::IsBatteryMv(mv)) return G435Result::Ok;
    s.Query(G435Acb::kCatWireless, 2, { G435Acb::kSetMode, 0x01 }, [](const std::vector<BYTE>&) { return 0; });
    mv = s.Battery();
    return G435Acb::IsBatteryMv(mv) ? G435Result::Ok : G435Result::Failed;
}

// ---- Logitech G435 Jieli (4C4A:4155) Helpers --------------------------------------------------

std::wstring LowerWide(std::wstring s) {
    for (auto& ch : s) ch = (wchar_t)std::towlower(ch);
    return s;
}

bool IsG435Name(const std::wstring& name) {
    std::wstring low = LowerWide(name);
    for (size_t pos = 0; (pos = low.find(L"g435", pos)) != std::wstring::npos; pos += 4) {
        bool left = pos == 0 || !std::iswalnum(low[pos - 1]);
        bool right = pos + 4 >= low.size() || !std::iswalnum(low[pos + 4]);
        if (left && right) return true;
    }
    return false;
}

struct G435BluetoothInfo {
    bool connected = false;
    int percent = -1;
};

G435BluetoothInfo QueryG435Bluetooth() {
    G435BluetoothInfo out;
    @autoreleasepool {
        @try {
            IOBluetoothHostController* hc = [IOBluetoothHostController defaultController];
            if (hc && hc.powerState == kBluetoothHCIPowerStateON) {
                for (id item in [IOBluetoothDevice pairedDevices]) {
                    if (![item isKindOfClass:[IOBluetoothDevice class]]) continue;
                    IOBluetoothDevice* dev = (IOBluetoothDevice*)item;
                    if (!dev.name) continue;
                    std::wstring name = Utf8ToWide([dev.name UTF8String]);
                    if (IsG435Name(name) && [dev isConnected]) {
                        out.connected = true;
                        break;
                    }
                }
            }
        } @catch (NSException*) {
        }
    }

    for (const char* cls : { "AppleDeviceManagementHIDEventService", "IOBluetoothHIDDriver", "IOHIDDevice" }) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) != KERN_SUCCESS ||
            iter == IO_OBJECT_NULL)
            continue;
        io_service_t svc = IO_OBJECT_NULL;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            std::wstring tr = Utf8ToWide(GetStrProp(svc, CFSTR("Transport")));
            if (tr == L"Bluetooth" || tr == L"BluetoothLowEnergy" ||
                IOObjectConformsTo(svc, "IOBluetoothHIDDriver")) {
                std::wstring prod = Utf8ToWide(GetStrProp(svc, CFSTR("Product")));
                if (IsG435Name(prod)) {
                    out.connected = true;
                    int pct = GetIntProp(svc, CFSTR("BatteryPercentSingle"));
                    if (pct < 0) pct = GetIntProp(svc, CFSTR("BatteryPercent"));
                    if (pct >= 0 && pct <= 100) out.percent = pct;
                }
            }
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
    }
    return out;
}

g435::State LoadG435State() {
    g435::State st;
    int real = macos_prefs::GetInt("G435LastReal", -1);
    if (real >= 0 && real <= 100) st.lastReal = real;
    st.usageSec = (std::uint64_t)std::max<int64_t>(0, macos_prefs::GetInt64("G435UsageSec", 0));
    int rate = macos_prefs::GetInt("G435RateMilli", 0);
    if (rate >= g435::kMinRateMilli && rate <= g435::kMaxRateMilli) st.rateMilli = rate;
    return st;
}

void SaveG435State(const g435::State& st) {
    macos_prefs::SetInt("G435LastReal", st.lastReal);
    macos_prefs::SetInt64("G435UsageSec", (int64_t)st.usageSec);
    macos_prefs::SetInt("G435RateMilli", st.rateMilli);
}

// ---- HidBatteryClass (QCY H3 Pro 3654:4A55) Helpers ------------------------------------------

bool ReadPowerSourceBattery(USHORT vid, USHORT pid, const std::wstring& matchName, int& percent, bool& charging) {
    // 1. Check IORegistry HID properties for USB device
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iter) == KERN_SUCCESS &&
        iter != IO_OBJECT_NULL) {
        io_service_t svc = IO_OBJECT_NULL;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            int v = GetIntProp(svc, CFSTR(kIOHIDVendorIDKey));
            int p = GetIntProp(svc, CFSTR(kIOHIDProductIDKey));
            if (v == vid && p == pid) {
                int pct = GetIntProp(svc, CFSTR("BatteryPercent"));
                if (pct < 0) pct = GetIntProp(svc, CFSTR("BatteryPercentSingle"));
                if (pct >= 0 && pct <= 100) {
                    percent = pct;
                    charging = GetBoolProp(svc, CFSTR("BatteryCharging")) ||
                               GetBoolProp(svc, CFSTR("IsCharging"));
                    IOObjectRelease(svc);
                    IOObjectRelease(iter);
                    return true;
                }
            }
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
    }

    // 2. Check IOPowerSources for non-internal battery matching VID/PID or product name
    @autoreleasepool {
        CFTypeRef blob = IOPSCopyPowerSourcesInfo();
        if (!blob) return false;
        CFArrayRef list = IOPSCopyPowerSourcesList(blob);
        bool found = false;
        if (list) {
            CFIndex count = CFArrayGetCount(list);
            std::wstring lowerTarget = LowerWide(matchName);
            for (CFIndex i = 0; i < count; ++i) {
                CFDictionaryRef desc = IOPSGetPowerSourceDescription(blob, CFArrayGetValueAtIndex(list, i));
                if (!desc) continue;
                NSDictionary* dict = (__bridge NSDictionary*)desc;
                NSString* type = dict[@kIOPSTypeKey];
                if (type && [type isEqualToString:@kIOPSInternalBatteryType]) continue;

                NSNumber* psVid = dict[@kIOPSVendorIDKey];
                NSNumber* psPid = dict[@kIOPSProductIDKey];
                NSString* psName = dict[@kIOPSNameKey];
                bool idMatch = (psVid && psPid && [psVid unsignedShortValue] == vid && [psPid unsignedShortValue] == pid);
                bool nameMatch = (psName && LowerWide(Utf8ToWide([psName UTF8String])).find(lowerTarget) != std::wstring::npos);
                if (!idMatch && !nameMatch) continue;

                NSNumber* cur = dict[@kIOPSCurrentCapacityKey];
                NSNumber* max = dict[@kIOPSMaxCapacityKey];
                if (cur && max && [max intValue] > 0) {
                    int pct = (int)std::lround((double)[cur intValue] * 100.0 / (double)[max intValue]);
                    percent = Clamp100(pct);
                    charging = [dict[@kIOPSIsChargingKey] boolValue] == YES;
                    found = true;
                    break;
                }
            }
            CFRelease(list);
        }
        CFRelease(blob);
        return found;
    }
}

}  // namespace

// ---- Exported Serial & Audio-Gated Drivers ----------------------------------------------------

void PollAtkSerial(PollContext& ctx) {
    struct Model {
        USHORT pid;
        const wchar_t* name;
        bool wired;
    };
    static constexpr Model kModels[] = {
        { 0x11CB, L"ATK N9 Pro", false },
        { 0x11CA, L"ATK N9 Pro", true },
        { 0x1204, L"ATK N9 Ultra", false },
        { 0x1203, L"ATK N9 Ultra", true },
    };
    std::vector<USHORT> pids = { 0x11CB, 0x11CA, 0x1204, 0x1203 };

    for (const auto& portInfo : FindUsbSerialPorts(0x373B, pids)) {
        const Model* model = nullptr;
        for (const auto& m : kModels) {
            if (m.pid == portInfo.pid) { model = &m; break; }
        }
        if (!model || ctx.IsClaimed(0x373B, model->pid)) continue;

        MacSerialPort port(portInfo.calloutPath, 9600, true);
        if (!port.ok()) continue;

        auto command = [&](BYTE cmd, BYTE sub, std::vector<BYTE>& data) -> bool {
            BYTE frame[64] = { 2, cmd, sub };
            if (!port.WriteAll(frame, sizeof(frame), 300)) return false;
            std::vector<BYTE> buf;
            ULONGLONG end = GetTickCount64() + 800;
            while (GetTickCount64() < end && buf.size() < 4096) {
                BYTE chunk[128];
                int n = port.ReadChunk(chunk, sizeof(chunk), 150);
                if (n < 0) return false;
                if (n > 0) buf.insert(buf.end(), chunk, chunk + n);
                while (buf.size() >= 64) {
                    if (buf[1] == cmd && buf[2] == sub) {
                        data.assign(buf.begin() + 3, buf.begin() + 64);
                        return true;
                    }
                    buf.erase(buf.begin(), buf.begin() + 64);
                }
            }
            return false;
        };

        std::vector<BYTE> data;
        if (!command(0x00, 0x04, data)) continue;

        DeviceStatus s;
        s.key = L"atk-serial:" + Hex4(model->pid);
        s.name = model->name;
        s.kind = DeviceKind::Headset;
        s.via = model->wired ? L"USB cable" : L"2.4 GHz receiver";
        s.connected = data.size() > 1 && data[1] == 1;
        if (s.connected && command(0x00, 0x03, data) && data.size() > 1) {
            s.percent = Clamp100(data[1] & 0x7F);
            s.charging = (data[1] & 0x80) != 0;
        }
        ctx.Add(s, 0x373B, model->pid);
    }
}

void PollRazerKrakenV3Pro(PollContext& ctx) {
    static constexpr USHORT kVid = 0x1532, kPid = 0x052C;
    if (ctx.IsClaimed(kVid, kPid) ||
        ctx.Find(kVid, kPid, [](const HidColl&) { return true; }).empty() ||
        SynapseRunning())
        return;

    for (const auto& portInfo : FindUsbSerialPorts(kVid, { kPid })) {
        MacSerialPort port(portInfo.calloutPath, 9600, false);
        if (!port.ok()) continue;

        BYTE req[28] = { 0x01, 0xF3, 0xFF, 0x18, 0x02, 0x20, 0x24 };
        if (!port.WriteAll(req, sizeof(req), 300)) continue;

        std::vector<BYTE> buf;
        int level = -1;
        bool charging = false;
        bool found = false;
        ULONGLONG end = GetTickCount64() + 700;
        while (!found && GetTickCount64() < end && buf.size() < 4096) {
            BYTE chunk[128];
            int n = port.ReadChunk(chunk, sizeof(chunk), 150);
            if (n < 0) break;
            if (n > 0) {
                buf.insert(buf.end(), chunk, chunk + n);
                found = FindKrakenStatus(buf, level, charging);
            }
        }

        DeviceStatus s;
        s.key = L"razer:kraken-v3-pro";
        s.name = L"Razer Kraken V3 Pro";
        s.kind = DeviceKind::Headset;
        s.via = L"2.4 GHz receiver";
        s.graceSec = 300;
        if (found) {
            s.percent = level;
            s.charging = charging;
        } else {
            s.connected = false;
        }
        ctx.Add(s, kVid, kPid);
        return;
    }
}

void PollSonyInzoneSerial(PollContext& ctx) {
    if (ctx.IsClaimed(0x054C, 0x0E53)) return;
    for (const auto& portInfo : FindUsbSerialPorts(0x054C, { 0x0E53 })) {
        MacSerialPort port(portInfo.calloutPath, 460800, true);
        if (!port.ok()) continue;

        USHORT tid = NextInzoneTid();
        std::vector<BYTE> req = SonyHci::BatteryGet(tid);
        if (!port.WriteAll(req.data(), req.size(), 1000)) continue;

        std::vector<BYTE> payload;
        bool found = false;
        std::vector<BYTE> buf;
        ULONGLONG end = GetTickCount64() + 1500;
        while (!found && GetTickCount64() < end && buf.size() < 4096) {
            BYTE chunk[256];
            int n = port.ReadChunk(chunk, sizeof(chunk), 200);
            if (n < 0) break;
            if (n > 0) {
                buf.insert(buf.end(), chunk, chunk + n);
                SonyHci::Event e;
                while (!found && SonyHci::NextSerialEvent(buf, e)) {
                    if (!IsInzoneBatteryReply(e, tid)) continue;
                    payload = std::move(e.payload);
                    found = true;
                }
            }
        }
        if (!found || payload.size() < 2) continue;

        DeviceStatus s;
        s.key = L"inzone:0E53";
        s.name = L"Sony INZONE H9 / H7";
        s.kind = DeviceKind::Headset;
        s.via = L"2.4 GHz receiver";
        bool offline = (payload[1] == 0xFF);
        s.connected = !offline;
        s.percent = offline ? -1 : (payload[1] <= 100 ? payload[1] : -1);
        s.charging = (payload[0] != 0);
        s.graceSec = 3600;
        ctx.Add(s, 0x054C, 0x0E53);
        return;
    }
}

void PollLogitechG435Acb(PollContext& ctx) {
    static constexpr USHORT kVid = 0x046D, kPid = 0x0ACB;
    static constexpr wchar_t kWaitingForQuiet[] = L"Waiting for a pause in the audio to read the battery";

    struct Dongle {
        G435Acb::Gate gate;
        G435Acb::ChargeInference charge;
        DeviceStatus last;
        bool haveLast = false;
    };
    static std::map<std::wstring, Dongle> dongles;
    static bool polled = false;
    const bool appRunning = polled;
    polled = true;

    if (ctx.IsClaimed(kVid, kPid)) return;
    bool present = false;
    for (const auto& c : ctx.colls) present |= (c.vid == kVid && c.pid == kPid);
    auto colls = ctx.Find(kVid, kPid, [](const HidColl& c) {
        return c.page() == 0xFFC0 && c.usage() == 0x0001 && c.featLen() == 64 && c.outLen() >= 64;
    });
    for (auto it = dongles.begin(); it != dongles.end();) {
        bool still = false;
        for (const HidColl* c : colls) still |= (c->path == it->first);
        it = still ? std::next(it) : dongles.erase(it);
    }
    if (!present) return;
    ctx.Claim(kVid, kPid);
    if (colls.empty()) return;

    const HidColl& c = *colls.front();
    Dongle& dg = dongles[c.path];
    const ULONGLONG now = GetTickCount64();
    dg.gate.Seen(now, appRunning);

    DeviceStatus s;
    s.key = G435Acb::kDeviceKey;
    s.name = L"Logitech G435";
    s.kind = DeviceKind::Headset;
    s.via = L"2.4 GHz receiver";

    auto reportLast = [&](const wchar_t* noteWithoutReading = L"") {
        if (dg.haveLast) {
            ctx.Add(dg.last, kVid, kPid);
        } else {
            s.note = noteWithoutReading;
            ctx.Add(s, kVid, kPid);
        }
    };

    const bool readDuringAudio = device_prefs::G435ReadDuringAudio();
    if (!dg.gate.Due(now, readDuringAudio)) {
        reportLast(dg.gate.WaitingForAudio(now) ? kWaitingForQuiet : L"");
        return;
    }
    if (dg.gate.DeferForAudio(now, readDuringAudio, audio_mute::IsG435AudioInUse)) {
        reportLast(kWaitingForQuiet);
        return;
    }

    HidDev d;
    int mv = -1;
    G435Result res = d.Open(c) ? ReadG435Millivolts(d, mv) : G435Result::Failed;
    dg.gate.Done(GetTickCount64(), res != G435Result::Failed);
    if (res == G435Result::Failed) {
        reportLast();
        return;
    }
    if (res == G435Result::Off) {
        s.connected = false;
    } else {
        s.millivolts = mv;
        s.percent = G435Adf::Percent(mv);
        s.charging = dg.charge.Observe(mv, now);
        if (s.charging) s.detail = L"Charging inferred from a rising battery voltage";
    }
    dg.last = s;
    dg.haveLast = true;
    ctx.Add(s, kVid, kPid);
}

void PollLogitechG435Jieli(PollContext& ctx) {
    static constexpr USHORT kVid = 0x4C4A, kPid = 0x4155;
    if (ctx.IsClaimed(kVid, kPid)) return;
    bool present = false;
    for (const HidColl& c : ctx.colls) present |= (c.vid == kVid && c.pid == kPid);
    if (!present) return;
    ctx.Claim(kVid, kPid);

    g435::State st = LoadG435State();
    bool dirty = false;
    G435BluetoothInfo bt = QueryG435Bluetooth();
    if (bt.percent >= 0) dirty |= g435::RecordReading(st, bt.percent);
    const std::uint64_t now = (std::uint64_t)std::time(nullptr);
    bool inUse = !bt.connected && audio_mute::IsG435AudioInUse();
    dirty |= g435::Accumulate(st, inUse, now);
    if (dirty) SaveG435State(st);
    if (bt.connected || !inUse) return;

    DeviceStatus s;
    s.key = L"g435:jieli";
    s.name = L"Logitech G435";
    s.kind = DeviceKind::Headset;
    s.via = L"LIGHTSPEED";
    s.vid = 0x046D;
    int pct = g435::Estimate(st);
    if (pct >= 0) {
        s.levelText = L"~" + std::to_wstring(pct) + L"%";
        s.detail = st.rateMilli
                       ? L"Estimated from use since the last Bluetooth reading (" + std::to_wstring(st.lastReal) + L"%)"
                       : L"Last Bluetooth reading";
    } else {
        s.note = L"Connect the headset over Bluetooth once to calibrate the estimate";
    }
    ctx.out.push_back(s);
}

void PollHidBatteryClass(PollContext& ctx) {
    struct Model {
        USHORT vid, pid;
        const wchar_t* name;
        DeviceKind kind;
    };
    static constexpr Model kModels[] = {
        { 0x3654, 0x4A55, L"QCY H3 Pro", DeviceKind::Headset },
    };

    for (const Model& m : kModels) {
        if (ctx.IsClaimed(m.vid, m.pid) ||
            ctx.Find(m.vid, m.pid, [](const HidColl&) { return true; }).empty())
            continue;
        int percent = -1;
        bool charging = false;
        if (!ReadPowerSourceBattery(m.vid, m.pid, m.name, percent, charging)) continue;

        DeviceStatus s;
        wchar_t key[40];
        std::swprintf(key, 40, L"hidbatt:%04x:%04x", m.vid, m.pid);
        s.key = key;
        s.name = m.name;
        s.kind = m.kind;
        s.via = L"USB cable";
        s.percent = percent;
        s.charging = charging;
        ctx.Add(s, m.vid, m.pid);
    }
}

#endif  // __APPLE__

#ifdef __APPLE__

#import "audio_macos.h"
#include "bt_profiler_parse.h"
#include "../drivers/drivers.h"
#include "../drivers/airpods_protocol.h"
#include "../drivers/armorx_trend.h"
#include "../drivers/battery_sanity.h"
#include "../drivers/bluetooth_identity.h"
#include "../drivers/bt_session_gate.h"
#include "../drivers/fastpair_stream.h"
#include "../drivers/galaxy_buds_protocol.h"
#include "../drivers/gamesir_ble_protocol.h"
#include "../drivers/huawei_freebuds_protocol.h"
#include "../drivers/jbl_speaker_protocol.h"
#include "../drivers/nothing_ear_protocol.h"
#include "../drivers/sony_headphones_protocol.h"
#include "../drivers/soundcore_protocol.h"

#import <CoreBluetooth/CoreBluetooth.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOBluetooth/objc/IOBluetoothDevice.h>
#import <IOBluetooth/objc/IOBluetoothHostController.h>
#import <IOBluetooth/objc/IOBluetoothL2CAPChannel.h>
#import <IOBluetooth/objc/IOBluetoothRFCOMMChannel.h>
#import <IOBluetooth/objc/IOBluetoothSDPDataElement.h>
#import <IOBluetooth/objc/IOBluetoothSDPServiceRecord.h>
#import <IOBluetooth/objc/IOBluetoothSDPUUID.h>
#import <IOKit/IOKitLib.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

namespace {

// ---- Common String / Address / Power Helpers --------------------------------------------------

std::wstring NsToWide(NSString* s) {
    if (!s) return {};
    const char* u = [s UTF8String];
    return u ? Utf8ToWide(u) : std::wstring{};
}

std::wstring LowerWide(std::wstring s) {
    for (auto& ch : s) ch = (wchar_t)std::towlower(ch);
    return s;
}

std::wstring UpperWide(std::wstring s) {
    for (auto& ch : s) ch = (wchar_t)std::towupper(ch);
    return s;
}

std::string LowerAscii(const std::wstring& s) {
    std::string out;
    out.reserve(s.size());
    for (wchar_t ch : s) out.push_back(ch < 128 ? (char)std::tolower((int)ch) : '?');
    return out;
}

std::wstring FormatMac12Upper(uint64_t addr) {
    wchar_t buf[20];
    std::swprintf(buf, 20, L"%012llX", static_cast<unsigned long long>(addr & 0xFFFFFFFFFFFFULL));
    return buf;
}

std::wstring FormatMac12Lower(uint64_t addr) {
    wchar_t buf[20];
    std::swprintf(buf, 20, L"%012llx", static_cast<unsigned long long>(addr & 0xFFFFFFFFFFFFULL));
    return buf;
}

NSString* FormatMacColons(uint64_t addr) {
    return [NSString stringWithFormat:@"%02x:%02x:%02x:%02x:%02x:%02x",
                                      (unsigned)((addr >> 40) & 0xFF),
                                      (unsigned)((addr >> 32) & 0xFF),
                                      (unsigned)((addr >> 24) & 0xFF),
                                      (unsigned)((addr >> 16) & 0xFF),
                                      (unsigned)((addr >> 8) & 0xFF),
                                      (unsigned)(addr & 0xFF)];
}

uint64_t ParseMacString(NSString* str) {
    if (!str) return 0;
    const char* p = [str UTF8String];
    if (!p) return 0;
    uint64_t val = 0;
    int digits = 0;
    for (; *p; ++p) {
        if (std::isxdigit((unsigned char)*p)) {
            int nib = (*p >= '0' && *p <= '9')   ? (*p - '0')
                      : (*p >= 'A' && *p <= 'F') ? (*p - 'A' + 10)
                                                 : (*p - 'a' + 10);
            val = (val << 4) | (uint64_t)nib;
            ++digits;
        }
    }
    return digits == 12 ? val : 0;
}

uint64_t DeviceAddrU64(IOBluetoothDevice* dev) {
    if (!dev) return 0;
    return ParseMacString(dev.addressString);
}

std::wstring PctStr(int v) {
    return v >= 0 ? std::to_wstring(v) + L"%" : L"-";
}

// Bluetooth radio power & TCC availability check with short cached backoff so CLI/off-radio polls never stall.
bool IsBluetoothRadioReady() {
    static std::mutex mu;
    static ULONGLONG cachedAt = 0;
    static bool cachedReady = false;
    ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lk(mu);
        if (cachedAt && now - cachedAt < (cachedReady ? 1000 : 5000))
            return cachedReady;
    }

    bool ready = false;
    @autoreleasepool {
        @try {
            IOBluetoothHostController* hc = [IOBluetoothHostController defaultController];
            if (hc && hc.powerState == kBluetoothHCIPowerStateON) {
                ready = true;
            }
        } @catch (NSException*) {
            ready = false;
        }
    }

    std::lock_guard<std::mutex> lk(mu);
    cachedAt = now;
    cachedReady = ready;
    return ready;
}

bool CanUseCoreBluetoothSafely() {
    @autoreleasepool {
        // CoreBluetooth aborts unbundled processes lacking NSBluetoothAlwaysUsageDescription if status is undetermined.
        NSBundle* mainBundle = [NSBundle mainBundle];
        id usageDesc = [mainBundle objectForInfoDictionaryKey:@"NSBluetoothAlwaysUsageDescription"];
        CBManagerAuthorization auth = [CBManager authorization];
        if (auth == CBManagerAuthorizationDenied || auth == CBManagerAuthorizationRestricted)
            return false;
        if (!usageDesc && auth != CBManagerAuthorizationAllowedAlways)
            return false;
        return IsBluetoothRadioReady();
    }
}

IOBluetoothSDPUUID* UuidFromGuidBytes(const uint8_t bytes[16]) {
    return [IOBluetoothSDPUUID uuidWithBytes:bytes length:16];
}

// ---- Dedicated IOBluetooth CFRunLoop Thread ---------------------------------------------------
// IOBluetooth L2CAP/RFCOMM delegate callbacks and SDP notifications require a running CFRunLoop.

class MacBtRunLoop {
public:
    static MacBtRunLoop& Instance() {
        static MacBtRunLoop* inst = new MacBtRunLoop();
        return *inst;
    }

    CFRunLoopRef Loop() {
        std::unique_lock<std::mutex> lk(mu_);
        cv_.wait(lk, [this] { return ready_; });
        return loop_;
    }

    bool IsOnThread() const { return std::this_thread::get_id() == tid_; }

    template <class Fn>
    void RunSync(Fn&& fn) {
        CFRunLoopRef rl = Loop();
        if (!rl) return;
        if (IsOnThread()) {
            fn();
            return;
        }
        struct SyncState {
            std::mutex mu;
            std::condition_variable cv;
            bool done = false;
        } state;
        SyncState* sp = &state;
        CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
            @autoreleasepool {
                fn();
            }
            std::lock_guard<std::mutex> lk(sp->mu);
            sp->done = true;
            sp->cv.notify_one();
        });
        CFRunLoopWakeUp(rl);
        std::unique_lock<std::mutex> lk(state.mu);
        state.cv.wait(lk, [&] { return state.done; });
    }

    template <class Fn>
    void DispatchAsync(Fn&& fn) {
        CFRunLoopRef rl = Loop();
        if (!rl) return;
        auto blockFn = std::make_shared<std::decay_t<Fn>>(std::forward<Fn>(fn));
        CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
            @autoreleasepool {
                (*blockFn)();
            }
        });
        CFRunLoopWakeUp(rl);
    }

private:
    MacBtRunLoop() {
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

// ---- Paired IOBluetooth Device Snapshot -------------------------------------------------------

struct PairedBtInfo {
    uint64_t addr = 0;
    std::wstring addrHexUpper;
    std::wstring addrHexLower;
    std::wstring name;
    bool connected = false;
    uint32_t classOfDevice = 0;
    uint16_t vid = 0;
    uint16_t pid = 0;
    IOBluetoothDevice* device = nil;
};

void ExtractSdpPnPIds(IOBluetoothDevice* dev, uint16_t& vid, uint16_t& pid) {
    // PnP Information Service Class UUID: 0x1200; VendorID attr = 0x0201, ProductID attr = 0x0202.
    IOBluetoothSDPUUID* pnpUuid = [IOBluetoothSDPUUID uuid16:0x1200];
    IOBluetoothSDPServiceRecord* rec = [dev getServiceRecordForUUID:pnpUuid];
    if (!rec) return;
    IOBluetoothSDPDataElement* vElem = [rec getAttributeDataElement:0x0201];
    IOBluetoothSDPDataElement* pElem = [rec getAttributeDataElement:0x0202];
    NSNumber* vNum = [vElem getNumberValue];
    NSNumber* pNum = [pElem getNumberValue];
    if (vNum) vid = (uint16_t)[vNum unsignedIntValue];
    if (pNum) pid = (uint16_t)[pNum unsignedIntValue];
}

std::vector<PairedBtInfo> GetPairedBtDevices(bool connectedOnly = false) {
    std::vector<PairedBtInfo> out;
    if (!IsBluetoothRadioReady()) return out;
    @autoreleasepool {
        @try {
            NSArray* list = [IOBluetoothDevice pairedDevices];
            for (id item in list) {
                if (![item isKindOfClass:[IOBluetoothDevice class]]) continue;
                IOBluetoothDevice* dev = (IOBluetoothDevice*)item;
                bool conn = [dev isConnected] == YES;
                if (connectedOnly && !conn) continue;
                uint64_t addr = DeviceAddrU64(dev);
                if (!addr) continue;
                PairedBtInfo info;
                info.addr = addr;
                info.addrHexUpper = FormatMac12Upper(addr);
                info.addrHexLower = FormatMac12Lower(addr);
                info.name = NsToWide(dev.name);
                info.connected = conn;
                info.classOfDevice = (uint32_t)dev.classOfDevice;
                info.device = dev;
                ExtractSdpPnPIds(dev, info.vid, info.pid);
                out.push_back(std::move(info));
            }
        } @catch (NSException*) {
        }
    }
    return out;
}

// ---- IORegistry Bluetooth Battery Inspection --------------------------------------------------

struct IoRegBtBattery {
    uint64_t addr = 0;
    std::wstring name;
    uint16_t vid = 0;
    uint16_t pid = 0;
    int single = -1;
    int left = -1;
    int right = -1;
    int casePct = -1;
    bool charging = false;
    bool isBle = false;
    std::wstring transport;
};

std::string CfStrToUtf8(CFTypeRef ref) {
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

bool CfNumToInt(CFTypeRef ref, int64_t& out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt64Type, &out);
}

int ReadIntProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    int64_t val = -1;
    bool ok = CfNumToInt(ref, val);
    if (ref) CFRelease(ref);
    return ok ? (int)val : -1;
}

bool ReadBoolProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    bool val = false;
    if (ref) {
        if (CFGetTypeID(ref) == CFBooleanGetTypeID()) val = CFBooleanGetValue(static_cast<CFBooleanRef>(ref));
        else if (CFGetTypeID(ref) == CFNumberGetTypeID()) {
            int64_t n = 0;
            if (CfNumToInt(ref, n)) val = (n != 0);
        }
        CFRelease(ref);
    }
    return val;
}

std::wstring ReadStrProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    std::string s = CfStrToUtf8(ref);
    if (ref) CFRelease(ref);
    return Utf8ToWide(s);
}

uint64_t ExtractAddrFromIoEntry(io_registry_entry_t entry) {
    for (CFStringRef key : { CFSTR("DeviceAddress"), CFSTR("BD_ADDR"), CFSTR("Address"),
                             CFSTR("SerialNumber"), CFSTR("PhysicalDeviceUniqueID") }) {
        CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
        if (!ref) continue;
        uint64_t addr = 0;
        if (CFGetTypeID(ref) == CFDataGetTypeID()) {
            CFDataRef d = static_cast<CFDataRef>(ref);
            if (CFDataGetLength(d) == 6) {
                const uint8_t* b = CFDataGetBytePtr(d);
                for (int i = 0; i < 6; ++i) addr = (addr << 8) | b[i];
            }
        } else if (CFGetTypeID(ref) == CFStringGetTypeID()) {
            std::string s = CfStrToUtf8(ref);
            uint64_t v = 0;
            int n = 0;
            for (unsigned char ch : s) {
                if (std::isxdigit(ch)) {
                    int nib = (ch >= '0' && ch <= '9')   ? (ch - '0')
                              : (ch >= 'A' && ch <= 'F') ? (ch - 'A' + 10)
                                                         : (ch - 'a' + 10);
                    v = (v << 4) | (uint64_t)nib;
                    ++n;
                }
            }
            if (n == 12) addr = v;
        }
        CFRelease(ref);
        if (addr) return addr;
    }
    return 0;
}

std::vector<IoRegBtBattery> ScanIoRegistryBtBatteries() {
    std::vector<IoRegBtBattery> out;
    std::set<uint64_t> seenRegIds;

    for (const char* cls : { "AppleDeviceManagementHIDEventService", "IOBluetoothHIDDriver",
                             "BNBMouseDevice", "BNBTrackpadDevice", "AppleBluetoothHIDKeyboard",
                             "IOHIDDevice" }) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) != KERN_SUCCESS ||
            iter == IO_OBJECT_NULL)
            continue;
        io_service_t svc = IO_OBJECT_NULL;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            uint64_t regId = 0;
            IORegistryEntryGetRegistryEntryID(svc, &regId);
            if (!seenRegIds.insert(regId).second) {
                IOObjectRelease(svc);
                continue;
            }

            std::wstring transport = ReadStrProp(svc, CFSTR("Transport"));
            bool isBt = (transport == L"Bluetooth" || transport == L"BluetoothLowEnergy" ||
                         IOObjectConformsTo(svc, "IOBluetoothHIDDriver") ||
                         IOObjectConformsTo(svc, "AppleDeviceManagementHIDEventService"));
            if (!isBt) {
                IOObjectRelease(svc);
                continue;
            }

            int pct = ReadIntProp(svc, CFSTR("BatteryPercent"));
            int pctSingle = ReadIntProp(svc, CFSTR("BatteryPercentSingle"));
            int pctLeft = ReadIntProp(svc, CFSTR("BatteryPercentLeft"));
            int pctRight = ReadIntProp(svc, CFSTR("BatteryPercentRight"));
            int pctCase = ReadIntProp(svc, CFSTR("BatteryPercentCase"));

            auto validPct = [](int v) { return (v >= 0 && v <= 100) ? v : -1; };
            pct = validPct(pct);
            pctSingle = validPct(pctSingle);
            pctLeft = validPct(pctLeft);
            pctRight = validPct(pctRight);
            pctCase = validPct(pctCase);

            if (pct < 0 && pctSingle < 0 && pctLeft < 0 && pctRight < 0 && pctCase < 0) {
                IOObjectRelease(svc);
                continue;
            }

            IoRegBtBattery entry;
            entry.single = (pctSingle >= 0) ? pctSingle : pct;
            entry.left = pctLeft;
            entry.right = pctRight;
            entry.casePct = pctCase;
            entry.charging = ReadBoolProp(svc, CFSTR("BatteryCharging")) ||
                             ReadBoolProp(svc, CFSTR("IsCharging"));
            entry.isBle = (transport == L"BluetoothLowEnergy");
            entry.transport = transport;
            entry.name = ReadStrProp(svc, CFSTR("Product"));
            if (entry.name.empty()) entry.name = ReadStrProp(svc, CFSTR("BluetoothDeviceName"));

            int v = ReadIntProp(svc, CFSTR("VendorID"));
            int p = ReadIntProp(svc, CFSTR("ProductID"));
            if (v > 0) entry.vid = (uint16_t)v;
            if (p > 0) entry.pid = (uint16_t)p;
            entry.addr = ExtractAddrFromIoEntry(svc);

            if (!entry.addr) {
                io_registry_entry_t cur = svc;
                IOObjectRetain(cur);
                for (int d = 0; d < 4; ++d) {
                    io_registry_entry_t parent = IO_OBJECT_NULL;
                    if (IORegistryEntryGetParentEntry(cur, kIOServicePlane, &parent) != KERN_SUCCESS ||
                        parent == IO_OBJECT_NULL) {
                        IOObjectRelease(cur);
                        break;
                    }
                    IOObjectRelease(cur);
                    cur = parent;
                    entry.addr = ExtractAddrFromIoEntry(cur);
                    if (entry.name.empty()) entry.name = ReadStrProp(cur, CFSTR("Product"));
                    if (!entry.vid) {
                        int pv = ReadIntProp(cur, CFSTR("VendorID"));
                        if (pv > 0) entry.vid = (uint16_t)pv;
                    }
                    if (!entry.pid) {
                        int pp = ReadIntProp(cur, CFSTR("ProductID"));
                        if (pp > 0) entry.pid = (uint16_t)pp;
                    }
                    if (entry.addr) {
                        IOObjectRelease(cur);
                        break;
                    }
                }
            }

            out.push_back(std::move(entry));
            IOObjectRelease(svc);
        }
        IOObjectRelease(iter);
    }
    return out;
}

// ---- IOBluetoothDevice & system_profiler Classic/HFP Battery Helpers --------------------------

bt_profiler::SanitizedBtBattery ReadIoBluetoothDeviceBattery(IOBluetoothDevice* dev) {
    int single = -1, left = -1, right = -1, box = -1;
    if (!dev) return {};
    @autoreleasepool {
        auto readKey = [dev](NSString* key) -> int {
            @try {
                SEL sel = NSSelectorFromString(key);
                if (!sel || ![dev respondsToSelector:sel]) return -1;
                id val = [dev valueForKey:key];
                if ([val isKindOfClass:[NSNumber class]] &&
                    CFGetTypeID((__bridge CFTypeRef)val) != CFBooleanGetTypeID()) {
                    long long v = [(NSNumber*)val longLongValue];
                    if (v >= 0 && v <= 100) return static_cast<int>(v);
                }
            } @catch (NSException*) {
            }
            return -1;
        };
        single = readKey(@"batteryPercentSingle");
        if (single < 0) single = readKey(@"batteryPercentCombined");
        left = readKey(@"batteryPercentLeft");
        right = readKey(@"batteryPercentRight");
        box = readKey(@"batteryPercentCase");
    }
    return bt_profiler::SanitizeGenericLevels(single, left, right, box, false);
}

std::vector<bt_profiler::SpBtDevice> QuerySpBluetoothDevicesCached(
    const std::vector<uint64_t>& connectedAddrs) {
    static std::mutex s_mu;
    static std::vector<uint64_t> s_lastAddrs;
    static std::vector<bt_profiler::SpBtDevice> s_lastDevices;
    static ULONGLONG s_lastAttempt = 0;
    static bool s_lastOk = false;

    const ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lk(s_mu);
        const ULONGLONG ttl = s_lastOk ? 25000ULL : 15000ULL;
        if (s_lastAttempt != 0 && connectedAddrs == s_lastAddrs && now - s_lastAttempt < ttl) {
            return s_lastDevices;
        }
    }

    std::vector<bt_profiler::SpBtDevice> devices;
    bool ok = false;
    @autoreleasepool {
        @try {
            NSTask* task = [[NSTask alloc] init];
            task.executableURL = [NSURL fileURLWithPath:@"/usr/sbin/system_profiler"];
            task.arguments = @[ @"SPBluetoothDataType", @"-json" ];
            NSPipe* outPipe = [NSPipe pipe];
            task.standardOutput = outPipe;
            task.standardError = [NSFileHandle fileHandleWithNullDevice];

            NSFileHandle* readHandle = outPipe.fileHandleForReading;
            __block NSData* captured = nil;
            dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                    @try {
                        captured = [readHandle readDataToEndOfFile];
                    } @catch (NSException*) {
                        captured = nil;
                    }
                }
                dispatch_semaphore_signal(doneSem);
            });

            NSError* launchErr = nil;
            if (![task launchAndReturnError:&launchErr]) {
                @try {
                    [outPipe.fileHandleForWriting closeFile];
                } @catch (NSException*) {
                }
                dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
            } else {
                @try {
                    [outPipe.fileHandleForWriting closeFile];
                } @catch (NSException*) {
                }
                long waitRes = dispatch_semaphore_wait(
                    doneSem, dispatch_time(DISPATCH_TIME_NOW, 4000LL * NSEC_PER_MSEC));
                if (waitRes != 0) {
                    if ([task isRunning]) {
                        [task terminate];
                    }
                    dispatch_semaphore_wait(doneSem, dispatch_time(DISPATCH_TIME_NOW, 500LL * NSEC_PER_MSEC));
                } else {
                    [task waitUntilExit];
                    if (task.terminationStatus == 0 && captured && captured.length > 0) {
                        std::string json(static_cast<const char*>(captured.bytes), captured.length);
                        devices = bt_profiler::ParseSpBluetoothJson(json);
                        ok = true;
                    }
                }
            }
        } @catch (NSException*) {
            ok = false;
            devices.clear();
        }
    }

    std::lock_guard<std::mutex> lk(s_mu);
    s_lastAttempt = GetTickCount64();
    s_lastAddrs = connectedAddrs;
    s_lastOk = ok;
    if (ok) {
        s_lastDevices = devices;
    } else {
        s_lastDevices.clear();
    }
    return s_lastDevices;
}

// ---- CoreBluetooth Shared Passive/Active BLE Scanner & GATT Engine ----------------------------

struct FastPairBattery {
    int left = -1, right = -1, box = -1;
    bool leftChg = false, rightChg = false, boxChg = false;
    ULONGLONG tick = 0;
};

struct BleGattCandidate {
    NSUUID* identifier = nil;
    NSString* name = nil;
    int rssi = -127;
    ULONGLONG tick = 0;
    bool hasJblMfg = false;
    bool isArmorX = false;
};

}  // namespace

@interface WbBleManager : NSObject <CBCentralManagerDelegate, CBPeripheralDelegate>
@property(nonatomic, strong) CBCentralManager* central;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, assign) BOOL scanning;
@property(nonatomic, assign) BOOL wantScan;
@property(nonatomic, assign) BOOL ready;
@end

namespace {

std::mutex g_bleLock;
std::map<uint64_t, AirPodsBle::Advert> g_airpodsAdverts;
std::map<std::string, BleGattCandidate> g_bleCandidates;  // UUID string -> candidate
std::map<std::string, FastPairBattery> g_fastPairByName;
WbBleManager* g_bleMgr = nil;
bool g_bleStarted = false;
ULONGLONG g_bleInitFailedAt = 0;

uint64_t UuidKeyToU64(NSUUID* uuid) {
    if (!uuid) return 0;
    uuid_t bytes{};
    [uuid getUUIDBytes:bytes];
    uint64_t h = 0;
    for (int i = 0; i < 8; ++i) h = (h << 8) | bytes[i];
    return h ? h : 1;
}

bool ParseFastPairServiceData(const uint8_t* d, size_t n, FastPairBattery& out) {
    if (!d || n < 2 || d[0] != 0x00) return false;
    auto comp = [](uint8_t b, bool& chg) {
        int lvl = b & 0x7F;
        chg = lvl <= 100 && (b & 0x80) != 0;
        return lvl <= 100 ? lvl : -1;
    };
    for (size_t i = 1; i < n;) {
        size_t len = d[i] >> 4;
        size_t type = d[i] & 0x0F;
        if (i + 1 + len > n) return false;
        if ((type == 3 || type == 4) && len >= 1) {
            out.left = comp(d[i + 1], out.leftChg);
            if (len >= 2) out.right = comp(d[i + 2], out.rightChg);
            if (len >= 3) out.box = comp(d[i + 3], out.boxChg);
            return out.left >= 0 || out.right >= 0 || out.box >= 0;
        }
        i += 1 + len;
    }
    return false;
}

struct GattRequest {
    std::mutex mu;
    std::condition_variable cv;
    bool done = false;
    bool ok = false;
    CBUUID* serviceUuid = nil;
    CBUUID* charUuid = nil;
    bool writeAndNotify = false;
    std::vector<uint8_t> writePayload;
    bool readTwiceWithSettle = false;
    std::vector<uint8_t> value;
    std::function<bool(const std::vector<uint8_t>&)> notifyParser;
    CBPeripheral* peripheral = nil;
    CBCharacteristic* targetChar = nil;
    CBCharacteristic* writeChar = nil;
    CBUUID* writeCharUuid = nil;
};

std::mutex g_gattActiveMu;
std::map<std::string, std::shared_ptr<GattRequest>> g_activeGatt;  // peripheral UUID -> request

}  // namespace

@implementation WbBleManager

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("com.github.krisgfx9.WirelessBattery.ble", DISPATCH_QUEUE_SERIAL);
        NSDictionary* opts = @{ CBCentralManagerOptionShowPowerAlertKey : @NO };
        _central = [[CBCentralManager alloc] initWithDelegate:self queue:_queue options:opts];
    }
    return self;
}

- (void)startScanIfReady {
    if (!_central) return;
    if (_central.state == CBManagerStatePoweredOn && _wantScan && !_scanning) {
        NSDictionary* scanOpts = @{ CBCentralManagerScanOptionAllowDuplicatesKey : @YES };
        [_central scanForPeripheralsWithServices:nil options:scanOpts];
        _scanning = YES;
    } else if (_central.state != CBManagerStatePoweredOn && _scanning) {
        [_central stopScan];
        _scanning = NO;
    }
}

- (void)centralManagerDidUpdateState:(CBCentralManager*)central {
    _ready = (central.state == CBManagerStatePoweredOn);
    if (_ready) {
        [self startScanIfReady];
    } else {
        _scanning = NO;
    }
}

- (void)centralManager:(CBCentralManager*)central
 didDiscoverPeripheral:(CBPeripheral*)peripheral
     advertisementData:(NSDictionary<NSString*, id>*)advertisementData
                  RSSI:(NSNumber*)RSSI {
    (void)central;
    int rssi = RSSI ? [RSSI intValue] : -127;
    if (rssi == 127) rssi = -127;
    ULONGLONG now = GetTickCount64();

    // 1. Manufacturer Data (Apple 0x004C AirPods, Harman 0x0057 JBL Flip 7)
    NSData* mfg = advertisementData[CBAdvertisementDataManufacturerDataKey];
    bool isJbl = false;
    if ([mfg isKindOfClass:[NSData class]] && mfg.length >= 2) {
        const uint8_t* bytes = static_cast<const uint8_t*>(mfg.bytes);
        uint16_t company = (uint16_t)(bytes[0] | (bytes[1] << 8));
        if (company == 0x004C && mfg.length > 2) {
            AirPodsBle::Advert a;
            if (AirPodsBle::Parse(bytes + 2, mfg.length - 2, a)) {
                a.rssi = rssi;
                a.tick = now;
                uint64_t key = UuidKeyToU64(peripheral.identifier);
                std::lock_guard<std::mutex> lk(g_bleLock);
                g_airpodsAdverts[key] = a;
                for (auto it = g_airpodsAdverts.begin(); it != g_airpodsAdverts.end();)
                    it = (now - it->second.tick > 10 * 60 * 1000) ? g_airpodsAdverts.erase(it) : std::next(it);
            }
        } else if (company == 0x0057 && mfg.length >= 4 && bytes[2] == 0x07 && bytes[3] == 0x21) {
            isJbl = true;
        }
    }

    // 2. Google Fast Pair Service Data (0xFE2C)
    NSDictionary* svcData = advertisementData[CBAdvertisementDataServiceDataKey];
    NSString* localName = advertisementData[CBAdvertisementDataLocalNameKey];
    if (!localName.length) localName = peripheral.name;

    if ([svcData isKindOfClass:[NSDictionary class]]) {
        CBUUID* fpUuid = [CBUUID UUIDWithString:@"FE2C"];
        NSData* fpData = svcData[fpUuid];
        if ([fpData isKindOfClass:[NSData class]] && fpData.length >= 2) {
            FastPairBattery fb;
            if (ParseFastPairServiceData(static_cast<const uint8_t*>(fpData.bytes), fpData.length, fb)) {
                fb.tick = now;
                if (localName.length) {
                    std::lock_guard<std::mutex> lk(g_bleLock);
                    g_fastPairByName[LowerAscii(NsToWide(localName))] = fb;
                }
            }
        }
    }

    // 3. Record peripheral candidate by UUID
    if (peripheral.identifier) {
        std::string uuidStr = [[peripheral.identifier UUIDString] UTF8String];
        bool isArmor = false;
        if (localName.length) {
            NSRange rng = [localName rangeOfString:@"ARMOR-X" options:NSCaseInsensitiveSearch];
            isArmor = (rng.location != NSNotFound);
        }
        std::lock_guard<std::mutex> lk(g_bleLock);
        BleGattCandidate& cand = g_bleCandidates[uuidStr];
        cand.identifier = peripheral.identifier;
        if (localName.length) cand.name = localName;
        cand.rssi = rssi;
        cand.tick = now;
        cand.hasJblMfg |= isJbl;
        cand.isArmorX |= isArmor;
    }
}

- (std::shared_ptr<GattRequest>)requestForPeripheral:(CBPeripheral*)peripheral {
    if (!peripheral.identifier) return nullptr;
    std::string key = [[peripheral.identifier UUIDString] UTF8String];
    std::lock_guard<std::mutex> lk(g_gattActiveMu);
    auto it = g_activeGatt.find(key);
    return it != g_activeGatt.end() ? it->second : nullptr;
}

- (void)finishRequest:(std::shared_ptr<GattRequest>)req ok:(BOOL)ok forPeripheral:(CBPeripheral*)peripheral {
    if (!req) return;
    {
        std::lock_guard<std::mutex> lk(req->mu);
        if (!req->done) {
            req->ok = (ok == YES);
            req->done = true;
            req->cv.notify_all();
        }
    }
    if (peripheral && _central) {
        [_central cancelPeripheralConnection:peripheral];
    }
}

- (void)centralManager:(CBCentralManager*)central didConnectPeripheral:(CBPeripheral*)peripheral {
    (void)central;
    auto req = [self requestForPeripheral:peripheral];
    if (!req) return;
    peripheral.delegate = self;
    [peripheral discoverServices:req->serviceUuid ? @[ req->serviceUuid ] : nil];
}

- (void)centralManager:(CBCentralManager*)central
didFailToConnectPeripheral:(CBPeripheral*)peripheral
                 error:(NSError*)error {
    (void)central;
    (void)error;
    auto req = [self requestForPeripheral:peripheral];
    [self finishRequest:req ok:NO forPeripheral:peripheral];
}

- (void)centralManager:(CBCentralManager*)central
didDisconnectPeripheral:(CBPeripheral*)peripheral
                 error:(NSError*)error {
    (void)central;
    (void)error;
    auto req = [self requestForPeripheral:peripheral];
    if (req) {
        std::lock_guard<std::mutex> lk(req->mu);
        if (!req->done) {
            req->ok = false;
            req->done = true;
            req->cv.notify_all();
        }
    }
}

- (void)peripheral:(CBPeripheral*)peripheral didDiscoverServices:(NSError*)error {
    auto req = [self requestForPeripheral:peripheral];
    if (!req) return;
    if (error) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    CBService* targetSvc = nil;
    for (CBService* svc in peripheral.services) {
        if (!req->serviceUuid || [svc.UUID isEqual:req->serviceUuid]) {
            targetSvc = svc;
            break;
        }
    }
    if (!targetSvc) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    NSArray<CBUUID*>* chars = nil;
    if (req->charUuid && req->writeCharUuid)
        chars = @[ req->charUuid, req->writeCharUuid ];
    else if (req->charUuid)
        chars = @[ req->charUuid ];
    [peripheral discoverCharacteristics:chars forService:targetSvc];
}

- (void)peripheral:(CBPeripheral*)peripheral
didDiscoverCharacteristicsForService:(CBService*)service
             error:(NSError*)error {
    auto req = [self requestForPeripheral:peripheral];
    if (!req) return;
    if (error) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    for (CBCharacteristic* ch in service.characteristics) {
        if (req->charUuid && [ch.UUID isEqual:req->charUuid]) req->targetChar = ch;
        if (req->writeCharUuid && [ch.UUID isEqual:req->writeCharUuid]) req->writeChar = ch;
    }
    if (!req->writeCharUuid) req->writeChar = req->targetChar;
    if (!req->targetChar) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    if (req->writeAndNotify) {
        if (!req->writeChar) {
            [self finishRequest:req ok:NO forPeripheral:peripheral];
            return;
        }
        [peripheral setNotifyValue:YES forCharacteristic:req->targetChar];
    } else {
        [peripheral readValueForCharacteristic:req->targetChar];
    }
}

- (void)peripheral:(CBPeripheral*)peripheral
didUpdateNotificationStateForCharacteristic:(CBCharacteristic*)characteristic
             error:(NSError*)error {
    (void)characteristic;
    auto req = [self requestForPeripheral:peripheral];
    if (!req) return;
    if (error) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    if (req->writeAndNotify && req->writeChar && !req->writePayload.empty()) {
        NSData* data = [NSData dataWithBytes:req->writePayload.data() length:req->writePayload.size()];
        CBCharacteristicWriteType wtype = (req->writeChar.properties & CBCharacteristicPropertyWrite)
                                              ? CBCharacteristicWriteWithResponse
                                              : CBCharacteristicWriteWithoutResponse;
        [peripheral writeValue:data forCharacteristic:req->writeChar type:wtype];
    }
}

- (void)peripheral:(CBPeripheral*)peripheral
didUpdateValueForCharacteristic:(CBCharacteristic*)characteristic
             error:(NSError*)error {
    auto req = [self requestForPeripheral:peripheral];
    if (!req) return;
    if (error || !characteristic.value) {
        [self finishRequest:req ok:NO forPeripheral:peripheral];
        return;
    }
    const uint8_t* p = static_cast<const uint8_t*>(characteristic.value.bytes);
    size_t len = characteristic.value.length;
    std::vector<uint8_t> bytes(p, p + len);

    if (req->writeAndNotify) {
        if (req->notifyParser && req->notifyParser(bytes)) {
            req->value = std::move(bytes);
            [peripheral setNotifyValue:NO forCharacteristic:characteristic];
            [self finishRequest:req ok:YES forPeripheral:peripheral];
        }
        return;
    }

    if (req->readTwiceWithSettle) {
        req->readTwiceWithSettle = false;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500LL * NSEC_PER_MSEC)), _queue, ^{
            auto active = [self requestForPeripheral:peripheral];
            if (!active || active != req) return;
            [peripheral readValueForCharacteristic:characteristic];
        });
        return;
    }

    req->value = std::move(bytes);
    [self finishRequest:req ok:YES forPeripheral:peripheral];
}

@end

namespace {

bool EnsureCoreBluetoothWatcher() {
    if (!CanUseCoreBluetoothSafely()) return false;
    std::lock_guard<std::mutex> lk(g_bleLock);
    ULONGLONG now = GetTickCount64();
    if (g_bleInitFailedAt && now - g_bleInitFailedAt < 10000) return false;
    if (!g_bleStarted) {
        g_bleStarted = true;
        g_bleMgr = [[WbBleManager alloc] init];
        if (!g_bleMgr) {
            g_bleStarted = false;
            g_bleInitFailedAt = now;
            return false;
        }
        g_bleMgr.wantScan = YES;
        dispatch_async(g_bleMgr.queue, ^{
            [g_bleMgr startScanIfReady];
        });
        return true;
    }
    if (g_bleMgr && !g_bleMgr.scanning) {
        g_bleMgr.wantScan = YES;
        dispatch_async(g_bleMgr.queue, ^{
            [g_bleMgr startScanIfReady];
        });
    }
    return false;
}

// Performs a bounded GATT read or write+notify on a CoreBluetooth peripheral UUID.
bool ExecuteGattRequest(NSUUID* peripheralId, const std::shared_ptr<GattRequest>& req, int timeoutMs) {
    if (!peripheralId || !CanUseCoreBluetoothSafely()) return false;
    EnsureCoreBluetoothWatcher();
    WbBleManager* mgr = nil;
    {
        std::lock_guard<std::mutex> lk(g_bleLock);
        mgr = g_bleMgr;
    }
    if (!mgr || !mgr.central) return false;

    std::string uuidKey = [[peripheralId UUIDString] UTF8String];
    {
        std::lock_guard<std::mutex> lk(g_gattActiveMu);
        g_activeGatt[uuidKey] = req;
    }

    dispatch_async(mgr.queue, ^{
        if (mgr.central.state != CBManagerStatePoweredOn) {
            [mgr finishRequest:req ok:NO forPeripheral:nil];
            return;
        }
        NSArray<CBPeripheral*>* list = [mgr.central retrievePeripheralsWithIdentifiers:@[ peripheralId ]];
        CBPeripheral* p = list.firstObject;
        if (!p) {
            [mgr finishRequest:req ok:NO forPeripheral:nil];
            return;
        }
        req->peripheral = p;
        [mgr.central connectPeripheral:p options:nil];
    });

    bool ok = false;
    {
        std::unique_lock<std::mutex> lk(req->mu);
        req->cv.wait_for(lk, std::chrono::milliseconds(timeoutMs), [&] { return req->done; });
        ok = req->done && req->ok;
    }

    dispatch_async(mgr.queue, ^{
        if (req->peripheral && mgr.central) {
            [mgr.central cancelPeripheralConnection:req->peripheral];
        }
    });
    {
        std::lock_guard<std::mutex> lk(g_gattActiveMu);
        g_activeGatt.erase(uuidKey);
    }
    return ok;
}

int ReadGattBatteryServiceLevel(NSUUID* peripheralId, bool settle) {
    auto req = std::make_shared<GattRequest>();
    req->serviceUuid = [CBUUID UUIDWithString:@"180F"];
    req->charUuid = [CBUUID UUIDWithString:@"2A19"];
    req->readTwiceWithSettle = settle;
    int timeout = settle ? 8000 : 5000;
    if (!ExecuteGattRequest(peripheralId, req, timeout) || req->value.empty()) return -1;
    uint8_t v = req->value[0];
    return v <= 100 ? (int)v : -1;
}

std::vector<BleGattCandidate> SnapshotBleCandidates() {
    std::vector<BleGattCandidate> out;
    std::lock_guard<std::mutex> lk(g_bleLock);
    ULONGLONG now = GetTickCount64();
    for (const auto& [k, c] : g_bleCandidates) {
        if (now - c.tick <= 5 * 60 * 1000) out.push_back(c);
    }
    std::sort(out.begin(), out.end(), [](const BleGattCandidate& a, const BleGattCandidate& b) {
        return a.rssi > b.rssi;
    });
    return out;
}

// ---- AirPods 1% AAP Session Manager over IOBluetoothL2CAPChannel (PSM 0x1001) ------------------

struct AapSessionState {
    uint64_t btAddr = 0;
    bool active = false;
    bool starting = false;
    bool connected = false;
    ULONGLONG lastAttemptTick = 0;
    ULONGLONG updatedTick = 0;
    AirPodsAap::BatteryReading battery;
    std::wstring lastStatus;
};

}  // namespace

@interface WbAapChannelDelegate : NSObject <IOBluetoothL2CAPChannelDelegate>
@property(nonatomic, assign) uint64_t btAddr;
@property(nonatomic, strong) IOBluetoothL2CAPChannel* channel;
@property(nonatomic, assign) BOOL closed;
@end

namespace {

constexpr ULONGLONG kAapRetryBackoffMs = 15 * 1000;
std::mutex g_aapMu;
std::condition_variable g_aapCv;
std::map<uint64_t, AapSessionState> g_aapStates;
std::map<uint64_t, WbAapChannelDelegate*> g_aapDelegates;

void AapRecordBattery(uint64_t addr, const AirPodsAap::BatteryReading& r) {
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        auto& st = g_aapStates[addr];
        AirPodsAap::MergeBattery(st.battery, r);
        st.updatedTick = GetTickCount64();
        st.connected = true;
        st.starting = false;
        st.lastStatus = L"connected";
    }
    g_aapCv.notify_all();
}

void AapUpdateStatus(uint64_t addr, bool connected, bool starting, const std::wstring& status) {
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        auto& st = g_aapStates[addr];
        st.connected = connected;
        st.starting = starting;
        st.lastStatus = status;
        if (!connected && !starting) {
            st.active = false;
            st.lastAttemptTick = GetTickCount64();
        }
    }
    g_aapCv.notify_all();
}

bool AapSendPacket(IOBluetoothL2CAPChannel* ch, const uint8_t* bytes, size_t len) {
    if (!ch) return false;
    return [ch writeSync:const_cast<uint8_t*>(bytes) length:(UInt16)len] == kIOReturnSuccess;
}

}  // namespace

@implementation WbAapChannelDelegate

- (void)l2capChannelOpenComplete:(IOBluetoothL2CAPChannel*)l2capChannel status:(IOReturn)error {
    if (self.closed) {
        [l2capChannel closeChannel];
        return;
    }
    if (error != kIOReturnSuccess) {
        AapUpdateStatus(_btAddr, false, false, L"l2cap open failed");
        self.channel = nil;
        return;
    }
    self.channel = l2capChannel;
    AapUpdateStatus(_btAddr, true, true, L"handshaking");

    uint64_t addr = _btAddr;
    __weak WbAapChannelDelegate* weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        WbAapChannelDelegate* strong = weakSelf;
        if (!strong || strong.closed) return;
        bool ok = AapSendPacket(l2capChannel, AirPodsAap::kHandshake, sizeof(AirPodsAap::kHandshake));
        if (ok) {
            Sleep(120);
            if (!strong.closed)
                ok = AapSendPacket(l2capChannel, AirPodsAap::kHostCapabilities, sizeof(AirPodsAap::kHostCapabilities));
        }
        if (ok) {
            Sleep(120);
            if (!strong.closed)
                ok = AapSendPacket(l2capChannel, AirPodsAap::kRequestNotifications, sizeof(AirPodsAap::kRequestNotifications));
        }
        if (!ok && !strong.closed) {
            AapUpdateStatus(addr, false, false, L"handshake failed");
            MacBtRunLoop::Instance().DispatchAsync(^{
                [l2capChannel closeChannel];
            });
        } else if (ok && !strong.closed) {
            AapUpdateStatus(addr, true, false, L"handshaked");
        }
    });
}

- (void)l2capChannelData:(IOBluetoothL2CAPChannel*)l2capChannel data:(void*)dataPointer length:(size_t)dataLength {
    (void)l2capChannel;
    if (self.closed || !dataPointer || dataLength == 0) return;
    const uint8_t* bytes = static_cast<const uint8_t*>(dataPointer);
    AirPodsAap::BatteryReading r;
    if (AirPodsAap::ParseBatteryPacket(bytes, dataLength, r)) {
        AapRecordBattery(_btAddr, r);
        return;
    }
    std::vector<uint8_t> stream(bytes, bytes + dataLength);
    AirPodsAap::BatteryReading merged;
    if (AirPodsAap::ExtractBatteryPackets(stream, merged)) {
        AapRecordBattery(_btAddr, merged);
    }
}

- (void)l2capChannelClosed:(IOBluetoothL2CAPChannel*)l2capChannel {
    (void)l2capChannel;
    self.channel = nil;
    if (!self.closed) {
        AapUpdateStatus(_btAddr, false, false, L"closed");
    }
}

@end

namespace {

bool EnsureAapSession(uint64_t addr) {
    if (!addr || !IsBluetoothRadioReady()) return false;
    ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        auto& st = g_aapStates[addr];
        if (st.active || (st.lastAttemptTick && now - st.lastAttemptTick < kAapRetryBackoffMs))
            return false;
        st.btAddr = addr;
        st.active = true;
        st.starting = true;
        st.connected = false;
        st.lastAttemptTick = now;
        st.lastStatus = L"opening";
    }

    MacBtRunLoop::Instance().DispatchAsync([addr] {
        IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
        if (!dev || ![dev isConnected]) {
            AapUpdateStatus(addr, false, false, L"not connected");
            return;
        }
        WbAapChannelDelegate* del = [[WbAapChannelDelegate alloc] init];
        del.btAddr = addr;
        IOBluetoothL2CAPChannel* chan = nil;
        IOReturn kr = [dev openL2CAPChannelAsync:&chan withPSM:AirPodsAap::kPsm delegate:del];
        if (kr != kIOReturnSuccess || !chan) {
            AapUpdateStatus(addr, false, false, L"openL2CAP failed");
            return;
        }
        del.channel = chan;
        std::lock_guard<std::mutex> lk(g_aapMu);
        g_aapDelegates[addr] = del;
    });
    return true;
}

void ReleaseAapSession(uint64_t addr) {
    WbAapChannelDelegate* del = nil;
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        auto it = g_aapDelegates.find(addr);
        if (it != g_aapDelegates.end()) {
            del = it->second;
            g_aapDelegates.erase(it);
        }
        auto stIt = g_aapStates.find(addr);
        if (stIt != g_aapStates.end()) {
            stIt->second.active = false;
            stIt->second.starting = false;
            stIt->second.connected = false;
        }
    }
    if (del) {
        del.closed = YES;
        MacBtRunLoop::Instance().RunSync([del] {
            if (del.channel) {
                [del.channel closeChannel];
                del.channel = nil;
            }
        });
    }
}

bool GetAapReading(uint64_t addr, AirPodsAap::BatteryReading& out) {
    std::lock_guard<std::mutex> lk(g_aapMu);
    auto it = g_aapStates.find(addr);
    if (it != g_aapStates.end() && it->second.connected && it->second.battery.HasAny()) {
        out = it->second.battery;
        return true;
    }
    return false;
}

bool IsAapStarting(uint64_t addr) {
    std::lock_guard<std::mutex> lk(g_aapMu);
    auto it = g_aapStates.find(addr);
    return it != g_aapStates.end() && it->second.active && it->second.starting;
}

bool FillDualBudStatus(DeviceStatus& s, int left, bool leftChg, int right, bool rightChg, int box, bool boxChg,
                       const wchar_t* suffix) {
    int disLo = -1, chgLo = -1;
    if (left >= 0) {
        int& dst = leftChg ? chgLo : disLo;
        if (dst < 0 || left < dst) dst = left;
    }
    if (right >= 0) {
        int& dst = rightChg ? chgLo : disLo;
        if (dst < 0 || right < dst) dst = right;
    }
    if (disLo >= 0) {
        s.percent = disLo;
        s.charging = false;
    } else if (chgLo >= 0) {
        s.percent = chgLo;
        s.charging = true;
    } else {
        s.percent = box;
        s.charging = boxChg;
    }
    if (s.percent < 0) return false;
    s.full = s.charging && s.percent >= 100;
    s.detail = L"L " + PctStr(left) + (leftChg ? L" \x26A1" : L"") +
               L", R " + PctStr(right) + (rightChg ? L" \x26A1" : L"") +
               L", case " + PctStr(box) + (boxChg ? L" \x26A1" : L"");
    if (suffix && *suffix) s.detail += suffix;
    if (left >= 0) s.batteries.push_back({ L"Left", left, leftChg, left >= 100 && leftChg });
    if (right >= 0) s.batteries.push_back({ L"Right", right, rightChg, right >= 100 && rightChg });
    if (box >= 0) s.batteries.push_back({ L"Case", box, boxChg, box >= 100 && boxChg });
    return true;
}

bool PickAirPodsBle(uint16_t pid, bool connected, AirPodsBle::Advert& best) {
    std::vector<AirPodsBle::Advert> snapshot;
    {
        std::lock_guard<std::mutex> lk(g_bleLock);
        snapshot.reserve(g_airpodsAdverts.size());
        for (const auto& [addr, a] : g_airpodsAdverts) snapshot.push_back(a);
    }
    return AirPodsBle::PickBestAdvert(snapshot, pid, connected, GetTickCount64(), best);
}

struct AppleAudioDev {
    std::wstring name;
    uint16_t pid = 0;
    uint64_t addr = 0;
    bool connected = false;
};

std::vector<AppleAudioDev> PairedAppleAudioDevices() {
    std::vector<AppleAudioDev> out;
    auto paired = GetPairedBtDevices(false);
    for (const auto& p : paired) {
        bool appleVid = (p.vid == 0x004C);
        bool appleAudioPid = appleVid && ((p.pid & 0xFF00) == 0x2000);
        std::wstring up = UpperWide(p.name);
        bool looksApple = up.find(L"AIRPODS") != std::wstring::npos ||
                          up.find(L"BEATS") != std::wstring::npos ||
                          up.find(L"POWERBEATS") != std::wstring::npos;
        if (appleAudioPid || (p.connected && looksApple)) {
            AppleAudioDev d;
            d.name = p.name;
            d.pid = p.pid;
            d.addr = p.addr;
            d.connected = p.connected;
            out.push_back(std::move(d));
        }
    }
    std::sort(out.begin(), out.end(), [](const AppleAudioDev& a, const AppleAudioDev& b) {
        return a.connected > b.connected;
    });
    return out;
}

// ---- Reusable IOBluetooth RFCOMM Session Helper -----------------------------------------------

struct RfcommSessionState {
    std::mutex mu;
    std::condition_variable cv;
    bool sdpDone = false;
    bool opened = false;
    bool openDone = false;
    bool closed = false;
    IOBluetoothRFCOMMChannel* channel = nil;
    std::vector<uint8_t> rxBuf;
};

}  // namespace

@interface WbRfcommDelegate : NSObject <IOBluetoothDeviceAsyncCallbacks, IOBluetoothRFCOMMChannelDelegate>
@property(nonatomic, assign) std::shared_ptr<RfcommSessionState> state;
@end

@implementation WbRfcommDelegate

- (void)remoteNameRequestComplete:(IOBluetoothDevice*)device status:(IOReturn)status {
    (void)device;
    (void)status;
}

- (void)connectionComplete:(IOBluetoothDevice*)device status:(IOReturn)status {
    (void)device;
    (void)status;
}

- (void)sdpQueryComplete:(IOBluetoothDevice*)device status:(IOReturn)status {
    (void)device;
    (void)status;
    auto st = _state;
    if (!st) return;
    {
        std::lock_guard<std::mutex> lk(st->mu);
        st->sdpDone = true;
    }
    st->cv.notify_all();
}

- (void)rfcommChannelOpenComplete:(IOBluetoothRFCOMMChannel*)rfcommChannel status:(IOReturn)error {
    auto st = _state;
    if (!st) return;
    {
        std::lock_guard<std::mutex> lk(st->mu);
        st->openDone = true;
        st->opened = (error == kIOReturnSuccess && rfcommChannel != nil);
        st->channel = st->opened ? rfcommChannel : nil;
    }
    st->cv.notify_all();
}

- (void)rfcommChannelData:(IOBluetoothRFCOMMChannel*)rfcommChannel data:(void*)dataPointer length:(size_t)dataLength {
    (void)rfcommChannel;
    auto st = _state;
    if (!st || !dataPointer || dataLength == 0) return;
    const uint8_t* bytes = static_cast<const uint8_t*>(dataPointer);
    {
        std::lock_guard<std::mutex> lk(st->mu);
        if (st->closed || st->rxBuf.size() >= 16384) return;
        st->rxBuf.insert(st->rxBuf.end(), bytes, bytes + dataLength);
    }
    st->cv.notify_all();
}

- (void)rfcommChannelClosed:(IOBluetoothRFCOMMChannel*)rfcommChannel {
    (void)rfcommChannel;
    auto st = _state;
    if (!st) return;
    {
        std::lock_guard<std::mutex> lk(st->mu);
        st->closed = true;
        st->openDone = true;
        st->channel = nil;
    }
    st->cv.notify_all();
}

@end

namespace {

bool RfcommWriteBytes(IOBluetoothRFCOMMChannel* chan, const std::vector<uint8_t>& data) {
    if (!chan || data.empty()) return false;
    uint16_t mtu = [chan getMTU];
    if (mtu == 0) mtu = 128;
    size_t off = 0;
    while (off < data.size()) {
        UInt16 chunk = (UInt16)std::min<size_t>(mtu, data.size() - off);
        if ([chan writeSync:const_cast<uint8_t*>(data.data() + off) length:chunk] != kIOReturnSuccess)
            return false;
        off += chunk;
    }
    return true;
}

std::vector<IOBluetoothSDPServiceRecord*> DeviceServiceRecords(uint64_t addr, NSArray<IOBluetoothSDPUUID*>* sdpUuids) {
    std::vector<IOBluetoothSDPServiceRecord*> out;
    if (!addr || !IsBluetoothRadioReady()) return out;

    auto st = std::make_shared<RfcommSessionState>();
    WbRfcommDelegate* del = [[WbRfcommDelegate alloc] init];
    del.state = st;

    BOOL needSdp = NO;
    MacBtRunLoop::Instance().RunSync([&] {
        IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
        if (!dev || ![dev isConnected]) return;
        for (IOBluetoothSDPUUID* u in sdpUuids) {
            IOBluetoothSDPServiceRecord* rec = [dev getServiceRecordForUUID:u];
            if (rec) out.push_back(rec);
        }
        if (out.empty() && !dev.services.count) {
            if ([dev performSDPQuery:del uuids:sdpUuids] == kIOReturnSuccess)
                needSdp = YES;
        }
    });

    if (needSdp) {
        std::unique_lock<std::mutex> lk(st->mu);
        st->cv.wait_for(lk, std::chrono::milliseconds(2500), [&] { return st->sdpDone; });
        MacBtRunLoop::Instance().RunSync([&] {
            IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
            if (!dev) return;
            for (IOBluetoothSDPUUID* u in sdpUuids) {
                IOBluetoothSDPServiceRecord* rec = [dev getServiceRecordForUUID:u];
                if (rec) out.push_back(rec);
            }
        });
    }
    return out;
}

template <class OnOpenFn, class OnBytesFn>
bool RfcommRunSession(uint64_t addr, IOBluetoothSDPUUID* uuid, int openTimeoutMs, int ioTimeoutMs,
                      OnOpenFn&& onOpen, OnBytesFn&& onBytes) {
    if (!addr || !uuid || !IsBluetoothRadioReady()) return false;

    auto recs = DeviceServiceRecords(addr, @[ uuid ]);
    if (recs.empty()) return false;

    BluetoothRFCOMMChannelID chanId = 0;
    bool hasChanId = false;
    for (IOBluetoothSDPServiceRecord* rec : recs) {
        if ([rec getRFCOMMChannelID:&chanId] == kIOReturnSuccess && chanId != 0) {
            hasChanId = true;
            break;
        }
    }
    if (!hasChanId) return false;

    auto st = std::make_shared<RfcommSessionState>();
    WbRfcommDelegate* del = [[WbRfcommDelegate alloc] init];
    del.state = st;

    IOReturn openRes = kIOReturnError;
    MacBtRunLoop::Instance().RunSync([&] {
        IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
        if (!dev || ![dev isConnected]) return;
        IOBluetoothRFCOMMChannel* ch = nil;
        openRes = [dev openRFCOMMChannelAsync:&ch withChannelID:chanId delegate:del];
        if (openRes == kIOReturnSuccess && ch) {
            std::lock_guard<std::mutex> lk(st->mu);
            st->channel = ch;
        }
    });
    if (openRes != kIOReturnSuccess) return false;

    {
        std::unique_lock<std::mutex> lk(st->mu);
        st->cv.wait_for(lk, std::chrono::milliseconds(openTimeoutMs), [&] { return st->openDone; });
        if (!st->opened || !st->channel || st->closed) {
            IOBluetoothRFCOMMChannel* ch = st->channel;
            lk.unlock();
            if (ch) {
                MacBtRunLoop::Instance().RunSync([ch] { [ch closeChannel]; });
            }
            return false;
        }
    }

    bool ok = false;
    IOBluetoothRFCOMMChannel* ch = st->channel;
    if (onOpen(ch)) {
        auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(ioTimeoutMs);
        std::vector<uint8_t> buf;
        for (;;) {
            {
                std::unique_lock<std::mutex> lk(st->mu);
                if (!st->rxBuf.empty()) {
                    buf.insert(buf.end(), st->rxBuf.begin(), st->rxBuf.end());
                    st->rxBuf.clear();
                }
            }
            if (!buf.empty() && onBytes(ch, buf)) {
                ok = true;
                break;
            }
            if (std::chrono::steady_clock::now() >= deadline) break;
            std::unique_lock<std::mutex> lk(st->mu);
            if (st->closed) break;
            if (st->rxBuf.empty()) {
                st->cv.wait_until(lk, deadline, [&] { return !st->rxBuf.empty() || st->closed; });
            }
        }
    }

    MacBtRunLoop::Instance().RunSync([ch] {
        if (ch && [ch isOpen]) [ch closeChannel];
    });
    return ok;
}

// ---- Galaxy Buds ------------------------------------------------------------------------------

bool LooksLikeBuds(const std::wstring& name) {
    return LowerWide(name).find(L"buds") != std::wstring::npos;
}

// ---- Nothing / CMF Ear ------------------------------------------------------------------------

bool LooksLikeNothingEar(const std::wstring& name) {
    std::wstring n = LowerWide(name);
    if (n.find(L"nothing") != std::wstring::npos &&
        (n.find(L"ear") != std::wstring::npos || n.find(L"buds") != std::wstring::npos))
        return true;
    return n.find(L"ear (") != std::wstring::npos || n.find(L"ear 3a") != std::wstring::npos ||
           n.find(L"cmf buds") != std::wstring::npos;
}

// ---- Sony Headphones (MDR) --------------------------------------------------------------------

bool QuerySonyMdr(uint64_t addr, const uint8_t uuidBytes[16], bool preferSingle, SonyMdr::Battery& b) {
    IOBluetoothSDPUUID* uuid = UuidFromGuidBytes(uuidBytes);
    auto recs = DeviceServiceRecords(addr, @[ uuid ]);
    if (recs.empty()) return false;
    BluetoothRFCOMMChannelID chanId = 0;
    if ([recs.front() getRFCOMMChannelID:&chanId] != kIOReturnSuccess || chanId == 0) return false;

    auto st = std::make_shared<RfcommSessionState>();
    WbRfcommDelegate* del = [[WbRfcommDelegate alloc] init];
    del.state = st;

    IOReturn openRes = kIOReturnError;
    MacBtRunLoop::Instance().RunSync([&] {
        IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
        if (!dev || ![dev isConnected]) return;
        IOBluetoothRFCOMMChannel* ch = nil;
        openRes = [dev openRFCOMMChannelAsync:&ch withChannelID:chanId delegate:del];
        if (openRes == kIOReturnSuccess && ch) {
            std::lock_guard<std::mutex> lk(st->mu);
            st->channel = ch;
        }
    });
    if (openRes != kIOReturnSuccess) return false;

    {
        std::unique_lock<std::mutex> lk(st->mu);
        st->cv.wait_for(lk, std::chrono::milliseconds(3000), [&] { return st->openDone; });
        if (!st->opened || !st->channel || st->closed) {
            IOBluetoothRFCOMMChannel* ch = st->channel;
            lk.unlock();
            if (ch) MacBtRunLoop::Instance().RunSync([ch] { [ch closeChannel]; });
            return false;
        }
    }

    IOBluetoothRFCOMMChannel* ch = st->channel;
    uint8_t seq = 0;
    std::vector<uint8_t> stream;
    ULONGLONG sessionDeadline = GetTickCount64() + 4000;

    auto nextMessage = [&](SonyMdr::Message& msg, ULONGLONG until) -> bool {
        for (;;) {
            if (SonyMdr::TakeMessage(stream, msg)) return true;
            ULONGLONG now = GetTickCount64();
            if (now >= until || stream.size() > 8192) return false;
            std::unique_lock<std::mutex> lk(st->mu);
            if (!st->rxBuf.empty()) {
                stream.insert(stream.end(), st->rxBuf.begin(), st->rxBuf.end());
                st->rxBuf.clear();
                continue;
            }
            if (st->closed) return false;
            st->cv.wait_for(lk, std::chrono::milliseconds(until - now), [&] {
                return !st->rxBuf.empty() || st->closed;
            });
            if (!st->rxBuf.empty()) {
                stream.insert(stream.end(), st->rxBuf.begin(), st->rxBuf.end());
                st->rxBuf.clear();
            } else if (st->closed || GetTickCount64() >= until) {
                return false;
            }
        }
    };

    auto ask = [&](const std::vector<uint8_t>& payload, uint8_t replyId, int timeoutMs,
                   SonyMdr::Message& reply, bool matchSubType = false) -> bool {
        if (!RfcommWriteBytes(ch, SonyMdr::Encode(SonyMdr::kTypeCommand, seq, payload))) return false;
        ULONGLONG until = std::min(sessionDeadline, GetTickCount64() + (ULONGLONG)timeoutMs);
        SonyMdr::Message m;
        while (nextMessage(m, until)) {
            if (m.type == SonyMdr::kTypeAck) {
                seq = m.seq;
                continue;
            }
            if (m.type != SonyMdr::kTypeCommand) continue;
            RfcommWriteBytes(ch, SonyMdr::Encode(SonyMdr::kTypeAck, (uint8_t)(1 - m.seq), {}));
            if (!m.payload.empty() && m.payload[0] == replyId &&
                (!matchSubType || payload.size() < 2 || (m.payload.size() >= 2 && m.payload[1] == payload[1]))) {
                reply = m;
                return true;
            }
        }
        return false;
    };

    bool ok = false;
    SonyMdr::Message m;
    bool v2 = ask({ 0x00, 0x00 }, 0x01, 1200, m) && m.payload.size() >= 8;
    uint8_t req = v2 ? SonyMdr::kBatteryRequestV2 : SonyMdr::kBatteryRequestV1;
    uint8_t rep = v2 ? SonyMdr::kBatteryReplyV2 : SonyMdr::kBatteryReplyV1;

    auto single = [&](uint8_t type) {
        SonyMdr::Battery tmp;
        if (!ask({ req, type }, rep, 1200, m, true) || !SonyMdr::ParseBattery(m.payload, tmp) || tmp.dual)
            return false;
        b = tmp;
        return true;
    };
    auto dual = [&](uint8_t type, uint8_t caseType) {
        SonyMdr::Battery tmp;
        if (!ask({ req, type }, rep, 1200, m, true) || !SonyMdr::ParseBattery(m.payload, tmp) || !tmp.dual)
            return false;
        if (caseType != 0xFF && ask({ req, caseType }, rep, 800, m, true))
            SonyMdr::ParseBattery(m.payload, tmp);
        if (tmp.level < 0) return false;
        b = tmp;
        return true;
    };

    if (v2) {
        SonyMdr::BatteryCaps caps;
        if (ask({ SonyMdr::kSupportFuncRequest, 0x00 }, SonyMdr::kSupportFuncReply, 1200, m, true))
            SonyMdr::ParseSupportFunctions(m.payload, caps);
        if (caps.known) {
            if (caps.hasDual) ok = dual(caps.dualType, caps.hasCase ? caps.caseType : 0xFF);
            else if (caps.hasSingle)
                ok = single(caps.singleType) ||
                     (caps.singleType != SonyMdr::kBatterySingle && single(SonyMdr::kBatterySingle));
        } else if (preferSingle) {
            ok = single(SonyMdr::kBatterySingle) || single(SonyMdr::kBatterySingleV2) ||
                 dual(SonyMdr::kBatteryDual, SonyMdr::kBatteryCase) ||
                 dual(SonyMdr::kBatteryDualV2, SonyMdr::kBatteryCase);
        } else {
            ok = dual(SonyMdr::kBatteryDual, SonyMdr::kBatteryCase) ||
                 dual(SonyMdr::kBatteryDualV2, SonyMdr::kBatteryCase) ||
                 single(SonyMdr::kBatterySingle) || single(SonyMdr::kBatterySingleV2);
        }
    } else if (single(SonyMdr::kBatterySingle)) {
        ok = true;
    } else {
        ok = dual(SonyMdr::kBatteryDual, SonyMdr::kBatteryCase);
    }

    MacBtRunLoop::Instance().RunSync([ch] {
        if (ch && [ch isOpen]) [ch closeChannel];
    });
    return ok;
}

// ---- Soundcore RFCOMM -------------------------------------------------------------------------

bool LooksLikeSoundcore(const std::wstring& name) {
    std::string n = LowerAscii(name);
    static const char* const kHints[] = {
        "soundcore", "anker",
        "life q20", "life q30", "life q35", "life tune", "life p3", "life a3", "life dot", "life note",
        "space q45", "space one", "space a40",
        "liberty ", "sport x10", "sport x20", "aerofit", "aeroclip", "vr p10", "sleep a10", "sleep a20",
    };
    for (const char* h : kHints)
        if (n.find(h) != std::string::npos) return true;
    return false;
}

bool IsSoundcoreVendorUuid(IOBluetoothSDPUUID* u) {
    if (!u || u.length != 16) return false;
    const uint8_t* b = static_cast<const uint8_t*>(u.bytes);
    // 0cf12d31-fac3-4553-bd80-d6832e7XXXXX
    return b[0] == 0x0C && b[1] == 0xF1 && b[2] == 0x2D && b[3] == 0x31 &&
           b[4] == 0xFA && b[5] == 0xC3 && b[6] == 0x45 && b[7] == 0x53 &&
           b[8] == 0xBD && b[9] == 0x80 && b[10] == 0xD6 && b[11] == 0x83 &&
           b[12] == 0x2E && (b[13] & 0xF0) == 0x70;
}

struct SoundcoreModelCache {
    Soundcore::Scale scale;
    bool dualHint = false;
    bool probed = false;
    int lastPercent = -1;
    bool lastCharging = false;
    bool lastDual = false;
    int lastLeft = -1;
    int lastRight = -1;
};

std::map<uint64_t, SoundcoreModelCache> g_soundcoreCache;

bool QuerySoundcoreChannel(const PairedBtInfo& dev, BluetoothRFCOMMChannelID chanId, bool isFastPair,
                           Soundcore::BatteryStatus& out) {
    auto st = std::make_shared<RfcommSessionState>();
    WbRfcommDelegate* del = [[WbRfcommDelegate alloc] init];
    del.state = st;

    IOReturn openRes = kIOReturnError;
    MacBtRunLoop::Instance().RunSync([&] {
        IOBluetoothDevice* btDev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(dev.addr)];
        if (!btDev || ![btDev isConnected]) return;
        IOBluetoothRFCOMMChannel* ch = nil;
        openRes = [btDev openRFCOMMChannelAsync:&ch withChannelID:chanId delegate:del];
        if (openRes == kIOReturnSuccess && ch) {
            std::lock_guard<std::mutex> lk(st->mu);
            st->channel = ch;
        }
    });
    if (openRes != kIOReturnSuccess) return false;

    {
        std::unique_lock<std::mutex> lk(st->mu);
        st->cv.wait_for(lk, std::chrono::milliseconds(2500), [&] { return st->openDone; });
        if (!st->opened || !st->channel || st->closed) {
            IOBluetoothRFCOMMChannel* ch = st->channel;
            lk.unlock();
            if (ch) MacBtRunLoop::Instance().RunSync([ch] { [ch closeChannel]; });
            return false;
        }
    }

    IOBluetoothRFCOMMChannel* ch = st->channel;
    bool ok = false;

    if (isFastPair) {
        ULONGLONG deadline = GetTickCount64() + 2800;
        std::vector<uint8_t> buf;
        while (GetTickCount64() < deadline) {
            {
                std::unique_lock<std::mutex> lk(st->mu);
                if (st->rxBuf.empty() && !st->closed) {
                    st->cv.wait_for(lk, std::chrono::milliseconds(300), [&] {
                        return !st->rxBuf.empty() || st->closed;
                    });
                }
                if (!st->rxBuf.empty()) {
                    buf.insert(buf.end(), st->rxBuf.begin(), st->rxBuf.end());
                    st->rxBuf.clear();
                } else if (st->closed) {
                    break;
                }
            }
            if (!buf.empty() && Soundcore::ParseFastPairStream(buf.data(), buf.size(), out)) {
                ok = true;
                break;
            }
        }
    } else {
        auto exchange = [&](Soundcore::Command cmd, Soundcore::Packet& reply, int timeoutMs) -> bool {
            auto req = Soundcore::BuildEmptyRequest(cmd);
            std::vector<uint8_t> reqVec(req.begin(), req.end());
            if (!RfcommWriteBytes(ch, reqVec)) return false;
            std::vector<uint8_t> buf;
            ULONGLONG deadline = GetTickCount64() + (ULONGLONG)timeoutMs;
            while (buf.size() < 4096) {
                ULONGLONG now = GetTickCount64();
                if (now >= deadline) break;
                std::unique_lock<std::mutex> lk(st->mu);
                if (st->rxBuf.empty() && !st->closed) {
                    st->cv.wait_for(lk, std::chrono::milliseconds(deadline - now), [&] {
                        return !st->rxBuf.empty() || st->closed;
                    });
                }
                if (!st->rxBuf.empty()) {
                    buf.insert(buf.end(), st->rxBuf.begin(), st->rxBuf.end());
                    st->rxBuf.clear();
                    lk.unlock();
                    if (Soundcore::FindInboundPacket(buf.data(), buf.size(), cmd, reply))
                        return true;
                } else if (st->closed) {
                    break;
                }
            }
            return false;
        };

        SoundcoreModelCache& cache = g_soundcoreCache[dev.addr];
        if (!cache.probed) {
            cache.probed = true;
            cache.scale = Soundcore::ScaleFromNameLower(LowerAscii(dev.name));
            Soundcore::Packet sn;
            if (exchange(Soundcore::kCmdSerialAndFw, sn, 600)) {
                std::string code = Soundcore::ExtractModelCode(sn.body);
                if (!code.empty()) {
                    cache.scale = Soundcore::ScaleForModelCode(code);
                    cache.dualHint = Soundcore::IsDualModelCode(code);
                }
            }
        }

        Soundcore::Packet lvl;
        if (exchange(Soundcore::kCmdBatteryLevel, lvl, 1000) &&
            Soundcore::ParseBatteryLevelBody(lvl.body, cache.scale, out)) {
            ok = true;
            Soundcore::Packet chg;
            if (exchange(Soundcore::kCmdBatteryCharging, chg, 800))
                Soundcore::ApplyBatteryChargingBody(chg.body, out);
        } else {
            Soundcore::Packet state;
            if (exchange(Soundcore::kCmdState, state, 1200)) {
                std::string code = Soundcore::ExtractModelCode(state.body);
                if (!code.empty()) {
                    cache.scale = Soundcore::ScaleForModelCode(code);
                    cache.dualHint = Soundcore::IsDualModelCode(code);
                }
                ok = Soundcore::ParseStateUpdateBody(state.body, cache.scale, cache.dualHint, out);
            }
        }
    }

    MacBtRunLoop::Instance().RunSync([ch] {
        if (ch && [ch isOpen]) [ch closeChannel];
    });
    return ok;
}

// ---- Moto Buds CRC32 Frame Helpers ------------------------------------------------------------

uint32_t MotoCrc32(const std::vector<uint8_t>& v) {
    uint32_t c = 0xFFFFFFFFu;
    for (uint8_t b : v) {
        c ^= b;
        for (int k = 0; k < 8; ++k) c = (c >> 1) ^ (0xEDB88320u & (0u - (c & 1)));
    }
    return ~c;
}

std::vector<uint8_t> MotoRequest(uint16_t seq) {
    std::vector<uint8_t> frame = { 0x00, 0x05, 0x80, 0x00, 0x00, 0x00, (uint8_t)seq, (uint8_t)(seq >> 8) };
    std::vector<uint8_t> v = { 'H', 'E', 'A', 'D', (uint8_t)frame.size(), (uint8_t)(frame.size() >> 8) };
    v.insert(v.end(), frame.begin(), frame.end());
    uint32_t crc = MotoCrc32(v);
    for (int i = 0; i < 4; ++i) v.push_back((uint8_t)(crc >> (8 * i)));
    v.insert(v.end(), { 'T', 'A', 'I', 'L' });
    return v;
}

struct MotoBattery {
    int left = -1, right = -1, caseLevel = -1;
    bool leftChg = false, rightChg = false, caseChg = false;
};

void MotoLevel(uint8_t b, int& level, bool& charging) {
    if (b == 0xFF) return;
    level = (b & 0x7F) > 100 ? 100 : (b & 0x7F);
    charging = (b & 0x80) != 0;
}

bool MotoFindBattery(const std::vector<uint8_t>& stream, MotoBattery& out) {
    size_t i = 0;
    while (i + 4 <= stream.size()) {
        if (!(stream[i] == 'H' && stream[i + 1] == 'E' && stream[i + 2] == 'A' && stream[i + 3] == 'D')) {
            ++i;
            continue;
        }
        if (i + 6 > stream.size()) return false;
        size_t len = stream[i + 4] | (stream[i + 5] << 8);
        if (i + 14 + len > stream.size()) return false;
        const uint8_t* tail = stream.data() + i + 10 + len;
        if (!(tail[0] == 'T' && tail[1] == 'A' && tail[2] == 'I' && tail[3] == 'L')) {
            ++i;
            continue;
        }
        const uint8_t* f = stream.data() + i + 6;
        if (len >= 8) {
            uint16_t op = (uint16_t)((f[0] << 8) | f[1]);
            size_t plen = f[4] | (f[5] << 8);
            if ((op == 5 || op == 9) && plen >= 3 && 8 + plen <= len) {
                MotoBattery b;
                MotoLevel(f[8], b.left, b.leftChg);
                MotoLevel(f[9], b.right, b.rightChg);
                MotoLevel(f[10], b.caseLevel, b.caseChg);
                if (b.left >= 0 || b.right >= 0 || b.caseLevel >= 0) {
                    out = b;
                    return true;
                }
            }
        }
        i += 14 + len;
    }
    return false;
}

// ---- Huawei FreeBuds Gate & Helpers -----------------------------------------------------------

bt_session::Gate<huawei_freebuds::Battery> g_huaweiGate;

void ApplyHuaweiBattery(DeviceStatus& s, const huawei_freebuds::Battery& b) {
    s.kind = DeviceKind::Headset;
    s.batteries.clear();
    s.detail.clear();
    const wchar_t* names[] = { L"Left", L"Right", L"Case" };
    const wchar_t* labels[] = { L"L ", L"R ", L"case " };
    int disLo = -1, chgLo = -1;
    for (size_t i = 0; i < 3; ++i) {
        if (b.level[i] < 0) continue;
        s.batteries.push_back({ names[i], b.level[i], b.charging[i], b.level[i] == 100 && b.charging[i] });
        if (!s.detail.empty()) s.detail += L", ";
        s.detail += labels[i];
        s.detail += std::to_wstring(b.level[i]) + L"%";
        if (b.charging[i]) s.detail += L" \x26a1";
        if (i < 2) {
            int& dst = b.charging[i] ? chgLo : disLo;
            if (dst < 0 || b.level[i] < dst) dst = b.level[i];
        }
    }
    if (disLo >= 0) {
        s.percent = disLo;
        s.charging = false;
    } else if (chgLo >= 0) {
        s.percent = chgLo;
        s.charging = true;
    }
}

// ---- BLE GATT Background Workers (Marshall, JBL Flip 7, GameSir Cyclone Pro, Armor X Pro) -----

struct CachedBleResult {
    bool running = false;
    ULONGLONG lastAttempt = 0;
    ULONGLONG lastOk = 0;
    int percent = -1;
    bool charging = false;
};

// Armor X Pro USB 045E:0B12 check via IORegistry
bool IsUsbDevicePresent(uint16_t targetVid, uint16_t targetPid, const PollContext& ctx) {
    for (const auto& c : ctx.colls) {
        if (c.vid == targetVid && c.pid == targetPid) return true;
    }
    for (const char* cls : { "IOUSBHostDevice", "IOUSBDevice" }) {
        io_iterator_t iter = IO_OBJECT_NULL;
        if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(cls), &iter) != KERN_SUCCESS ||
            iter == IO_OBJECT_NULL)
            continue;
        bool found = false;
        io_service_t svc = IO_OBJECT_NULL;
        while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
            int vid = ReadIntProp(svc, CFSTR("idVendor"));
            int pid = ReadIntProp(svc, CFSTR("idProduct"));
            IOObjectRelease(svc);
            if (vid == targetVid && pid == targetPid) {
                found = true;
                break;
            }
        }
        IOObjectRelease(iter);
        if (found) return true;
    }
    return false;
}

}  // namespace

// ---- Exported macOS Bluetooth Functions -------------------------------------------------------

bool DisconnectBluetoothAddress(uint64_t addr) {
    if (!addr || !IsBluetoothRadioReady()) return false;
    bool ok = false;
    MacBtRunLoop::Instance().RunSync([addr, &ok] {
        @try {
            IOBluetoothDevice* dev = [IOBluetoothDevice deviceWithAddressString:FormatMacColons(addr)];
            if (dev && [dev isConnected]) {
                ok = ([dev closeConnection] == kIOReturnSuccess);
            }
        } @catch (NSException*) {
            ok = false;
        }
    });
    return ok;
}

void PollAirPods(PollContext& ctx) {
    if (!IsBluetoothRadioReady()) return;

    auto devices = PairedAppleAudioDevices();
    auto regBatteries = ScanIoRegistryBtBatteries();
    if (devices.empty() && regBatteries.empty()) return;

    bool anyNewAap = false;
    for (const auto& d : devices) {
        if (!d.addr) continue;
        if (d.connected) {
            if (EnsureAapSession(d.addr)) anyNewAap = true;
        } else {
            ReleaseAapSession(d.addr);
        }
    }

    if (anyNewAap) {
        for (int i = 0; i < 12; ++i) {
            bool allSettled = true;
            for (const auto& d : devices) {
                if (!d.connected || !d.addr) continue;
                AirPodsAap::BatteryReading tmp;
                if (!GetAapReading(d.addr, tmp) && IsAapStarting(d.addr)) {
                    allSettled = false;
                    break;
                }
            }
            if (allSettled) break;
            Sleep(100);
        }
    }

    bool needBle = false;
    for (const auto& d : devices) {
        AirPodsAap::BatteryReading tmp;
        if (!(d.connected && d.addr && GetAapReading(d.addr, tmp) && tmp.HasAny())) {
            needBle = true;
            break;
        }
    }

    if (needBle && EnsureCoreBluetoothWatcher()) {
        for (int i = 0; i < 10; ++i) {
            AirPodsBle::Advert a;
            bool any = false;
            for (const auto& d : devices) any |= PickAirPodsBle(d.pid, d.connected, a);
            if (any) break;
            Sleep(150);
        }
    }

    std::set<uint16_t> usedPid;
    for (const auto& d : devices) {
        if (d.pid && !d.connected && usedPid.count(d.pid)) continue;

        DeviceStatus s;
        s.name = d.name.empty() ? L"AirPods" : d.name;
        s.key = L"airpods:" + Hex4(d.pid) + L":" + s.name;
        s.kind = AirPodsBle::IsSpeakerModel(d.pid) ? DeviceKind::Speaker : DeviceKind::Headset;
        s.vid = 0x004C;
        s.via = L"Bluetooth";
        s.graceSec = d.connected ? 300 : 0;

        // 1. 1% AAP via IOBluetoothL2CAPChannel PSM 0x1001
        AirPodsAap::BatteryReading b;
        if (d.connected && d.addr && GetAapReading(d.addr, b) && b.HasAny()) {
            const bool single = b.singleModel || AirPodsBle::IsSingleBatteryModel(d.pid);
            if (single) {
                int pct = b.single;
                bool chg = b.singleCharging;
                if (pct < 0 && b.left >= 0) { pct = b.left; chg = b.leftCharging; }
                if (pct < 0 && b.right >= 0) { pct = b.right; chg = b.rightCharging; }
                if (pct >= 0) {
                    s.percent = pct;
                    s.charging = chg;
                    s.full = s.charging && s.percent >= 100;
                    s.detail = L"AAP";
                    if (d.pid) usedPid.insert(d.pid);
                    ctx.out.push_back(s);
                    continue;
                }
            } else if (FillDualBudStatus(s, b.left, b.leftCharging, b.right, b.rightCharging,
                                         b.box, b.boxCharging, L" \x00B7 AAP")) {
                if (d.pid) usedPid.insert(d.pid);
                ctx.out.push_back(s);
                continue;
            }
        }

        // 2. IORegistry Apple Bluetooth battery properties
        bool usedIoReg = false;
        if (d.connected) {
            for (const auto& rb : regBatteries) {
                bool match = (d.addr && rb.addr == d.addr) ||
                             (!d.name.empty() && !rb.name.empty() && LowerWide(rb.name) == LowerWide(d.name));
                if (!match) continue;
                if (rb.left >= 0 || rb.right >= 0 || rb.casePct >= 0) {
                    if (FillDualBudStatus(s, rb.left, false, rb.right, false, rb.casePct, false, nullptr)) {
                        usedIoReg = true;
                        break;
                    }
                } else if (rb.single >= 0) {
                    s.percent = rb.single;
                    s.charging = rb.charging;
                    s.full = s.charging && s.percent >= 100;
                    usedIoReg = true;
                    break;
                }
            }
        }
        if (usedIoReg) {
            if (d.pid) usedPid.insert(d.pid);
            ctx.out.push_back(s);
            continue;
        }

        // 3. BLE Continuity 0x004C proximity pairing advertisements (10% steps)
        AirPodsBle::Advert a;
        if (!PickAirPodsBle(d.pid, d.connected, a)) continue;
        if (d.pid) usedPid.insert(d.pid);
        if (a.single) {
            s.percent = a.left;
            s.charging = a.leftChg;
            s.full = s.charging && s.percent >= 100;
        } else {
            if (!FillDualBudStatus(s, a.left, a.leftChg, a.right, a.rightChg, a.box, a.boxChg, nullptr))
                continue;
        }
        ctx.out.push_back(s);
    }
}

void ShutdownAirPods() {
    std::vector<uint64_t> addrs;
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        for (const auto& [addr, del] : g_aapDelegates) addrs.push_back(addr);
    }
    for (uint64_t addr : addrs) ReleaseAapSession(addr);
}

std::wstring DumpAirPodsStatus() {
    std::wstring out = L"\nApple AirPods / Beats:\n";
    auto devices = PairedAppleAudioDevices();
    if (devices.empty()) {
        out += L"  paired devices: none\n";
    } else {
        for (const auto& d : devices) {
            out += L"  " + (d.name.empty() ? std::wstring(L"(unnamed)") : d.name) +
                   L"  PID=" + Hex4(d.pid) +
                   L"  addr=" + (d.addr ? FormatMac12Upper(d.addr) : L"none") +
                   L"  connected=" + (d.connected ? L"true" : L"false") + L"\n";
        }
    }
    {
        std::lock_guard<std::mutex> lk(g_aapMu);
        for (const auto& [addr, st] : g_aapStates) {
            out += L"  AAP session " + FormatMac12Upper(addr) +
                   L": connected=" + (st.connected ? L"true" : L"false") +
                   L" status=" + st.lastStatus + L"\n";
        }
    }
    {
        ULONGLONG now = GetTickCount64();
        std::lock_guard<std::mutex> lk(g_bleLock);
        out += L"  BLE 0x07 cache entries: " + std::to_wstring(g_airpodsAdverts.size()) + L"\n";
        for (const auto& [addr, a] : g_airpodsAdverts) {
            ULONGLONG ageSec = now >= a.tick ? (now - a.tick) / 1000 : 0;
            out += L"    BLE=" + FormatMac12Upper(addr) +
                   L" model=" + Hex4(a.model) +
                   L" rssi=" + std::to_wstring(a.rssi) +
                   L" age=" + std::to_wstring(ageSec) + L"s";
            if (a.single) {
                out += L" single=" + PctStr(a.left) + (a.leftChg ? L"+" : L"");
            } else {
                out += L" L=" + PctStr(a.left) + (a.leftChg ? L"+" : L"") +
                       L" R=" + PctStr(a.right) + (a.rightChg ? L"+" : L"") +
                       L" case=" + PctStr(a.box) + (a.boxChg ? L"+" : L"");
            }
            out += L"\n";
        }
    }
    return out;
}

void PollGalaxyBuds(PollContext& ctx) {
    static bt_session::Gate<DeviceStatus> gate;
    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> list;
    std::vector<uint64_t> connected;
    for (const auto& d : paired) {
        if (LooksLikeBuds(d.name)) {
            list.push_back(d);
            connected.push_back(d.addr);
        }
    }
    gate.Keep(connected);
    if (list.empty()) return;

    static const uint8_t kSppNew[16] = { 0x2e, 0x73, 0xa4, 0xad, 0x33, 0x2d, 0x41, 0xfc,
                                         0x90, 0xe2, 0x16, 0xbe, 0xf0, 0x65, 0x23, 0xf2 };
    static const uint8_t kSppStd[16] = { 0x00, 0x00, 0x11, 0x01, 0x00, 0x00, 0x10, 0x00,
                                         0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b, 0x34, 0xfb };
    static const uint8_t kSppLeg[16] = { 0x00, 0x00, 0x11, 0x02, 0x00, 0x00, 0x10, 0x00,
                                         0x80, 0x00, 0x00, 0x80, 0x5f, 0x9b, 0x34, 0xfd };

    for (const auto& b : list) {
        ULONGLONG now = GetTickCount64();
        if (!gate.MayOpen(b.addr, now)) {
            if (const DeviceStatus* last = gate.Last(b.addr)) ctx.out.push_back(*last);
            continue;
        }
        GalaxyBuds::Status st;
        auto tryService = [&](const uint8_t uuid[16], bool legacy) {
            return RfcommRunSession(
                b.addr, UuidFromGuidBytes(uuid), 2500, 2800,
                [](IOBluetoothRFCOMMChannel*) { return true; },
                [&](IOBluetoothRFCOMMChannel*, const std::vector<uint8_t>& buf) {
                    return GalaxyBuds::FindStatus(buf.data(), buf.size(), legacy, st);
                });
        };
        bool ok = tryService(kSppNew, false) || tryService(kSppStd, false) || tryService(kSppLeg, true);
        if (!ok) {
            gate.Failed(b.addr, now);
            continue;
        }
        DeviceStatus s;
        s.key = L"galaxybuds:" + b.addrHexUpper;
        s.name = b.name;
        s.via = L"Bluetooth";
        s.kind = DeviceKind::Headset;
        if (st.left >= 0 && st.right >= 0) s.percent = std::min(st.left, st.right);
        else s.percent = st.left >= 0 ? st.left : st.right;
        s.detail = L"L " + PctStr(st.left) + L", R " + PctStr(st.right);
        if (st.caseLevel >= 0) s.detail += L", case " + PctStr(st.caseLevel);
        if (st.left >= 0) s.batteries.push_back({ L"Left", st.left, false, false });
        if (st.right >= 0) s.batteries.push_back({ L"Right", st.right, false, false });
        if (st.caseLevel >= 0) s.batteries.push_back({ L"Case", st.caseLevel, false, false });
        s.graceSec = 180;
        gate.Succeeded(b.addr, now, s);
        ctx.out.push_back(s);
    }
}

void PollNothingEar(PollContext& ctx) {
    static bt_session::Gate<DeviceStatus> gate;
    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> list;
    std::vector<uint64_t> connected;
    for (const auto& d : paired) {
        if (LooksLikeNothingEar(d.name)) {
            list.push_back(d);
            connected.push_back(d.addr);
        }
    }
    gate.Keep(connected);
    if (list.empty()) return;

    static const uint8_t kNtLink[16] = { 0xae, 0xac, 0x4a, 0x03, 0xdf, 0xf5, 0x49, 0x8f,
                                         0x84, 0x3a, 0x34, 0x48, 0x7c, 0xf1, 0x33, 0xeb };

    for (const auto& b : list) {
        ULONGLONG now = GetTickCount64();
        if (!gate.MayOpen(b.addr, now)) {
            if (const DeviceStatus* last = gate.Last(b.addr)) ctx.out.push_back(*last);
            continue;
        }
        NothingEar::Status st;
        bool ok = RfcommRunSession(
            b.addr, UuidFromGuidBytes(kNtLink), 2500, 2000,
            [](IOBluetoothRFCOMMChannel* ch) {
                auto q = NothingEar::BuildBatteryQuery(1);
                return RfcommWriteBytes(ch, std::vector<uint8_t>(q.begin(), q.end()));
            },
            [&](IOBluetoothRFCOMMChannel*, const std::vector<uint8_t>& buf) {
                return NothingEar::FindStatus(buf.data(), buf.size(), st);
            });
        if (!ok) {
            gate.Failed(b.addr, now);
            continue;
        }
        DeviceStatus s;
        s.key = L"nothingear:" + b.addrHexUpper;
        s.name = b.name;
        s.via = L"Bluetooth";
        s.kind = DeviceKind::Headset;
        if (st.left >= 0 && st.right >= 0) s.percent = std::min(st.left, st.right);
        else s.percent = st.left >= 0 ? st.left : st.right;
        s.charging = st.leftCharging || st.rightCharging;
        s.detail = L"L " + PctStr(st.left) + L", R " + PctStr(st.right);
        if (st.caseLevel >= 0) s.detail += L", case " + PctStr(st.caseLevel);
        if (st.left >= 0) s.batteries.push_back({ L"Left", st.left, st.leftCharging, st.left >= 100 && st.leftCharging });
        if (st.right >= 0) s.batteries.push_back({ L"Right", st.right, st.rightCharging, st.right >= 100 && st.rightCharging });
        if (st.caseLevel >= 0) s.batteries.push_back({ L"Case", st.caseLevel, st.caseCharging, st.caseLevel >= 100 && st.caseCharging });
        s.graceSec = 180;
        gate.Succeeded(b.addr, now, s);
        ctx.out.push_back(s);
    }
}

void PollSonyHeadphones(PollContext& ctx) {
    static bt_session::Gate<DeviceStatus> gate;
    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> list;
    std::vector<uint64_t> connected;

    static const uint8_t kMdrV1[16] = { 0x96, 0xcc, 0x20, 0x3e, 0x50, 0x68, 0x46, 0xad,
                                        0xb3, 0x2d, 0xe3, 0x16, 0xf5, 0xe0, 0x69, 0xba };
    static const uint8_t kMdrV2[16] = { 0x95, 0x6c, 0x7b, 0x26, 0xd4, 0x9a, 0x4b, 0xa8,
                                        0xb0, 0x3f, 0xb1, 0x7d, 0x39, 0x3c, 0xb6, 0xe2 };

    for (const auto& d : paired) {
        std::wstring up = UpperWide(d.name);
        bool isSony = (d.vid == 0x054C) ||
                      up.find(L"WH-1000") != std::wstring::npos ||
                      up.find(L"WF-1000") != std::wstring::npos ||
                      up.find(L"WH-CH") != std::wstring::npos ||
                      up.find(L"WF-C") != std::wstring::npos ||
                      up.find(L"LINKBUDS") != std::wstring::npos ||
                      up.find(L"ULT WEAR") != std::wstring::npos;
        if (isSony) {
            list.push_back(d);
            connected.push_back(d.addr);
        }
    }
    gate.Keep(connected);
    if (list.empty()) return;

    for (const auto& h : list) {
        ULONGLONG now = GetTickCount64();
        if (!gate.MayOpen(h.addr, now)) {
            if (const DeviceStatus* last = gate.Last(h.addr)) ctx.out.push_back(*last);
            continue;
        }
        SonyMdr::Battery b;
        std::wstring up = UpperWide(h.name);
        bool preferSingle = up.find(L"WH-") != std::wstring::npos || up.find(L"ULT") != std::wstring::npos;
        if (!QuerySonyMdr(h.addr, kMdrV1, preferSingle, b) &&
            !QuerySonyMdr(h.addr, kMdrV2, preferSingle, b)) {
            gate.Failed(h.addr, now);
            continue;
        }
        DeviceStatus s;
        s.key = L"sonymdr:" + h.addrHexUpper;
        s.name = h.name;
        s.via = L"Bluetooth";
        s.kind = DeviceKind::Headset;
        s.percent = b.level;
        s.charging = b.charging;
        if (b.dual) {
            s.detail = L"L " + PctStr(b.left) + L", R " + PctStr(b.right);
            if (b.caseLevel >= 0) s.detail += L", case " + PctStr(b.caseLevel);
            if (b.left >= 0) s.batteries.push_back({ L"Left", b.left, b.leftCharging, false });
            if (b.right >= 0) s.batteries.push_back({ L"Right", b.right, b.rightCharging, false });
            if (b.caseLevel >= 0) s.batteries.push_back({ L"Case", b.caseLevel, false, false });
        }
        s.graceSec = 180;
        gate.Succeeded(h.addr, now, s);
        ctx.out.push_back(s);
    }
}

void PollSoundcore(PollContext& ctx) {
    static bt_session::Gate<int> gate;
    auto paired = GetPairedBtDevices(true);

    static const uint8_t kFastPairBytes[16] = { 0xDF, 0x21, 0xFE, 0x2C, 0x25, 0x15, 0x4F, 0xDB,
                                                0x88, 0x86, 0xF1, 0x2C, 0x4D, 0x67, 0x92, 0x7C };
    static const uint8_t kSppBytes[16] = { 0x00, 0x00, 0x11, 0x01, 0x00, 0x00, 0x10, 0x00,
                                           0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB };

    struct Candidate {
        PairedBtInfo dev;
        std::vector<std::pair<BluetoothRFCOMMChannelID, bool>> channels;  // chanId, isFastPair
    };
    std::vector<Candidate> list;
    std::vector<uint64_t> connected;

    for (const auto& d : paired) {
        std::vector<std::pair<BluetoothRFCOMMChannelID, bool>> chans;
        bool hasVendor = false;
        @autoreleasepool {
            for (IOBluetoothSDPServiceRecord* rec in d.device.services) {
                BluetoothRFCOMMChannelID cid = 0;
                if ([rec getRFCOMMChannelID:&cid] != kIOReturnSuccess || cid == 0) continue;
                IOBluetoothSDPDataElement* proto = [rec getAttributeDataElement:0x0001];
                (void)proto;
                for (id key in rec.attributes) {
                    IOBluetoothSDPDataElement* el = rec.attributes[key];
                    auto checkElem = [&](IOBluetoothSDPDataElement* item) {
                        if (!item) return false;
                        if ([item getTypeDescriptor] == kBluetoothSDPDataElementTypeUUID) {
                            return IsSoundcoreVendorUuid([item getUUIDValue]);
                        }
                        if ([item getTypeDescriptor] == kBluetoothSDPDataElementTypeDataElementSequence) {
                            for (IOBluetoothSDPDataElement* sub in [item getArrayValue]) {
                                if ([sub getTypeDescriptor] == kBluetoothSDPDataElementTypeUUID &&
                                    IsSoundcoreVendorUuid([sub getUUIDValue]))
                                    return true;
                            }
                        }
                        return false;
                    };
                    if (checkElem(el)) {
                        hasVendor = true;
                        chans.push_back({ cid, false });
                        break;
                    }
                }
            }
        }
        if (!hasVendor && !LooksLikeSoundcore(d.name)) continue;

        IOBluetoothSDPUUID* fpUuid = UuidFromGuidBytes(kFastPairBytes);
        IOBluetoothSDPUUID* sppUuid = UuidFromGuidBytes(kSppBytes);
        for (IOBluetoothSDPServiceRecord* rec : DeviceServiceRecords(d.addr, @[ fpUuid, sppUuid ])) {
            BluetoothRFCOMMChannelID cid = 0;
            if ([rec getRFCOMMChannelID:&cid] != kIOReturnSuccess || cid == 0) continue;
            bool isFp = [rec hasServiceFromArray:@[ fpUuid ]];
            chans.push_back({ cid, isFp });
        }
        connected.push_back(d.addr);
        list.push_back({ d, std::move(chans) });
    }
    gate.Keep(connected);
    if (list.empty()) return;

    for (const auto& c : list) {
        SoundcoreModelCache& cache = g_soundcoreCache[c.dev.addr];
        Soundcore::BatteryStatus st;
        bool ok = false;
        ULONGLONG now = GetTickCount64();
        if (gate.MayOpen(c.dev.addr, now)) {
            for (auto [cid, isFp] : c.channels) {
                if (QuerySoundcoreChannel(c.dev, cid, isFp, st)) {
                    ok = true;
                    break;
                }
            }
            if (ok && st.percent >= 0) gate.Succeeded(c.dev.addr, now, st.percent);
            else gate.Failed(c.dev.addr, now);
        }
        if (ok && st.percent >= 0) {
            cache.lastPercent = st.percent;
            cache.lastCharging = st.charging;
            cache.lastDual = st.dual;
            cache.lastLeft = st.left;
            cache.lastRight = st.right;
        } else if (cache.lastPercent >= 0) {
            st.percent = cache.lastPercent;
            st.charging = cache.lastCharging;
            st.dual = cache.lastDual;
            st.left = cache.lastLeft;
            st.right = cache.lastRight;
            ok = true;
        }
        if (!ok || st.percent < 0) continue;
        DeviceStatus s;
        s.key = L"soundcore:" + c.dev.addrHexUpper;
        s.name = c.dev.name;
        s.via = L"Bluetooth";
        s.kind = DeviceKind::Headset;
        s.percent = st.percent;
        s.charging = st.charging;
        if (st.dual) s.detail = L"L " + PctStr(st.left) + L", R " + PctStr(st.right);
        s.graceSec = 1800;
        ctx.out.push_back(s);
    }
}

void PollMotoBuds(PollContext& ctx) {
    static bt_session::Gate<DeviceStatus> gate;
    static uint16_t seq = 1;
    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> list;
    std::vector<uint64_t> connected;
    for (const auto& d : paired) {
        std::wstring low = LowerWide(d.name);
        if (low.find(L"moto buds") != std::wstring::npos && low.find(L"bose") == std::wstring::npos) {
            list.push_back(d);
            connected.push_back(d.addr);
        }
    }
    gate.Keep(connected);
    if (list.empty()) return;

    static const uint8_t kSvc0[16] = { 0xFC, 0x9D, 0x9F, 0xE0, 0x48, 0x99, 0x11, 0xEE,
                                       0xBE, 0x56, 0x02, 0x42, 0xAC, 0x12, 0x00, 0x02 };
    static const uint8_t kSvc1[16] = { 0x00, 0x00, 0x9F, 0xE0, 0x48, 0x99, 0x11, 0xEE,
                                       0xBE, 0x56, 0x02, 0x42, 0xAC, 0x12, 0x00, 0x02 };

    for (const auto& b : list) {
        ULONGLONG now = GetTickCount64();
        if (!gate.MayOpen(b.addr, now)) {
            if (const DeviceStatus* last = gate.Last(b.addr)) ctx.out.push_back(*last);
            continue;
        }
        MotoBattery bat;
        auto askSvc = [&](const uint8_t uuid[16]) {
            return RfcommRunSession(
                b.addr, UuidFromGuidBytes(uuid), 2500, 2000,
                [](IOBluetoothRFCOMMChannel* ch) { return RfcommWriteBytes(ch, MotoRequest(seq++)); },
                [&](IOBluetoothRFCOMMChannel*, const std::vector<uint8_t>& buf) {
                    return MotoFindBattery(buf, bat);
                });
        };
        if (!askSvc(kSvc0) && !askSvc(kSvc1)) {
            gate.Failed(b.addr, now);
            continue;
        }
        DeviceStatus s;
        s.key = L"moto:" + b.addrHexUpper;
        s.name = b.name;
        s.via = L"Bluetooth";
        s.kind = DeviceKind::Headset;
        if (bat.left >= 0 && bat.right >= 0) s.percent = std::min(bat.left, bat.right);
        else s.percent = bat.left >= 0 ? bat.left : bat.right;
        s.charging = (bat.left >= 0 && bat.leftChg) || (bat.right >= 0 && bat.rightChg);
        s.detail = L"L " + PctStr(bat.left) + L", R " + PctStr(bat.right);
        if (bat.caseLevel >= 0) s.detail += L", case " + PctStr(bat.caseLevel);
        if (bat.left >= 0) s.batteries.push_back({ L"Left", bat.left, bat.leftChg, false });
        if (bat.right >= 0) s.batteries.push_back({ L"Right", bat.right, bat.rightChg, false });
        if (bat.caseLevel >= 0) s.batteries.push_back({ L"Case", bat.caseLevel, bat.caseChg, false });
        s.graceSec = 180;
        gate.Succeeded(b.addr, now, s);
        ctx.out.push_back(s);
    }
}

bool HuaweiFreeBudsName(const std::wstring& name) {
    return huawei_freebuds::Matches(name);
}

void KeepHuaweiFreeBuds(const std::vector<std::uint64_t>& connected) {
    g_huaweiGate.Keep(connected);
}

bool ReadHuaweiFreeBuds(std::uint64_t addr, DeviceStatus& status) {
    if (!addr || !huawei_freebuds::Matches(status.name) || !status.connected) return false;
    ULONGLONG now = GetTickCount64();
    if (!g_huaweiGate.MayOpen(addr, now)) {
        if (const auto* last = g_huaweiGate.Last(addr)) {
            ApplyHuaweiBattery(status, *last);
            return true;
        }
        return false;
    }
    static const uint8_t kSpp[16] = { 0x00, 0x00, 0x11, 0x01, 0x00, 0x00, 0x10, 0x00,
                                      0x80, 0x00, 0x00, 0x80, 0x5F, 0x9B, 0x34, 0xFB };
    huawei_freebuds::Battery battery;
    bool ok = RfcommRunSession(
        addr, UuidFromGuidBytes(kSpp), 2500, 2500,
        [](IOBluetoothRFCOMMChannel* ch) {
            auto q = huawei_freebuds::Query();
            return RfcommWriteBytes(ch, std::vector<uint8_t>(q.begin(), q.end()));
        },
        [&](IOBluetoothRFCOMMChannel*, const std::vector<uint8_t>& buf) {
            return huawei_freebuds::FindBattery(buf.data(), buf.size(), battery);
        });
    if (!ok) {
        g_huaweiGate.Failed(addr, now);
        return false;
    }
    g_huaweiGate.Succeeded(addr, now, battery);
    ApplyHuaweiBattery(status, battery);
    return true;
}

void PollMarshall(PollContext& ctx) {
    static std::mutex mu;
    static std::map<uint64_t, CachedBleResult> cache;
    static bool workerRunning = false;

    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> speakers;
    static const uint8_t kFastPairUuid[16] = { 0xdf, 0x21, 0xfe, 0x2c, 0x25, 0x15, 0x4f, 0xdb,
                                               0x88, 0x86, 0xf1, 0x2c, 0x4d, 0x67, 0x92, 0x7c };
    for (const auto& d : paired) {
        if (LowerWide(d.name).rfind(L"emberton", 0) != 0) continue;
        if (!DeviceServiceRecords(d.addr, @[ UuidFromGuidBytes(kFastPairUuid) ]).empty()) {
            speakers.push_back(d);
        }
    }
    if (speakers.empty() || !CanUseCoreBluetoothSafely()) return;

    EnsureCoreBluetoothWatcher();
    std::vector<PairedBtInfo> due;
    ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lk(mu);
        if (!workerRunning) {
            for (const auto& sp : speakers) {
                auto& c = cache[sp.addr];
                ULONGLONG wait = c.lastOk && c.lastOk >= c.lastAttempt ? 120000ULL : 60000ULL;
                if (c.lastAttempt && now - c.lastAttempt < wait) continue;
                c.lastAttempt = now;
                due.push_back(sp);
            }
            if (!due.empty()) {
                workerRunning = true;
                std::thread([due]() mutable {
                    for (const auto& sp : due) {
                        FastPairStream::Info fpInfo;
                        RfcommRunSession(
                            sp.addr, UuidFromGuidBytes(kFastPairUuid), 2500, 2000,
                            [](IOBluetoothRFCOMMChannel*) { return true; },
                            [&](IOBluetoothRFCOMMChannel*, const std::vector<uint8_t>& buf) {
                                FastPairStream::Parse(buf.data(), buf.size(), fpInfo);
                                return fpInfo.hasModelId && fpInfo.hasLeAddress;
                            });
                        int lvl = -1;
                        if (fpInfo.hasModelId && fpInfo.modelId == 0x15AE46) {
                            auto cands = SnapshotBleCandidates();
                            for (const auto& cand : cands) {
                                if (!cand.name) continue;
                                std::wstring ln = LowerWide(NsToWide(cand.name));
                                if (ln.find(L"emberton") != std::wstring::npos) {
                                    lvl = ReadGattBatteryServiceLevel(cand.identifier, true);
                                    if (lvl >= 0) break;
                                }
                            }
                        }
                        if (lvl >= 0) {
                            std::lock_guard<std::mutex> lk(mu);
                            auto& c = cache[sp.addr];
                            c.percent = lvl;
                            c.lastOk = GetTickCount64();
                        }
                    }
                    std::lock_guard<std::mutex> lk(mu);
                    workerRunning = false;
                }).detach();
            }
        }
    }

    std::lock_guard<std::mutex> lk(mu);
    now = GetTickCount64();
    for (const auto& sp : speakers) {
        const auto& c = cache[sp.addr];
        if (!c.lastOk || now - c.lastOk >= 6 * 60 * 1000ULL) continue;
        DeviceStatus s;
        s.key = L"marshall:" + sp.addrHexUpper;
        s.name = sp.name;
        s.kind = DeviceKind::Speaker;
        s.via = L"Bluetooth";
        s.percent = c.percent;
        s.graceSec = 600;
        ctx.out.push_back(s);
    }
}

void PollJblSpeaker(PollContext& ctx) {
    static std::mutex mu;
    static std::map<uint64_t, CachedBleResult> cache;
    static bool workerRunning = false;

    auto paired = GetPairedBtDevices(true);
    std::vector<PairedBtInfo> speakers;
    for (const auto& d : paired) {
        if (LowerWide(d.name).find(L"jbl flip 7") != std::wstring::npos)
            speakers.push_back(d);
    }
    if (speakers.empty() || !CanUseCoreBluetoothSafely()) return;

    EnsureCoreBluetoothWatcher();
    std::vector<PairedBtInfo> due;
    ULONGLONG now = GetTickCount64();
    {
        std::lock_guard<std::mutex> lk(mu);
        if (!workerRunning) {
            for (const auto& sp : speakers) {
                auto& c = cache[sp.addr];
                ULONGLONG wait = c.lastOk && c.lastOk >= c.lastAttempt ? 60000ULL : 30000ULL;
                if (c.lastAttempt && now - c.lastAttempt < wait) continue;
                c.lastAttempt = now;
                due.push_back(sp);
            }
            if (!due.empty()) {
                workerRunning = true;
                std::thread([due]() mutable {
                    for (const auto& sp : due) {
                        auto cands = SnapshotBleCandidates();
                        for (const auto& cand : cands) {
                            if (!cand.hasJblMfg &&
                                (!cand.name || LowerWide(NsToWide(cand.name)).find(L"jbl") == std::wstring::npos))
                                continue;
                            auto parserInfo = std::make_shared<jbl_speaker::Info>();
                            auto req = std::make_shared<GattRequest>();
                            req->serviceUuid = [CBUUID UUIDWithString:@"65786365-6C70-6F69-6E74-2E636F6D0000"];
                            req->charUuid = [CBUUID UUIDWithString:@"65786365-6C70-6F69-6E74-2E636F6D0001"];
                            req->writeCharUuid = [CBUUID UUIDWithString:@"65786365-6C70-6F69-6E74-2E636F6D0002"];
                            req->writeAndNotify = true;
                            req->writePayload.assign(std::begin(jbl_speaker::request), std::end(jbl_speaker::request));
                            req->notifyParser = [parserInfo](const std::vector<uint8_t>& data) {
                                parserInfo->Feed(data.data(), data.size());
                                return parserInfo->pid == jbl_speaker::product && parserInfo->percent >= 0;
                            };
                            if (ExecuteGattRequest(cand.identifier, req, 5000) && parserInfo->percent >= 0) {
                                std::lock_guard<std::mutex> lk(mu);
                                auto& c = cache[sp.addr];
                                c.percent = parserInfo->percent;
                                c.charging = parserInfo->charging;
                                c.lastOk = GetTickCount64();
                                break;
                            }
                        }
                    }
                    std::lock_guard<std::mutex> lk(mu);
                    workerRunning = false;
                }).detach();
            }
        }
    }

    std::lock_guard<std::mutex> lk(mu);
    now = GetTickCount64();
    for (const auto& sp : speakers) {
        const auto& c = cache[sp.addr];
        if (!c.lastOk || now - c.lastOk >= 5 * 60 * 1000ULL) continue;
        DeviceStatus s;
        s.key = L"jbl-speaker:" + sp.addrHexUpper;
        s.name = sp.name;
        s.kind = DeviceKind::Speaker;
        s.percent = c.percent;
        s.charging = c.charging;
        s.via = L"Bluetooth LE";
        s.graceSec = 120;
        ctx.out.push_back(s);
    }
}

void PollGameSirBle(PollContext& ctx) {
    static constexpr USHORT kVid = 0x3537, kDonglePid = 0x1015;
    static std::mutex mu;
    static bool running = false;
    static ULONGLONG lastAttempt = 0, lastOk = 0;
    static GameSirBle::Reading reading;
    static std::wstring padId;

    bool dongle = false;
    for (const auto& c : ctx.colls) dongle |= (c.vid == kVid && c.pid == kDonglePid);

    if (!CanUseCoreBluetoothSafely()) return;
    EnsureCoreBluetoothWatcher();

    std::vector<BleGattCandidate> cands = SnapshotBleCandidates();
    NSUUID* targetUuid = nil;
    std::wstring foundAddr;
    for (const auto& c : cands) {
        if (!c.name) continue;
        if (LowerWide(NsToWide(c.name)).rfind(L"gamesir-cyclone", 0) == 0) {
            targetUuid = c.identifier;
            foundAddr = Utf8ToWide([[c.identifier UUIDString] UTF8String]);
            break;
        }
    }
    if (!targetUuid && !dongle) return;

    if (targetUuid) {
        std::lock_guard<std::mutex> lk(mu);
        ULONGLONG now = GetTickCount64();
        if (padId != foundAddr) {
            padId = foundAddr;
            lastOk = 0;
            lastAttempt = 0;
        }
        ULONGLONG wait = (lastOk && lastOk >= lastAttempt) ? 120000ULL : 60000ULL;
        if (!running && (!lastAttempt || now - lastAttempt >= wait)) {
            running = true;
            lastAttempt = now;
            std::thread([targetUuid]() {
                auto parsed = std::make_shared<GameSirBle::Reading>();
                auto req = std::make_shared<GattRequest>();
                req->serviceUuid = [CBUUID UUIDWithString:@"8650"];
                req->charUuid = [CBUUID UUIDWithString:@"865F"];
                req->writeAndNotify = true;
                req->writePayload = { 0x01, 0x01 };
                req->notifyParser = [parsed](const std::vector<uint8_t>& data) {
                    return GameSirBle::Parse(data.data(), data.size(), *parsed);
                };
                bool ok = ExecuteGattRequest(targetUuid, req, 4000);
                std::lock_guard<std::mutex> lk(mu);
                if (ok) {
                    if (parsed->charging && lastOk) parsed->percent = reading.percent;
                    reading = *parsed;
                    lastOk = GetTickCount64();
                }
                running = false;
            }).detach();
        }
    }

    if (dongle) ctx.Claim(kVid, kDonglePid);
    std::lock_guard<std::mutex> lk(mu);
    if (!lastOk || GetTickCount64() - lastOk >= 6 * 60 * 1000ULL) return;

    DeviceStatus s;
    s.key = L"gamesir-ble:" + padId;
    s.name = L"GameSir Cyclone Pro";
    s.kind = DeviceKind::Gamepad;
    s.via = dongle ? L"2.4 GHz receiver (battery over Bluetooth LE)" : L"Bluetooth LE";
    s.percent = reading.percent;
    s.charging = reading.charging;
    s.graceSec = 600;
    s.vid = kVid;
    ctx.Add(s, kVid, dongle ? kDonglePid : 0);
}

void PollArmorX(PollContext& ctx) {
    if (!IsUsbDevicePresent(0x045E, 0x0B12, ctx)) return;
    if (!CanUseCoreBluetoothSafely()) return;
    EnsureCoreBluetoothWatcher();

    NSUUID* targetUuid = nil;
    for (const auto& c : SnapshotBleCandidates()) {
        if (c.isArmorX) {
            targetUuid = c.identifier;
            break;
        }
    }
    if (!targetUuid) return;
    ctx.Claim(0x045E, 0x0B12);

    static std::mutex mu;
    static bool running = false;
    static int percent = -1;
    static bool charging = false;
    static ULONGLONG lastOk = 0, lastAttempt = 0;
    static ArmorX::Trend trend;

    ULONGLONG now = GetTickCount64();
    std::lock_guard<std::mutex> lk(mu);
    if (!running && (!lastAttempt || now - lastAttempt >= 60000ULL)) {
        running = true;
        lastAttempt = now;
        std::thread([targetUuid]() {
            int raw = ReadGattBatteryServiceLevel(targetUuid, false);
            std::lock_guard<std::mutex> lk2(mu);
            if (raw >= 0) {
                bool chg = false;
                percent = trend.Add(raw, chg);
                charging = chg;
                lastOk = GetTickCount64();
            }
            running = false;
        }).detach();
    }

    if (!lastOk || now - lastOk >= 10 * 60 * 1000ULL) return;
    DeviceStatus s;
    s.key = L"armorx";
    s.name = L"Armor X Pro";
    s.via = L"Bluetooth";
    s.kind = DeviceKind::Gamepad;
    s.graceSec = 1800;
    s.percent = percent;
    s.charging = charging;
    ctx.out.push_back(s);
}

void PollBluetooth(PollContext& ctx) {
    if (!IsBluetoothRadioReady()) return;

    auto paired = GetPairedBtDevices(true);
    auto regBatteries = ScanIoRegistryBtBatteries();

    // Map HID container -> (vid, pid) and claimed physical containers
    std::set<std::wstring> reported;
    std::map<std::wstring, std::pair<USHORT, USHORT>> hidIds;
    for (const auto& c : ctx.colls) {
        std::wstring cont = HidContainer(c.path);
        hidIds[cont] = { c.vid, c.pid };
        if (ctx.IsClaimed(c.vid, c.pid)) reported.insert(cont);
    }

    // Track Huawei FreeBuds 6 connected Classic addresses
    std::vector<uint64_t> connectedHuawei;
    for (const auto& d : paired) {
        if (HuaweiFreeBudsName(d.name)) connectedHuawei.push_back(d.addr);
    }
    KeepHuaweiFreeBuds(connectedHuawei);

    // Track which Bluetooth containers have already been added in this fallback
    std::set<std::wstring> emittedContainers;

    auto classifyCod = [](uint32_t cod) -> DeviceKind {
        uint32_t major = (cod >> 8) & 0x1F;
        uint32_t minor = (cod >> 2) & 0x3F;
        if (major == 0x02) return DeviceKind::Phone;
        if (major == 0x04) return DeviceKind::Headset;
        if (major == 0x05) {
            if ((minor & 0x0F) == 0x01 || (minor & 0x0F) == 0x02) return DeviceKind::Gamepad;
            if ((minor >> 4) == 1) return DeviceKind::Keyboard;
            if ((minor >> 4) == 2) return DeviceKind::Mouse;
        }
        return DeviceKind::Other;
    };

    // 1. IORegistry Bluetooth HID battery entries (Apple Magic devices, BT mice/keyboards/controllers)
    for (const auto& rb : regBatteries) {
        std::wstring cid = rb.addr ? (L"bt:" + FormatMac12Lower(rb.addr))
                                   : (L"bt-reg:" + Hex4(rb.vid) + L":" + Hex4(rb.pid) + L":" + rb.name);
        if (reported.count(cid) || emittedContainers.count(cid)) continue;

        int rawPct = rb.single;
        if (rawPct < 0 && (rb.left >= 0 || rb.right >= 0)) {
            if (rb.left >= 0 && rb.right >= 0) rawPct = std::min(rb.left, rb.right);
            else rawPct = rb.left >= 0 ? rb.left : rb.right;
        }
        if (rawPct < 0) continue;

        DeviceStatus s;
        s.key = cid;
        s.name = rb.name.empty() ? L"Bluetooth device" : rb.name;
        if (IsDuplicateBluetoothDevice(s, ctx.out)) continue;

        s.via = L"Bluetooth";
        s.connected = true;
        s.charging = rb.charging;
        s.full = rb.charging && rawPct >= 100;
        s.percent = battery_sanity::GenericLevel(rawPct, rb.charging);
        if (s.percent < 0) continue;

        s.vid = rb.vid;
        auto ids = hidIds.find(cid);
        if (!s.vid && ids != hidIds.end()) s.vid = ids->second.first;
        if (ids != hidIds.end()) s.kind = KindFromCollections(ctx.colls, ids->second.first, ids->second.second);
        if (s.kind == DeviceKind::Other) s.kind = GuessKind(s.name);
        if (rb.left >= 0 || rb.right >= 0 || rb.casePct >= 0) {
            FillDualBudStatus(s, rb.left, false, rb.right, false, rb.casePct, false, nullptr);
        }

        s.btContainer = cid;
        emittedContainers.insert(cid);
        ctx.out.push_back(s);
        ctx.btContainers.insert(cid);
    }

    // 2. Connected IOBluetooth devices (Huawei FreeBuds, FastPair-cached headsets,
    //    IOBluetoothDevice battery properties, and system_profiler Classic/HFP fallback)
    std::vector<uint64_t> connectedAddrs;
    connectedAddrs.reserve(paired.size());
    for (const auto& d : paired) {
        if (d.addr) connectedAddrs.push_back(d.addr);
    }
    std::sort(connectedAddrs.begin(), connectedAddrs.end());
    connectedAddrs.erase(std::unique(connectedAddrs.begin(), connectedAddrs.end()), connectedAddrs.end());

    auto applySanitizedBattery = [](DeviceStatus& s, const bt_profiler::SanitizedBtBattery& bat) -> bool {
        if (bat.HasDual()) {
            return FillDualBudStatus(s, bat.left, false, bat.right, false, bat.casePct, false, nullptr);
        }
        if (bat.single >= 0) {
            s.percent = bat.single;
            s.charging = false;
            s.full = false;
            return true;
        }
        return false;
    };

    auto emitBtDevice = [&](DeviceStatus& s, const std::wstring& cid) {
        std::wstring low = LowerWide(s.name);
        if (low == L"major iv" || low == L"marshall major iv" || low == L"major 4" || low == L"marshall major 4") {
            s.name = L"Marshall Major IV";
            s.kind = DeviceKind::Headset;
        }
        s.btContainer = cid;
        emittedContainers.insert(cid);
        ctx.out.push_back(s);
        ctx.btContainers.insert(cid);
    };

    struct PendingPairedBt {
        const PairedBtInfo* info = nullptr;
        DeviceStatus status;
        std::wstring cid;
    };
    std::vector<PendingPairedBt> pendingPaired;

    for (const auto& d : paired) {
        std::wstring cid = L"bt:" + d.addrHexLower;
        if (reported.count(cid) || emittedContainers.count(cid)) continue;

        DeviceStatus s;
        s.key = cid;
        s.name = d.name.empty() ? L"Bluetooth device" : d.name;
        if (IsDuplicateBluetoothDevice(s, ctx.out)) continue;

        s.via = L"Bluetooth";
        s.connected = true;
        s.kind = classifyCod(d.classOfDevice);
        if (s.kind == DeviceKind::Other) s.kind = GuessKind(s.name);
        s.vid = d.vid;

        bool populated = false;
        if (ReadHuaweiFreeBuds(d.addr, s)) {
            populated = (s.percent >= 0);
        }

        if (!populated && s.kind == DeviceKind::Headset) {
            std::lock_guard<std::mutex> lk(g_bleLock);
            auto it = g_fastPairByName.find(LowerAscii(s.name));
            if (it != g_fastPairByName.end() && GetTickCount64() - it->second.tick < 5 * 60 * 1000ULL) {
                if (FillDualBudStatus(s, it->second.left, it->second.leftChg,
                                      it->second.right, it->second.rightChg,
                                      it->second.box, it->second.boxChg, nullptr)) {
                    populated = true;
                }
            }
        }

        if (!populated) {
            populated = applySanitizedBattery(s, ReadIoBluetoothDeviceBattery(d.device));
        }

        if (!populated) {
            pendingPaired.push_back({ &d, std::move(s), std::move(cid) });
            continue;
        }

        emitBtDevice(s, cid);
    }

    if (!pendingPaired.empty()) {
        auto spDevices = QuerySpBluetoothDevicesCached(connectedAddrs);
        std::vector<bool> spMatched(spDevices.size(), false);

        for (auto& p : pendingPaired) {
            if (reported.count(p.cid) || emittedContainers.count(p.cid)) continue;
            if (IsDuplicateBluetoothDevice(p.status, ctx.out)) continue;

            size_t matchIdx = spDevices.size();
            if (p.info && p.info->addr) {
                for (size_t i = 0; i < spDevices.size(); ++i) {
                    if (spDevices[i].addr && spDevices[i].addr == p.info->addr) {
                        matchIdx = i;
                        break;
                    }
                }
            }
            if (matchIdx == spDevices.size() && !p.status.name.empty()) {
                std::wstring targetLow = LowerWide(p.status.name);
                for (size_t i = 0; i < spDevices.size(); ++i) {
                    if (!spDevices[i].addr && !spDevices[i].name.empty() &&
                        LowerWide(spDevices[i].name) == targetLow) {
                        matchIdx = i;
                        break;
                    }
                }
            }
            if (matchIdx == spDevices.size()) continue;
            spMatched[matchIdx] = true;

            const auto& sp = spDevices[matchIdx];
            auto bat = bt_profiler::SanitizeGenericLevels(sp.single, sp.left, sp.right, sp.casePct, false);
            if (!applySanitizedBattery(p.status, bat)) continue;

            if (p.status.kind == DeviceKind::Other) {
                p.status.kind = bt_profiler::MapMinorType(sp.minorType);
                if (p.status.kind == DeviceKind::Other) p.status.kind = GuessKind(p.status.name);
            }
            if (!p.status.vid && sp.vid) p.status.vid = sp.vid;
            emitBtDevice(p.status, p.cid);
        }

        for (size_t i = 0; i < spDevices.size(); ++i) {
            if (spMatched[i]) continue;
            const auto& sp = spDevices[i];
            if (!sp.HasAnyBattery()) continue;

            std::wstring cid = sp.addr
                                   ? (L"bt:" + sp.addrHexLower)
                                   : (L"bt-sp:" + Hex4(sp.vid) + L":" + Hex4(sp.pid) + L":" + sp.name);
            if (reported.count(cid) || emittedContainers.count(cid)) continue;

            DeviceStatus s;
            s.key = cid;
            s.name = sp.name.empty() ? L"Bluetooth device" : sp.name;
            if (IsDuplicateBluetoothDevice(s, ctx.out)) continue;

            auto bat = bt_profiler::SanitizeGenericLevels(sp.single, sp.left, sp.right, sp.casePct, false);
            if (!applySanitizedBattery(s, bat)) continue;

            s.via = L"Bluetooth";
            s.connected = true;
            s.vid = sp.vid;
            s.kind = bt_profiler::MapMinorType(sp.minorType);
            if (s.kind == DeviceKind::Other) s.kind = GuessKind(s.name);
            emitBtDevice(s, cid);
        }
    }

    // 3. CoreBluetooth GATT Battery Service (0x180F / 0x2A19) fallback for connected BLE peripherals
    if (CanUseCoreBluetoothSafely()) {
        EnsureCoreBluetoothWatcher();
        WbBleManager* mgr = nil;
        {
            std::lock_guard<std::mutex> lk(g_bleLock);
            mgr = g_bleMgr;
        }
        if (mgr && mgr.central && mgr.central.state == CBManagerStatePoweredOn) {
            struct BleBatteryCacheEntry {
                int level = -1;
                ULONGLONG lastOk = 0;
                ULONGLONG lastAttempt = 0;
                bool running = false;
            };
            static std::mutex s_gattBatMu;
            static std::map<std::string, BleBatteryCacheEntry> s_gattBatCache;

            NSArray<CBPeripheral*>* connectedBle =
                [mgr.central retrieveConnectedPeripheralsWithServices:@[ [CBUUID UUIDWithString:@"180F"] ]];
            ULONGLONG now = GetTickCount64();
            for (CBPeripheral* p in connectedBle) {
                if (!p.identifier) continue;
                std::string uuidStr = [[p.identifier UUIDString] UTF8String];
                std::wstring cid = L"ble:" + Utf8ToWide(uuidStr);
                if (reported.count(cid) || emittedContainers.count(cid)) continue;

                std::wstring name = p.name.length ? NsToWide(p.name) : L"Bluetooth LE device";
                DeviceStatus s;
                s.key = cid;
                s.name = name;
                if (IsDuplicateBluetoothDevice(s, ctx.out)) continue;

                int cachedLvl = -1;
                {
                    std::lock_guard<std::mutex> lk(s_gattBatMu);
                    auto& ce = s_gattBatCache[uuidStr];
                    ULONGLONG wait = (ce.lastOk && ce.lastOk >= ce.lastAttempt) ? 60000ULL : 30000ULL;
                    if (!ce.running && (!ce.lastAttempt || now - ce.lastAttempt >= wait)) {
                        ce.running = true;
                        ce.lastAttempt = now;
                        NSUUID* pid = p.identifier;
                        std::thread([pid, uuidStr]() {
                            int lvl = ReadGattBatteryServiceLevel(pid, false);
                            std::lock_guard<std::mutex> lk2(s_gattBatMu);
                            auto& ce2 = s_gattBatCache[uuidStr];
                            if (lvl >= 0) {
                                ce2.level = lvl;
                                ce2.lastOk = GetTickCount64();
                            }
                            ce2.running = false;
                        }).detach();
                    }
                    if (ce.lastOk && now - ce.lastOk < 10 * 60 * 1000ULL) {
                        cachedLvl = ce.level;
                    }
                }
                if (cachedLvl < 0) continue;

                s.via = L"Bluetooth LE";
                s.connected = true;
                s.percent = battery_sanity::GenericLevel(cachedLvl, false);
                if (s.percent < 0) continue;
                s.kind = GuessKind(s.name);
                s.btContainer = cid;
                emittedContainers.insert(cid);
                ctx.out.push_back(s);
                ctx.btContainers.insert(cid);
            }
        }
    }
}

void TagBluetoothControllers(PollContext& ctx) {
    auto isBluetoothHid = [](const std::wstring& path) {
        std::wstring p = LowerWide(path);
        return p.find(L"{00001124-0000-1000-8000-00805f9b34fb}") != std::wstring::npos ||
               p.find(L"{00001812-0000-1000-8000-00805f9b34fb}") != std::wstring::npos;
    };
    auto pathHash = [](const std::wstring& path) {
        uint32_t h = 2166136261u;
        for (wchar_t ch : path) {
            h ^= (uint32_t)ch;
            h *= 16777619u;
        }
        return std::to_wstring(h);
    };
    auto notBluetoothVia = [](const std::wstring& via) {
        std::wstring v = LowerWide(via);
        for (const wchar_t* w : { L"2.4", L"usb", L"receiver", L"dongle", L"adapter" })
            if (v.find(w) != std::wstring::npos) return true;
        return false;
    };

    struct Pad {
        std::wstring container, hash;
        USHORT vid;
    };
    std::vector<Pad> pads;
    for (const auto& c : ctx.colls) {
        if (c.page() != 0x01 || (c.usage() != 0x04 && c.usage() != 0x05) || !isBluetoothHid(c.path)) continue;
        std::wstring cont = HidContainer(c.path);
        if (!cont.empty()) pads.push_back({ cont, pathHash(c.path), c.vid });
    }
    if (pads.empty()) return;

    std::set<std::wstring> used;
    for (const auto& s : ctx.out)
        if (!s.btContainer.empty()) used.insert(s.btContainer);

    auto untagged = [&](const DeviceStatus& s) {
        return s.kind == DeviceKind::Gamepad && s.connected && !s.unsupported &&
               s.btContainer.empty() && !notBluetoothVia(s.via);
    };

    for (auto& s : ctx.out) {
        if (!untagged(s)) continue;
        size_t colon = s.key.rfind(L':');
        if (colon == std::wstring::npos) continue;
        std::wstring tail = s.key.substr(colon + 1);
        for (const auto& p : pads) {
            if (p.hash == tail && !used.count(p.container)) {
                s.btContainer = p.container;
                used.insert(p.container);
                break;
            }
        }
    }

    for (auto& s : ctx.out) {
        if (!untagged(s) || !s.vid) continue;
        int listed = 0;
        for (const auto& o : ctx.out) listed += (untagged(o) && o.vid == s.vid) ? 1 : 0;
        std::set<std::wstring> conts;
        for (const auto& p : pads)
            if (p.vid == s.vid && !used.count(p.container)) conts.insert(p.container);
        if (listed != 1 || conts.size() != 1) continue;
        s.btContainer = *conts.begin();
        used.insert(s.btContainer);
    }
}

#endif  // __APPLE__

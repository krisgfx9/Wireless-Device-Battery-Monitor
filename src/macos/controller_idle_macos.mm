#ifdef __APPLE__

#import "audio_macos.h"
#include "../controller_idle_model.h"
#include "../hid.h"
#include "../platform_compat.h"

#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDDevice.h>
#import <IOKit/hid/IOHIDElement.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hid/IOHIDValue.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <time.h>
#include <vector>

namespace controller_idle {

namespace {

constexpr double kCheckIntervalSec = 15.0;

// Unbiased monotonic uptime that does not advance during macOS sleep (matches QueryUnbiasedInterruptTime).
unsigned long long NowMs() {
    return static_cast<unsigned long long>(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1000000ULL);
}

std::wstring Hex12(unsigned long long a) {
    wchar_t b[16];
    std::swprintf(b, 16, L"%012llX", a);
    return b;
}

unsigned long long AddrFromContainer(const std::wstring& cont) {
    std::wstring low = cont;
    for (auto& ch : low) ch = (wchar_t)std::towlower(ch);
    if (low.rfind(L"bt:", 0) == 0 && low.size() >= 15) {
        unsigned long long a = 0;
        for (size_t i = 3; i < 15; ++i) {
            wchar_t c = low[i];
            int v = (c >= L'0' && c <= L'9')   ? (c - L'0')
                    : (c >= L'a' && c <= L'f') ? (c - L'a' + 10)
                                               : -1;
            if (v < 0) return 0;
            a = (a << 4) | (unsigned long long)v;
        }
        return a;
    }
    return BtAddressFromInstance(cont);
}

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

bool CfNumToInt64(CFTypeRef ref, int64_t& out) {
    if (!ref || CFGetTypeID(ref) != CFNumberGetTypeID()) return false;
    return CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt64Type, &out);
}

std::string NormalizeHex12(const std::string& s) {
    std::string hex;
    hex.reserve(12);
    for (unsigned char ch : s) {
        if (std::isxdigit(ch)) hex.push_back((char)std::tolower(ch));
    }
    return hex.size() == 12 ? hex : std::string{};
}

std::string ExtractInstanceToken(const std::wstring& path) {
    std::wstring p = path;
    for (auto& ch : p) ch = (wchar_t)std::towlower(ch);
    size_t a = p.find(L'#');
    size_t b = a == std::wstring::npos ? std::wstring::npos : p.find(L'#', a + 1);
    size_t e = b == std::wstring::npos ? std::wstring::npos : p.find(L'#', b + 1);
    if (e == std::wstring::npos) return {};
    std::wstring inst = p.substr(b + 1, e - b - 1);
    size_t amp = inst.rfind(L'&');
    if (amp != std::wstring::npos) inst.erase(amp);
    return WideToUtf8(inst);
}

IOHIDDeviceRef CreateMatchingHidDevice(const HidColl& target) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iter) != KERN_SUCCESS ||
        iter == IO_OBJECT_NULL)
        return nullptr;

    const std::string targetInst = ExtractInstanceToken(target.path);
    io_service_t exactSvc = IO_OBJECT_NULL;
    io_service_t fallbackSvc = IO_OBJECT_NULL;
    io_service_t svc = IO_OBJECT_NULL;

    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        CFTypeRef vRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDVendorIDKey), kCFAllocatorDefault, 0);
        CFTypeRef pRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDProductIDKey), kCFAllocatorDefault, 0);
        CFTypeRef locRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDLocationIDKey), kCFAllocatorDefault, 0);
        CFTypeRef physRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDPhysicalDeviceUniqueIDKey), kCFAllocatorDefault, 0);
        CFTypeRef serRef = IORegistryEntryCreateCFProperty(svc, CFSTR(kIOHIDSerialNumberKey), kCFAllocatorDefault, 0);

        int64_t vid = 0, pid = 0, loc = 0;
        CfNumToInt64(vRef, vid);
        CfNumToInt64(pRef, pid);
        CfNumToInt64(locRef, loc);
        std::string phys = NormalizeHex12(CfStringToUtf8(physRef));
        std::string ser = NormalizeHex12(CfStringToUtf8(serRef));

        if (vRef) CFRelease(vRef);
        if (pRef) CFRelease(pRef);
        if (locRef) CFRelease(locRef);
        if (physRef) CFRelease(physRef);
        if (serRef) CFRelease(serRef);

        if ((USHORT)vid == target.vid && (USHORT)pid == target.pid) {
            char locBuf[16] = {};
            if (loc != 0) std::snprintf(locBuf, sizeof(locBuf), "%08x", (uint32_t)loc);
            bool instMatches = !targetInst.empty() &&
                               (targetInst == locBuf || targetInst == phys || targetInst == ser);
            if (instMatches) {
                exactSvc = svc;
                IOObjectRetain(exactSvc);
                IOObjectRelease(svc);
                break;
            }
            if (fallbackSvc == IO_OBJECT_NULL) {
                fallbackSvc = svc;
                IOObjectRetain(fallbackSvc);
            }
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);

    io_service_t chosen = (exactSvc != IO_OBJECT_NULL) ? exactSvc : fallbackSvc;
    IOHIDDeviceRef dev = (chosen != IO_OBJECT_NULL) ? IOHIDDeviceCreate(kCFAllocatorDefault, chosen) : nullptr;
    if (exactSvc != IO_OBJECT_NULL) IOObjectRelease(exactSvc);
    if (fallbackSvc != IO_OBJECT_NULL) IOObjectRelease(fallbackSvc);
    return dev;
}

struct AxisMeta {
    long logicalMin = 0;
    long logicalMax = 0;
    bool hat = false;
    bool seen = false;
    long baseline = 0;
};

struct ButtonMeta {
    bool seen = false;
    long lastVal = 0;
};

}  // namespace

struct Disconnector::Impl {
    struct Reader {
        std::wstring container;
        Impl* owner = nullptr;
        IOHIDDeviceRef dev = nullptr;
        bool scheduled = false;
        bool hasDecodable = false;
        std::map<IOHIDElementCookie, AxisMeta> axes;
        std::map<IOHIDElementCookie, ButtonMeta> buttons;
        std::vector<uint8_t> rawBuf;
        std::map<uint32_t, std::vector<uint8_t>> lastRawByReportId;
    };

    Impl(Notify notify, Log log) : notify_(std::move(notify)), log_(std::move(log)) {}

    Notify notify_;
    Log log_;
    IRefreshSink* sink_ = nullptr;

    std::mutex cfgMu_;
    int interval_ = 0;
    std::vector<Target> targets_;

    std::mutex runMu_;
    std::condition_variable initCv_;
    bool initialized_ = false;
    bool running_ = false;
    std::atomic<bool> stopping_{ false };
    CFRunLoopRef loop_ = nullptr;
    CFRunLoopSourceRef keepalive_ = nullptr;
    CFRunLoopSourceRef rescan_ = nullptr;
    CFRunLoopTimerRef checkTimer_ = nullptr;
    std::thread thread_;

    // Watcher thread only:
    int activeInterval_ = 0;
    std::vector<Target> active_;
    std::vector<std::unique_ptr<Reader>> readers_;
    std::map<std::wstring, unsigned long long> lastActivity_;
    std::map<std::wstring, unsigned long long> address_;

    static void OnRescanPerform(void* info) {
        auto* self = static_cast<Impl*>(info);
        if (self && !self->stopping_.load(std::memory_order_acquire)) self->Reopen();
    }

    static void OnCheckTimer(CFRunLoopTimerRef, void* info) {
        auto* self = static_cast<Impl*>(info);
        if (self && !self->stopping_.load(std::memory_order_acquire)) self->Check();
    }

    static void OnInputValue(void* context, IOReturn result, void*, IOHIDValueRef value) {
        auto* r = static_cast<Reader*>(context);
        if (!r || !r->owner || result != kIOReturnSuccess || !value) return;
        IOHIDElementRef elem = IOHIDValueGetElement(value);
        if (!elem) return;

        IOHIDElementCookie cookie = IOHIDElementGetCookie(elem);
        CFIndex v = IOHIDValueGetIntegerValue(value);

        if (auto bit = r->buttons.find(cookie); bit != r->buttons.end()) {
            ButtonMeta& bm = bit->second;
            if (!bm.seen) {
                bm.lastVal = (long)v;
                bm.seen = true;
            } else if (bm.lastVal != (long)v) {
                bm.lastVal = (long)v;
                r->owner->lastActivity_[r->container] = NowMs();
            }
            return;
        }

        if (auto ait = r->axes.find(cookie); ait != r->axes.end()) {
            AxisMeta& am = ait->second;
            if (!am.seen) {
                am.baseline = (long)v;
                am.seen = true;
            } else {
                bool moved = am.hat ? ((long)v != am.baseline)
                                    : AxisMoved(am.baseline, (long)v, am.logicalMin, am.logicalMax);
                if (moved) {
                    am.baseline = (long)v;
                    r->owner->lastActivity_[r->container] = NowMs();
                }
            }
        }
    }

    static void OnInputReport(void* context, IOReturn result, void*, IOHIDReportType type,
                              uint32_t reportID, uint8_t* report, CFIndex reportLength) {
        auto* r = static_cast<Reader*>(context);
        if (!r || !r->owner || result != kIOReturnSuccess || type != kIOHIDReportTypeInput ||
            !report || reportLength <= 0)
            return;

        // Only treat raw reports as activity when the device has no decodable input elements.
        if (r->hasDecodable) return;
        std::vector<uint8_t> cur(report, report + reportLength);
        auto it = r->lastRawByReportId.find(reportID);
        if (it == r->lastRawByReportId.end()) {
            r->lastRawByReportId[reportID] = std::move(cur);
        } else if (it->second != cur) {
            it->second = std::move(cur);
            r->owner->lastActivity_[r->container] = NowMs();
        }
    }

    bool OpenReader(const HidColl& c, const std::wstring& cont, std::unique_ptr<Reader>& out) {
        IOHIDDeviceRef dev = CreateMatchingHidDevice(c);
        if (!dev) return false;
        if (IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
            CFRelease(dev);
            return false;
        }

        auto r = std::make_unique<Reader>();
        r->container = cont;
        r->owner = this;
        r->dev = dev;

        CFArrayRef elems = IOHIDDeviceCopyMatchingElements(dev, nullptr, kIOHIDOptionsTypeNone);
        if (elems) {
            CFIndex n = CFArrayGetCount(elems);
            for (CFIndex i = 0; i < n; ++i) {
                IOHIDElementRef el = (IOHIDElementRef)CFArrayGetValueAtIndex(elems, i);
                if (!el) continue;
                IOHIDElementType et = IOHIDElementGetType(el);
                uint32_t page = IOHIDElementGetUsagePage(el);
                uint32_t usage = IOHIDElementGetUsage(el);
                IOHIDElementCookie cookie = IOHIDElementGetCookie(el);

                if (et == kIOHIDElementTypeInput_Button) {
                    if (IsInputPage(page)) {
                        r->buttons[cookie] = ButtonMeta{};
                        r->hasDecodable = true;
                    }
                } else if (et == kIOHIDElementTypeInput_Misc || et == kIOHIDElementTypeInput_Axis) {
                    if (IsInputValue(page, usage)) {
                        AxisMeta am;
                        am.logicalMin = (long)IOHIDElementGetLogicalMin(el);
                        am.logicalMax = (long)IOHIDElementGetLogicalMax(el);
                        am.hat = (page == 0x01 && usage == 0x39);
                        r->axes[cookie] = am;
                        r->hasDecodable = true;
                    }
                }
            }
            CFRelease(elems);
        }

        int64_t maxIn = 0;
        CFTypeRef maxRef = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDMaxInputReportSizeKey));
        CfNumToInt64(maxRef, maxIn);
        size_t bufSize = std::max<size_t>({ (size_t)c.inLen(), (size_t)std::max<int64_t>(0, maxIn), 64 });
        r->rawBuf.assign(bufSize, 0);

        IOHIDDeviceScheduleWithRunLoop(dev, loop_, kCFRunLoopDefaultMode);
        if (r->hasDecodable) {
            IOHIDDeviceRegisterInputValueCallback(dev, &Impl::OnInputValue, r.get());
        } else {
            IOHIDDeviceRegisterInputReportCallback(
                dev, r->rawBuf.data(), (CFIndex)r->rawBuf.size(), &Impl::OnInputReport, r.get());
        }
        r->scheduled = true;
        out = std::move(r);
        return true;
    }

    void CloseAllReaders() {
        for (auto& r : readers_) {
            if (!r || !r->dev) continue;
            if (r->scheduled) {
                if (r->hasDecodable) {
                    IOHIDDeviceRegisterInputValueCallback(r->dev, nullptr, nullptr);
                } else {
                    IOHIDDeviceRegisterInputReportCallback(
                        r->dev, r->rawBuf.data(), (CFIndex)r->rawBuf.size(), nullptr, nullptr);
                }
                if (loop_) IOHIDDeviceUnscheduleFromRunLoop(r->dev, loop_, kCFRunLoopDefaultMode);
                r->scheduled = false;
            }
            IOHIDDeviceClose(r->dev, kIOHIDOptionsTypeNone);
            CFRelease(r->dev);
            r->dev = nullptr;
        }
        readers_.clear();
    }

    void Reopen() {
        CloseAllReaders();
        {
            std::lock_guard<std::mutex> lk(cfgMu_);
            activeInterval_ = interval_;
            active_ = targets_;
        }
        if (!activeInterval_ || active_.empty()) {
            lastActivity_.clear();
            address_.clear();
            return;
        }

        std::map<std::wstring, unsigned long long> seen;
        address_.clear();
        for (const auto& t : active_) {
            if (unsigned long long a = AddrFromContainer(t.container)) {
                address_[t.container] = a;
            }
        }

        for (const HidColl& c : EnumHid()) {
            if (c.page() != 0x01 || (c.usage() != 0x04 && c.usage() != 0x05)) continue;
            if (!IsBluetoothHidPath(c.path)) continue;
            std::wstring cont = HidContainer(c.path);
            if (cont.empty()) continue;

            auto t = std::find_if(active_.begin(), active_.end(), [&](const Target& x) {
                return _wcsicmp(x.container.c_str(), cont.c_str()) == 0;
            });
            if (t == active_.end() || t->optedOut) continue;

            if (unsigned long long a = AddrFromContainer(cont)) {
                address_[t->container] = a;
            }

            std::unique_ptr<Reader> r;
            if (!OpenReader(c, t->container, r)) {
                if (log_) log_(L"idle: cannot read " + t->name + L" (" + Hex4(c.vid) + L":" + Hex4(c.pid) + L"), never disconnected");
                continue;
            }
            auto prev = lastActivity_.find(t->container);
            seen[t->container] = prev != lastActivity_.end() ? prev->second : NowMs();
            if (log_) log_(L"idle: watching " + t->name + L" (" + Hex4(c.vid) + L":" + Hex4(c.pid) + L")");
            readers_.push_back(std::move(r));
        }
        lastActivity_ = std::move(seen);
    }

    void Check() {
        const unsigned long long now = NowMs();
        for (const Target& t : active_) {
            auto last = lastActivity_.find(t.container);
            Watch w;
            w.enabled = activeInterval_ > 0;
            w.intervalMin = activeInterval_;
            w.optedOut = t.optedOut;
            w.canWatch = last != lastActivity_.end() &&
                         std::any_of(readers_.begin(), readers_.end(), [&](const std::unique_ptr<Reader>& r) {
                             return r->container == t.container;
                         });
            w.lastActivityMs = w.canWatch ? last->second : now;
            w.nowMs = now;
            if (!ShouldDisconnect(w)) continue;

            auto addr = address_.find(t.container);
            if (addr == address_.end()) {
                for (const auto& [c, a] : address_) {
                    if (_wcsicmp(c.c_str(), t.container.c_str()) == 0) {
                        addr = address_.find(c);
                        break;
                    }
                }
            }
            if (addr == address_.end() || !addr->second) {
                if (log_) log_(L"idle: " + t.name + L" idle, but no Bluetooth address found; left connected");
                last->second = now;
                continue;
            }

            if (DisconnectBluetoothAddress(addr->second)) {
                if (log_) log_(L"idle: disconnected " + t.name + L" [" + Hex12(addr->second) + L"] after " +
                               std::to_wstring(activeInterval_) + L" min idle");
                lastActivity_.erase(last);
                if (notify_) notify_(t.key, t.name, activeInterval_);
                if (sink_) sink_->RequestRefresh(3000);
            } else {
                if (log_) log_(L"idle: disconnecting " + t.name + L" [" + Hex12(addr->second) + L"] failed");
                last->second = now;
            }
        }
    }

    void ThreadMain() {
        CFRunLoopRef rl = CFRunLoopGetCurrent();
        CFRetain(rl);

        CFRunLoopSourceContext keepCtx{};
        keepCtx.version = 0;
        CFRunLoopSourceRef keep = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &keepCtx);
        CFRunLoopAddSource(rl, keep, kCFRunLoopDefaultMode);

        CFRunLoopSourceContext rescanCtx{};
        rescanCtx.version = 0;
        rescanCtx.info = this;
        rescanCtx.perform = &Impl::OnRescanPerform;
        CFRunLoopSourceRef rescan = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &rescanCtx);
        CFRunLoopAddSource(rl, rescan, kCFRunLoopDefaultMode);

        CFRunLoopTimerContext timerCtx{};
        timerCtx.info = this;
        CFRunLoopTimerRef timer = CFRunLoopTimerCreate(
            kCFAllocatorDefault, CFAbsoluteTimeGetCurrent() + kCheckIntervalSec,
            kCheckIntervalSec, 0, 0, &Impl::OnCheckTimer, &timerCtx);
        CFRunLoopAddTimer(rl, timer, kCFRunLoopDefaultMode);

        {
            std::lock_guard<std::mutex> lk(runMu_);
            loop_ = rl;
            keepalive_ = keep;
            rescan_ = rescan;
            checkTimer_ = timer;
            initialized_ = true;
            initCv_.notify_all();
        }

        if (!stopping_.load(std::memory_order_acquire)) Reopen();
        CFRunLoopRun();

        CloseAllReaders();
        {
            std::lock_guard<std::mutex> lk(runMu_);
            checkTimer_ = nullptr;
            rescan_ = nullptr;
            keepalive_ = nullptr;
            loop_ = nullptr;
        }
        CFRunLoopTimerInvalidate(timer);
        CFRelease(timer);
        CFRunLoopRemoveSource(rl, rescan, kCFRunLoopDefaultMode);
        CFRunLoopRemoveSource(rl, keep, kCFRunLoopDefaultMode);
        CFRelease(rescan);
        CFRelease(keep);
        CFRelease(rl);
    }
};

Disconnector::Disconnector(Notify notify, Log log)
    : impl_(std::make_unique<Impl>(std::move(notify), std::move(log))) {}

Disconnector::~Disconnector() { Stop(); }

bool Disconnector::Start(IRefreshSink& sink) {
    if (!impl_) return false;
    {
        std::lock_guard<std::mutex> lk(impl_->runMu_);
        if (impl_->running_) return true;
        impl_->sink_ = &sink;
        impl_->stopping_.store(false, std::memory_order_release);
        impl_->initialized_ = false;
        impl_->running_ = true;
    }

    try {
        impl_->thread_ = std::thread([this] { impl_->ThreadMain(); });
    } catch (...) {
        std::lock_guard<std::mutex> lk(impl_->runMu_);
        impl_->running_ = false;
        return false;
    }

    std::unique_lock<std::mutex> lk(impl_->runMu_);
    impl_->initCv_.wait(lk, [this] { return impl_->initialized_; });
    return true;
}

void Disconnector::Stop() {
    if (!impl_) return;
    impl_->stopping_.store(true, std::memory_order_release);

    CFRunLoopRef rl = nullptr;
    {
        std::lock_guard<std::mutex> lk(impl_->runMu_);
        if (!impl_->running_) return;
        rl = impl_->loop_;
        if (rl) CFRetain(rl);
    }

    if (rl) {
        Impl* raw = impl_.get();
        CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
            raw->CloseAllReaders();
            CFRunLoopStop(rl);
        });
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
    }

    if (impl_->thread_.joinable()) impl_->thread_.join();

    std::lock_guard<std::mutex> lk(impl_->runMu_);
    impl_->running_ = false;
    impl_->initialized_ = false;
}

void Disconnector::DevicesChanged() {
    if (!impl_) return;
    std::lock_guard<std::mutex> lk(impl_->runMu_);
    if (impl_->running_ && !impl_->stopping_.load(std::memory_order_acquire) &&
        impl_->rescan_ && impl_->loop_) {
        CFRunLoopSourceSignal(impl_->rescan_);
        CFRunLoopWakeUp(impl_->loop_);
    }
}

void Disconnector::Configure(int intervalMin, std::vector<Target> targets) {
    intervalMin = ValidInterval((std::uint32_t)intervalMin);
    if (!intervalMin) targets.clear();
    std::sort(targets.begin(), targets.end(), [](const Target& a, const Target& b) {
        return a.container < b.container;
    });
    bool changed = false;
    {
        std::lock_guard<std::mutex> lk(impl_->cfgMu_);
        changed = intervalMin != impl_->interval_ || targets.size() != impl_->targets_.size();
        for (size_t i = 0; !changed && i < targets.size(); ++i) {
            changed = targets[i].container != impl_->targets_[i].container ||
                      targets[i].optedOut != impl_->targets_[i].optedOut ||
                      targets[i].key != impl_->targets_[i].key;
        }
        impl_->interval_ = intervalMin;
        impl_->targets_ = std::move(targets);
    }
    if (changed) DevicesChanged();
}

}  // namespace controller_idle

#endif  // __APPLE__

// macOS push-event HID listener built on IOKit (IOHIDManager + IOHIDDevice input callbacks)
// running on a dedicated CFRunLoop thread with a permanent keepalive source.

#ifdef __APPLE__

#include "../hid_listener.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDDevice.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDManager.h>

#include <algorithm>
#include <atomic>
#include <cctype>
#include <condition_variable>
#include <cstdio>
#include <cstring>
#include <cwctype>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {

std::wstring HexReport(const BYTE* d, size_t n) {
    static const wchar_t digits[] = L"0123456789ABCDEF";
    std::wstring s;
    for (size_t i = 0; i < n; ++i) {
        if (i) s += L' ';
        s += digits[d[i] >> 4];
        s += digits[d[i] & 15];
    }
    return s;
}

bool GetIntProp(io_registry_entry_t entry, CFStringRef key, int64_t& out) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    bool ok = false;
    if (ref && CFGetTypeID(ref) == CFNumberGetTypeID())
        ok = CFNumberGetValue(static_cast<CFNumberRef>(ref), kCFNumberSInt64Type, &out);
    if (ref) CFRelease(ref);
    return ok;
}

std::string GetStringProp(io_registry_entry_t entry, CFStringRef key) {
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    std::string out;
    if (ref && CFGetTypeID(ref) == CFStringGetTypeID()) {
        CFStringRef s = static_cast<CFStringRef>(ref);
        CFIndex len = CFStringGetLength(s);
        CFIndex maxBytes = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
        out.assign((size_t)maxBytes, '\0');
        if (CFStringGetCString(s, out.data(), maxBytes, kCFStringEncodingUTF8))
            out.resize(std::strlen(out.c_str()));
        else
            out.clear();
    }
    if (ref) CFRelease(ref);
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

std::string ExtractInstanceTokenFromPath(const std::wstring& path) {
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

std::string NormalizeHex12(const std::string& s) {
    std::string hex;
    hex.reserve(12);
    for (unsigned char ch : s) {
        if (std::isxdigit(ch)) hex.push_back((char)std::tolower(ch));
    }
    return hex.size() == 12 ? hex : std::string{};
}

IOHIDDeviceRef CreateMatchingHidDevice(const HidColl& target) {
    io_iterator_t iter = IO_OBJECT_NULL;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOHIDDeviceKey), &iter) != KERN_SUCCESS ||
        iter == IO_OBJECT_NULL) {
        return nullptr;
    }

    const std::string targetInst = ExtractInstanceTokenFromPath(target.path);
    io_service_t exactSvc = IO_OBJECT_NULL;
    io_service_t fallbackSvc = IO_OBJECT_NULL;
    io_service_t svc = IO_OBJECT_NULL;

    while ((svc = IOIteratorNext(iter)) != IO_OBJECT_NULL) {
        int64_t vid = 0, pid = 0, loc = 0;
        GetIntProp(svc, CFSTR(kIOHIDVendorIDKey), vid);
        GetIntProp(svc, CFSTR(kIOHIDProductIDKey), pid);
        GetIntProp(svc, CFSTR(kIOHIDLocationIDKey), loc);
        if ((USHORT)vid == target.vid && (USHORT)pid == target.pid) {
            int iface = ExtractInterfaceNumber(svc);
            bool ifaceOk = (target.iface < 0 || iface == target.iface);
            if (ifaceOk) {
                char locBuf[16] = {};
                if (loc != 0) std::snprintf(locBuf, sizeof(locBuf), "%08x", (uint32_t)loc);
                std::string phys = NormalizeHex12(GetStringProp(svc, CFSTR(kIOHIDPhysicalDeviceUniqueIDKey)));
                std::string ser = NormalizeHex12(GetStringProp(svc, CFSTR(kIOHIDSerialNumberKey)));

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
        }
        IOObjectRelease(svc);
    }
    IOObjectRelease(iter);

    io_service_t chosen = exactSvc != IO_OBJECT_NULL ? exactSvc : fallbackSvc;
    IOHIDDeviceRef dev = chosen != IO_OBJECT_NULL ? IOHIDDeviceCreate(kCFAllocatorDefault, chosen) : nullptr;
    if (exactSvc != IO_OBJECT_NULL) IOObjectRelease(exactSvc);
    if (fallbackSvc != IO_OBJECT_NULL) IOObjectRelease(fallbackSvc);
    return dev;
}

}  // namespace

struct HidEventListener::Impl {
    struct Reader {
        HidColl coll;
        const IHidEventDecoder* decoder = nullptr;
        HidEventListener* owner = nullptr;
        IOHIDDeviceRef dev = nullptr;
        std::vector<uint8_t> buf;
    };

    explicit Impl(HidEventListener* o) : owner(o) {}

    HidEventListener* owner = nullptr;
    std::mutex mu;
    std::condition_variable initCv;
    bool initialized = false;
    bool running = false;
    std::atomic<bool> stopping{ false };
    CFRunLoopRef loop = nullptr;
    CFRunLoopSourceRef keepaliveSource = nullptr;
    CFRunLoopSourceRef rescanSource = nullptr;
    IOHIDManagerRef mgr = nullptr;
    std::thread thread;
    std::vector<std::unique_ptr<Reader>> readers;

    static void OnRescanPerform(void* info) {
        auto* self = static_cast<Impl*>(info);
        if (self && !self->stopping.load(std::memory_order_acquire)) self->Reopen();
    }

    static void OnDeviceMatched(void* context, IOReturn, void*, IOHIDDeviceRef) {
        auto* self = static_cast<Impl*>(context);
        if (self && self->owner) self->owner->DevicesChanged();
    }

    static void OnDeviceRemoved(void* context, IOReturn, void*, IOHIDDeviceRef) {
        auto* self = static_cast<Impl*>(context);
        if (self && self->owner) self->owner->DevicesChanged();
    }

    static void OnInputReport(void* context, IOReturn result, void*, IOHIDReportType type,
                              uint32_t reportID, uint8_t* report, CFIndex reportLength) {
        auto* r = static_cast<Reader*>(context);
        if (!r || !r->owner || result != kIOReturnSuccess || type != kIOHIDReportTypeInput ||
            !report || reportLength <= 0)
            return;

        const BYTE* frame = report;
        size_t len = (size_t)reportLength;
        std::vector<BYTE> prefixed;
        if (reportID != 0) {
            const BYTE rid = (BYTE)(reportID & 0xFF);
            if (report[0] != rid) {
                prefixed.reserve(len + 1);
                prefixed.push_back(rid);
                prefixed.insert(prefixed.end(), report, report + len);
                frame = prefixed.data();
                len = prefixed.size();
            }
        }

        std::optional<DeviceSignal> s;
        if (r->decoder->Channel().Accepts(frame, len)) s = r->decoder->Decode(frame, len);
        bool change = s && r->owner->edges_.IsChange(r->coll.path, *s);
        if (r->owner->log_) {
            std::wstring what = s ? L"  -> " + s->what + (change ? L"" : L" (repeat, ignored)") : L"";
            r->owner->log_(Hex4(r->coll.pid) + L"  " + HexReport(frame, len) + what);
        }
        if (change && r->owner->sink_) r->owner->sink_->RequestRefresh(r->decoder->SettleMs());
    }

    void Reopen() {
        CloseAll();
        if (stopping.load(std::memory_order_acquire)) return;

        for (const HidColl& c : EnumHid()) {
            for (const auto& d : owner->decoders_) {
                if (!d->Channel().Matches(c)) continue;
                IOHIDDeviceRef dev = CreateMatchingHidDevice(c);
                if (!dev) break;
                if (IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
                    CFRelease(dev);
                    break;
                }

                int64_t maxIn = 0;
                CFTypeRef maxRef = IOHIDDeviceGetProperty(dev, CFSTR(kIOHIDMaxInputReportSizeKey));
                if (maxRef && CFGetTypeID(maxRef) == CFNumberGetTypeID())
                    CFNumberGetValue(static_cast<CFNumberRef>(maxRef), kCFNumberSInt64Type, &maxIn);
                size_t bufSize = std::max<size_t>({ (size_t)c.inLen(), (size_t)std::max<int64_t>(0, maxIn), 64 });

                auto r = std::make_unique<Reader>();
                r->coll = c;
                r->decoder = d.get();
                r->owner = owner;
                r->dev = dev;
                r->buf.assign(bufSize, 0);

                IOHIDDeviceScheduleWithRunLoop(dev, loop, kCFRunLoopDefaultMode);
                IOHIDDeviceRegisterInputReportCallback(
                    dev, r->buf.data(), (CFIndex)r->buf.size(), &Impl::OnInputReport, r.get());

                if (owner->log_) {
                    owner->log_(std::wstring(L"listening: ") + d->Name() + L"  " + Hex4(c.vid) + L":" +
                                Hex4(c.pid) + L"  " + Hex4(c.page()) + L":" + Hex4(c.usage()));
                }
                readers.push_back(std::move(r));
                break;  // one decoder per collection
            }
        }
    }

    void CloseAll() {
        for (auto& r : readers) {
            if (r && r->dev) {
                IOHIDDeviceRegisterInputReportCallback(
                    r->dev, r->buf.data(), (CFIndex)r->buf.size(), nullptr, nullptr);
                if (loop) IOHIDDeviceUnscheduleFromRunLoop(r->dev, loop, kCFRunLoopDefaultMode);
                IOHIDDeviceClose(r->dev, kIOHIDOptionsTypeNone);
                CFRelease(r->dev);
                r->dev = nullptr;
            }
        }
        readers.clear();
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

        IOHIDManagerRef hidMgr = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
        if (hidMgr) {
            IOHIDManagerSetDeviceMatching(hidMgr, nullptr);
            IOHIDManagerRegisterDeviceMatchingCallback(hidMgr, &Impl::OnDeviceMatched, this);
            IOHIDManagerRegisterDeviceRemovalCallback(hidMgr, &Impl::OnDeviceRemoved, this);
            IOHIDManagerScheduleWithRunLoop(hidMgr, rl, kCFRunLoopDefaultMode);
            if (IOHIDManagerOpen(hidMgr, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
                IOHIDManagerUnscheduleFromRunLoop(hidMgr, rl, kCFRunLoopDefaultMode);
                CFRelease(hidMgr);
                hidMgr = nullptr;
            }
        }

        {
            std::lock_guard<std::mutex> lk(mu);
            loop = rl;
            keepaliveSource = keep;
            rescanSource = rescan;
            mgr = hidMgr;
            initialized = true;
            initCv.notify_all();
        }

        if (!stopping.load(std::memory_order_acquire)) Reopen();
        CFRunLoopRun();

        CloseAll();
        if (hidMgr) {
            IOHIDManagerRegisterDeviceMatchingCallback(hidMgr, nullptr, nullptr);
            IOHIDManagerRegisterDeviceRemovalCallback(hidMgr, nullptr, nullptr);
            IOHIDManagerUnscheduleFromRunLoop(hidMgr, rl, kCFRunLoopDefaultMode);
            IOHIDManagerClose(hidMgr, kIOHIDOptionsTypeNone);
            CFRelease(hidMgr);
        }

        {
            std::lock_guard<std::mutex> lk(mu);
            mgr = nullptr;
            rescanSource = nullptr;
            keepaliveSource = nullptr;
            loop = nullptr;
        }
        CFRunLoopRemoveSource(rl, rescan, kCFRunLoopDefaultMode);
        CFRunLoopRemoveSource(rl, keep, kCFRunLoopDefaultMode);
        CFRelease(rescan);
        CFRelease(keep);
        CFRelease(rl);
    }
};

HidEventListener::HidEventListener(std::vector<std::unique_ptr<IHidEventDecoder>> decoders, Log log)
    : decoders_(std::move(decoders)), log_(std::move(log)), impl_(std::make_unique<Impl>(this)) {}

HidEventListener::~HidEventListener() { Stop(); }

bool HidEventListener::Start(IRefreshSink& sink) {
    if (!impl_) impl_ = std::make_unique<Impl>(this);
    {
        std::lock_guard<std::mutex> lk(impl_->mu);
        if (impl_->running) return true;
        sink_ = &sink;
        impl_->stopping.store(false, std::memory_order_release);
        impl_->initialized = false;
        impl_->running = true;
    }

    try {
        impl_->thread = std::thread([this] { impl_->ThreadMain(); });
    } catch (...) {
        std::lock_guard<std::mutex> lk(impl_->mu);
        impl_->running = false;
        return false;
    }

    std::unique_lock<std::mutex> lk(impl_->mu);
    impl_->initCv.wait(lk, [this] { return impl_->initialized; });
    return true;
}

void HidEventListener::Stop() {
    if (!impl_) return;
    impl_->stopping.store(true, std::memory_order_release);

    CFRunLoopRef rl = nullptr;
    {
        std::lock_guard<std::mutex> lk(impl_->mu);
        if (!impl_->running) return;
        rl = impl_->loop;
        if (rl) CFRetain(rl);
    }

    if (rl) {
        Impl* rawImpl = impl_.get();
        CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
            rawImpl->CloseAll();
            CFRunLoopStop(rl);
        });
        CFRunLoopWakeUp(rl);
        CFRelease(rl);
    }

    if (impl_->thread.joinable()) impl_->thread.join();

    std::lock_guard<std::mutex> lk(impl_->mu);
    impl_->running = false;
    impl_->initialized = false;
}

void HidEventListener::DevicesChanged() {
    if (!impl_) return;
    std::lock_guard<std::mutex> lk(impl_->mu);
    if (impl_->running && !impl_->stopping.load(std::memory_order_acquire) &&
        impl_->rescanSource && impl_->loop) {
        CFRunLoopSourceSignal(impl_->rescanSource);
        CFRunLoopWakeUp(impl_->loop);
    }
}

#endif  // __APPLE__

// Black-box contract and descriptor tests for the macOS IOKit HID backend (src/macos/hid_macos.mm).
// Includes hid_macos.mm directly with a toggleable IOKit/CoreFoundation mock layer so both
// simulated HID descriptors/ring-buffers and real host EnumHid() are exercised without hardware.
#include "../src/hid.h"

#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/hid/IOHIDDevice.h>
#include <IOKit/hid/IOHIDKeys.h>
#include <IOKit/hid/IOHIDManager.h>
#include <IOKit/usb/USBSpec.h>

#include <algorithm>
#include <atomic>
#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <set>
#include <string>
#include <thread>
#include <vector>

namespace hid_test_hooks {

struct MockServiceNode {
    uint64_t id = 0;
    uint64_t parentId = 0;
    std::set<std::string> conformsTo;
    int64_t vid = 0;
    int64_t pid = 0;
    int64_t version = 0;
    int64_t locationId = 0;
    int64_t iface = -1;
    bool hasIface = false;
    int64_t primaryPage = 0;
    int64_t primaryUsage = 0;
    int64_t maxIn = 0;
    int64_t maxOut = 0;
    int64_t maxFeat = 0;
    std::string product;
    std::string transport;
    std::string serial;
    std::string physId;
    std::string bdAddrStr;
    std::vector<uint8_t> bdAddrBytes;
    std::vector<uint8_t> reportDescriptor;

    // Device-level simulation configuration
    IOReturn openResult = kIOReturnSuccess;
    IOReturn setReportResult = kIOReturnSuccess;
    IOReturn getReportResult = kIOReturnSuccess;
    std::function<void(IOHIDReportType, CFIndex, const uint8_t*, CFIndex)> onSetReport;
    std::function<IOReturn(IOHIDReportType, CFIndex, uint8_t*, CFIndex*)> onGetReport;
};

struct MockSetReportCall {
    IOHIDReportType type = kIOHIDReportTypeOutput;
    CFIndex reportId = 0;
    std::vector<uint8_t> data;
};

struct MockHidDevice {
    std::shared_ptr<MockServiceNode> node;
    int refCount = 1;
    CFNumberRef maxInNumber = nullptr;
    bool opened = false;
    bool closed = false;
    bool cfReleased = false;
    bool scheduled = false;
    int unscheduledCount = 0;
    int unregisteredCount = 0;
    bool unregisteredBeforeClose = false;
    bool unscheduledBeforeClose = false;
    bool closedBeforeCfRelease = false;

    IOHIDReportCallback cb = nullptr;
    void* cbContext = nullptr;
    uint8_t* cbBuf = nullptr;
    CFIndex cbBufLen = 0;
    CFRunLoopRef runLoop = nullptr;

    std::vector<MockSetReportCall> setReports;

    ~MockHidDevice() {
        if (maxInNumber) ::CFRelease(maxInNumber);
    }

    void PushInputReport(uint32_t reportId, const std::vector<uint8_t>& payload) {
        if (!cb || !cbBuf || cbBufLen <= 0) return;
        CFIndex n = (CFIndex)std::min<size_t>(payload.size(), (size_t)cbBufLen);
        if (n > 0) std::memcpy(cbBuf, payload.data(), (size_t)n);
        cb(cbContext, kIOReturnSuccess, this, kIOHIDReportTypeInput, reportId, cbBuf, n);
    }
};

struct MockIterator {
    std::vector<uint64_t> services;
    size_t pos = 0;
};

std::mutex g_mu;
bool g_mockIokit = false;
uint64_t g_nextHandle = 0x10000;
std::map<uint64_t, std::shared_ptr<MockServiceNode>> g_nodes;
std::vector<uint64_t> g_hidServices;
std::map<uint64_t, int> g_objectRefCounts;
std::map<uint64_t, MockIterator> g_iterators;
std::map<const void*, std::shared_ptr<MockHidDevice>> g_activeDevices;
std::vector<std::shared_ptr<MockHidDevice>> g_createdDevices;

void ResetMockState(bool enableMock) {
    std::lock_guard<std::mutex> lk(g_mu);
    g_mockIokit = enableMock;
    g_nextHandle = 0x10000;
    g_nodes.clear();
    g_hidServices.clear();
    g_objectRefCounts.clear();
    g_iterators.clear();
    g_activeDevices.clear();
    g_createdDevices.clear();
}

std::shared_ptr<MockServiceNode> AddNode(const MockServiceNode& tmpl, bool isHidService) {
    std::lock_guard<std::mutex> lk(g_mu);
    auto node = std::make_shared<MockServiceNode>(tmpl);
    node->id = ++g_nextHandle;
    g_nodes[node->id] = node;
    if (isHidService) g_hidServices.push_back(node->id);
    return node;
}

std::shared_ptr<MockHidDevice> LastCreatedDevice() {
    std::lock_guard<std::mutex> lk(g_mu);
    return g_createdDevices.empty() ? nullptr : g_createdDevices.back();
}

kern_return_t Hook_IOServiceGetMatchingServices(mach_port_t mainPort, CFDictionaryRef matching,
                                              io_iterator_t* existing) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_mockIokit) {
            if (matching) ::CFRelease(matching);
            io_iterator_t it = (io_iterator_t)(++g_nextHandle);
            g_iterators[it] = MockIterator{ g_hidServices, 0 };
            g_objectRefCounts[it] = 1;
            *existing = it;
            return KERN_SUCCESS;
        }
    }
    return ::IOServiceGetMatchingServices(mainPort, matching, existing);
}

io_object_t Hook_IOIteratorNext(io_iterator_t iterator) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_iterators.find(iterator);
        if (it != g_iterators.end()) {
            if (it->second.pos >= it->second.services.size()) return IO_OBJECT_NULL;
            uint64_t svc = it->second.services[it->second.pos++];
            g_objectRefCounts[svc]++;
            return (io_object_t)svc;
        }
    }
    return ::IOIteratorNext(iterator);
}

kern_return_t Hook_IOObjectRetain(io_object_t object) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_nodes.count(object) || g_iterators.count(object)) {
            g_objectRefCounts[object]++;
            return KERN_SUCCESS;
        }
    }
    return ::IOObjectRetain(object);
}

kern_return_t Hook_IOObjectRelease(io_object_t object) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto rc = g_objectRefCounts.find(object);
        if (rc != g_objectRefCounts.end()) {
            if (--rc->second <= 0) {
                g_objectRefCounts.erase(rc);
                g_iterators.erase(object);
            }
            return KERN_SUCCESS;
        }
    }
    return ::IOObjectRelease(object);
}

boolean_t Hook_IOObjectConformsTo(io_object_t object, const io_name_t className) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_nodes.find(object);
        if (it != g_nodes.end()) {
            return it->second->conformsTo.count(className ? className : "") ? TRUE : FALSE;
        }
    }
    return ::IOObjectConformsTo(object, className);
}

kern_return_t Hook_IORegistryEntryGetParentEntry(io_registry_entry_t entry, const io_name_t plane,
                                                 io_registry_entry_t* parent) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_nodes.find(entry);
        if (it != g_nodes.end()) {
            if (it->second->parentId && g_nodes.count(it->second->parentId)) {
                g_objectRefCounts[it->second->parentId]++;
                *parent = (io_registry_entry_t)it->second->parentId;
                return KERN_SUCCESS;
            }
            *parent = IO_OBJECT_NULL;
            return kIOReturnNoDevice;
        }
    }
    return ::IORegistryEntryGetParentEntry(entry, plane, parent);
}

kern_return_t Hook_IORegistryEntryGetRegistryEntryID(io_registry_entry_t entry, uint64_t* entryID) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        if (g_nodes.count(entry)) {
            *entryID = entry;
            return KERN_SUCCESS;
        }
    }
    return ::IORegistryEntryGetRegistryEntryID(entry, entryID);
}

CFTypeRef Hook_IORegistryEntryCreateCFProperty(io_registry_entry_t entry, CFStringRef key,
                                               CFAllocatorRef allocator, IOOptionBits options) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_nodes.find(entry);
        if (it != g_nodes.end()) {
            const MockServiceNode& n = *it->second;
            auto makeNum = [](int64_t v) -> CFTypeRef {
                return CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &v);
            };
            auto makeStr = [](const std::string& s) -> CFTypeRef {
                if (s.empty()) return nullptr;
                return CFStringCreateWithCString(kCFAllocatorDefault, s.c_str(), kCFStringEncodingUTF8);
            };
            if (CFEqual(key, CFSTR(kIOHIDVendorIDKey))) return makeNum(n.vid);
            if (CFEqual(key, CFSTR(kIOHIDProductIDKey))) return makeNum(n.pid);
            if (CFEqual(key, CFSTR(kIOHIDVersionNumberKey))) return makeNum(n.version);
            if (CFEqual(key, CFSTR(kIOHIDLocationIDKey))) return n.locationId ? makeNum(n.locationId) : nullptr;
            if (CFEqual(key, CFSTR("bInterfaceNumber"))) return n.hasIface ? makeNum(n.iface) : nullptr;
            if (CFEqual(key, CFSTR(kIOHIDPrimaryUsagePageKey))) return makeNum(n.primaryPage);
            if (CFEqual(key, CFSTR(kIOHIDPrimaryUsageKey))) return makeNum(n.primaryUsage);
            if (CFEqual(key, CFSTR(kIOHIDMaxInputReportSizeKey))) return makeNum(n.maxIn);
            if (CFEqual(key, CFSTR(kIOHIDMaxOutputReportSizeKey))) return makeNum(n.maxOut);
            if (CFEqual(key, CFSTR(kIOHIDMaxFeatureReportSizeKey))) return makeNum(n.maxFeat);
            if (CFEqual(key, CFSTR(kIOHIDProductKey))) return makeStr(n.product);
            if (CFEqual(key, CFSTR(kIOHIDTransportKey))) return makeStr(n.transport);
            if (CFEqual(key, CFSTR(kIOHIDSerialNumberKey))) return makeStr(n.serial);
            if (CFEqual(key, CFSTR(kIOHIDPhysicalDeviceUniqueIDKey))) return makeStr(n.physId);
            if (CFEqual(key, CFSTR(kIOHIDReportDescriptorKey))) {
                if (n.reportDescriptor.empty()) return nullptr;
                return CFDataCreate(kCFAllocatorDefault, n.reportDescriptor.data(),
                                    (CFIndex)n.reportDescriptor.size());
            }
            if (CFEqual(key, CFSTR("BD_ADDR")) || CFEqual(key, CFSTR("DeviceAddress")) ||
                CFEqual(key, CFSTR("Address"))) {
                if (!n.bdAddrBytes.empty())
                    return CFDataCreate(kCFAllocatorDefault, n.bdAddrBytes.data(), (CFIndex)n.bdAddrBytes.size());
                return makeStr(n.bdAddrStr);
            }
            return nullptr;
        }
    }
    return ::IORegistryEntryCreateCFProperty(entry, key, allocator, options);
}

IOHIDDeviceRef Hook_IOHIDDeviceCreate(CFAllocatorRef allocator, io_service_t service) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_nodes.find(service);
        if (it != g_nodes.end()) {
            auto dev = std::make_shared<MockHidDevice>();
            dev->node = it->second;
            int64_t maxIn = it->second->maxIn;
            dev->maxInNumber = CFNumberCreate(kCFAllocatorDefault, kCFNumberSInt64Type, &maxIn);
            g_activeDevices[dev.get()] = dev;
            g_createdDevices.push_back(dev);
            return (IOHIDDeviceRef)dev.get();
        }
    }
    return ::IOHIDDeviceCreate(allocator, service);
}

IOReturn Hook_IOHIDDeviceOpen(IOHIDDeviceRef device, IOOptionBits options) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        if (dev->node->openResult == kIOReturnSuccess) dev->opened = true;
        return dev->node->openResult;
    }
    return ::IOHIDDeviceOpen(device, options);
}

IOReturn Hook_IOHIDDeviceClose(IOHIDDeviceRef device, IOOptionBits options) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        dev->unregisteredBeforeClose = (dev->cb == nullptr);
        dev->unscheduledBeforeClose = !dev->scheduled;
        dev->closed = true;
        return kIOReturnSuccess;
    }
    return ::IOHIDDeviceClose(device, options);
}

CFTypeRef Hook_IOHIDDeviceGetProperty(IOHIDDeviceRef device, CFStringRef key) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        if (CFEqual(key, CFSTR(kIOHIDMaxInputReportSizeKey))) return dev->maxInNumber;
        return nullptr;
    }
    return ::IOHIDDeviceGetProperty(device, key);
}

void Hook_IOHIDDeviceScheduleWithRunLoop(IOHIDDeviceRef device, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        dev->scheduled = true;
        dev->runLoop = runLoop;
        return;
    }
    ::IOHIDDeviceScheduleWithRunLoop(device, runLoop, runLoopMode);
}

void Hook_IOHIDDeviceUnscheduleFromRunLoop(IOHIDDeviceRef device, CFRunLoopRef runLoop, CFStringRef runLoopMode) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        dev->scheduled = false;
        dev->unscheduledCount++;
        return;
    }
    ::IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, runLoopMode);
}

void Hook_IOHIDDeviceRegisterInputReportCallback(IOHIDDeviceRef device, uint8_t* report, CFIndex reportLength,
                                                 IOHIDReportCallback callback, void* context) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        if (!callback && dev->cb) dev->unregisteredCount++;
        dev->cb = callback;
        dev->cbContext = context;
        dev->cbBuf = report;
        dev->cbBufLen = reportLength;
        return;
    }
    ::IOHIDDeviceRegisterInputReportCallback(device, report, reportLength, callback, context);
}

IOReturn Hook_IOHIDDeviceSetReport(IOHIDDeviceRef device, IOHIDReportType reportType, CFIndex reportID,
                                   const uint8_t* report, CFIndex reportLength) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        std::vector<uint8_t> data(report, report + std::max<CFIndex>(0, reportLength));
        dev->setReports.push_back({ reportType, reportID, data });
        if (dev->node->onSetReport) dev->node->onSetReport(reportType, reportID, report, reportLength);
        return dev->node->setReportResult;
    }
    return ::IOHIDDeviceSetReport(device, reportType, reportID, report, reportLength);
}

IOReturn Hook_IOHIDDeviceGetReport(IOHIDDeviceRef device, IOHIDReportType reportType, CFIndex reportID,
                                   uint8_t* report, CFIndex* pReportLength) {
    std::shared_ptr<MockHidDevice> dev;
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(device);
        if (it != g_activeDevices.end()) dev = it->second;
    }
    if (dev) {
        if (dev->node->onGetReport) return dev->node->onGetReport(reportType, reportID, report, pReportLength);
        return dev->node->getReportResult;
    }
    return ::IOHIDDeviceGetReport(device, reportType, reportID, report, pReportLength);
}

void Hook_CFRelease(CFTypeRef cf) {
    {
        std::lock_guard<std::mutex> lk(g_mu);
        auto it = g_activeDevices.find(cf);
        if (it != g_activeDevices.end()) {
            it->second->closedBeforeCfRelease = it->second->closed;
            if (--it->second->refCount <= 0) {
                it->second->cfReleased = true;
                g_activeDevices.erase(it);
            }
            return;
        }
    }
    ::CFRelease(cf);
}

}  // namespace hid_test_hooks

// Redirect IOKit/CF symbols only inside hid_macos.mm so real host EnumHid() still delegates cleanly.
#define IOServiceGetMatchingServices hid_test_hooks::Hook_IOServiceGetMatchingServices
#define IOIteratorNext hid_test_hooks::Hook_IOIteratorNext
#define IOObjectRetain hid_test_hooks::Hook_IOObjectRetain
#define IOObjectRelease hid_test_hooks::Hook_IOObjectRelease
#define IOObjectConformsTo hid_test_hooks::Hook_IOObjectConformsTo
#define IORegistryEntryGetParentEntry hid_test_hooks::Hook_IORegistryEntryGetParentEntry
#define IORegistryEntryGetRegistryEntryID hid_test_hooks::Hook_IORegistryEntryGetRegistryEntryID
#define IORegistryEntryCreateCFProperty hid_test_hooks::Hook_IORegistryEntryCreateCFProperty
#define IOHIDDeviceCreate hid_test_hooks::Hook_IOHIDDeviceCreate
#define IOHIDDeviceOpen hid_test_hooks::Hook_IOHIDDeviceOpen
#define IOHIDDeviceClose hid_test_hooks::Hook_IOHIDDeviceClose
#define IOHIDDeviceGetProperty hid_test_hooks::Hook_IOHIDDeviceGetProperty
#define IOHIDDeviceScheduleWithRunLoop hid_test_hooks::Hook_IOHIDDeviceScheduleWithRunLoop
#define IOHIDDeviceUnscheduleFromRunLoop hid_test_hooks::Hook_IOHIDDeviceUnscheduleFromRunLoop
#define IOHIDDeviceRegisterInputReportCallback hid_test_hooks::Hook_IOHIDDeviceRegisterInputReportCallback
#define IOHIDDeviceSetReport hid_test_hooks::Hook_IOHIDDeviceSetReport
#define IOHIDDeviceGetReport hid_test_hooks::Hook_IOHIDDeviceGetReport
#define CFRelease hid_test_hooks::Hook_CFRelease

#include "../src/macos/hid_macos.mm"

#undef IOServiceGetMatchingServices
#undef IOIteratorNext
#undef IOObjectRetain
#undef IOObjectRelease
#undef IOObjectConformsTo
#undef IORegistryEntryGetParentEntry
#undef IORegistryEntryGetRegistryEntryID
#undef IORegistryEntryCreateCFProperty
#undef IOHIDDeviceCreate
#undef IOHIDDeviceOpen
#undef IOHIDDeviceClose
#undef IOHIDDeviceGetProperty
#undef IOHIDDeviceScheduleWithRunLoop
#undef IOHIDDeviceUnscheduleFromRunLoop
#undef IOHIDDeviceRegisterInputReportCallback
#undef IOHIDDeviceSetReport
#undef IOHIDDeviceGetReport
#undef CFRelease

namespace {

void TestReportDescriptorParser() {
    // 1. Multi-collection: mouse with 2-byte input report + vendor with 7-byte feature report.
    const uint8_t multi[] = {
        0x05, 0x01,        // Usage Page (Generic Desktop)
        0x09, 0x02,        // Usage (Mouse)
        0xA1, 0x01,        // Collection (Application)
        0x75, 0x08,        //   Report Size (8)
        0x95, 0x02,        //   Report Count (2)
        0x81, 0x02,        //   Input (Data,Var,Abs)
        0xC0,              // End Collection
        0x06, 0x00, 0xFF,  // Usage Page (FF00)
        0x09, 0x01,        // Usage (1)
        0xA1, 0x01,        // Collection (Application)
        0x75, 0x08,        //   Report Size (8)
        0x95, 0x07,        //   Report Count (7)
        0xB1, 0x02,        //   Feature (Data,Var,Abs)
        0xC0,              // End Collection
    };
    auto infos = ParseReportDescriptor(multi, sizeof(multi));
    assert(infos.size() == 2);
    assert(infos[0].usagePage == 0x01 && infos[0].usage == 0x02);
    assert(infos[0].in == 3 && infos[0].out == 0 && infos[0].feat == 0);  // +1 report ID byte parity
    assert(infos[1].usagePage == 0xFF00 && infos[1].usage == 0x01);
    assert(infos[1].feat == 8 && infos[1].in == 0 && infos[1].out == 0);

    // 2. Numbered feature-only collection (+1 report ID byte).
    const uint8_t numberedFeat[] = {
        0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01,
        0x85, 0x10,                          // Report ID (16)
        0x75, 0x08, 0x95, 0x20, 0xB1, 0x02,  // 32-byte feature
        0xC0,
    };
    auto numInfos = ParseReportDescriptor(numberedFeat, sizeof(numberedFeat));
    assert(numInfos.size() == 1 && numInfos[0].feat == 33 && numInfos[0].in == 0 && numInfos[0].out == 0);

    // 3. Unnumbered 64-byte feature-only collection -> 65 bytes (+1 for report ID 0).
    const uint8_t unnumberedFeat[] = {
        0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01,
        0x75, 0x08, 0x95, 0x40, 0xB1, 0x02,
        0xC0,
    };
    auto unnumInfos = ParseReportDescriptor(unnumberedFeat, sizeof(unnumberedFeat));
    assert(unnumInfos.size() == 1 && unnumInfos[0].feat == 65 && unnumInfos[0].in == 0 && unnumInfos[0].out == 0);

    // 4. Numbered input-only collection -> feat == 0, in == 9.
    const uint8_t numberedInputOnly[] = {
        0x05, 0x01, 0x09, 0x02, 0xA1, 0x01,
        0x85, 0x02,
        0x75, 0x08, 0x95, 0x08, 0x81, 0x02,
        0xC0,
    };
    auto inOnly = ParseReportDescriptor(numberedInputOnly, sizeof(numberedInputOnly));
    assert(inOnly.size() == 1 && inOnly[0].in == 9 && inOnly[0].out == 0 && inOnly[0].feat == 0);

    // 5. Multiple numbered reports inside one collection take max length, + Push/Pop, nested Physical
    // collection, bit-packed fields (11 bits -> 2 bytes + 1 = 3), and long item (0xFE).
    const uint8_t complexDesc[] = {
        0x06, 0x43, 0xFF,                    // Usage Page (FF43)
        0x0A, 0x02, 0x02,                    // Usage (0x0202)
        0xA1, 0x01,                          // Collection (Application)
        0xA4,                                //   Push
        0x85, 0x10,                          //   Report ID (0x10)
        0x75, 0x08, 0x95, 0x06, 0x81, 0x02,  //   Input: 6 bytes -> 7
        0x91, 0x02,                          //   Output: 6 bytes -> 7
        0xA1, 0x00,                          //   Collection (Physical)
        0x85, 0x11,                          //     Report ID (0x11)
        0x75, 0x08, 0x95, 0x13, 0x81, 0x02,  //     Input: 19 bytes -> 20
        0x91, 0x02,                          //     Output: 19 bytes -> 20
        0xC0,                                //   End Collection (Physical)
        0xB4,                                //   Pop
        0xFE, 0x02, 0x00, 0xAA, 0xBB,        //   Long item (2 bytes skipped)
        0x85, 0x12,                          //   Report ID (0x12)
        0x75, 0x01, 0x95, 0x0B, 0xB1, 0x02,  //   Feature: 11 bits -> ceil(11/8)+1 = 3
        0xC0,                                // End Collection (Application)
    };
    auto compInfos = ParseReportDescriptor(complexDesc, sizeof(complexDesc));
    assert(compInfos.size() == 1);
    assert(compInfos[0].usagePage == 0xFF43 && compInfos[0].usage == 0x0202);
    assert(compInfos[0].in == 20 && compInfos[0].out == 20 && compInfos[0].feat == 3);
}

void TestPathAndContainerExtraction() {
    hid_test_hooks::ResetMockState(true);

    // Parent USB interface node carrying bInterfaceNumber = 2.
    hid_test_hooks::MockServiceNode usbDev;
    usbDev.conformsTo.insert("IOUSBHostDevice");
    auto usbDevNode = hid_test_hooks::AddNode(usbDev, false);

    hid_test_hooks::MockServiceNode usbIface;
    usbIface.parentId = usbDevNode->id;
    usbIface.hasIface = true;
    usbIface.iface = 2;
    auto usbIfaceNode = hid_test_hooks::AddNode(usbIface, false);

    // USB HID service with two collections (col01 + col02) under iface 2.
    hid_test_hooks::MockServiceNode usbHid;
    usbHid.parentId = usbIfaceNode->id;
    usbHid.vid = 0x0B05;
    usbHid.pid = 0x1ACE;
    usbHid.version = 0x0102;
    usbHid.locationId = 0x14200000;
    usbHid.product = "  ROG Omni Receiver  ";
    usbHid.transport = "USB";
    usbHid.reportDescriptor = {
        0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x75, 0x08, 0x95, 0x07, 0x81, 0x02, 0xC0,
        0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01, 0x75, 0x08, 0x95, 0x3F, 0x81, 0x02, 0x91, 0x02, 0xC0,
    };
    hid_test_hooks::AddNode(usbHid, true);

    // BLE HID service without descriptor (fallback to PrimaryUsagePage / Max*ReportSize).
    hid_test_hooks::MockServiceNode bleHid;
    bleHid.vid = 0x046D;
    bleHid.pid = 0xB034;
    bleHid.transport = "BluetoothLowEnergy";
    bleHid.physId = "AA:BB:CC:DD:EE:FF";
    bleHid.product = "MX Master 3S";
    bleHid.primaryPage = 0x01;
    bleHid.primaryUsage = 0x02;
    bleHid.maxIn = 16;
    hid_test_hooks::AddNode(bleHid, true);

    // Classic Bluetooth HID service getting BD_ADDR from parent IOBluetoothDevice.
    hid_test_hooks::MockServiceNode btParent;
    btParent.bdAddrBytes = { 0x11, 0x22, 0x33, 0x44, 0x55, 0x66 };
    auto btParentNode = hid_test_hooks::AddNode(btParent, false);

    hid_test_hooks::MockServiceNode btClassic;
    btClassic.parentId = btParentNode->id;
    btClassic.vid = 0x054C;
    btClassic.pid = 0x0CE6;
    btClassic.conformsTo.insert("IOBluetoothHIDDriver");
    btClassic.product = "DualSense Wireless Controller";
    btClassic.reportDescriptor = {
        0x05, 0x01, 0x09, 0x05, 0xA1, 0x01, 0x85, 0x31, 0x75, 0x08, 0x95, 0x4D, 0x81, 0x02, 0xC0,
    };
    hid_test_hooks::AddNode(btClassic, true);

    auto colls = EnumHid();
    assert(colls.size() == 4);

    // Verify USB paths + &mi_02 + &col01/&col02 + GUID + HidProduct trimming.
    assert(colls[0].vid == 0x0B05 && colls[0].pid == 0x1ACE && colls[0].iface == 2);
    assert(colls[0].product == L"ROG Omni Receiver" && HidProduct(colls[0]) == L"ROG Omni Receiver");
    assert(colls[0].path == L"\\\\?\\hid#vid_0b05&pid_1ace&mi_02&col01#14200000&0000#{4d1e55b2-f16f-11cf-88cb-001111000030}");
    assert(colls[1].path == L"\\\\?\\hid#vid_0b05&pid_1ace&mi_02&col02#14200000&0001#{4d1e55b2-f16f-11cf-88cb-001111000030}");
    assert(colls[0].inLen() == 8 && colls[0].outLen() == 0);
    assert(colls[1].inLen() == 64 && colls[1].outLen() == 64);

    // Both USB collections belong to the same physical container, and &mi_02 / &colNN tokens match.
    assert(HidContainer(colls[0].path) == L"usb:14200000");
    assert(HidContainer(colls[1].path) == L"usb:14200000");
    assert(colls[0].path.find(L"&mi_02&col01#") != std::wstring::npos);

    // Verify BLE path (no &mi_xx, HOGP 1812 UUID, normalized lowercase 12-hex MAC).
    assert(colls[2].iface == -1 && colls[2].inLen() == 16);
    assert(colls[2].path == L"\\\\?\\hid#vid_046d&pid_b034&col01#aabbccddeeff&0000#{00001812-0000-1000-8000-00805f9b34fb}");
    assert(HidContainer(colls[2].path) == L"bt:aabbccddeeff");

    // Verify Classic BT path (1124 UUID, parent BD_ADDR extraction, case-insensitive HidContainer).
    assert(colls[3].iface == -1 && colls[3].inLen() == 78);
    assert(colls[3].path == L"\\\\?\\hid#vid_054c&pid_0ce6&col01#112233445566&0000#{00001124-0000-1000-8000-00805f9b34fb}");
    assert(HidContainer(colls[3].path) == L"bt:112233445566");
    std::wstring upperPath = colls[3].path;
    for (auto& ch : upperPath) ch = (wchar_t)std::towupper(ch);
    assert(HidContainer(upperPath) == L"bt:112233445566");

    hid_test_hooks::ResetMockState(false);
}

void TestHidDevContract() {
    hid_test_hooks::ResetMockState(true);

    // Device 1: Multi-collection Logitech-style device where col01 has short inLen=7,
    // kIOHIDMaxInputReportSizeKey=64, outLen=20, featLen=65 (supports both unnumbered & numbered tests).
    hid_test_hooks::MockServiceNode n1;
    n1.vid = 0x046D;
    n1.pid = 0xC547;
    n1.locationId = 0x01020304;
    n1.hasIface = true;
    n1.iface = 2;
    n1.maxIn = 64;
    n1.reportDescriptor = {
        0x06, 0x00, 0xFF, 0x09, 0x01, 0xA1, 0x01,
        0x85, 0x10, 0x75, 0x08, 0x95, 0x06, 0x81, 0x02, 0x91, 0x02,  // short 7-byte
        0x85, 0x11, 0x75, 0x08, 0x95, 0x13, 0x91, 0x02,              // 20-byte out
        0x85, 0x20, 0x75, 0x08, 0x95, 0x40, 0xB1, 0x02,              // 65-byte feat
        0xC0,
        // Collection 2: short input=7, out=20, feat=65 to specifically test cbBuf >= max(inLen, maxIn, 64)
        0x06, 0x00, 0xFF, 0x09, 0x02, 0xA1, 0x01,
        0x75, 0x08, 0x95, 0x06, 0x81, 0x02,                          // inLen = 7
        0x75, 0x08, 0x95, 0x13, 0x91, 0x02,                          // outLen = 20
        0x75, 0x08, 0x95, 0x40, 0xB1, 0x02,                          // featLen = 65
        0xC0,
    };

    std::shared_ptr<hid_test_hooks::MockHidDevice> activeMock;
    bool featureIdIncluded = true;
    bool inputIdIncluded = true;
    bool inputUnsupported = false;

    n1.onSetReport = [&](IOHIDReportType type, CFIndex reportId, const uint8_t* data, CFIndex len) {
        if (!activeMock) return;
        if (type == kIOHIDReportTypeOutput && len >= 2 && data[0] == 0xAA) {
            // Unnumbered reply (reportId == 0): push [0x55, 0x66, 0x77]
            activeMock->PushInputReport(0, { 0x55, 0x66, 0x77 });
        } else if (type == kIOHIDReportTypeOutput && reportId == 0x11 && len >= 4 && data[1] == 0xFF) {
            // Multi-collection large 20-byte report arriving on a collection whose c_.inLen() == 7.
            std::vector<uint8_t> longReply(20, 0x42);
            longReply[0] = 0x11;
            longReply[1] = 0x01;
            longReply[19] = 0x99;
            activeMock->PushInputReport(0x11, longReply);
        }
    };

    n1.onGetReport = [&](IOHIDReportType type, CFIndex reportId, uint8_t* out, CFIndex* pLen) -> IOReturn {
        if (type == kIOHIDReportTypeInput && inputUnsupported) return kIOReturnUnsupported;
        if (reportId == 0) {
            // Unnumbered report: macOS writes payload bytes (e.g. [0x11, 0x22, 0x33]).
            out[0] = 0x11;
            out[1] = 0x22;
            out[2] = 0x33;
            *pLen = 3;
            return kIOReturnSuccess;
        }
        bool includeId = (type == kIOHIDReportTypeFeature) ? featureIdIncluded : inputIdIncluded;
        if (includeId) {
            out[0] = (uint8_t)reportId;
            out[1] = 0x7A;
            out[2] = 0xBC;
            *pLen = 3;
        } else {
            // macOS omitted the report ID prefix: payload byte 0 sits at out[0] (must NOT be overwritten!).
            out[0] = 0x4D;
            out[1] = 0x5E;
            out[2] = 0x6F;
            *pLen = 3;
        }
        return kIOReturnSuccess;
    };

    auto node1 = hid_test_hooks::AddNode(n1, true);
    auto colls = EnumHid();
    assert(colls.size() == 2);
    const HidColl& shortInColl = colls[1];
    assert(shortInColl.inLen() == 7 && shortInColl.outLen() == 20 && shortInColl.featLen() == 65);

    // 1. Open, ok(), callback registration, and Write() padding/ID semantics.
    {
        HidDev d;
        assert(!d.ok());
        assert(d.Open(shortInColl));
        assert(d.ok());
        activeMock = hid_test_hooks::LastCreatedDevice();
        assert(activeMock && activeMock->opened && activeMock->scheduled && activeMock->cb != nullptr);
        assert(activeMock->cbBufLen == 64);  // max(inLen=7, maxIn=64, 64)

        // Write unnumbered (reportId == 0): ID 0 stripped, remaining 19 bytes zero-padded.
        assert(d.Write({ 0x00, 0x01, 0x02 }));
        assert(activeMock->setReports.size() == 1);
        assert(activeMock->setReports[0].type == kIOHIDReportTypeOutput);
        assert(activeMock->setReports[0].reportId == 0);
        assert(activeMock->setReports[0].data.size() == 19);
        assert(activeMock->setReports[0].data[0] == 0x01 && activeMock->setReports[0].data[1] == 0x02);
        assert(activeMock->setReports[0].data[18] == 0x00);

        // Write numbered (reportId == 0x11): ID 0x11 preserved at [0], zero-padded to outLen() == 20.
        assert(d.Write({ 0x11, 0x01, 0x02, 0x03 }));
        assert(activeMock->setReports.size() == 2);
        assert(activeMock->setReports[1].reportId == 0x11);
        assert(activeMock->setReports[1].data.size() == 20);
        assert(activeMock->setReports[1].data[0] == 0x11 && activeMock->setReports[1].data[3] == 0x03);
        assert(activeMock->setReports[1].data[19] == 0x00);

        // Empty write fails cleanly.
        assert(!d.Write(std::vector<BYTE>{}));

        // 2. Read(): unnumbered (reportId == 0) strips leading 0; numbered (reportId != 0) keeps ID or prepends it.
        activeMock->PushInputReport(0, { 0xDE, 0xAD, 0xBE, 0xEF });
        std::vector<BYTE> r;
        assert(d.Read(r, 100) == 4);
        assert((r == std::vector<BYTE>{ 0xDE, 0xAD, 0xBE, 0xEF }));

        // Numbered report where macOS includes reportId in byte 0:
        activeMock->PushInputReport(0x10, { 0x10, 0x22, 0x33 });
        assert(d.Read(r, 100) == 3);
        assert((r == std::vector<BYTE>{ 0x10, 0x22, 0x33 }));

        // Numbered report where macOS omits reportId prefix:
        activeMock->PushInputReport(0x10, { 0x44, 0x55 });
        assert(d.Read(r, 100) == 3);
        assert((r == std::vector<BYTE>{ 0x10, 0x44, 0x55 }));

        // Flush() discards queued reports; Read() times out with -1.
        activeMock->PushInputReport(0, { 0x01 });
        activeMock->PushInputReport(0, { 0x02 });
        d.Flush();
        assert(d.Read(r, 20) == -1);

        // 3. Multi-collection large-buffer preservation (inLen=7, 20-byte reply via WriteAndRead).
        bool writeOk = false;
        int n = d.WriteAndRead({ 0x11, 0xFF, 0x00, 0x00 }, r, 100, &writeOk);
        assert(writeOk && n == 20 && r.size() == 20);
        assert(r[0] == 0x11 && r[1] == 0x01 && r[19] == 0x99);

        // SetOutputAndRead() with unnumbered trigger.
        n = d.SetOutputAndRead({ 0x00, 0xAA }, r, 100);
        assert(n == 3 && (r == std::vector<BYTE>{ 0x55, 0x66, 0x77 }));

        // WriteAndRead() write-succeeded flag when reply times out.
        writeOk = false;
        assert(d.WriteAndRead({ 0x11, 0x05 }, r, 20, &writeOk) == -1);
        assert(writeOk == true);

        // WriteAndRead() write-succeeded flag when IOHIDDeviceSetReport fails.
        node1->setReportResult = kIOReturnError;
        writeOk = true;
        assert(d.WriteAndRead({ 0x11, 0x05 }, r, 20, &writeOk) == -1);
        assert(writeOk == false);
        node1->setReportResult = kIOReturnSuccess;

        // Ring buffer FIFO cap at 256 reports: pushing 260 drops oldest 4.
        for (int i = 0; i < 260; ++i)
            activeMock->PushInputReport(0, { (uint8_t)(i & 0xFF), (uint8_t)(i >> 8) });
        assert(d.Read(r, 20) == 2 && r[0] == 4 && r[1] == 0);
        d.Flush();

        // 4. SetFeature / GetFeature / GetFeatureByte / GetInputReport.
        assert(d.SetFeature({ 0x00, 0xA1, 0xB2 }));
        const auto& sf0 = activeMock->setReports.back();
        assert(sf0.type == kIOHIDReportTypeFeature && sf0.reportId == 0 && sf0.data.size() == 64);
        assert(sf0.data[0] == 0xA1 && sf0.data[1] == 0xB2 && sf0.data[63] == 0x00);

        assert(d.SetFeature({ 0x20, 0xC3, 0xD4 }));
        const auto& sf1 = activeMock->setReports.back();
        assert(sf1.type == kIOHIDReportTypeFeature && sf1.reportId == 0x20 && sf1.data.size() == 65);
        assert(sf1.data[0] == 0x20 && sf1.data[1] == 0xC3 && sf1.data[64] == 0x00);

        // GetFeature unnumbered (reportId == 0)
        assert(d.GetFeature(0x00, r) && r.size() == 65);
        assert(r[0] == 0x00 && r[1] == 0x11 && r[2] == 0x22 && r[3] == 0x33);

        // GetFeature numbered with prefix included
        featureIdIncluded = true;
        assert(d.GetFeature(0x20, r) && r.size() == 65);
        assert(r[0] == 0x20 && r[1] == 0x7A && r[2] == 0xBC);

        // GetFeatureByte
        BYTE fb = 0;
        assert(d.GetFeatureByte(0x20, fb) && fb == 0x7A);
        assert(!d.GetFeatureByte(0x00, fb));

        // GetFeature numbered when macOS omits report ID prefix -> payload byte 0 preserved at r[1]!
        featureIdIncluded = false;
        assert(d.GetFeature(0x20, r) && r.size() == 65);
        assert(r[0] == 0x20 && r[1] == 0x4D && r[2] == 0x5E && r[3] == 0x6F);

        // GetInputReport numbered when macOS omits report ID prefix -> payload byte 0 preserved at r[1]!
        inputIdIncluded = false;
        assert(d.GetInputReport(0x10, r) && r.size() == 7);
        assert(r[0] == 0x10 && r[1] == 0x4D && r[2] == 0x5E && r[3] == 0x6F);

        // GetInputReport falls back to Read(out, 50) on kIOReturnUnsupported.
        inputUnsupported = true;
        activeMock->PushInputReport(0, { 0x91, 0x92 });
        assert(d.GetInputReport(0x10, r) && r.size() == 2 && r[0] == 0x91 && r[1] == 0x92);
        inputUnsupported = false;

        // 5. Synchronized Close(): unregisters callback & unschedules from runloop BEFORE close/release.
        d.Close();
        assert(!d.ok());
        assert(activeMock->unregisteredCount == 1);
        assert(activeMock->unscheduledCount == 1);
        assert(activeMock->unregisteredBeforeClose);
        assert(activeMock->unscheduledBeforeClose);
        assert(activeMock->closedBeforeCfRelease);
        assert(activeMock->closed && activeMock->cfReleased);
    }

    // 6. OpenFeatureOnly: skips runloop scheduling/callback, allows GetFeature, rejects Write/Read.
    {
        HidDev d;
        assert(d.OpenFeatureOnly(shortInColl) && d.ok());
        auto m = hid_test_hooks::LastCreatedDevice();
        assert(m && !m->scheduled && m->cb == nullptr);
        assert(!d.Write({ 0x00, 0x01 }));
        std::vector<BYTE> r;
        assert(d.Read(r, 10) == -1);
        assert(d.GetFeature(0x20, r) && r[0] == 0x20 && r[1] == 0x4D);
        // On OpenFeatureOnly, kIOReturnUnsupported GetInputReport must not Read().
        inputUnsupported = true;
        assert(!d.GetInputReport(0x10, r));
        inputUnsupported = false;
        d.Close();
        assert(m->closed && m->cfReleased && m->unscheduledCount == 0);
    }

    // 7. OpenReadOnly works and Close() wakes a thread blocked in Read() with -1.
    {
        HidDev d;
        assert(d.OpenReadOnly(shortInColl) && d.ok());
        auto m = hid_test_hooks::LastCreatedDevice();
        std::atomic<int> readResult{ 999 };
        std::thread reader([&] {
            std::vector<BYTE> buf;
            readResult = d.Read(buf, 5000);
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(30));
        d.Close();
        reader.join();
        assert(readResult == -1);
        assert(m->closed && m->cfReleased);
    }

    // 8. Concurrent report delivery while Close() executes: zero UAF, synchronized teardown.
    {
        HidDev d;
        assert(d.Open(shortInColl));
        auto m = hid_test_hooks::LastCreatedDevice();
        std::atomic<bool> stop{ false };
        std::thread pusher([&] {
            while (!stop.load()) {
                CFRunLoopRef rl = m->runLoop;
                if (rl) {
                    auto* raw = m.get();
                    CFRunLoopPerformBlock(rl, kCFRunLoopDefaultMode, ^{
                        if (raw->cb) raw->PushInputReport(0, { 0x01, 0x02 });
                    });
                    CFRunLoopWakeUp(rl);
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(1));
            }
        });
        std::this_thread::sleep_for(std::chrono::milliseconds(20));
        stop = true;
        d.Close();
        pusher.join();
        assert(m->unregisteredBeforeClose && m->unscheduledBeforeClose && m->cfReleased);
    }

    // 9. Open fails cleanly on kIOReturnExclusiveAccess and kIOReturnNotPermitted.
    {
        HidDev d;
        node1->openResult = kIOReturnExclusiveAccess;
        assert(!d.Open(shortInColl) && !d.ok());
        assert(hid_test_hooks::LastCreatedDevice()->cfReleased);

        node1->openResult = kIOReturnNotPermitted;
        assert(!d.OpenFeatureOnly(shortInColl) && !d.ok());
        assert(hid_test_hooks::LastCreatedDevice()->cfReleased);
        node1->openResult = kIOReturnSuccess;
    }

    hid_test_hooks::ResetMockState(false);
}

void TestHelpersAndHostEnum() {
    assert(Clamp100(-5) == 0 && Clamp100(0) == 0 && Clamp100(42) == 42 && Clamp100(150) == 100);
    assert(MapTo100(50, 0, 100) == 50);
    assert(MapTo100(0x64, 0x64, 0x9A) == 0 && MapTo100(0x9A, 0x64, 0x9A) == 100);
    assert(MapTo100(50, 100, 100) == 50);

    const int mv[] = { 4200, 3800, 3400 };
    const int pct[] = { 100, 50, 0 };
    assert(Interpolate(4300, mv, pct, 3) == 100);
    assert(Interpolate(4000, mv, pct, 3) == 75);
    assert(Interpolate(3300, mv, pct, 3) == 0);

    assert(Hex4(0x046D) == L"046D" && Hex4(0x000A) == L"000A");

    assert(GuessKind(L"Logitech PRO X Superlight Mouse") == DeviceKind::Mouse);
    assert(GuessKind(L"Keychron Q1 Keyboard") == DeviceKind::Keyboard);
    assert(GuessKind(L"DualSense Wireless Controller") == DeviceKind::Gamepad);
    assert(GuessKind(L"SteelSeries Arctis Nova 7") == DeviceKind::Headset);
    assert(GuessKind(L"Unknown Widget") == DeviceKind::Other);

    HidColl kbd, pad, mouse, vendor;
    kbd.vid = pad.vid = mouse.vid = vendor.vid = 0x1234;
    kbd.pid = pad.pid = mouse.pid = vendor.pid = 0x5678;
    kbd.caps.UsagePage = 0x01; kbd.caps.Usage = 0x06;
    pad.caps.UsagePage = 0x01; pad.caps.Usage = 0x05;
    mouse.caps.UsagePage = 0x01; mouse.caps.Usage = 0x02;
    vendor.caps.UsagePage = 0xFF00; vendor.caps.Usage = 0x01;
    // Priority: Mouse > Gamepad > Keyboard; ignore non-0x01 usage pages.
    assert(KindFromCollections({ vendor }, 0x1234, 0x5678) == DeviceKind::Other);
    assert(KindFromCollections({ kbd, vendor }, 0x1234, 0x5678) == DeviceKind::Keyboard);
    assert(KindFromCollections({ kbd, pad }, 0x1234, 0x5678) == DeviceKind::Gamepad);
    assert(KindFromCollections({ kbd, pad, mouse }, 0x1234, 0x5678) == DeviceKind::Mouse);

    // Live non-crashing host Mac enumeration & diagnostic dump.
    hid_test_hooks::ResetMockState(false);
    auto live = EnumHid();
    for (const auto& c : live) {
        assert(!c.path.empty());
        assert(c.vid != 0 || c.pid != 0);
        (void)HidContainer(c.path);
        (void)HidProduct(c);
    }
    auto extras = DumpMacosExtras();
    assert(!extras.empty());
}

}  // namespace

int main() {
    TestReportDescriptorParser();
    TestPathAndContainerExtraction();
    TestHidDevContract();
    TestHelpersAndHostEnum();
    std::puts("macOS HID tests passed (descriptor parser, paths, HidContainer, HidDev contract, helpers, host EnumHid).");
    return 0;
}

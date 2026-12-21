#ifdef __APPLE__

#import "storage_macos.h"
#include "../devices.h"
#include "../drivers/battery_sanity.h"
#include "../drivers/drivers.h"
#include "../hid.h"
#include "../platform_compat.h"

#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <IOKit/hid/IOHIDDevice.h>
#import <IOKit/hid/IOHIDElement.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hid/IOHIDValue.h>

#include <algorithm>
#include <cctype>
#include <cstdio>
#include <cstring>
#include <cwchar>
#include <cwctype>
#include <set>
#include <string>
#include <utility>
#include <vector>

namespace {

std::vector<std::pair<USHORT, USHORT>> IgnoredDevices() {
    std::vector<std::pair<USHORT, USHORT>> out;
    std::wstring raw = macos_prefs::GetString("IgnoreDevices");
    if (raw.empty()) return out;
    for (const wchar_t* p = raw.c_str(); *p;) {
        unsigned vid = 0, pid = 0;
        int used = 0;
        if (std::swscanf(p, L" %x:%x%n", &vid, &pid, &used) == 2 && used > 0) {
            out.push_back({ (USHORT)vid, (USHORT)pid });
            p += used;
        } else {
            ++p;
        }
        while (*p == L',' || *p == L';' || *p == L' ' || *p == L'\t') ++p;
    }
    return out;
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

IOHIDDeviceRef OpenMatchingIoHidDevice(const HidColl& target) {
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
    if (dev && IOHIDDeviceOpen(dev, kIOHIDOptionsTypeNone) != kIOReturnSuccess) {
        CFRelease(dev);
        dev = nullptr;
    }
    return dev;
}

bool IsBatteryUsage(uint32_t page, uint32_t usage) {
    return (page == 0x06 && usage == 0x20) || (page == 0x85 && usage == 0x65);
}

}  // namespace

void PollGenericHid(PollContext& ctx) {
    // Never probe drawing tablets / pen displays (Digitizers page 0x0D).
    std::vector<std::pair<USHORT, USHORT>> digitizers;
    for (const auto& c : ctx.colls) {
        if (c.page() == 0x0D) digitizers.push_back({ c.vid, c.pid });
    }

    std::set<std::pair<USHORT, USHORT>> probed;
    for (const auto& c : ctx.colls) {
        if (ctx.IsClaimed(c.vid, c.pid)) continue;
        if (c.page() == 0x84 || c.page() == 0x85) continue;
        if (std::find(digitizers.begin(), digitizers.end(), std::make_pair(c.vid, c.pid)) != digitizers.end()) continue;
        if (!ctx.btContainers.empty() && ctx.btContainers.count(HidContainer(c.path))) continue;
        if (!probed.insert({ c.vid, c.pid }).second) continue;

        IOHIDDeviceRef dev = OpenMatchingIoHidDevice(c);
        if (!dev) continue;

        int pct = -1;
        bool charging = false, full = false, ac = false, discharging = false;

        CFArrayRef elems = IOHIDDeviceCopyMatchingElements(dev, nullptr, kIOHIDOptionsTypeNone);
        if (elems) {
            CFIndex count = CFArrayGetCount(elems);
            for (CFIndex i = 0; i < count; ++i) {
                IOHIDElementRef el = (IOHIDElementRef)CFArrayGetValueAtIndex(elems, i);
                if (!el) continue;
                IOHIDElementType et = IOHIDElementGetType(el);
                if (et != kIOHIDElementTypeFeature &&
                    et != kIOHIDElementTypeInput_Misc &&
                    et != kIOHIDElementTypeInput_Axis &&
                    et != kIOHIDElementTypeInput_Button)
                    continue;

                uint32_t page = IOHIDElementGetUsagePage(el);
                uint32_t usage = IOHIDElementGetUsage(el);

                if (pct < 0 && IsBatteryUsage(page, usage)) {
                    IOHIDValueRef valRef = nullptr;
                    if (IOHIDDeviceGetValue(dev, el, &valRef) == kIOReturnSuccess && valRef) {
                        CFIndex raw = IOHIDValueGetIntegerValue(valRef);
                        CFIndex lmin = IOHIDElementGetLogicalMin(el);
                        CFIndex lmax = IOHIDElementGetLogicalMax(el);
                        bool percentQuirk = (c.vid == 0x05AC && raw >= 0 && raw <= 100);
                        if (percentQuirk) {
                            pct = (int)raw;
                        } else if (lmax > lmin) {
                            pct = Clamp100((int)(((long long)raw - lmin) * 100 / (lmax - lmin)));
                        } else if (raw >= 0 && raw <= 100) {
                            pct = (int)raw;
                        }
                    }
                } else if (page == 0x85 && (usage == 0x44 || usage == 0x45 || usage == 0x46 || usage == 0xD0)) {
                    IOHIDValueRef valRef = nullptr;
                    if (IOHIDDeviceGetValue(dev, el, &valRef) == kIOReturnSuccess && valRef) {
                        CFIndex v = IOHIDValueGetIntegerValue(valRef);
                        if (v != 0) {
                            charging |= (usage == 0x44);
                            discharging |= (usage == 0x45);
                            full |= (usage == 0x46);
                            ac |= (usage == 0xD0);
                        }
                    }
                }
            }
            CFRelease(elems);
        }

        IOHIDDeviceClose(dev, kIOHIDOptionsTypeNone);
        CFRelease(dev);

        if (pct < 0) continue;

        DeviceStatus s;
        s.name = HidProduct(c);
        if (s.name.empty()) s.name = L"Wireless device";
        s.key = L"hid:" + Hex4(c.vid) + L":" + Hex4(c.pid);
        s.via = L"HID";
        s.kind = KindFromCollections(ctx.colls, c.vid, c.pid);
        if (s.kind == DeviceKind::Other) s.kind = GuessKind(s.name);
        s.full = full;
        s.charging = charging || full || (ac && !discharging);
        s.percent = battery_sanity::GenericLevel(pct, s.charging);
        if (s.percent < 0) continue;
        ctx.Add(s, c.vid, c.pid);
    }
}

void PollHeadsetControl(PollContext&) {}
void PollPhoneLink(PollContext&) {}
void PollXInput(PollContext&) {}
DWORD LastGamepadActivityTick() { return 0; }

std::vector<DeviceStatus> PollAllDevices() {
    PollContext ctx;
    ctx.seenBefore = &battery_history::KeysAtStartup();
    ctx.colls = EnumHid();
    auto ignored = IgnoredDevices();
    if (!ignored.empty()) {
        ctx.colls.erase(std::remove_if(ctx.colls.begin(), ctx.colls.end(), [&](const HidColl& c) {
                            return std::find(ignored.begin(), ignored.end(), std::make_pair(c.vid, c.pid)) != ignored.end();
                        }),
                        ctx.colls.end());
    }

    PollZebronics(ctx);
    PollSinowealthReceiver(ctx);
    PollGlorious(ctx);
    PollGloriousModelI2(ctx);
    PollAula(ctx);
    PollAulaMouse(ctx);
    PollAulaHeadset(ctx);
    PollEweadn(ctx);
    PollDareu(ctx);
    PollPiao(ctx);
    PollZenith(ctx);
    PollDarmoshark(ctx);
    PollDarmosharkNrf(ctx);
    PollWaizowlOgm(ctx);
    PollAtkSerial(ctx);
    PollAtkMercury(ctx);
    PollAtkKeyboard(ctx);
    PollRedragonEvision(ctx);
    PollPulsar(ctx);
    PollAtkBitmouse(ctx);
    PollChimera(ctx);
    PollHub5565Headsets(ctx);
    PollKysona(ctx);
    PollKeychron(ctx);
    PollIChipKeyboard(ctx);
    PollCherry(ctx);
    PollNuphy(ctx);
    PollWobkey(ctx);
    PollNuphyHalo96(ctx);
    PollCrociris(ctx);
    PollXiberia(ctx);
    PollArbiter(ctx);
    PollLamzu(ctx);
    PollEndgame(ctx);
    PollEndgameWe(ctx);
    PollVaxee(ctx);
    PollWlmouse(ctx);
    PollFinalmouse(ctx);
    PollScyrox(ctx);
    PollNinjutso(ctx);
    PollSprime(ctx);
    PollRawm(ctx);
    PollBloody(ctx);
    PollAkko(ctx);
    PollRongyuan(ctx);
    PollVgnTurbo(ctx);
    PollVgnClient(ctx);
    PollAulaF99Max(ctx);
    PollSonix(ctx);
    PollSonixFefc(ctx);
    PollAjazzAj200p(ctx);
    PollHecateG5(ctx);
    PollFnatic(ctx);
    PollEweadnX23(ctx);
    PollViaDongle(ctx);
    PollSemico(ctx);
    PollAjazzAk992(ctx);
    PollSonyInzone(ctx);
    PollPlayStationLink(ctx);
    PollFractal(ctx);
    PollJabra(ctx);
    PollJbl(ctx);
    PollRog(ctx);
    PollZowie(ctx);
    PollRoyalKludge(ctx);
    PollMchose(ctx);
    PollMchoseA5(ctx);
    PollRapoo(ctx);
    PollAreson(ctx);
    PollMchoseG3(ctx);
    PollMsi(ctx);
    PollMachenike(ctx);
    PollNiceboy(ctx);
    PollMchoseModern(ctx);
    PollMchoseHeadset(ctx);
    PollMchoseV9Pro(ctx);
    PollMchoseV9Turbo(ctx);
    PollVgn(ctx);
    PollMchoseKeyboard(ctx);
    PollMiscMice(ctx);
    PollFantech(ctx);
    PollRaigor(ctx);
    PollDexp(ctx);
    PollSolakaka(ctx);
    PollRazerHeadsets(ctx);
    PollRazerKrakenV3Pro(ctx);
    PollBarracudaPro(ctx);
    PollHyperX(ctx);
    PollLogitechG435(ctx);
    PollLogitechG435Acb(ctx);
    PollLogitechG435Jieli(ctx);
    PollLogitechG735(ctx);
    PollLogitechCenturion(ctx);
    PollLogitechG321(ctx);
    PollAstro(ctx);
    PollLogitech(ctx);
    PollRazer(ctx);
    PollSteelSeriesElite(ctx);
    PollSteelSeriesOmni(ctx);
    PollSteelSeries(ctx);
    PollAudeze(ctx);
    PollEndorfy(ctx);
    PollTurtleBeach(ctx);
    PollRoccat(ctx);
    PollAkg(ctx);
    PollNzxt(ctx);
    PollPlantronics(ctx);
    PollCorsair(ctx);
    PollCoolerMaster(ctx);
    PollPlayStation(ctx);
    PollSwitchPro(ctx);
    PollSteamController(ctx);
    PollGameSir(ctx);
    PollFlydigi(ctx);
    PollGameSirCyclone(ctx);
    PollGameSirSapjoy(ctx);
    PollGameSirBle(ctx);
    Poll8BitDo(ctx);
    PollBeitong(ctx);
    PollMojhon(ctx);
    PollSonyPulse3d(ctx);
    PollAirPods(ctx);
    PollPhoneLink(ctx);
    PollGalaxyBuds(ctx);
    PollNothingEar(ctx);
    PollSonyHeadphones(ctx);
    PollMotoBuds(ctx);
    PollMarshall(ctx);
    PollSoundcore(ctx);
    PollMoondrop(ctx);
    PollDarkrim(ctx);
    PollAlienware(ctx);
    PollMaono(ctx);
    PollPressPlayIcarus(ctx);
    PollMl903Nearlink(ctx);
    PollHidBatteryClass(ctx);
    PollHeadsetControl(ctx);
    PollJblSpeaker(ctx);
    PollBluetooth(ctx);
    PollGenericHid(ctx);
    PollAutoDetect(ctx);
    PollArmorX(ctx);
    PollXInput(ctx);
    PollUnsupported(ctx);
    TagBluetoothControllers(ctx);
    return DedupeByKey(std::move(ctx.out));
}

std::wstring DumpHidCollections() {
    std::wstring out = L"VID:PID    IF  UsagePg:Usage  In  Out Feat  Product\n";
    for (const auto& c : EnumHid()) {
        wchar_t line[160];
        std::swprintf(line, 160, L"%04X:%04X  %2d  %04X:%04X    %3u %3u %3u   ",
                      c.vid, c.pid, c.iface, c.page(), c.usage(), c.inLen(), c.outLen(), c.featLen());
        out += line + HidProduct(c) + L"\n";
    }
    out += DumpMacosExtras();
    out += DumpXentaFrames();
    out += DumpAstroFrames();
    out += DumpAirPodsStatus();
    return out;
}

void ShutdownDevices() {
    ShutdownAirPods();
}

#endif  // __APPLE__

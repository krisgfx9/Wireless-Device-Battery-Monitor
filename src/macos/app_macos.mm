#ifdef __APPLE__

#import "audio_macos.h"
#import "hotkeys_macos.h"
#import "storage_macos.h"
#import "ui_macos.h"

#include "../alert_rules.h"
#include "../app_version.h"
#include "../app_volume_model.h"
#include "../battery_intelligence.h"
#include "../brands.h"
#include "../charge_estimate.h"
#include "../coarse_level.h"
#include "../controller_idle_model.h"
#include "../device_aliases.h"
#include "../device_prefs.h"
#include "../devices.h"
#include "../drivers/drivers.h"
#include "../drivers/event_decoders.h"
#include "../drivers/hidpp_events.h"
#include "../hid.h"
#include "../hid_listener.h"
#include "../history_model.h"
#include "../hotkey_model.h"
#include "../i18n.h"
#include "../json_output.h"
#include "../labels.h"
#include "../platform_compat.h"
#include "../reading_freshness.h"
#include "../refresh_policy.h"
#include "../runtime_estimate.h"
#include "../status_json.h"
#include "../update_core.h"
#include "../voltage_charge.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOBluetooth/IOBluetooth.h>
#import <IOKit/hid/IOHIDManager.h>
#import <ServiceManagement/ServiceManagement.h>
#import <UserNotifications/UserNotifications.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <climits>
#include <cmath>
#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <cwchar>
#include <cwctype>
#include <fcntl.h>
#include <functional>
#include <mach-o/dyld.h>
#include <map>
#include <memory>
#include <mutex>
#include <poll.h>
#include <set>
#include <signal.h>
#include <string>
#include <sys/file.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>
#include <utility>
#include <vector>

void SetAutoDetectEnabled(bool on);  // src/drivers/autodetect.cpp

namespace {

constexpr int kLowBattery = 20;
constexpr uint32_t kPollSecondsChoices[] = { 30, 60, 120, 300, 600, 900, 1800, 3600 };
constexpr int kIconColors[] = { 0xE81123, 0xF7630C, 0xFFB900, 0x16C60C, 0x0078D4, 0x00B7C3, 0x8E44AD, 0xE3008C };
const wchar_t* const kIconColorNames[] = { L"Red", L"Orange", L"Yellow", L"Green", L"Blue", L"Teal", L"Purple", L"Pink" };
constexpr int kWarnLevels[] = { 50, 40, 30, 20, 15, 10, 5 };

const char* kBundleId = "com.github.krisgfx9.WirelessBattery";
const char* kReleasesUrl = "https://github.com/krisgfx9/Wireless-Device-Battery-Monitor/releases";
const char* kSponsorsUrl = "https://github.com/sponsors/krisgfx9";
const char* kDeviceRequestUrl = "https://github.com/krisgfx9/Wireless-Device-Battery-Monitor/issues/new?template=device-request.yml";

// ---- Helpers & Path Scoping ---------------------------------------------------------------------

NSString* ToNS(const std::wstring& w) {
    if (w.empty()) return @"";
    std::string u = WideToUtf8(w);
    NSString* s = [NSString stringWithUTF8String:u.c_str()];
    return s ? s : @"";
}

std::wstring FromNS(NSString* s) {
    if (!s || s.length == 0) return {};
    const char* u = [s UTF8String];
    return u ? Utf8ToWide(u) : std::wstring{};
}

std::string HomeDirUtf8() {
    const char* h = std::getenv("HOME");
    if (h && *h) return h;
    NSString* nsHome = NSHomeDirectory();
    return nsHome ? [nsHome UTF8String] : "/tmp";
}

void EnsureDirRecursive(const std::string& dir) {
    if (dir.empty()) return;
    std::string cur;
    size_t pos = 0;
    if (dir[0] == '/') {
        cur = "/";
        pos = 1;
    }
    while (pos < dir.size()) {
        size_t slash = dir.find('/', pos);
        std::string part = (slash == std::string::npos) ? dir.substr(pos) : dir.substr(pos, slash - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur += '/';
            cur += part;
            ::mkdir(cur.c_str(), 0755);
        }
        if (slash == std::string::npos) break;
        pos = slash + 1;
    }
}

std::string AppSupportPathUtf8() {
    std::string p = WideToUtf8(macos_prefs::AppSupportDir());
    EnsureDirRecursive(p);
    return p;
}

std::string LockFilePath() {
    return AppSupportPathUtf8() + "/app.lock";
}

std::string SocketPath() {
    std::string candidate = AppSupportPathUtf8() + "/app.sock";
    struct sockaddr_un addr{};
    if (candidate.size() < sizeof(addr.sun_path)) return candidate;
    // Fallback for unusually long $HOME paths: deterministic FNV-1a hash of $HOME in /tmp
    uint64_t h = 14695981039346656037ULL;
    for (unsigned char c : HomeDirUtf8()) {
        h ^= c;
        h *= 1099511628211ULL;
    }
    char buf[64];
    std::snprintf(buf, sizeof(buf), "/tmp/wb-ipc-%016llx.sock", (unsigned long long)h);
    return buf;
}

std::string ExecutablePathUtf8() {
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    if (size == 0) return {};
    std::string raw(size, '\0');
    if (_NSGetExecutablePath(raw.data(), &size) != 0) return {};
    char resolved[PATH_MAX] = {};
    if (::realpath(raw.c_str(), resolved)) return resolved;
    return std::string(raw.c_str());
}

bool IsRunningInAppBundle() {
    NSBundle* b = [NSBundle mainBundle];
    return b && b.bundleIdentifier != nil && [b.bundlePath hasSuffix:@".app"];
}

bool CanUseNotifications() {
    return IsRunningInAppBundle();
}

void OpenUrlUtf8(const char* url) {
    if (!url || !*url) return;
    @autoreleasepool {
        NSString* s = [NSString stringWithUTF8String:url];
        if (!s) return;
        NSURL* u = [NSURL URLWithString:s];
        if (u) [[NSWorkspace sharedWorkspace] openURL:u];
    }
}

void CopyToClipboard(const std::wstring& text) {
    @autoreleasepool {
        NSPasteboard* pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setString:ToNS(text) forType:NSPasteboardTypeString];
    }
}

// ---- Trace Logging ------------------------------------------------------------------------------

bool g_trace = false;
std::mutex g_traceMu;

void TraceLine(const std::wstring& text) {
    if (!g_trace) return;
    std::lock_guard<std::mutex> lock(g_traceMu);
    std::string logDir = HomeDirUtf8() + "/Library/Logs";
    EnsureDirRecursive(logDir);
    std::string path = logDir + "/BatteryHub-trace.log";
    FILE* f = std::fopen(path.c_str(), "a");
    if (!f) return;
    struct timespec ts{};
    ::clock_gettime(CLOCK_REALTIME, &ts);
    struct tm tmv{};
    ::localtime_r(&ts.tv_sec, &tmv);
    std::string utf8 = WideToUtf8(text);
    std::fprintf(f, "%02d:%02d:%02d.%03d  %s\n",
                 tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(ts.tv_nsec / 1000000), utf8.c_str());
    std::fclose(f);
}

// ---- Demo Devices (1:1 parity with src/main.cpp) ------------------------------------------------

std::vector<DeviceStatus> DemoDevices() {
    auto make = [](const wchar_t* key, const wchar_t* name, DeviceKind kind, int pct, unsigned short vid, bool charging) {
        DeviceStatus s;
        s.key = key;
        s.name = name;
        s.kind = kind;
        s.percent = pct;
        s.vid = vid;
        s.charging = charging;
        s.via = L"demo";
        return s;
    };
    std::vector<DeviceStatus> devices = {
        make(L"razer:demo", L"Razer DeathAdder V3 Pro", DeviceKind::Mouse, 78, 0x1532, false),
        make(L"demo:logi", L"Logitech G PRO X 2 LIGHTSPEED", DeviceKind::Headset, 64, 0x046D, false),
        make(L"steelseries:demo", L"SteelSeries Arctis Nova 7", DeviceKind::Headset, 55, 0, false),
        make(L"hsc:1b1c:0a6b", L"Corsair HS80 RGB Wireless", DeviceKind::Headset, 81, 0x1B1C, false),
        make(L"hyperx:demo", L"HyperX Cloud III Wireless", DeviceKind::Headset, 47, 0, false),
        make(L"rog:demo", L"ROG Harpe Ace", DeviceKind::Mouse, 90, 0, false),
        make(L"zowie:demo", L"ZOWIE EC2-CW", DeviceKind::Mouse, 66, 0x04A5, false),
        make(L"bt:demo-ps", L"Wireless Controller", DeviceKind::Gamepad, 38, 0x054C, false),
        make(L"xbox:demo", L"Xbox Wireless Controller", DeviceKind::Gamepad, 72, 0x045E, false),
        make(L"bt:demo-buds", L"Galaxy Buds3 Pro", DeviceKind::Headset, 59, 0, false),
        make(L"airpods:demo", L"AirPods Pro", DeviceKind::Headset, 85, 0, false),
        make(L"jabra:demo", L"Jabra Evolve2 65", DeviceKind::Headset, 23, 0x0B0E, false),
        make(L"jbl:demo", L"JBL Quantum 910", DeviceKind::Headset, 70, 0x0ECB, false),
        make(L"coolermaster:demo", L"Cooler Master MM712", DeviceKind::Mouse, 12, 0x2516, false),
        make(L"steam:demo", L"Steam Controller", DeviceKind::Gamepad, 50, 0x28DE, true),
        make(L"bt:demo-plain", L"Bluetooth Headphones", DeviceKind::Headset, 100, 0, true),
    };
    DeviceStatus offline = make(L"demo:offline-receiver", L"Offline wireless headset", DeviceKind::Headset, -1, 0, false);
    offline.via = L"2.4 GHz receiver";
    offline.connected = false;
    devices.push_back(offline);
    return devices;
}

// ---- Autostart (SMAppService + LaunchAgent plist fallback, zero launchctl/osascript) ------------

NSURL* LaunchAgentPlistURL() {
    std::string dir = HomeDirUtf8() + "/Library/LaunchAgents";
    EnsureDirRecursive(dir);
    std::string file = dir + "/" + kBundleId + ".plist";
    return [NSURL fileURLWithPath:[NSString stringWithUTF8String:file.c_str()]];
}

bool AutostartEnabled() {
    @autoreleasepool {
        if (@available(macOS 13.0, *)) {
            if (IsRunningInAppBundle()) {
                if (SMAppService.mainAppService.status == SMAppServiceStatusEnabled) return true;
            }
        }
        NSURL* plistUrl = LaunchAgentPlistURL();
        return [[NSFileManager defaultManager] fileExistsAtPath:plistUrl.path];
    }
}

void SetAutostart(bool on) {
    @autoreleasepool {
        NSURL* plistUrl = LaunchAgentPlistURL();
        if (!on) {
            if (@available(macOS 13.0, *)) {
                if (IsRunningInAppBundle()) {
                    NSError* err = nil;
                    [SMAppService.mainAppService unregisterAndReturnError:&err];
                }
            }
            [[NSFileManager defaultManager] removeItemAtURL:plistUrl error:nil];
            return;
        }

        if (@available(macOS 13.0, *)) {
            if (IsRunningInAppBundle()) {
                NSError* err = nil;
                if ([SMAppService.mainAppService registerAndReturnError:&err]) {
                    [[NSFileManager defaultManager] removeItemAtURL:plistUrl error:nil];
                    return;
                }
            }
        }

        std::string exe = ExecutablePathUtf8();
        if (exe.empty()) return;
        NSDictionary* plist = @{
            @"Label": [NSString stringWithUTF8String:kBundleId],
            @"ProgramArguments": @[ [NSString stringWithUTF8String:exe.c_str()] ],
            @"RunAtLoad": @YES,
            @"LimitLoadToSessionType": @"Aqua",
        };
        [plist writeToURL:plistUrl error:nil];
    }
}

// ---- App State ----------------------------------------------------------------------------------

struct TrayEntry {
    DeviceStatus st;
    int lastPct = -1;
    uint64_t lastSeen = 0;
    uint64_t lastReadingTick = 0;
    bool lowWarned = false;
    bool chargedWarned = false;
    int missStreak = 0;
    bool limitWarned = false;
    bool shortWarned = false;
    charge::Tracker charge;
    macos_prefs::ChargeRecord chargeRecord;
    bool chargeLoaded = false;
};

bool g_demo = false;
bool g_openHistoryOnStart = false;
bool g_openSupportOnStart = false;
bool g_openBugOnStart = false;

bool g_wantWidget = true;      // Menu Bar Strip mode (true) vs Individual Menu Bar Icons mode (false)
ui_macos::StripStyle g_stripStyle = ui_macos::StripStyle::Icon;
bool g_floatingWidget = false; // Optional Floating Desktop Widget (NSPanel)
bool g_trayDeviceIcons = false;
bool g_hideLastKnown = false;
bool g_keepMouseLastKnown = false;
bool g_showDisconnectedDevices = false;
bool g_dimSleeping = true;
bool g_recordHistory = true;
bool g_brandColors = false;
bool g_showPercentSign = true;
bool g_connectionIcons = false;
bool g_animateCharging = false;
bool g_hoverChart = true;
bool g_runtimeWidget = false;
bool g_trackSince = false;
bool g_trackAwake = false;
bool g_trackEmpty = false;
bool g_chargedAlert = true;
bool g_tieredAlerts = true;
bool g_shortRuntimeAlert = true;
bool g_autoDetect = false;
int g_chargeLimit = 0;
int g_defaultThreshold = alerts::kDefaultThreshold;
int g_idleMinutes = 0;
std::atomic<bool> g_idleAwarePolling{ false };
std::atomic<uint32_t> g_pollIntervalMs{ 60 * 1000 };
std::atomic<long> g_lastCount{ 0 };

bool g_micIcon = false;
bool g_micInStrip = false;
int g_micState = -1;
bool g_mixerIcon = false;
bool g_nowPlayingEnabled = false;

std::map<std::wstring, TrayEntry> g_entries;
std::vector<DeviceStatus> g_unsupported;
std::map<std::wstring, alerts::LowLatch> g_alertLatches;
std::set<std::wstring> g_hidden;
std::vector<std::wstring> g_order;
aliases::AliasMap g_aliases;
std::map<std::wstring, int> g_alertOverrides;
std::vector<hotkeys::Binding> g_bindings;
bool g_prefsDirty = false;
uint64_t g_lastPollTick = 0;
uint64_t g_lastForgetCheck = 0;
constexpr long long kForgetAfterSec = 7LL * 24 * 3600;

struct IdleReading { int pct; uint64_t at; };
std::map<std::wstring, IdleReading> g_idlePct;
constexpr uint64_t kIdlePctMaxAgeMs = 12ULL * 60 * 60 * 1000;
std::map<std::wstring, voltage_charge::State> g_voltageCharge;

// Polling & monitor state
std::mutex g_workerMu;
std::condition_variable g_workerCv;
bool g_workerStop = false;
bool g_workerRefresh = false;
refresh_policy::Mode g_monitorRequest = refresh_policy::Mode::Idle;
std::set<std::wstring> g_monitorKeys;
std::set<std::wstring> g_awakeBeforeSleep;
std::thread g_workerThread;

// Event sources
std::vector<std::unique_ptr<IEventSource>> g_sources;
controller_idle::Disconnector* g_idleDisconnector = nullptr;
IEventSource* g_hidListener = nullptr;

// Updates state
bool g_autoUpdate = true;
bool g_updateChecking = false;
updates::CheckSchedule g_updateSchedule;
updates::ReleaseInfo g_knownUpdate;
std::string g_updateError;

// Lock & IPC
int g_lockFd = -1;
int g_ipcListenFd = -1;
std::thread g_ipcThread;
std::atomic<bool> g_ipcStop{ false };

// ---- Utility & Persistence ----------------------------------------------------------------------

uint64_t NowFiletimeSec() {
    return static_cast<uint64_t>(std::time(nullptr)) + 11644473600ULL;
}

std::wstring DurationText(uint64_t sec) {
    std::wstring d = std::to_wstring(sec / 86400);
    std::wstring h = std::to_wstring(sec / 3600 % 24);
    std::wstring m = std::to_wstring(sec / 60 % 60);
    if (sec >= 86400) return TF(L"{days} d {hours} h", { { L"days", d }, { L"hours", h } });
    if (sec >= 3600) return TF(L"{hours} h {minutes} min", { { L"hours", h }, { L"minutes", m } });
    return TF(L"{minutes} min", { { L"minutes", m } });
}

std::wstring ApproxMinutes(int mins) {
    if (mins < 60) return TF(L"~{minutes} min", { { L"minutes", std::to_wstring(std::max(5, (mins + 2) / 5 * 5)) } });
    int h = mins / 60, m = (mins % 60 + 5) / 10 * 10;
    if (m == 60) { h++; m = 0; }
    return m ? TF(L"~{hours} h {minutes} min", { { L"hours", std::to_wstring(h) }, { L"minutes", std::to_wstring(m) } })
             : TF(L"~{hours} h", { { L"hours", std::to_wstring(h) } });
}

std::wstring DisplayName(const TrayEntry& e) {
    return aliases::DisplayName(g_aliases, e.st.key, e.st.name);
}

std::wstring EntryName(const std::wstring& key);

void LoadHidden() {
    g_hidden.clear();
    for (const auto& k : macos_prefs::GetStringList("HiddenDevices")) {
        if (!k.empty()) g_hidden.insert(k);
    }
}

void SaveHidden() {
    std::vector<std::wstring> list(g_hidden.begin(), g_hidden.end());
    macos_prefs::SetStringList("HiddenDevices", list);
}

bool IsHidden(const std::wstring& key) { return g_hidden.count(key) != 0; }

void LoadOrder() {
    g_order = macos_prefs::GetStringList("DeviceOrder");
}

void SaveOrder() {
    if (g_order.size() > 64) g_order.resize(64);
    macos_prefs::SetStringList("DeviceOrder", g_order);
}

void LoadAliases() {
    g_aliases.clear();
    for (const auto& line : macos_prefs::GetStringList("DeviceAliases")) {
        size_t tab = line.find(L'\t');
        if (tab == std::wstring::npos || tab == 0) continue;
        std::wstring k = line.substr(0, tab);
        std::wstring v = aliases::Trim(line.substr(tab + 1));
        if (k.size() <= aliases::kMaxDeviceKeyLength && aliases::ValidName(v) && g_aliases.size() < aliases::kMaxAliases) {
            g_aliases[k] = v;
        }
    }
}

void SaveAliases() {
    std::vector<std::wstring> lines;
    for (const auto& [k, v] : g_aliases) {
        if (!k.empty() && aliases::ValidName(v)) lines.push_back(k + L"\t" + v);
    }
    macos_prefs::SetStringList("DeviceAliases", lines);
}

void LoadAlertThresholds() {
    g_alertOverrides.clear();
    for (const auto& item : macos_prefs::GetStringList("AlertThresholds")) {
        size_t sep = item.rfind(L'\t');
        if (sep == std::wstring::npos || sep == 0) continue;
        std::wstring value = item.substr(sep + 1);
        wchar_t* tail = nullptr;
        long n = std::wcstol(value.c_str(), &tail, 10);
        if (tail != value.c_str() && *tail == 0 && n >= -1 && n <= 40 && alerts::ValidOverride((int)n)) {
            g_alertOverrides[item.substr(0, sep)] = (int)n;
        }
    }
}

void SaveAlertThresholds() {
    std::vector<std::wstring> lines;
    for (const auto& [k, thr] : g_alertOverrides) {
        lines.push_back(k + L"\t" + std::to_wstring(thr));
    }
    macos_prefs::SetStringList("AlertThresholds", lines);
}

void LoadBindings() {
    g_bindings.clear();
    if (!macos_prefs::HasKey("Hotkeys")) {
        g_bindings = hotkeys::DefaultBindings(macos_prefs::GetBool("MicMuteHotkey", false),
                                              macos_prefs::GetBool("DeafenHotkey", false));
        return;
    }
    for (const auto& line : macos_prefs::GetStringList("Hotkeys")) {
        hotkeys::Binding b;
        if (hotkeys::FromLine(line, b) && g_bindings.size() < 64) {
            g_bindings.push_back(b);
        }
    }
}

void SaveBindings() {
    std::vector<std::wstring> lines;
    for (const auto& b : g_bindings) lines.push_back(hotkeys::ToLine(b));
    macos_prefs::SetStringList("Hotkeys", lines);
}

bool IsEntryHidden(const TrayEntry& e) {
    if (IsHidden(e.st.key)) return true;
    if (g_showDisconnectedDevices && !e.st.connected) return false;
    if (g_hideLastKnown && g_keepMouseLastKnown && e.st.kind == DeviceKind::Mouse && e.lastPct >= 0) return false;
    return g_hideLastKnown && (e.st.asleep || (e.st.percent < 0 && e.lastPct >= 0));
}

bool ShouldDim(const DeviceStatus& s) {
    if (!s.connected) return true;
    if (s.asleep && !g_dimSleeping) return false;
    return s.percent < 0;
}

bool IsShown(const TrayEntry& e) {
    return (e.st.connected || g_showDisconnectedDevices) && !IsEntryHidden(e);
}

int KindOrder(DeviceKind k) {
    switch (k) {
        case DeviceKind::Headset:  return 0;
        case DeviceKind::Mouse:    return 1;
        case DeviceKind::Keyboard: return 2;
        case DeviceKind::Gamepad:  return 3;
        case DeviceKind::Phone:    return 4;
        default:                   return 5;
    }
}

std::vector<TrayEntry*> OrderedEntries(bool shownOnly) {
    std::vector<TrayEntry*> list;
    for (auto& [k, e] : g_entries) {
        if (!shownOnly || IsShown(e)) list.push_back(&e);
    }
    auto rank = [](const TrayEntry* e) {
        auto it = std::find(g_order.begin(), g_order.end(), e->st.key);
        return it == g_order.end() ? INT_MAX : (int)(it - g_order.begin());
    };
    std::stable_sort(list.begin(), list.end(), [&](const TrayEntry* a, const TrayEntry* b) {
        int ra = rank(a), rb = rank(b);
        if (ra != rb) return ra < rb;
        int ka = KindOrder(a->st.kind), kb = KindOrder(b->st.kind);
        if (ka != kb) return ka < kb;
        return DisplayName(*a) != DisplayName(*b) ? DisplayName(*a) < DisplayName(*b) : a->st.key < b->st.key;
    });
    return list;
}

int DisplayBatteryPercent(const TrayEntry& e) {
    if (!e.st.connected) return e.st.showLastBatteryOffline ? e.lastPct : -1;
    return e.st.percent >= 0 ? e.st.percent : e.lastPct;
}

std::wstring FreshnessText(const TrayEntry& e) {
    if (!e.lastReadingTick) return L"";
    uint64_t now = GetTickCount64(), age = reading_freshness::AgeMinutes(e.lastReadingTick, now);
    std::wstring ago = age == 0 ? std::wstring(T(L"just now"))
                     : age < 60 ? TF(L"{count} min ago", { { L"count", std::to_wstring(age) } })
                     : age < 1440 ? TF(L"{count} h ago", { { L"count", std::to_wstring(age / 60) } })
                                  : TF(L"{count} d ago", { { L"count", std::to_wstring(age / 1440) } });
    switch (reading_freshness::Classify(e.lastReadingTick, now, g_pollIntervalMs.load())) {
        case reading_freshness::State::Fresh: return TF(L"Last reading: {age}", { { L"age", ago } });
        case reading_freshness::State::Delayed: return TF(L"Delayed reading: {age}", { { L"age", ago } });
        case reading_freshness::State::Stale: return TF(L"Stale reading: {age}", { { L"age", ago } });
        default: return L"";
    }
}

bool IsStale(const TrayEntry& e) {
    return reading_freshness::Classify(e.lastReadingTick, GetTickCount64(), g_pollIntervalMs.load()) ==
           reading_freshness::State::Stale;
}

std::wstring StatusText(const TrayEntry& e) {
    const auto& s = e.st;
    if (!s.connected) {
        std::wstring off = T(L"off / not connected");
        if (int last = DisplayBatteryPercent(e); last >= 0)
            off += L", " + TF(L"{percent}% (last known)", { { L"percent", std::to_wstring(last) } });
        if (e.lastReadingTick) off += L", " + FreshnessText(e);
        return off;
    }
    std::wstring t;
    if (!s.levelText.empty() && s.percent >= 0) t = T(s.levelText);
    else if (s.percent >= 0) t = std::to_wstring(s.percent) + L"%";
    else if (e.lastPct >= 0) t = TF(L"{percent}% (last known)", { { L"percent", std::to_wstring(e.lastPct) } });
    else t = T(L"unknown");
    if (!s.detail.empty() && s.percent >= 0) t += L" (" + s.detail + L")";
    if (s.full || (s.charging && s.percent >= 100)) t += std::wstring(L", ") + T(L"fully charged");
    else if (int mins = s.charging ? charge::MinutesToFull(e.charge, (int64_t)std::time(nullptr)) : -1; mins > 0)
        t += std::wstring(L", ") + T(L"charging") + L", " + TF(L"full in {time}", { { L"time", ApproxMinutes(mins) } });
    else if (s.charging) t += std::wstring(L", ") + T(L"charging");
    if (s.asleep) t += std::wstring(L", ") + T(L"asleep");
    if (!s.note.empty() && s.percent < 0) t += std::wstring(L", ") + T(s.note);
    const auto& c = e.chargeRecord;
    if (c.since && !s.charging && !s.full) {
        uint64_t now = NowFiletimeSec(), age = now > c.since ? now - c.since : 0;
        if (g_trackSince) t += L", " + TF(L"{time} since charge", { { L"time", DurationText(age) } });
        if (g_trackAwake) t += L", " + TF(L"~{time} awake", { { L"time", DurationText(c.awakeSec) } });
    }
    if (g_trackEmpty && g_recordHistory && !device_prefs::BatteryOnly(s.key) && !s.charging && !s.full) {
        std::wstring left = battery_history::TimeToEmpty(s.key);
        if (!left.empty()) t += L", " + TF(L"{time} to empty", { { L"time", left } });
    }
    if (e.lastReadingTick) t += L", " + FreshnessText(e);
    return t;
}

int ConnectionKind(const std::wstring& via) {
    if (via == L"Bluetooth") return 2;
    if (via == L"USB cable" || via == L"USB base station") return 3;
    if (via.find(L"receiver") != std::wstring::npos || via.find(L"dongle") != std::wstring::npos ||
        via.rfind(L"2.4 GHz", 0) == 0 || via == L"Wireless adapter" || via == L"Base station")
        return 1;
    return 0;
}

std::wstring UnsupportedReport(const DeviceStatus& status) {
    std::wstring vid, pid;
    if (status.key.compare(0, 12, L"unsupported:") == 0) {
        std::wstring ids = status.key.substr(12);
        size_t colon = ids.find(L':');
        if (colon != std::wstring::npos) {
            vid = ids.substr(0, colon);
            pid = ids.substr(colon + 1);
        }
    }
    std::wstring name = status.name;
    size_t suffix = name.rfind(L" (");
    if (suffix != std::wstring::npos && !name.empty() && name.back() == L')') name = name.substr(0, suffix);
    const wchar_t* kind = L"other";
    switch (status.kind) {
        case DeviceKind::Mouse: kind = L"mouse"; break;
        case DeviceKind::Keyboard: kind = L"keyboard"; break;
        case DeviceKind::Headset: kind = L"headset"; break;
        case DeviceKind::Gamepad: kind = L"controller"; break;
        default: break;
    }
    std::wstring text = L"Device: " + name + L"\nType: " + kind + L"\nIDs " + vid + L":" + pid + L"\nHID: ";
    bool first = true;
    for (const auto& collection : EnumHid()) {
        if (Hex4(collection.vid) != vid || Hex4(collection.pid) != pid) continue;
        wchar_t line[96];
        std::swprintf(line, 96, L"%sif%d %04X:%04X %u/%u/%u", first ? L"" : L", ", collection.iface,
                      collection.page(), collection.usage(), collection.inLen(), collection.outLen(), collection.featLen());
        text += line;
        first = false;
    }
    if (first) text += L"(no HID collections found)";
    return text;
}

// ---- Notifications (Guarded UNUserNotificationCenter) ------------------------------------------

void SetupNotifications() {
    if (!CanUseNotifications()) return;
    @autoreleasepool {
        @try {
            UNUserNotificationCenter* center = [UNUserNotificationCenter currentNotificationCenter];
            [center requestAuthorizationWithOptions:(UNAuthorizationOptionAlert | UNAuthorizationOptionSound)
                                  completionHandler:^(BOOL granted, NSError* error) {
                (void)granted;
                (void)error;
            }];
        } @catch (NSException*) {
        }
    }
}

void PostNotification(const std::wstring& title, const std::wstring& body, bool sound) {
    if (!CanUseNotifications()) return;
    @autoreleasepool {
        @try {
            UNMutableNotificationContent* content = [[UNMutableNotificationContent alloc] init];
            content.title = ToNS(title);
            content.body = ToNS(body);
            if (sound) content.sound = [UNNotificationSound defaultSound];
            NSString* ident = [[NSUUID UUID] UUIDString];
            UNNotificationRequest* req = [UNNotificationRequest requestWithIdentifier:ident content:content trigger:nil];
            [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req withCompletionHandler:nil];
        } @catch (NSException*) {
        }
    }
}

void ShowBatteryAlert(TrayEntry& e, alerts::LowAlert level) {
    const wchar_t* title = level == alerts::LowAlert::Emergency ? L"Battery almost empty"
                         : level == alerts::LowAlert::Critical  ? L"Battery critically low"
                                                                : L"Low battery";
    const wchar_t* text = level == alerts::LowAlert::Emergency ? L"{name} is at {percent}%. Charge it now."
                                                               : L"{name} is at {percent}%";
    PostNotification(T(title), TF(text, { { L"name", DisplayName(e) }, { L"percent", std::to_wstring(e.st.percent) } }), true);
}

void ShowChargedAlert(TrayEntry& e) {
    PostNotification(T(L"Fully charged"), TF(L"{name} is fully charged.", { { L"name", DisplayName(e) } }), true);
}

void ShowChargeLimitAlert(TrayEntry& e) {
    PostNotification(T(L"You can unplug it"),
                     TF(L"{name} is charged to {percent}%. Stopping around here helps the battery last longer.",
                        { { L"name", DisplayName(e) }, { L"percent", std::to_wstring(e.st.percent) } }),
                     true);
}

void ShowShortRuntimeAlert(TrayEntry& e, const std::wstring& left) {
    PostNotification(T(L"Charge today"), TF(L"{name} may run out in {time}", { { L"name", DisplayName(e) }, { L"time", left } }), true);
}

void ShowAppNotice(const std::wstring& title, const std::wstring& message) {
    PostNotification(title, message, false);
}

// ---- Smooth Charging, Charge Tracking, Join/Forget ----------------------------------------------

void TrackCharge(TrayEntry& e, const DeviceStatus& s, uint64_t sampleMs) {
    auto& r = e.chargeRecord;
    if (!e.chargeLoaded) {
        r = macos_prefs::GetChargeRecord(s.key);
        e.chargeLoaded = true;
    }
    auto before = r;
    bool awake = s.connected && !s.asleep && s.percent >= 0;
    if (s.charging || s.full || !r.since || (awake && r.lastPct >= 0 && s.percent >= r.lastPct + 10)) {
        r.since = NowFiletimeSec();
        r.awakeSec = 0;
    } else if (awake) {
        r.awakeSec += sampleMs / 1000;
    }
    if (awake) r.lastPct = s.percent;
    if (before.since != r.since || before.awakeSec != r.awakeSec || before.lastPct != r.lastPct) {
        macos_prefs::SetChargeRecord(s.key, r);
    }
}

void SmoothCharging(DeviceStatus& s) {
    if (s.percent < 0 || s.name.empty() || s.name.find(L"wireless device") != std::wstring::npos) return;
    uint64_t now = GetTickCount64();
    if (s.percentFromVoltage) {
        int shown = voltage_charge::Adjust(g_voltageCharge[s.name], s.charging, s.full, s.percent, s.millivolts,
                                           (voltage_charge::Curve)s.chargeCurve, now);
        if (shown != s.percent) {
            s.percent = shown;
            s.levelText.clear();
        }
        return;
    }
    if (!s.charging) {
        g_idlePct[s.name] = { s.percent, now };
        return;
    }
    auto it = g_idlePct.find(s.name);
    if (it == g_idlePct.end() || now - it->second.at > kIdlePctMaxAgeMs) return;
    if (s.percent < it->second.pct) {
        s.percent = it->second.pct;
        s.levelText.clear();
    } else {
        g_idlePct.erase(it);
    }
}

std::wstring JoinTarget(const std::wstring& key) {
    const device_prefs::Prefs* p = device_prefs::Find(key);
    return p && !p->joinTo.empty() && p->joinTo != key ? p->joinTo : key;
}

std::vector<std::wstring> JoinedTo(const std::wstring& key) {
    std::vector<std::wstring> out;
    for (const auto& [k, p] : device_prefs::All()) {
        if (p.joinTo == key && k != key) out.push_back(k);
    }
    return out;
}

void NoteSeen(const DeviceStatus& s) {
    long long now = (long long)std::time(nullptr);
    auto& p = device_prefs::Get(s.key);
    if (now - p.lastSeen >= 3600) {
        p.lastSeen = now;
        g_prefsDirty = true;
    }
    std::wstring name = s.name;
    name.erase(std::remove_if(name.begin(), name.end(), [](wchar_t c) { return c == L'\t' || c == L'\r' || c == L'\n'; }),
               name.end());
    if (!name.empty() && p.extra[L"name"] != name) {
        p.extra[L"name"] = name;
        g_prefsDirty = true;
    }
}

void JoinConnections(std::vector<DeviceStatus>& results) {
    std::map<std::wstring, size_t> best;
    auto score = [](const DeviceStatus& s) { return !s.connected ? 0 : s.percent < 0 ? 1 : s.asleep ? 2 : 3; };
    std::vector<bool> keep(results.size(), true), own(results.size(), true);
    for (size_t i = 0; i < results.size(); ++i) {
        std::wstring target = JoinTarget(results[i].key);
        own[i] = (target == results[i].key);
        results[i].key = target;
        auto it = best.find(target);
        if (it == best.end()) { best[target] = i; continue; }
        size_t j = it->second;
        int si = score(results[i]), sj = score(results[j]);
        bool iWins = (si != sj) ? (si > sj) : (own[i] != own[j] ? (bool)own[i] : results[i].charging && !results[j].charging);
        if (iWins) {
            keep[j] = false;
            it->second = i;
        } else {
            keep[i] = false;
        }
    }
    std::vector<DeviceStatus> out;
    for (size_t i = 0; i < results.size(); ++i) {
        if (!keep[i]) continue;
        if (!own[i]) {
            const device_prefs::Prefs* p = device_prefs::Find(results[i].key);
            if (p) {
                auto n = p->extra.find(L"name");
                if (n != p->extra.end() && !n->second.empty()) results[i].name = n->second;
            }
        }
        out.push_back(std::move(results[i]));
    }
    results = std::move(out);
}

void ClearMeasurements(const std::wstring& key) {
    battery_history::ClearDevice(key);
    battery_intelligence::ClearChargingHistory(key);
    macos_prefs::RemoveChargeRecord(key);
    auto it = g_entries.find(key);
    if (it != g_entries.end()) {
        it->second.charge = charge::Tracker{};
        it->second.chargeRecord = macos_prefs::ChargeRecord{};
    }
}

void ForgetDevice(const std::wstring& key) {
    ClearMeasurements(key);
    device_prefs::Forget(key);
    g_prefsDirty = true;
    if (g_aliases.erase(key)) SaveAliases();
    if (g_hidden.erase(key)) SaveHidden();
    auto o = std::find(g_order.begin(), g_order.end(), key);
    if (o != g_order.end()) { g_order.erase(o); SaveOrder(); }
    if (g_alertOverrides.erase(key)) SaveAlertThresholds();
    g_alertLatches.erase(key);
    g_entries.erase(key);
}

std::vector<std::wstring> GoneDevices() {
    std::set<std::wstring> keys = battery_history::Keys();
    for (const auto& [k, p] : device_prefs::All()) keys.insert(k);
    for (const auto& [k, v] : g_aliases) keys.insert(k);
    for (const auto& k : g_hidden) keys.insert(k);
    for (const auto& k : g_order) keys.insert(k);
    for (const auto& [k, v] : g_alertOverrides) keys.insert(k);
    std::vector<std::wstring> out;
    for (const auto& k : keys) {
        if (!g_entries.count(k) && JoinTarget(k) == k) out.push_back(k);
    }
    return out;
}

std::wstring KnownName(const std::wstring& key) {
    auto a = g_aliases.find(key);
    if (a != g_aliases.end() && !a->second.empty()) return a->second;
    const device_prefs::Prefs* p = device_prefs::Find(key);
    if (p) {
        auto n = p->extra.find(L"name");
        if (n != p->extra.end() && !n->second.empty()) return n->second;
    }
    return key;
}

std::wstring EntryName(const std::wstring& key) {
    auto it = g_entries.find(key);
    return it != g_entries.end() ? DisplayName(it->second) : KnownName(key);
}

void ForgetGoneDevices() {
    long long now = (long long)std::time(nullptr);
    for (const auto& key : GoneDevices()) {
        const device_prefs::Prefs* p = device_prefs::Find(key);
        long long last = std::max<long long>(battery_history::LastReadingTime(key), p ? p->lastSeen : 0);
        for (const auto& source : JoinedTo(key)) {
            const device_prefs::Prefs* sp = device_prefs::Find(source);
            if (sp) last = std::max(last, sp->lastSeen);
        }
        if (last <= 0) {
            device_prefs::Get(key).lastSeen = now;
            g_prefsDirty = true;
        } else if (now - last > kForgetAfterSec) {
            for (const auto& source : JoinedTo(key)) ForgetDevice(source);
            ForgetDevice(key);
        }
    }
}

void SavePrefsIfDirty() {
    if (!g_prefsDirty || g_demo) return;
    device_prefs::Save();
    g_prefsDirty = false;
}

StatusDevice ToStatus(const DeviceStatus& s, int lastPct) {
    StatusDevice d;
    d.key = s.key;
    d.name = s.name;
    d.via = s.via;
    d.detail = s.detail;
    d.levelText = s.levelText;
    d.kind = s.kind;
    d.percent = s.percent;
    d.lastPct = lastPct;
    d.millivolts = s.millivolts;
    d.charging = s.charging;
    d.asleep = s.asleep;
    d.connected = s.connected;
    return d;
}

void UpdateStatusSnapshot() {
    if (g_demo) return;
    std::vector<StatusDevice> devices;
    for (auto* e : OrderedEntries(true)) devices.push_back(ToStatus(e->st, e->lastPct));
    WriteStatusSnapshot(devices, "snapshot", kLowBattery);
}

bool NoIdleDisconnect(const std::wstring& key) {
    const device_prefs::Prefs* p = device_prefs::Find(key);
    return p && p->extra.count(L"noidle");
}

void UpdateIdleTargets() {
    if (!g_idleDisconnector) return;
    std::vector<controller_idle::Target> targets;
    if (g_idleMinutes) {
        for (const auto& [k, e] : g_entries) {
            if (e.st.connected && e.st.kind == DeviceKind::Gamepad && !e.st.btContainer.empty()) {
                targets.push_back({ k, DisplayName(e), e.st.btContainer, NoIdleDisconnect(k) });
            }
        }
    }
    g_idleDisconnector->Configure(g_idleMinutes, std::move(targets));
}

// ---- Worker Thread & Polling --------------------------------------------------------------------

void RequestRefresh(uint32_t delayMs = 0) {
    if (delayMs > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayMs * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            std::lock_guard<std::mutex> lock(g_workerMu);
            g_workerRefresh = true;
            g_workerCv.notify_one();
        });
        return;
    }
    std::lock_guard<std::mutex> lock(g_workerMu);
    g_workerRefresh = true;
    g_workerCv.notify_one();
}

void RequestMonitor(refresh_policy::Mode mode, std::set<std::wstring> keys) {
    std::lock_guard<std::mutex> lock(g_workerMu);
    if (mode != refresh_policy::Mode::Arrival || g_monitorRequest != refresh_policy::Mode::Resume) {
        g_monitorRequest = mode;
        g_monitorKeys = std::move(keys);
    }
}

std::set<std::wstring> AwakeDevices() {
    std::set<std::wstring> keys;
    for (const auto& [k, e] : g_entries) {
        if (e.st.connected && !e.st.asleep) keys.insert(k);
    }
    return keys;
}

std::set<std::wstring> DevicesWithLevel() {
    std::set<std::wstring> keys;
    for (const auto& [k, e] : g_entries) {
        if (e.st.connected && e.st.percent >= 0) keys.insert(k);
    }
    return keys;
}

constexpr double kIdleSkipSec = 30.0;

bool IsSessionIdle() {
    if (!g_idleAwarePolling.load() || g_demo) return false;
    CFTimeInterval idleSec = CGEventSourceSecondsSinceLastEventType(
        kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
    return idleSec >= kIdleSkipSec;
}

std::vector<DeviceStatus> PollWithRetry() {
    std::vector<DeviceStatus> first = PollAllDevices();
    bool incomplete = first.empty();
    for (const auto& s : first) {
        if (s.connected && !s.asleep && s.percent < 0 && s.levelText.empty() && !device_prefs::IsG435AcbDevice(s.key)) {
            incomplete = true;
        }
    }
    long known = g_lastCount.load();
    if (known > 0 && (long)first.size() < known) incomplete = true;
    if (!incomplete || (first.empty() && known == 0)) {
        g_lastCount = (long)first.size();
        return first;
    }
    {
        std::unique_lock<std::mutex> lock(g_workerMu);
        if (g_workerCv.wait_for(lock, std::chrono::milliseconds(250), [] { return g_workerStop; })) {
            return first;
        }
    }
    std::vector<DeviceStatus> second = PollAllDevices();
    std::set<std::wstring> keys;
    for (const auto& s : second) keys.insert(s.key);
    for (const auto& s : first) {
        if (keys.count(s.key)) continue;
        second.push_back(s);
        keys.insert(s.key);
    }
    g_lastCount = (long)second.size();
    return second;
}

void TracePoll(const std::vector<DeviceStatus>& v) {
    if (!g_trace) return;
    std::wstring line = L"poll: " + std::to_wstring(v.size()) + L" device(s)";
    for (const auto& s : v) {
        line += L"  [" + s.key + L" " + std::to_wstring(s.percent) + L"%" + (s.asleep ? L" asleep" : L"") + L"]";
    }
    TraceLine(line);
}

void UpdateEventSources() {
    const bool want = !g_demo && !g_idleAwarePolling.load();
    if (want && !g_hidListener) {
        auto l = std::make_unique<HidEventListener>(HidEventDecoders());
        struct MainSink final : IRefreshSink {
            void RequestRefresh(std::uint32_t delayMs) override {
                ::RequestRefresh(delayMs);
            }
        };
        static MainSink sink;
        if (l->Start(sink)) {
            g_hidListener = l.get();
            g_sources.push_back(std::move(l));
        }
    } else if (!want && g_hidListener) {
        g_hidListener->Stop();
        for (auto it = g_sources.begin(); it != g_sources.end(); ++it) {
            if (it->get() == g_hidListener) { g_sources.erase(it); break; }
        }
        g_hidListener = nullptr;
    }
}

}  // namespace

// ---- Objective-C Action Helper & App Delegate ---------------------------------------------------

@interface MenuActionTarget : NSObject
@property (nonatomic, copy) void (^handler)(id sender);
- (void)invoke:(id)sender;
@end

@implementation MenuActionTarget
- (void)invoke:(id)sender {
    if (self.handler) self.handler(sender);
}
@end

@interface StatusItemTag : NSObject
@property (nonatomic, assign) std::wstring key;
@end
@implementation StatusItemTag
@end

@interface BatteryHubAppDelegate : NSObject <NSApplicationDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem* stripItem;
@property (nonatomic, strong) NSStatusItem* placeholderItem;
@property (nonatomic, strong) NSMutableArray<NSStatusItem*>* deviceItems;
@property (nonatomic, strong) NSStatusItem* micItem;
@property (nonatomic, strong) NSStatusItem* mixerItem;
@property (nonatomic, strong) NSStatusItem* nowPlayingItem;
@property (nonatomic, strong) NSMutableArray<MenuActionTarget*>* menuTargets;
@property (nonatomic, strong) NSTimer* animTimer;
@property (nonatomic, strong) NSTimer* updateTimer;
@property (nonatomic, strong) id btConnectNotif;
@property (nonatomic, strong) id scrollMonitor;
@property (nonatomic, assign) int animPhase;
@property (nonatomic, assign) int mixerWheelRemainder;
@property (nonatomic, assign) int mixerWheelPct;
@property (nonatomic, assign) uint64_t mixerWheelTick;
@property (nonatomic, assign) IOHIDManagerRef hotplugHidManager;
- (void)onPollResults:(std::vector<DeviceStatus>)results;
- (void)refreshAllUI;
@end

static BatteryHubAppDelegate* g_delegate = nil;

namespace {

void OnResultsMain(std::vector<DeviceStatus>& results) {
    if (ui_macos::IsDashboardOpen()) {
        ui_macos::UpdateDashboardDevices(results, g_aliases);
    }
    g_unsupported.clear();
    results.erase(std::remove_if(results.begin(), results.end(), [](const DeviceStatus& s) {
                      if (s.unsupported) g_unsupported.push_back(s);
                      return s.unsupported;
                  }),
                  results.end());

    for (auto& s : results) SmoothCharging(s);
    if (!g_demo) {
        for (const auto& s : results) NoteSeen(s);
    }
    JoinConnections(results);

    std::map<std::wstring, bool> seen;
    uint64_t tick = GetTickCount64();
    uint64_t sampleMs = g_lastPollTick ? std::min<uint64_t>(tick - g_lastPollTick, g_pollIntervalMs.load()) : 0;
    g_lastPollTick = tick;

    for (auto& s : results) {
        bool inserted = !g_entries.count(s.key);
        auto& e = g_entries[s.key];
        if (inserted && s.showLastBatteryOffline && s.percent < 0 && g_recordHistory && !device_prefs::BatteryOnly(s.key)) {
            const int64_t now = (int64_t)std::time(nullptr);
            e.lastPct = battery_history::GetStore().Summarize(s.key, now - battery_history::kRetentionSeconds, now).last;
        }
        const int previousPercent = (e.st.connected && !e.st.asleep) ? e.st.percent : -1;
        e.st = s;
        if (s.percent >= 0) e.lastPct = s.percent;
        if (reading_freshness::Confirmed(s.percent, s.connected, s.asleep)) e.lastReadingTick = GetTickCount64();
        e.lastSeen = GetTickCount64();
        e.missStreak = 0;
        seen[s.key] = true;

        alerts::LowLatch& latch = g_alertLatches[s.key];
        alerts::LowAlert low = IsHidden(s.key)
            ? alerts::LowAlert::None
            : alerts::EvaluateLow(s, alerts::EffectiveThreshold(g_alertOverrides, s.key, g_defaultThreshold), latch, g_tieredAlerts);
        e.lowWarned = latch.low;
        bool notify = (low != alerts::LowAlert::None);
        if (g_alertLatches.size() > 256) g_alertLatches.erase(g_alertLatches.begin());

        bool charged = g_chargedAlert && !IsHidden(s.key) && alerts::ShouldNotifyCharged(s, previousPercent, e.chargedWarned);
        const bool batteryOnly = device_prefs::BatteryOnly(s.key);
        if (g_recordHistory && !batteryOnly && s.connected && !s.asleep && s.percent >= 0) {
            battery_history::Observe(s.key, s.percent, s.charging);
        }
        if (g_recordHistory && !batteryOnly && !g_demo) {
            battery_intelligence::ObserveDevice(s, (int64_t)std::time(nullptr));
        }
        bool limit = !IsHidden(s.key) && alerts::ShouldNotifyChargeLimit(s, g_chargeLimit, previousPercent, e.limitWarned);
        if (s.connected && !s.asleep && !batteryOnly) {
            charge::Observe(e.charge, s.charging, s.percent, (int64_t)std::time(nullptr));
        }

        bool shortRuntime = false;
        std::wstring left;
        if (g_shortRuntimeAlert && !batteryOnly && !notify && !IsHidden(s.key) && s.connected && !s.asleep && s.percent >= 0) {
            int threshold = alerts::EffectiveThreshold(g_alertOverrides, s.key, g_defaultThreshold);
            double hours = s.charging ? -1 : battery_history::HoursRemaining(s.key);
            if (threshold != alerts::kDisabled &&
                charge::ShouldWarnShortRuntime(hours, s.charging, s.percent, threshold, e.shortWarned)) {
                shortRuntime = true;
                left = battery_history::RemainingText(s.key);
            }
        } else if (s.charging) {
            e.shortWarned = false;
        }

        if (!g_demo && !batteryOnly && (g_trackSince || g_trackAwake)) {
            TrackCharge(e, s, sampleMs);
        }
        if (notify) ShowBatteryAlert(e, low);
        else if (charged) ShowChargedAlert(e);
        else if (limit) ShowChargeLimitAlert(e);
        else if (shortRuntime && !left.empty()) ShowShortRuntimeAlert(e, left);
    }

    std::set<std::wstring> liveNames;
    for (const auto& s : results) {
        if (s.connected && !s.asleep && s.percent >= 0 && s.name.find(L"wireless device") == std::wstring::npos) {
            liveNames.insert(s.name);
        }
    }
    for (auto it = g_entries.begin(); it != g_entries.end();) {
        auto& e = it->second;
        bool inGrace = !seen.count(it->first) && e.st.graceSec > 0 && e.st.connected &&
                       GetTickCount64() - e.lastSeen <
                           std::max<uint64_t>((uint64_t)e.st.graceSec * 1000, 2ULL * g_pollIntervalMs.load()) &&
                       !liveNames.count(e.st.name);
        if (inGrace) {
            if (++e.missStreak >= 2) {
                e.st.percent = -1;
                e.st.asleep = true;
            }
            ++it;
        } else if (!seen.count(it->first)) {
            it = g_entries.erase(it);
        } else {
            ++it;
        }
    }

    if (!g_lastForgetCheck) g_lastForgetCheck = GetTickCount64();
    if (!g_demo && GetTickCount64() - g_lastForgetCheck > 3600ULL * 1000) {
        g_lastForgetCheck = GetTickCount64();
        ForgetGoneDevices();
    }
    SavePrefsIfDirty();
    UpdateIdleTargets();
    ui_macos::RefreshHistoryWindowIfOpen();
    if (g_delegate) [g_delegate refreshAllUI];
    UpdateStatusSnapshot();
}

void WorkerLoop() {
    refresh_policy::Monitor monitor;
    monitor.BeginStartup();
    for (;;) {
        if (IsSessionIdle()) {
            std::unique_lock<std::mutex> lock(g_workerMu);
            g_workerCv.wait_for(lock, std::chrono::seconds(1), [] { return g_workerStop || g_workerRefresh; });
            if (g_workerStop) return;
            if (!g_workerRefresh) continue;
        }

        refresh_policy::Mode reqMode = refresh_policy::Mode::Idle;
        std::set<std::wstring> reqKeys;
        {
            std::lock_guard<std::mutex> lock(g_workerMu);
            g_workerRefresh = false;
            reqMode = std::exchange(g_monitorRequest, refresh_policy::Mode::Idle);
            reqKeys = std::move(g_monitorKeys);
            g_monitorKeys.clear();
        }
        if (reqMode == refresh_policy::Mode::Resume) monitor.BeginResume(std::move(reqKeys));
        else if (reqMode == refresh_policy::Mode::Arrival) monitor.BeginArrival(std::move(reqKeys));

        std::vector<DeviceStatus> v = g_demo ? DemoDevices() : PollWithRetry();
        TracePoll(v);
        uint32_t delay = (uint32_t)monitor.DelayAfterPoll(v, g_pollIntervalMs.load());

        auto sharedV = std::make_shared<std::vector<DeviceStatus>>(std::move(v));
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_delegate) [g_delegate onPollResults:*sharedV];
        });

        uint32_t remaining = delay;
        for (;;) {
            uint32_t slice = (g_idleAwarePolling.load() && !g_demo && remaining > 1000) ? 1000 : remaining;
            std::unique_lock<std::mutex> lock(g_workerMu);
            bool woken = g_workerCv.wait_for(lock, std::chrono::milliseconds(slice), [] {
                return g_workerStop || g_workerRefresh;
            });
            if (g_workerStop) return;
            if (woken) {
                monitor.OnWaitFinished(false);
                break;
            }
            if (g_idleAwarePolling.load() && !g_demo) {
                remaining -= slice;
                if (remaining == 0) {
                    monitor.OnWaitFinished(true);
                    break;
                }
                if (IsSessionIdle()) break;
            } else {
                monitor.OnWaitFinished(true);
                break;
            }
        }
    }
}

std::vector<ui_macos::StripItem> BuildStripItems(std::wstring* outSummary) {
    std::vector<TrayEntry*> list = OrderedEntries(true);
    std::vector<LabelInput> labelIn;
    for (auto* e : list) labelIn.push_back({ e->st.kind, DisplayName(*e) });
    std::vector<std::wstring> labels = ShortLabels(labelIn, 3);

    std::vector<ui_macos::StripItem> items;
    std::wstring summary;

    for (size_t idx = 0; idx < list.size(); ++idx) {
        TrayEntry* e = list[idx];
        ui_macos::StripItem it;
        it.key = e->st.key;
        it.kind = e->st.kind;
        bool offline = !e->st.connected;
        const device_prefs::Prefs* prefs = device_prefs::Find(e->st.key);
        const bool batteryOnly = prefs && prefs->batteryOnly;
        it.percent = DisplayBatteryPercent(*e);
        if (offline) {
            if (it.percent < 0) it.text = L"\u00D7";
        } else if (e->st.percent >= 0) {
            if (g_runtimeWidget && g_recordHistory && !batteryOnly && !e->st.asleep && !e->st.charging && !e->st.full) {
                it.text = battery_history::EstimatedRuntimeText(e->st.key);
            }
            if (it.text.empty()) it.text = T(e->st.levelText);
            if (it.text.empty()) {
                for (const auto& b : e->st.batteries) {
                    if (b.name == L"Left") it.budLeft = b.percent;
                    else if (b.name == L"Right") it.budRight = b.percent;
                    else if (b.name == L"Case") it.budCase = b.percent;
                }
            }
        }
        it.charging = !offline && !e->st.asleep && e->st.charging;
        it.full = !offline && (e->st.full || (e->st.charging && it.percent >= 100));
        it.dim = (offline && it.percent >= 0) || ShouldDim(e->st) || IsStale(*e);
        it.low = !offline && !it.charging && it.percent >= 0 && it.percent <= device_prefs::WarnLevel(e->st.key);
        it.bluetooth = (e->st.via == L"Bluetooth");
        it.wirelessLink = !offline && (e->st.via.rfind(L"2.4 GHz", 0) == 0);
        it.link = offline ? 0 : ConnectionKind(e->st.via);
        if (prefs) {
            it.color = prefs->color;
            it.glow = prefs->glow;
            it.iconFile = prefs->icon;
        }
        it.label = labels[idx];
        it.accent = g_brandColors ? BrandOf(e->st) : Accent::None;
        it.name = DisplayName(*e);

        std::vector<std::wstring> parts;
        if (offline) parts.push_back(T(L"off / not connected"));
        else {
            if (!e->st.detail.empty() && e->st.percent >= 0) parts.push_back(e->st.detail);
            if (it.full) parts.push_back(T(L"fully charged"));
            else if (it.charging) parts.push_back(T(L"charging"));
            if (e->st.asleep) parts.push_back(T(L"asleep"));
        }
        for (const auto& p : parts) it.status += (it.status.empty() ? L"" : L", ") + p;
        if (!it.status.empty()) it.status[0] = (wchar_t)std::towupper(it.status[0]);

        if (!offline && !e->st.charging && !batteryOnly) {
            it.hoursLeft = battery_history::HoursRemaining(e->st.key);
            it.hoursLeftText = battery_history::RemainingText(e->st.key);
            if (it.hoursLeft < 0) {
                it.hoursLeft = battery_history::RoughHoursRemaining(e->st.key);
                if (it.hoursLeft >= 0) {
                    it.hoursLeftText = TF(L"{time} (approx.)", { { L"time", battery_history::FormatHours(it.hoursLeft) } });
                }
            }
            if (!it.hoursLeftText.empty()) {
                it.info.push_back(std::wstring(T(L"Estimated time to empty")) + L": " + it.hoursLeftText);
            }
        }
        if (const auto& c = e->chargeRecord; !offline && c.since && !e->st.charging && !e->st.full) {
            uint64_t now = NowFiletimeSec(), age = now > c.since ? now - c.since : 0;
            if (g_trackSince) it.info.push_back(std::wstring(T(L"Time since charge")) + L": " + DurationText(age));
            if (g_trackAwake) it.info.push_back(std::wstring(T(L"Awake time (rough)")) + L": ~" + DurationText(c.awakeSec));
        }
        if (!e->st.via.empty() && e->st.via != L"demo") it.info.push_back(T(e->st.via));
        if (g_hoverChart && g_recordHistory && !batteryOnly) {
            for (const auto& pt : battery_history::Recent(e->st.key, 24)) {
                it.trend.push_back({ pt.secondsAgo, pt.percent });
            }
        }

        items.push_back(it);
        if (!summary.empty()) summary += L"\n";
        summary += DisplayName(*e) + L": " + StatusText(*e);
    }

    if (g_micInStrip) {
        ui_macos::StripItem it;
        it.kind = DeviceKind::Microphone;
        it.glyph = g_micState > 0 ? 0xEC54 : 0xE720;
        it.text = g_micState > 0 ? T(L"Muted") : g_micState == 0 ? T(L"On") : T(L"No mic");
        it.alert = g_micState > 0;
        it.dim = g_micState < 0;
        it.clickId = 0x10000;
        it.name = T(L"Microphone");
        it.status = g_micState > 0 ? T(L"Muted. Click to unmute.") : g_micState == 0 ? T(L"On. Click to mute.") : T(L"No microphone found");
        if (!summary.empty()) summary += L"\n";
        summary += it.name + L": " + it.text;
        items.push_back(it);
    }

    if (summary.empty()) summary = std::wstring(L"BatteryHub: ") + T(L"No devices with battery info found");
    if (outSummary) *outSummary = summary;
    return items;
}

// ---- Hotkeys Dispatch ---------------------------------------------------------------------------

void SwitchAudioDevice(const hotkeys::Binding& b) {
    bool input = (b.action == hotkeys::Action::SwitchInput);
    std::vector<std::wstring> list, available;
    for (const auto& d : b.cycle) list.push_back(d.id);
    for (const auto& d : audio_mute::ListDevices()) {
        if (d.capture == input) available.push_back(d.id);
    }
    int next = hotkeys::NextDevice(list, audio_mute::DefaultId(input ? audio_mute::Flow::Capture : audio_mute::Flow::Render), available);
    const wchar_t* title = input ? T(L"Switch input device") : T(L"Switch output device");
    if (next < 0) {
        ShowAppNotice(title, T(L"Fewer than two of the chosen devices are connected."));
        return;
    }
    std::wstring name = audio_mute::DeviceName(b.cycle[(size_t)next].id);
    if (name.empty()) name = b.cycle[(size_t)next].name;
    if (!audio_mute::SetDefault(b.cycle[(size_t)next].id)) {
        ShowAppNotice(T(L"Default device not changed"), name);
        return;
    }
    ShowAppNotice(TF(input ? L"Input: {device}" : L"Output: {device}", { { L"device", name } }),
                  TF(L"{device} is now the default.", { { L"device", name } }) + L"\n" +
                      TF(L"Press {keys} to switch again.", { { L"keys", hotkeys_macos::MacComboText(b.combo) } }));
    ui_macos::RefreshVolumeMixerIfOpen();
}

void OnHotkeyTriggered(size_t idx) {
    if (idx >= g_bindings.size()) return;
    const hotkeys::Binding b = g_bindings[idx];
    const std::wstring keys = hotkeys_macos::MacComboText(b.combo);
    auto again = [&](int muted) {
        return TF(muted ? L"Press {keys} to unmute." : L"Press {keys} to mute.", { { L"keys", keys } });
    };
    switch (b.action) {
        case hotkeys::Action::MicMute:
        case hotkeys::Action::Deafen: {
            bool mic = (b.action == hotkeys::Action::MicMute);
            int state = audio_mute::Toggle(mic ? audio_mute::Flow::Capture : audio_mute::Flow::Render);
            if (state < 0) {
                ShowAppNotice(T(L"Mute hotkeys"), mic ? T(L"No microphone found") : T(L"No playback device found"));
            } else {
                ShowAppNotice(mic ? (state ? T(L"Microphone muted") : T(L"Microphone on"))
                                  : (state ? T(L"Headset muted") : T(L"Headset sound on")),
                              again(state));
            }
            if (g_delegate) [g_delegate refreshAllUI];
            ui_macos::RefreshVolumeMixerIfOpen();
            break;
        }
        case hotkeys::Action::MuteDevice: {
            std::wstring name = audio_mute::DeviceName(b.deviceId);
            int state = audio_mute::ToggleDevice(b.deviceId);
            if (state < 0) ShowAppNotice(T(L"Device not connected"), b.deviceName);
            else ShowAppNotice(state ? T(L"Device muted") : T(L"Device on"), name + L"\n" + again(state));
            ui_macos::RefreshVolumeMixerIfOpen();
            break;
        }
        case hotkeys::Action::DefaultDevice: {
            std::wstring name = audio_mute::DeviceName(b.deviceId);
            if (name.empty()) ShowAppNotice(T(L"Device not connected"), b.deviceName);
            else if (audio_mute::SetDefault(b.deviceId))
                ShowAppNotice(T(L"Default device changed"), TF(L"{device} is now the default.", { { L"device", name } }));
            else ShowAppNotice(T(L"Default device not changed"), name);
            ui_macos::RefreshVolumeMixerIfOpen();
            break;
        }
        case hotkeys::Action::SwitchOutput:
        case hotkeys::Action::SwitchInput:
            SwitchAudioDevice(b);
            break;
        case hotkeys::Action::AppVolumes:
            if (g_delegate && g_delegate.mixerItem) ui_macos::ToggleVolumeMixer(g_delegate.mixerItem);
            else ui_macos::ToggleVolumeMixerStandalone();
            break;
    }
}

void ApplyHotkeys(bool announce) {
    auto failed = hotkeys_macos::RegisterBindings(g_bindings, [](size_t idx) {
        dispatch_async(dispatch_get_main_queue(), ^{
            OnHotkeyTriggered(idx);
        });
    });
    if (announce && !failed.empty()) {
        std::wstring keys;
        for (size_t i : failed) {
            if (!keys.empty()) keys += L", ";
            keys += hotkeys_macos::MacComboText(g_bindings[i].combo);
        }
        ShowAppNotice(T(L"Hotkey not available"),
                      TF(L"{keys} is already used by another app, so BatteryHub can't use it.", { { L"keys", keys } }));
    }
}

void OpenDashboardFor(const std::wstring& key) {
    ui_macos::ShowDashboardWindow(g_demo, [](const std::wstring& k) {
        auto it = g_entries.find(k);
        if (it != g_entries.end()) {
            ui_macos::ShowHistoryWindow(k, DisplayName(it->second), g_demo, OpenDashboardFor, [] {
                if (g_delegate) [g_delegate refreshAllUI];
            });
        }
    });
    std::vector<DeviceStatus> live;
    for (const auto& [k, e] : g_entries) live.push_back(e.st);
    ui_macos::UpdateDashboardDevices(live, g_aliases);
    if (!key.empty()) ui_macos::SelectDashboardDevice(key);
}

void OpenHistoryFor(const std::wstring& key) {
    auto it = g_entries.find(key);
    if (it == g_entries.end()) return;
    ui_macos::ShowHistoryWindow(key, DisplayName(it->second), g_demo, OpenDashboardFor, [] {
        if (g_delegate) [g_delegate refreshAllUI];
    });
}

// ---- Update Checking (NSURLSession + update_core.h) ---------------------------------------------

uint64_t UnixNow() { return (uint64_t)std::time(nullptr); }

void LoadUpdatesState() {
    g_autoUpdate = macos_prefs::GetBool("AutoCheckUpdates", true);
    g_updateSchedule.lastAttempt = (uint64_t)macos_prefs::GetInt64("UpdatesLastAttempt", 0);
    g_updateSchedule.nextAutomatic = (uint64_t)macos_prefs::GetInt64("UpdatesNextAutomatic", 0);
    g_updateSchedule.retryAfter = (uint64_t)macos_prefs::GetInt64("UpdatesRetryAfter", 0);

    std::wstring cachedTag = macos_prefs::GetString("UpdatesAvailableVersion");
    if (!cachedTag.empty()) {
        std::string tagUtf8 = WideToUtf8(cachedTag);
        updates::Version cur{}, avail{};
        updates::ParseVersion(appversion::text, cur);
        if (updates::ParseVersion(tagUtf8, avail) && updates::Newer(avail, cur)) {
            g_knownUpdate.version = avail;
            g_knownUpdate.tag = tagUtf8;
            g_knownUpdate.page = std::string("https://github.com/") + updates::Repository + "/releases/tag/" + tagUtf8;
        }
    }
}

void SaveUpdatesSchedule() {
    macos_prefs::SetInt64("UpdatesLastAttempt", (int64_t)g_updateSchedule.lastAttempt);
    macos_prefs::SetInt64("UpdatesNextAutomatic", (int64_t)g_updateSchedule.nextAutomatic);
    macos_prefs::SetInt64("UpdatesRetryAfter", (int64_t)g_updateSchedule.retryAfter);
}

void ShowUpdatePrompt(const updates::ReleaseInfo& rel) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = ToNS(T(L"BatteryHub update"));
        alert.informativeText = ToNS(TF(L"BatteryHub {version} is available (you have {current}).",
                                        { { L"version", Utf8ToWide(rel.tag) }, { L"current", appversion::wide } }));
        [alert addButtonWithTitle:ToNS(T(L"Open download page"))];
        [alert addButtonWithTitle:ToNS(T(L"Later"))];
        if ([alert runModal] == NSAlertFirstButtonReturn) {
            std::string page = rel.page.empty() ? kReleasesUrl : rel.page;
            OpenUrlUtf8(page.c_str());
        }
    }
}

void StartUpdateCheck(bool manual) {
    if (g_updateChecking) return;
    if (!appversion::official) {
        if (manual) {
            @autoreleasepool {
                [NSApp activateIgnoringOtherApps:YES];
                NSAlert* a = [[NSAlert alloc] init];
                a.messageText = ToNS(T(L"BatteryHub update"));
                a.informativeText = ToNS(T(L"This is a development build. Automatic release updates are disabled to preserve local changes."));
                [a runModal];
            }
        }
        return;
    }
    if (manual && !g_knownUpdate.tag.empty()) {
        ShowUpdatePrompt(g_knownUpdate);
        return;
    }
    if (manual && !g_updateSchedule.ManualAllowed(UnixNow())) {
        @autoreleasepool {
            [NSApp activateIgnoringOtherApps:YES];
            NSAlert* a = [[NSAlert alloc] init];
            a.messageText = ToNS(T(L"BatteryHub update"));
            a.informativeText = ToNS(T(L"Please wait before checking again. GitHub may temporarily limit update checks."));
            [a runModal];
        }
        return;
    }

    g_updateChecking = true;
    std::string url = std::string("https://api.github.com/repos/") + updates::Repository + "/releases/latest";
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithUTF8String:url.c_str()]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:15.0];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    [req setValue:[NSString stringWithFormat:@"BatteryHub/%s", appversion::text] forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse*)response).statusCode : 0;
            uint64_t retry = 0;
            bool ok = false;
            updates::ReleaseInfo rel;
            std::string errMsg;

            if (!error && status == 200 && data && data.length <= 1024 * 1024) {
                std::string body((const char*)data.bytes, data.length);
                updates::Version current{};
                updates::ParseVersion(appversion::text, current);
                if (updates::ParseRelease(body, current, rel) != updates::ReleaseResult::Invalid) {
                    ok = true;
                } else {
                    errMsg = "GitHub returned invalid update information. Please try again later.";
                }
            } else if (!error && status == 404) {
                ok = true;
            } else if (!error && (status == 403 || status == 429)) {
                retry = UnixNow() + 3600;
                errMsg = "GitHub temporarily limited update checks. Please try again later.";
            } else {
                errMsg = "Could not check for updates. Check your Internet connection and try again.";
            }

            dispatch_async(dispatch_get_main_queue(), ^{
                g_updateChecking = false;
                g_updateSchedule.Finished(UnixNow(), ok, retry);
                SaveUpdatesSchedule();
                g_updateError = errMsg;
                if (ok) {
                    g_knownUpdate = rel;
                    if (rel.tag.empty()) macos_prefs::RemoveKey("UpdatesAvailableVersion");
                    else macos_prefs::SetString("UpdatesAvailableVersion", Utf8ToWide(rel.tag));
                }
                if (manual) {
                    if (!ok) {
                        [NSApp activateIgnoringOtherApps:YES];
                        NSAlert* a = [[NSAlert alloc] init];
                        a.messageText = ToNS(T(L"BatteryHub update"));
                        a.informativeText = ToNS(T(Utf8ToWide(g_updateError)));
                        [a runModal];
                    } else if (!g_knownUpdate.tag.empty()) {
                        ShowUpdatePrompt(g_knownUpdate);
                    } else {
                        [NSApp activateIgnoringOtherApps:YES];
                        NSAlert* a = [[NSAlert alloc] init];
                        a.messageText = ToNS(T(L"BatteryHub update"));
                        a.informativeText = ToNS(T(L"BatteryHub is up to date."));
                        [a runModal];
                    }
                }
            });
        }];
    [task resume];
}

// ---- Menu Helpers -------------------------------------------------------------------------------

bool ConfirmAlert(const std::wstring& message) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert* a = [[NSAlert alloc] init];
        a.messageText = @"BatteryHub";
        a.informativeText = ToNS(message);
        [a addButtonWithTitle:ToNS(T(L"Yes"))];
        [a addButtonWithTitle:ToNS(T(L"No"))];
        a.alertStyle = NSAlertStyleInformational;
        return [a runModal] == NSAlertFirstButtonReturn;
    }
}

void PrefsChanged() {
    g_prefsDirty = true;
    SavePrefsIfDirty();
    if (g_delegate) [g_delegate refreshAllUI];
    UpdateStatusSnapshot();
}

void RearmLowAlert(const std::wstring& key) {
    g_alertLatches.erase(key);
    auto it = g_entries.find(key);
    if (it != g_entries.end()) it->second.lowWarned = false;
}

void ChooseDeviceIcon(const std::wstring& key) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        NSOpenPanel* panel = [NSOpenPanel openPanel];
        panel.title = ToNS(T(L"Custom icon..."));
        panel.canChooseFiles = YES;
        panel.canChooseDirectories = NO;
        panel.allowsMultipleSelection = NO;
        if ([panel runModal] != NSModalResponseOK) return;
        NSURL* url = panel.URL;
        if (!url) return;
        std::wstring file = FromNS(url.path);
        if (!icon_image::Readable(file)) {
            NSAlert* err = [[NSAlert alloc] init];
            err.messageText = @"BatteryHub";
            err.informativeText = ToNS(T(L"This picture cannot be read. Choose an ICO, PNG, BMP, GIF or JPEG file."));
            [err runModal];
            return;
        }
        icon_image::ClearCache();
        device_prefs::Get(key).icon = file;
        PrefsChanged();
    }
}

void ChooseDeviceColor(const std::wstring& key) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        auto& p = device_prefs::Get(key);
        int cur = p.color >= 0 ? p.color : 0x0078D4;
        NSColor* initial = [NSColor colorWithSRGBRed:((cur >> 16) & 0xFF) / 255.0
                                               green:((cur >> 8) & 0xFF) / 255.0
                                                blue:(cur & 0xFF) / 255.0
                                               alpha:1.0];
        NSColorWell* well = [[NSColorWell alloc] initWithFrame:NSMakeRect(0, 0, 80, 32)];
        well.color = initial;

        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = ToNS(T(L"Custom colour..."));
        alert.informativeText = ToNS(T(L"Click the colour swatch to pick an icon colour:"));
        alert.accessoryView = well;
        [alert addButtonWithTitle:ToNS(T(L"Save"))];
        [alert addButtonWithTitle:ToNS(T(L"Cancel"))];
        if ([alert runModal] != NSAlertFirstButtonReturn) {
            [[NSColorPanel sharedColorPanel] orderOut:nil];
            return;
        }
        NSColor* chosen = [well.color colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        [[NSColorPanel sharedColorPanel] orderOut:nil];
        if (!chosen) return;
        int r = std::clamp((int)std::lround(chosen.redComponent * 255.0), 0, 255);
        int g = std::clamp((int)std::lround(chosen.greenComponent * 255.0), 0, 255);
        int b = std::clamp((int)std::lround(chosen.blueComponent * 255.0), 0, 255);
        p.color = (r << 16) | (g << 8) | b;
        PrefsChanged();
    }
}

void RenameDevice(const std::wstring& key) {
    auto it = g_entries.find(key);
    if (it == g_entries.end()) return;
    std::wstring orig = it->second.st.name;
    std::wstring chosen;
    if (!ui_macos::PromptRenameDevice(DisplayName(it->second), orig, chosen)) return;
    if (chosen == orig) g_aliases.erase(key);
    else if (g_aliases.count(key) || g_aliases.size() < aliases::kMaxAliases) g_aliases[key] = chosen;
    else return;
    SaveAliases();
    if (g_delegate) [g_delegate refreshAllUI];
    UpdateStatusSnapshot();
}

void MoveEntry(const std::wstring& key, int dir) {
    std::vector<TrayEntry*> list = OrderedEntries(true);
    auto pos = std::find_if(list.begin(), list.end(), [&](const TrayEntry* e) { return e->st.key == key; });
    if (pos == list.end()) return;
    ptrdiff_t i = pos - list.begin(), j = i + dir;
    if (j < 0 || j >= (ptrdiff_t)list.size()) return;
    std::swap(list[i], list[j]);
    std::vector<std::wstring> order;
    for (auto* e : list) order.push_back(e->st.key);
    for (const auto& k : g_order) {
        if (std::find(order.begin(), order.end(), k) == order.end()) order.push_back(k);
    }
    g_order = std::move(order);
    SaveOrder();
    if (g_delegate) [g_delegate refreshAllUI];
    UpdateStatusSnapshot();
}

}  // namespace

@implementation BatteryHubAppDelegate

- (NSMenuItem*)addItemTo:(NSMenu*)menu
                   title:(NSString*)title
                 checked:(BOOL)checked
                 enabled:(BOOL)enabled
                   block:(void (^)(id sender))block {
    NSMenuItem* item = [[NSMenuItem alloc] initWithTitle:title ? title : @"" action:nil keyEquivalent:@""];
    item.state = checked ? NSControlStateValueOn : NSControlStateValueOff;
    item.enabled = enabled;
    if (block && enabled) {
        MenuActionTarget* t = [[MenuActionTarget alloc] init];
        t.handler = block;
        [_menuTargets addObject:t];
        item.target = t;
        item.action = @selector(invoke:);
    }
    [menu addItem:item];
    return item;
}

- (NSMenu*)buildMainMenu {
    if (!_menuTargets) _menuTargets = [NSMutableArray array];
    [_menuTargets removeAllObjects];

    __weak BatteryHubAppDelegate* weakSelf = self;
    NSMenu* root = [[NSMenu alloc] initWithTitle:@"BatteryHub"];
    root.autoenablesItems = NO;

    bool isDarkMenu = ui_macos::IsDarkMenuBar();
    std::vector<TrayEntry*> all = OrderedEntries(false);
    std::vector<TrayEntry*> shown = OrderedEntries(true);

    if (all.empty()) {
        [self addItemTo:root title:ToNS(T(L"No devices with battery info found")) checked:NO enabled:NO block:nil];
    } else {
        [self addItemTo:root title:ToNS(T(L"Point at a device to show, hide or move it")) checked:NO enabled:NO block:nil];
    }

    for (TrayEntry* e : all) {
        const std::wstring k = e->st.key;
        auto pos = std::find(shown.begin(), shown.end(), e);
        bool canLeft = (pos != shown.end() && pos != shown.begin());
        bool canRight = (pos != shown.end() && pos + 1 != shown.end());

        std::wstring line = DisplayName(*e) + L"  ·  " + StatusText(*e);
        NSMenuItem* devItem = [self addItemTo:root title:ToNS(line) checked:!IsHidden(k) enabled:YES block:nil];
        devItem.image = ui_macos::RenderMenuDeviceIcon(e->st.kind, e->st.via == L"Bluetooth", isDarkMenu);

        NSMenu* sub = [[NSMenu alloc] initWithTitle:ToNS(DisplayName(*e))];
        sub.autoenablesItems = NO;
        devItem.submenu = sub;

        if (!e->st.via.empty()) {
            std::wstring conn = TF(L"Connection: {connection}", { { L"connection", T(e->st.via) } });
            [self addItemTo:sub title:ToNS(conn) checked:NO enabled:NO block:nil];
            [sub addItem:[NSMenuItem separatorItem]];
        }

        [self addItemTo:sub
                  title:ToNS(g_wantWidget ? T(L"Show in menu bar strip") : T(L"Show in menu bar"))
                checked:!IsHidden(k)
                enabled:YES
                  block:^(id) {
            if (!g_hidden.erase(k)) g_hidden.insert(k);
            SaveHidden();
            [weakSelf refreshAllUI];
            UpdateStatusSnapshot();
        }];
        [sub addItem:[NSMenuItem separatorItem]];
        [self addItemTo:sub title:ToNS(g_wantWidget ? T(L"Move left") : T(L"Move up")) checked:NO enabled:canLeft block:^(id) {
            MoveEntry(k, -1);
        }];
        [self addItemTo:sub title:ToNS(g_wantWidget ? T(L"Move right") : T(L"Move down")) checked:NO enabled:canRight block:^(id) {
            MoveEntry(k, +1);
        }];
        [sub addItem:[NSMenuItem separatorItem]];
        [self addItemTo:sub title:ToNS(T(L"Rename device...")) checked:NO enabled:YES block:^(id) {
            RenameDevice(k);
        }];
        [self addItemTo:sub title:ToNS(T(L"Reset to original name")) checked:NO enabled:(g_aliases.count(k) != 0) block:^(id) {
            if (g_aliases.erase(k)) {
                SaveAliases();
                [weakSelf refreshAllUI];
                UpdateStatusSnapshot();
            }
        }];

        // Battery alerts submenu
        {
            NSMenuItem* alertItem = [self addItemTo:sub title:ToNS(T(L"Battery alerts")) checked:NO enabled:YES block:nil];
            NSMenu* alertMenu = [[NSMenu alloc] init];
            alertMenu.autoenablesItems = NO;
            alertItem.submenu = alertMenu;

            int sel = alerts::OverrideFor(g_alertOverrides, k);
            std::wstring useDef = g_defaultThreshold == alerts::kDisabled
                ? std::wstring(T(L"Use default (off)"))
                : TF(L"Use default ({percent}%)", { { L"percent", std::to_wstring(g_defaultThreshold) } });
            [self addItemTo:alertMenu title:ToNS(useDef) checked:(sel == alerts::kUseDefault) enabled:YES block:^(id) {
                g_alertOverrides.erase(k);
                SaveAlertThresholds();
                RearmLowAlert(k);
                RequestRefresh();
            }];
            [self addItemTo:alertMenu title:ToNS(T(L"Disable notifications")) checked:(sel == alerts::kDisabled) enabled:YES block:^(id) {
                g_alertOverrides[k] = alerts::kDisabled;
                SaveAlertThresholds();
                RearmLowAlert(k);
                RequestRefresh();
            }];
            [alertMenu addItem:[NSMenuItem separatorItem]];
            for (int i = 0; i < alerts::kThresholdCount; ++i) {
                int lvl = alerts::kThresholds[i];
                [self addItemTo:alertMenu
                          title:[NSString stringWithFormat:@"%d%%", lvl]
                        checked:(sel == lvl)
                        enabled:YES
                          block:^(id) {
                    g_alertOverrides[k] = lvl;
                    SaveAlertThresholds();
                    RearmLowAlert(k);
                    RequestRefresh();
                }];
            }
        }

        [self addItemTo:sub title:ToNS(T(L"Battery history...")) checked:NO enabled:YES block:^(id) {
            OpenHistoryFor(k);
        }];
        [self addItemTo:sub title:ToNS(T(L"View in dashboard...")) checked:NO enabled:YES block:^(id) {
            OpenDashboardFor(k);
        }];

        if (device_prefs::IsG435AcbDevice(k)) {
            [self addItemTo:sub
                      title:ToNS(T(L"Read battery during audio"))
                    checked:device_prefs::G435ReadDuringAudio()
                    enabled:YES
                      block:^(id) {
                bool on = !device_prefs::G435ReadDuringAudio();
                if (on && !ConfirmAlert(T(L"Battery reads may briefly interrupt audio playback and the microphone. Enable reads during audio?"))) {
                    return;
                }
                device_prefs::SetG435ReadDuringAudio(on);
                PrefsChanged();
            }];
        }

        [sub addItem:[NSMenuItem separatorItem]];
        const device_prefs::Prefs* prefs = device_prefs::Find(k);

        // Icon and colour submenu
        {
            NSMenuItem* lookItem = [self addItemTo:sub title:ToNS(T(L"Icon and colour")) checked:NO enabled:YES block:nil];
            NSMenu* look = [[NSMenu alloc] init];
            look.autoenablesItems = NO;
            lookItem.submenu = look;

            [self addItemTo:look title:ToNS(T(L"Custom icon...")) checked:NO enabled:YES block:^(id) {
                ChooseDeviceIcon(k);
            }];
            [self addItemTo:look
                      title:ToNS(T(L"Use the built-in icon"))
                    checked:NO
                    enabled:(prefs && !prefs->icon.empty())
                      block:^(id) {
                device_prefs::Get(k).icon.clear();
                PrefsChanged();
            }];
            [look addItem:[NSMenuItem separatorItem]];

            NSMenuItem* colorsItem = [self addItemTo:look title:ToNS(T(L"Icon colour")) checked:NO enabled:YES block:nil];
            NSMenu* colors = [[NSMenu alloc] init];
            colors.autoenablesItems = NO;
            colorsItem.submenu = colors;
            int color = prefs ? prefs->color : -1;
            [self addItemTo:colors title:ToNS(T(L"Automatic")) checked:(color < 0) enabled:YES block:^(id) {
                device_prefs::Get(k).color = -1;
                PrefsChanged();
            }];
            [colors addItem:[NSMenuItem separatorItem]];
            bool matchedPreset = false;
            for (size_t c = 0; c < sizeof(kIconColors) / sizeof(kIconColors[0]); ++c) {
                bool match = (color == kIconColors[c]);
                if (match) matchedPreset = true;
                int rgb = kIconColors[c];
                [self addItemTo:colors title:ToNS(T(kIconColorNames[c])) checked:match enabled:YES block:^(id) {
                    device_prefs::Get(k).color = rgb;
                    PrefsChanged();
                }];
            }
            [colors addItem:[NSMenuItem separatorItem]];
            [self addItemTo:colors
                      title:ToNS(T(L"Custom colour..."))
                    checked:(color >= 0 && !matchedPreset)
                    enabled:YES
                      block:^(id) {
                ChooseDeviceColor(k);
            }];

            [self addItemTo:look title:ToNS(T(L"Glowing icon")) checked:(prefs && prefs->glow) enabled:YES block:^(id) {
                device_prefs::Get(k).glow = !device_prefs::Get(k).glow;
                PrefsChanged();
            }];
            [look addItem:[NSMenuItem separatorItem]];

            NSMenuItem* warnItem = [self addItemTo:look title:ToNS(T(L"Red at or below")) checked:NO enabled:YES block:nil];
            NSMenu* warn = [[NSMenu alloc] init];
            warn.autoenablesItems = NO;
            warnItem.submenu = warn;
            int curWarn = device_prefs::WarnLevel(k);
            for (int w : kWarnLevels) {
                [self addItemTo:warn
                          title:[NSString stringWithFormat:@"%d%%", w]
                        checked:(curWarn == w)
                        enabled:YES
                          block:^(id) {
                    device_prefs::Get(k).warn = (w == 15) ? 0 : w;
                    PrefsChanged();
                }];
            }
        }

        // Join / Separate connections
        {
            NSMenuItem* joinItem = [self addItemTo:sub title:ToNS(T(L"Join with another connection")) checked:NO enabled:YES block:nil];
            NSMenu* join = [[NSMenu alloc] init];
            join.autoenablesItems = NO;
            joinItem.submenu = join;
            int count = 0;
            for (TrayEntry* other : all) {
                if (other == e || count >= 64) continue;
                std::wstring otherKey = other->st.key;
                std::wstring lbl = DisplayName(*other);
                if (!other->st.via.empty()) lbl += L"  ·  " + std::wstring(T(other->st.via));
                [self addItemTo:join title:ToNS(lbl) checked:NO enabled:YES block:^(id) {
                    std::wstring into = JoinTarget(otherKey);
                    if (into == k) return;
                    for (const auto& src : JoinedTo(k)) device_prefs::Get(src).joinTo = into;
                    device_prefs::Get(k).joinTo = into;
                    g_prefsDirty = true;
                    SavePrefsIfDirty();
                    g_entries.erase(k);
                    [weakSelf refreshAllUI];
                    RequestRefresh();
                }];
                ++count;
            }
            if (count == 0) {
                [self addItemTo:join title:ToNS(T(L"No other device is listed")) checked:NO enabled:NO block:nil];
            }
            if (!JoinedTo(k).empty()) {
                [self addItemTo:sub title:ToNS(T(L"Separate the connections again")) checked:NO enabled:YES block:^(id) {
                    for (const auto& src : JoinedTo(k)) device_prefs::Get(src).joinTo.clear();
                    g_prefsDirty = true;
                    SavePrefsIfDirty();
                    RequestRefresh();
                }];
            }
        }

        [sub addItem:[NSMenuItem separatorItem]];
        if (e->st.kind == DeviceKind::Gamepad && !e->st.btContainer.empty()) {
            [self addItemTo:sub
                      title:ToNS(T(L"Never disconnect this controller when idle"))
                    checked:NoIdleDisconnect(k)
                    enabled:(g_idleMinutes != 0)
                      block:^(id) {
                auto& extra = device_prefs::Get(k).extra;
                if (extra.count(L"noidle")) extra.erase(L"noidle");
                else extra[L"noidle"] = L"1";
                PrefsChanged();
                UpdateIdleTargets();
            }];
        }
        [self addItemTo:sub
                  title:ToNS(T(L"Battery only (no history, statistics or forecast)"))
                checked:(prefs && prefs->batteryOnly)
                enabled:YES
                  block:^(id) {
            bool on = !(prefs && prefs->batteryOnly);
            if (on) {
                std::wstring q = TF(L"Only the level of {name} will be shown: nothing is recorded or worked out for it, and its battery history and statistics are deleted now. Continue?",
                                    { { L"name", EntryName(k) } });
                if (!ConfirmAlert(q)) return;
                ClearMeasurements(k);
            }
            device_prefs::Get(k).batteryOnly = on;
            PrefsChanged();
        }];
        [self addItemTo:sub title:ToNS(T(L"Reset measurements...")) checked:NO enabled:YES block:^(id) {
            std::wstring q = TF(L"Delete the battery history and statistics of {name}? Measuring starts again from now.",
                                { { L"name", EntryName(k) } });
            if (!ConfirmAlert(q)) return;
            ClearMeasurements(k);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:sub title:ToNS(T(L"Delete device...")) checked:NO enabled:YES block:^(id) {
            std::wstring q = TF(L"Forget {name}? Its battery history, statistics, name and settings are deleted. If it connects again, it shows up as a new device.",
                                { { L"name", EntryName(k) } });
            if (!ConfirmAlert(q)) return;
            for (const auto& src : JoinedTo(k)) ForgetDevice(src);
            ForgetDevice(k);
            SavePrefsIfDirty();
            [weakSelf refreshAllUI];
            UpdateStatusSnapshot();
        }];
    }

    if (!g_unsupported.empty()) {
        std::wstring title = TF(L"No battery info ({count})", { { L"count", std::to_wstring(g_unsupported.size()) } });
        NSMenuItem* unItem = [self addItemTo:root title:ToNS(title) checked:NO enabled:YES block:nil];
        NSMenu* un = [[NSMenu alloc] init];
        un.autoenablesItems = NO;
        unItem.submenu = un;
        for (const auto& u : g_unsupported) {
            DeviceStatus copy = u;
            [self addItemTo:un title:ToNS(u.name) checked:NO enabled:YES block:^(id) {
                CopyToClipboard(UnsupportedReport(copy));
                OpenUrlUtf8(kDeviceRequestUrl);
            }];
        }
        [un addItem:[NSMenuItem separatorItem]];
        [self addItemTo:un title:ToNS(T(L"Click a device to copy its info and open the request form")) checked:NO enabled:NO block:nil];
        [self addItemTo:un title:ToNS(T(L"Request support for a device...")) checked:NO enabled:YES block:^(id) {
            ui_macos::ShowRequestSupportWindow();
        }];
    }

    std::vector<std::wstring> gone = GoneDevices();
    if (gone.size() > 99) gone.resize(99);
    if (!gone.empty()) {
        NSMenuItem* fgItem = [self addItemTo:root title:ToNS(T(L"Forget a device")) checked:NO enabled:YES block:nil];
        NSMenu* fg = [[NSMenu alloc] init];
        fg.autoenablesItems = NO;
        fgItem.submenu = fg;
        for (const auto& gk : gone) {
            [self addItemTo:fg title:ToNS(KnownName(gk) + L"...") checked:NO enabled:YES block:^(id) {
                std::wstring q = TF(L"Forget {name}? Its battery history, statistics, name and settings are deleted. If it connects again, it shows up as a new device.",
                                    { { L"name", EntryName(gk) } });
                if (!ConfirmAlert(q)) return;
                for (const auto& src : JoinedTo(gk)) ForgetDevice(src);
                ForgetDevice(gk);
                SavePrefsIfDirty();
                [weakSelf refreshAllUI];
            }];
        }
    }

    if (!all.empty() || !gone.empty()) [root addItem:[NSMenuItem separatorItem]];

    [self addItemTo:root title:ToNS(T(L"Record battery history")) checked:g_recordHistory enabled:YES block:^(id) {
        g_recordHistory = !g_recordHistory;
        macos_prefs::SetBool("RecordBatteryHistory", g_recordHistory);
        [weakSelf refreshAllUI];
    }];

    // Warn when...
    {
        NSMenuItem* warnItem = [self addItemTo:root title:ToNS(T(L"Warn when...")) checked:NO enabled:YES block:nil];
        NSMenu* warn = [[NSMenu alloc] init];
        warn.autoenablesItems = NO;
        warnItem.submenu = warn;

        NSMenuItem* limItem = [self addItemTo:warn title:ToNS(T(L"Notify when charged to (saves the battery)")) checked:NO enabled:YES block:nil];
        NSMenu* lim = [[NSMenu alloc] init];
        lim.autoenablesItems = NO;
        limItem.submenu = lim;
        [self addItemTo:lim title:ToNS(T(L"Off")) checked:(g_chargeLimit == 0) enabled:YES block:^(id) {
            g_chargeLimit = 0;
            macos_prefs::SetInt("ChargeLimitAlert", 0);
            for (auto& [k, e] : g_entries) e.limitWarned = false;
        }];
        [lim addItem:[NSMenuItem separatorItem]];
        for (int i = 0; i < alerts::kChargeLimitCount; ++i) {
            int l = alerts::kChargeLimits[i];
            [self addItemTo:lim
                      title:[NSString stringWithFormat:@"%d%%", l]
                    checked:(g_chargeLimit == l)
                    enabled:YES
                      block:^(id) {
                g_chargeLimit = l;
                macos_prefs::SetInt("ChargeLimitAlert", l);
                for (auto& [k, e] : g_entries) e.limitWarned = false;
            }];
        }

        [self addItemTo:warn title:ToNS(T(L"Notify when fully charged")) checked:g_chargedAlert enabled:YES block:^(id) {
            g_chargedAlert = !g_chargedAlert;
            macos_prefs::SetBool("ChargedAlert", g_chargedAlert);
        }];
        [warn addItem:[NSMenuItem separatorItem]];
        [self addItemTo:warn title:ToNS(T(L"Warn again at 10% and 5%")) checked:g_tieredAlerts enabled:YES block:^(id) {
            g_tieredAlerts = !g_tieredAlerts;
            macos_prefs::SetBool("TieredAlerts", g_tieredAlerts);
        }];
        [self addItemTo:warn
                  title:ToNS(T(L"Warn when a battery won't last the day"))
                checked:g_shortRuntimeAlert
                enabled:g_recordHistory
                  block:^(id) {
            g_shortRuntimeAlert = !g_shortRuntimeAlert;
            macos_prefs::SetBool("ShortRuntimeAlert", g_shortRuntimeAlert);
        }];
    }

    // Battery tracking
    {
        NSMenuItem* trkItem = [self addItemTo:root title:ToNS(T(L"Battery tracking")) checked:NO enabled:YES block:nil];
        NSMenu* trk = [[NSMenu alloc] init];
        trk.autoenablesItems = NO;
        trkItem.submenu = trk;
        [self addItemTo:trk title:ToNS(T(L"Time since charge")) checked:g_trackSince enabled:YES block:^(id) {
            g_trackSince = !g_trackSince;
            macos_prefs::SetBool("TrackSinceCharge", g_trackSince);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:trk title:ToNS(T(L"Awake time (rough)")) checked:g_trackAwake enabled:YES block:^(id) {
            g_trackAwake = !g_trackAwake;
            macos_prefs::SetBool("TrackAwakeTime", g_trackAwake);
            [weakSelf refreshAllUI];
        }];
    }

    // Disconnect idle Bluetooth controllers
    {
        NSMenuItem* idleItem = [self addItemTo:root
                                         title:ToNS(T(L"Disconnect idle Bluetooth controllers"))
                                       checked:(g_idleMinutes != 0)
                                       enabled:YES
                                         block:nil];
        NSMenu* idleMenu = [[NSMenu alloc] init];
        idleMenu.autoenablesItems = NO;
        idleItem.submenu = idleMenu;
        [self addItemTo:idleMenu title:ToNS(T(L"Off")) checked:(g_idleMinutes == 0) enabled:YES block:^(id) {
            g_idleMinutes = 0;
            macos_prefs::SetInt("IdleControllerDisconnectMinutes", 0);
            UpdateIdleTargets();
        }];
        [idleMenu addItem:[NSMenuItem separatorItem]];
        for (int mins : controller_idle::kIntervals) {
            std::wstring lbl = TF(L"After {minutes} minutes without input", { { L"minutes", std::to_wstring(mins) } });
            [self addItemTo:idleMenu title:ToNS(lbl) checked:(g_idleMinutes == mins) enabled:YES block:^(id) {
                g_idleMinutes = mins;
                macos_prefs::SetInt("IdleControllerDisconnectMinutes", mins);
                UpdateIdleTargets();
            }];
        }
        [idleMenu addItem:[NSMenuItem separatorItem]];
        [self addItemTo:idleMenu
                  title:ToNS(T(L"They stay paired: press the home button to reconnect"))
                checked:NO
                enabled:NO
                  block:nil];
    }

    [root addItem:[NSMenuItem separatorItem]];

    // Display settings
    {
        NSMenuItem* dispItem = [self addItemTo:root title:ToNS(T(L"Display settings")) checked:NO enabled:YES block:nil];
        NSMenu* disp = [[NSMenu alloc] init];
        disp.autoenablesItems = NO;
        dispItem.submenu = disp;

        NSMenuItem* styleItem = [self addItemTo:disp title:ToNS(T(L"Battery style")) checked:NO enabled:YES block:nil];
        NSMenu* styleMenu = [[NSMenu alloc] init];
        styleMenu.autoenablesItems = NO;
        styleItem.submenu = styleMenu;

        auto addStripStyle = [&](const wchar_t* title, ui_macos::StripStyle st) {
            [self addItemTo:styleMenu
                      title:ToNS(T(title))
                    checked:(g_wantWidget && g_stripStyle == st)
                    enabled:YES
                      block:^(id) {
                g_wantWidget = true;
                g_stripStyle = st;
                macos_prefs::SetBool("TaskbarWidget", true);
                macos_prefs::SetInt("WidgetStyle", (int)st);
                [weakSelf refreshAllUI];
            }];
        };
        addStripStyle(L"Icon", ui_macos::StripStyle::Icon);
        addStripStyle(L"Icon (compact, percentage)", ui_macos::StripStyle::CompactPercent);
        addStripStyle(L"Icon (compact, bar)", ui_macos::StripStyle::CompactBar);
        addStripStyle(L"Ring", ui_macos::StripStyle::Ring);
        [self addItemTo:styleMenu
                  title:ToNS(T(L"Menu bar (device icon)"))
                checked:(!g_wantWidget && g_trayDeviceIcons)
                enabled:YES
                  block:^(id) {
            g_wantWidget = false;
            g_trayDeviceIcons = true;
            macos_prefs::SetBool("TaskbarWidget", false);
            macos_prefs::SetBool("TrayDeviceIcons", true);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:styleMenu
                  title:ToNS(T(L"Menu bar (battery percentage)"))
                checked:(!g_wantWidget && !g_trayDeviceIcons)
                enabled:YES
                  block:^(id) {
            g_wantWidget = false;
            g_trayDeviceIcons = false;
            macos_prefs::SetBool("TaskbarWidget", false);
            macos_prefs::SetBool("TrayDeviceIcons", false);
            [weakSelf refreshAllUI];
        }];

        [disp addItem:[NSMenuItem separatorItem]];
        [self addItemTo:disp title:ToNS(T(L"Floating desktop widget")) checked:g_floatingWidget enabled:YES block:^(id) {
            g_floatingWidget = !g_floatingWidget;
            macos_prefs::SetBool("FloatingWidget", g_floatingWidget);
            ui_macos::ShowFloatingWidget(g_floatingWidget);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp title:ToNS(T(L"Show percent sign (%)")) checked:g_showPercentSign enabled:YES block:^(id) {
            g_showPercentSign = !g_showPercentSign;
            macos_prefs::SetBool("ShowPercentSign", g_showPercentSign);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp title:ToNS(T(L"Animate charging devices")) checked:g_animateCharging enabled:YES block:^(id) {
            g_animateCharging = !g_animateCharging;
            macos_prefs::SetBool("AnimateCharging", g_animateCharging);
            [weakSelf updateAnimationTimer];
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp title:ToNS(T(L"Show connection icons (2.4 GHz, Bluetooth, USB)")) checked:g_connectionIcons enabled:YES block:^(id) {
            g_connectionIcons = !g_connectionIcons;
            macos_prefs::SetBool("ConnectionIcons", g_connectionIcons);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp
                  title:ToNS(T(L"Show the last 24 hours in the card"))
                checked:g_hoverChart
                enabled:g_recordHistory
                  block:^(id) {
            g_hoverChart = !g_hoverChart;
            macos_prefs::SetBool("HoverCardChart", g_hoverChart);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp
                  title:ToNS(T(L"Show estimated time instead of % (when available)"))
                checked:g_runtimeWidget
                enabled:YES
                  block:^(id) {
            g_runtimeWidget = !g_runtimeWidget;
            macos_prefs::SetBool("EstimatedRuntimeInWidget", g_runtimeWidget);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp
                  title:ToNS(T(L"Brand colors (Razer green, Logitech blue, ...)"))
                checked:g_brandColors
                enabled:YES
                  block:^(id) {
            g_brandColors = !g_brandColors;
            macos_prefs::SetBool("BrandColors", g_brandColors);
            [weakSelf refreshAllUI];
        }];
        [disp addItem:[NSMenuItem separatorItem]];
        [self addItemTo:disp title:ToNS(T(L"Hide last known / asleep devices")) checked:g_hideLastKnown enabled:YES block:^(id) {
            g_hideLastKnown = !g_hideLastKnown;
            macos_prefs::SetBool("HideLastKnownDevices", g_hideLastKnown);
            [weakSelf refreshAllUI];
            UpdateStatusSnapshot();
        }];
        [self addItemTo:disp
                  title:ToNS(T(L"Keep last known battery for mice"))
                checked:g_keepMouseLastKnown
                enabled:g_hideLastKnown
                  block:^(id) {
            g_keepMouseLastKnown = !g_keepMouseLastKnown;
            macos_prefs::SetBool("KeepMouseLastKnown", g_keepMouseLastKnown);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp title:ToNS(T(L"Show disconnected devices")) checked:g_showDisconnectedDevices enabled:YES block:^(id) {
            g_showDisconnectedDevices = !g_showDisconnectedDevices;
            macos_prefs::SetBool("ShowDisconnectedDevices", g_showDisconnectedDevices);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp title:ToNS(T(L"Dim sleeping devices")) checked:g_dimSleeping enabled:YES block:^(id) {
            g_dimSleeping = !g_dimSleeping;
            macos_prefs::SetBool("DimSleepingDevices", g_dimSleeping);
            [weakSelf refreshAllUI];
        }];
        [self addItemTo:disp
                  title:ToNS(T(L"Show time to empty in the menu and tooltips"))
                checked:g_trackEmpty
                enabled:g_recordHistory
                  block:^(id) {
            g_trackEmpty = !g_trackEmpty;
            macos_prefs::SetBool("TrackTimeToEmpty", g_trackEmpty);
            [weakSelf refreshAllUI];
        }];
        [disp addItem:[NSMenuItem separatorItem]];
        [self addItemTo:disp title:ToNS(T(L"Show what is playing")) checked:g_nowPlayingEnabled enabled:YES block:^(id) {
            g_nowPlayingEnabled = !g_nowPlayingEnabled;
            macos_prefs::SetBool("NowPlayingPanel", g_nowPlayingEnabled);
            [weakSelf refreshAllUI];
        }];
    }

    [root addItem:[NSMenuItem separatorItem]];

    // Language
    {
        i18n::Init();
        auto languages = i18n::Available();
        if (languages.size() > 64) languages.resize(64);
        NSMenuItem* langItem = [self addItemTo:root title:ToNS(T(L"Language")) checked:NO enabled:YES block:nil];
        NSMenu* langMenu = [[NSMenu alloc] init];
        langMenu.autoenablesItems = NO;
        langItem.submenu = langMenu;
        std::wstring choice = i18n::Choice();
        [self addItemTo:langMenu title:ToNS(T(L"Automatic (system language)")) checked:choice.empty() enabled:YES block:^(id) {
            i18n::SetChoice(L"");
            [weakSelf refreshAllUI];
        }];
        [langMenu addItem:[NSMenuItem separatorItem]];
        for (const auto& l : languages) {
            std::wstring code = l.code;
            bool match = (!choice.empty() && ::_wcsicmp(choice.c_str(), code.c_str()) == 0);
            [self addItemTo:langMenu title:ToNS(l.name) checked:match enabled:YES block:^(id) {
                i18n::SetChoice(code);
                [weakSelf refreshAllUI];
            }];
        }
        [langMenu addItem:[NSMenuItem separatorItem]];
        [self addItemTo:langMenu title:ToNS(T(L"Add your own language...")) checked:NO enabled:YES block:^(id) {
            i18n::OpenUserFolder();
        }];
    }

    // Check battery every
    {
        NSMenuItem* pollItem = [self addItemTo:root title:ToNS(T(L"Check battery every")) checked:NO enabled:YES block:nil];
        NSMenu* pollMenu = [[NSMenu alloc] init];
        pollMenu.autoenablesItems = NO;
        pollItem.submenu = pollMenu;
        uint32_t curSec = g_pollIntervalMs.load() / 1000;
        for (uint32_t s : kPollSecondsChoices) {
            std::wstring lbl = s < 60 ? TF(L"{seconds} s", { { L"seconds", std::to_wstring(s) } })
                                      : TF(L"{minutes} min", { { L"minutes", std::to_wstring(s / 60) } });
            [self addItemTo:pollMenu title:ToNS(lbl) checked:(curSec == s) enabled:YES block:^(id) {
                g_pollIntervalMs = s * 1000;
                macos_prefs::SetInt("PollIntervalSeconds", (int)s);
                RequestRefresh();
            }];
        }
        [pollMenu addItem:[NSMenuItem separatorItem]];
        [self addItemTo:pollMenu
                  title:ToNS(T(L"Pause while the Mac is idle (lets the screen turn off)"))
                checked:g_idleAwarePolling.load()
                enabled:YES
                  block:^(id) {
            bool on = !g_idleAwarePolling.load();
            g_idleAwarePolling = on;
            macos_prefs::SetBool("IdleAwarePolling", on);
            UpdateEventSources();
            RequestRefresh();
        }];
    }

    // Default battery alert
    {
        NSMenuItem* defItem = [self addItemTo:root title:ToNS(T(L"Default battery alert")) checked:NO enabled:YES block:nil];
        NSMenu* defMenu = [[NSMenu alloc] init];
        defMenu.autoenablesItems = NO;
        defItem.submenu = defMenu;
        [self addItemTo:defMenu title:ToNS(T(L"Off")) checked:(g_defaultThreshold == alerts::kDisabled) enabled:YES block:^(id) {
            g_defaultThreshold = alerts::kDisabled;
            macos_prefs::SetInt("DefaultAlertThreshold", alerts::kDisabled);
            for (const auto& [k, e] : g_entries) {
                if (alerts::OverrideFor(g_alertOverrides, k) == alerts::kUseDefault) RearmLowAlert(k);
            }
            RequestRefresh();
        }];
        [defMenu addItem:[NSMenuItem separatorItem]];
        for (int i = 0; i < alerts::kThresholdCount; ++i) {
            int thr = alerts::kThresholds[i];
            [self addItemTo:defMenu
                      title:[NSString stringWithFormat:@"%d%%", thr]
                    checked:(g_defaultThreshold == thr)
                    enabled:YES
                      block:^(id) {
                g_defaultThreshold = thr;
                macos_prefs::SetInt("DefaultAlertThreshold", thr);
                for (const auto& [k, e] : g_entries) {
                    if (alerts::OverrideFor(g_alertOverrides, k) == alerts::kUseDefault) RearmLowAlert(k);
                }
                RequestRefresh();
            }];
        }
        [defMenu addItem:[NSMenuItem separatorItem]];
        [self addItemTo:defMenu
                  title:ToNS(T(L"Use this level for all devices"))
                checked:NO
                enabled:!g_alertOverrides.empty()
                  block:^(id) {
            std::map<std::wstring, int> dropped;
            dropped.swap(g_alertOverrides);
            SaveAlertThresholds();
            for (const auto& [k, thr] : dropped) RearmLowAlert(k);
            RequestRefresh();
        }];
    }

    [self addItemTo:root
              title:ToNS(T(L"Clear all battery history"))
            checked:NO
            enabled:!battery_history::GetStore().samples.empty()
              block:^(id) {
        if (!ConfirmAlert(T(L"Clear the battery history of every device? This cannot be undone."))) return;
        battery_history::ClearAll();
        [weakSelf refreshAllUI];
        ui_macos::RefreshHistoryWindowIfOpen();
    }];

    // Microphone and headset mute
    {
        NSMenuItem* micMenuItem = [self addItemTo:root title:ToNS(T(L"Microphone and headset mute")) checked:NO enabled:YES block:nil];
        NSMenu* micMenu = [[NSMenu alloc] init];
        micMenu.autoenablesItems = NO;
        micMenuItem.submenu = micMenu;

        auto firstIdx = [](hotkeys::Action a) -> int {
            for (size_t i = 0; i < g_bindings.size(); ++i)
                if (g_bindings[i].action == a) return (int)i;
            return -1;
        };
        auto shortcutKeys = [&](hotkeys::Action a) {
            int i = firstIdx(a);
            return hotkeys_macos::MacComboText(i >= 0 ? g_bindings[(size_t)i].combo : hotkeys::DefaultCombo(a));
        };
        auto toggleMuteShortcut = [&](hotkeys::Action a) {
            int i = firstIdx(a);
            if (i < 0) {
                hotkeys::Binding b;
                b.action = a;
                b.combo = hotkeys::DefaultCombo(a);
                b.enabled = false;
                g_bindings.push_back(b);
                i = (int)g_bindings.size() - 1;
            }
            g_bindings[(size_t)i].enabled = !g_bindings[(size_t)i].enabled;
            SaveBindings();
            ApplyHotkeys(true);
        };

        int micIdx = firstIdx(hotkeys::Action::MicMute);
        int deafIdx = firstIdx(hotkeys::Action::Deafen);
        [self addItemTo:micMenu
                  title:ToNS(TF(L"Mute or unmute the microphone ({keys})", { { L"keys", shortcutKeys(hotkeys::Action::MicMute) } }))
                checked:(micIdx >= 0 && g_bindings[(size_t)micIdx].enabled)
                enabled:YES
                  block:^(id) { toggleMuteShortcut(hotkeys::Action::MicMute); }];
        [self addItemTo:micMenu
                  title:ToNS(TF(L"Mute or unmute the headset sound ({keys})", { { L"keys", shortcutKeys(hotkeys::Action::Deafen) } }))
                checked:(deafIdx >= 0 && g_bindings[(size_t)deafIdx].enabled)
                enabled:YES
                  block:^(id) { toggleMuteShortcut(hotkeys::Action::Deafen); }];

        if (int sw = firstIdx(hotkeys::Action::SwitchOutput); sw >= 0) {
            std::wstring now = audio_mute::DeviceName(audio_mute::DefaultId(audio_mute::Flow::Render));
            std::wstring keys = hotkeys_macos::MacComboText(g_bindings[(size_t)sw].combo);
            std::wstring lbl = now.empty()
                ? std::wstring(T(L"Switch output device")) + L" (" + keys + L")"
                : TF(L"Output: {device} (switch: {keys})", { { L"device", now }, { L"keys", keys } });
            hotkeys::Binding b = g_bindings[(size_t)sw];
            [self addItemTo:micMenu title:ToNS(lbl) checked:NO enabled:YES block:^(id) {
                SwitchAudioDevice(b);
            }];
        }
        [micMenu addItem:[NSMenuItem separatorItem]];
        [self addItemTo:micMenu
                  title:ToNS(T(L"Show the microphone state next to the devices"))
                checked:g_micInStrip
                enabled:YES
                  block:^(id) {
            g_micInStrip = !g_micInStrip;
            macos_prefs::SetBool("MicInWidget", g_micInStrip);
            [weakSelf updateMicWatch];
            [weakSelf refreshMic];
        }];
        [self addItemTo:micMenu
                  title:ToNS(T(L"Show the microphone state in the menu bar"))
                checked:g_micIcon
                enabled:YES
                  block:^(id) {
            g_micIcon = !g_micIcon;
            macos_prefs::SetBool("MicTrayIcon", g_micIcon);
            [weakSelf updateMicWatch];
            [weakSelf refreshMic];
        }];
    }

    // Note: "Headset controls (HeadsetControl)" is intentionally omitted on macOS (SPEC.md).

    [self addItemTo:root title:ToNS(T(L"Volume mixer...")) checked:NO enabled:YES block:^(id) {
        BatteryHubAppDelegate* s = weakSelf;
        if (s && s.mixerItem) ui_macos::ToggleVolumeMixer(s.mixerItem);
        else ui_macos::ToggleVolumeMixerStandalone();
    }];
    [self addItemTo:root title:ToNS(T(L"Show a volume mixer icon in the menu bar")) checked:g_mixerIcon enabled:YES block:^(id) {
        g_mixerIcon = !g_mixerIcon;
        macos_prefs::SetBool("MixerTrayIcon", g_mixerIcon);
        [weakSelf refreshAllUI];
    }];
    [self addItemTo:root title:ToNS(T(L"Keyboard shortcuts...")) checked:NO enabled:YES block:^(id) {
        hotkeys_macos::UnregisterAll();
        std::vector<hotkeys_macos::AudioDeviceInfo> audioDevs;
        for (const auto& d : audio_mute::ListDevices()) {
            audioDevs.push_back({ d.id, d.name, d.capture });
        }
        hotkeys_macos::ShowShortcutsWindow(
            g_bindings,
            audioDevs,
            ^(const std::vector<hotkeys::Binding>& updated) {
                g_bindings = updated;
                SaveBindings();
                ApplyHotkeys(true);
            },
            ^{
                ApplyHotkeys(false);
            });
    }];
    [self addItemTo:root title:ToNS(T(L"Device dashboard...")) checked:NO enabled:YES block:^(id) {
        OpenDashboardFor(L"");
    }];
    [self addItemTo:root title:ToNS(T(L"Refresh now")) checked:NO enabled:YES block:^(id) {
        RequestRefresh();
    }];
    [self addItemTo:root title:ToNS(T(L"Start at login")) checked:AutostartEnabled() enabled:YES block:^(id) {
        SetAutostart(!AutostartEnabled());
    }];
    [self addItemTo:root title:ToNS(T(L"Request support for a device...")) checked:NO enabled:YES block:^(id) {
        ui_macos::ShowRequestSupportWindow();
    }];
    [self addItemTo:root title:ToNS(T(L"Report a bug...")) checked:NO enabled:YES block:^(id) {
        std::vector<DeviceStatus> devices;
        for (const auto& [k, e] : g_entries) devices.push_back(e.st);
        std::vector<std::wstring> unsupported;
        for (const auto& s : g_unsupported) unsupported.push_back(s.name);
        ui_macos::ShowReportBugWindow(devices, unsupported);
    }];
    [self addItemTo:root
              title:ToNS(T(L"Try to read unknown devices (experimental)"))
            checked:g_autoDetect
            enabled:YES
              block:^(id) {
        g_autoDetect = !g_autoDetect;
        macos_prefs::SetBool("AutoDetect", g_autoDetect);
        SetAutoDetectEnabled(g_autoDetect);
        RequestRefresh();
    }];
    [self addItemTo:root title:ToNS(T(L"Support the project...")) checked:NO enabled:YES block:^(id) {
        OpenUrlUtf8(kSponsorsUrl);
    }];

    [root addItem:[NSMenuItem separatorItem]];
    std::wstring verLabel = TF(L"Current version: {version}", { { L"version", appversion::wide } });
    [self addItemTo:root title:ToNS(verLabel) checked:NO enabled:NO block:nil];

    std::wstring updLabel = g_updateChecking
        ? T(L"Checking for updates...")
        : !g_knownUpdate.tag.empty()
            ? TF(L"Update available: {version}...", { { L"version", Utf8ToWide(g_knownUpdate.tag) } })
            : g_updateError.empty()
                ? T(L"Check for updates...")
                : T(L"Update check failed - try again...");
    [self addItemTo:root title:ToNS(updLabel) checked:NO enabled:!g_updateChecking block:^(id) {
        StartUpdateCheck(true);
    }];
    [self addItemTo:root title:ToNS(T(L"Install another version...")) checked:NO enabled:YES block:^(id) {
        OpenUrlUtf8(kReleasesUrl);
    }];
    [self addItemTo:root
              title:ToNS(T(L"Automatically check for updates"))
            checked:(g_autoUpdate && appversion::official)
            enabled:appversion::official
              block:^(id) {
        if (!appversion::official) return;
        g_autoUpdate = !g_autoUpdate;
        macos_prefs::SetBool("AutoCheckUpdates", g_autoUpdate);
    }];

    [root addItem:[NSMenuItem separatorItem]];
    [self addItemTo:root title:ToNS(T(L"Quit BatteryHub")) checked:NO enabled:YES block:^(id) {
        [NSApp terminate:nil];
    }];

    return root;
}

- (void)popMainMenuFromButton:(NSStatusBarButton*)button {
    NSMenu* menu = [self buildMainMenu];
    if (button) {
        [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, button.bounds.size.height + 4) inView:button];
    } else {
        NSPoint pt = [NSEvent mouseLocation];
        [menu popUpMenuPositioningItem:nil atLocation:pt inView:nil];
    }
}

- (void)stripClicked:(id)sender {
    (void)sender;
    NSEvent* ev = NSApp.currentEvent;
    if (ev && (ev.modifierFlags & NSEventModifierFlagOption)) {
        auto shown = OrderedEntries(true);
        if (!shown.empty()) {
            OpenHistoryFor(shown[0]->st.key);
            return;
        }
    }
    [self popMainMenuFromButton:self.stripItem.button];
}

- (void)placeholderClicked:(id)sender {
    (void)sender;
    [self popMainMenuFromButton:self.placeholderItem.button];
}

- (void)deviceItemClicked:(id)sender {
    NSStatusBarButton* btn = [sender isKindOfClass:[NSStatusBarButton class]] ? (NSStatusBarButton*)sender : nil;
    NSEvent* ev = NSApp.currentEvent;
    if (ev && (ev.modifierFlags & NSEventModifierFlagOption) && btn && [btn.cell isKindOfClass:[NSCell class]]) {
        StatusItemTag* tag = nil;
        for (NSStatusItem* item in self.deviceItems) {
            if (item.button == btn) {
                tag = item.button.cell.representedObject;
                break;
            }
        }
        if (tag && !tag.key.empty()) {
            OpenHistoryFor(tag.key);
            return;
        }
    }
    [self popMainMenuFromButton:btn];
}

- (void)micItemClicked:(id)sender {
    (void)sender;
    NSEvent* ev = NSApp.currentEvent;
    if (ev && ev.type == NSEventTypeRightMouseUp) {
        [self popMainMenuFromButton:self.micItem.button];
        return;
    }
    audio_mute::Toggle(audio_mute::Flow::Capture);
    [self refreshMic];
}

- (void)mixerItemClicked:(id)sender {
    (void)sender;
    NSEvent* ev = NSApp.currentEvent;
    if (ev && ev.type == NSEventTypeRightMouseUp) {
        [self popMainMenuFromButton:self.mixerItem.button];
        return;
    }
    if (ev && ev.type == NSEventTypeOtherMouseUp) {
        audio_mute::SetMasterMute(!audio_mute::MasterMuted());
        [self refreshMixerItem];
        ui_macos::RefreshVolumeMixerIfOpen();
        return;
    }
    ui_macos::ToggleVolumeMixer(self.mixerItem);
}

- (void)nowPlayingItemClicked:(id)sender {
    (void)sender;
    NSEvent* ev = NSApp.currentEvent;
    if (ev && ev.type == NSEventTypeRightMouseUp) {
        [self popMainMenuFromButton:self.nowPlayingItem.button];
        return;
    }
    now_playing::SendPlayPause();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self refreshNowPlayingItem];
    });
}

- (void)refreshStatusItems {
    bool isDark = ui_macos::IsDarkMenuBar();
    std::wstring summary;
    std::vector<ui_macos::StripItem> stripItems = BuildStripItems(&summary);

    if (g_wantWidget) {
        // Remove individual device icons
        if (self.deviceItems) {
            for (NSStatusItem* it in self.deviceItems) {
                [[NSStatusBar systemStatusBar] removeStatusItem:it];
            }
            [self.deviceItems removeAllObjects];
        }
        if (self.placeholderItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:self.placeholderItem];
            self.placeholderItem = nil;
        }
        if (!self.stripItem) {
            self.stripItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
            self.stripItem.button.target = self;
            self.stripItem.button.action = @selector(stripClicked:);
            [self.stripItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
        }
        self.stripItem.button.image = ui_macos::RenderStripImage(
            stripItems, g_stripStyle, g_showPercentSign, g_connectionIcons,
            g_animateCharging, _animPhase, g_brandColors, isDark);
        self.stripItem.button.toolTip = ToNS(summary);
    } else {
        // Individual NSStatusItem per device
        if (self.stripItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:self.stripItem];
            self.stripItem = nil;
        }
        if (!self.deviceItems) self.deviceItems = [NSMutableArray array];
        for (NSStatusItem* it in self.deviceItems) {
            [[NSStatusBar systemStatusBar] removeStatusItem:it];
        }
        [self.deviceItems removeAllObjects];

        std::vector<TrayEntry*> shown = OrderedEntries(true);
        if (shown.empty()) {
            if (!self.placeholderItem) {
                self.placeholderItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
                self.placeholderItem.button.target = self;
                self.placeholderItem.button.action = @selector(placeholderClicked:);
                [self.placeholderItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
            }
            self.placeholderItem.button.image = ui_macos::RenderPlaceholderStatusImage(isDark);
            self.placeholderItem.button.toolTip = [NSString stringWithFormat:@"BatteryHub\n%@",
                                                   ToNS(T(L"No devices with battery info found"))];
        } else {
            if (self.placeholderItem) {
                [[NSStatusBar systemStatusBar] removeStatusItem:self.placeholderItem];
                self.placeholderItem = nil;
            }
            for (size_t i = 0; i < shown.size() && i < stripItems.size(); ++i) {
                TrayEntry* e = shown[i];
                const auto& si = stripItems[i];
                NSStatusItem* item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
                item.button.target = self;
                item.button.action = @selector(deviceItemClicked:);
                [item.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
                StatusItemTag* tag = [[StatusItemTag alloc] init];
                tag.key = e->st.key;
                item.button.cell.representedObject = tag;
                item.button.image = ui_macos::RenderDeviceStatusImage(
                    si, g_trayDeviceIcons, g_brandColors, isDark, device_prefs::WarnLevel(e->st.key));
                item.button.toolTip = [NSString stringWithFormat:@"%@\n%@", ToNS(DisplayName(*e)), ToNS(StatusText(*e))];
                [self.deviceItems addObject:item];
            }
        }
    }

    if (g_floatingWidget) {
        now_playing::TrackInfo np = g_nowPlayingEnabled ? now_playing::GetNowPlaying() : now_playing::TrackInfo{};
        ui_macos::ShowFloatingWidget(true);
        ui_macos::UpdateFloatingWidget(stripItems, g_stripStyle, g_showPercentSign, g_connectionIcons,
                                       g_animateCharging, _animPhase, g_brandColors, g_hoverChart,
                                       g_nowPlayingEnabled, np.app, np.playing);
    } else {
        ui_macos::ShowFloatingWidget(false);
    }
}

- (void)refreshMicItem {
    if (!g_micIcon) {
        if (self.micItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:self.micItem];
            self.micItem = nil;
        }
        return;
    }
    if (!self.micItem) {
        self.micItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        self.micItem.button.target = self;
        self.micItem.button.action = @selector(micItemClicked:);
        [self.micItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }
    bool isDark = ui_macos::IsDarkMenuBar();
    self.micItem.button.image = ui_macos::RenderMicStatusImage(g_micState, isDark);
    std::wstring tip = g_micState > 0 ? T(L"Microphone muted (click to unmute)")
                     : g_micState == 0 ? T(L"Microphone on (click to mute)")
                                       : T(L"No microphone found");
    self.micItem.button.toolTip = ToNS(tip);
}

- (void)refreshMixerItem {
    if (!g_mixerIcon) {
        if (self.mixerItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:self.mixerItem];
            self.mixerItem = nil;
        }
        return;
    }
    if (!self.mixerItem) {
        self.mixerItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        self.mixerItem.button.target = self;
        self.mixerItem.button.action = @selector(mixerItemClicked:);
        [self.mixerItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp | NSEventMaskOtherMouseUp)];
    }
    bool isDark = ui_macos::IsDarkMenuBar();
    std::wstring defId = audio_mute::DefaultId(audio_mute::Flow::Render);
    bool present = !defId.empty();
    float vol = present ? audio_mute::MasterVolume() : 0.0f;
    bool muted = present ? audio_mute::MasterMuted() : false;
    int pct = app_volume::ToPercent(vol);
    self.mixerItem.button.image = ui_macos::RenderMixerStatusImage(present, pct, muted, isDark);
    std::wstring name = present ? audio_mute::DeviceName(defId) : T(L"No playback device found");
    if (!present) {
        self.mixerItem.button.toolTip = ToNS(name);
    } else if (muted) {
        self.mixerItem.button.toolTip = ToNS(TF(L"{app}: muted", { { L"app", name } }));
    } else {
        self.mixerItem.button.toolTip = ToNS(TF(L"{app} volume: {percent}%", {
            { L"app", name }, { L"percent", std::to_wstring(pct) }
        }));
    }
}

- (void)refreshNowPlayingItem {
    if (!g_nowPlayingEnabled) {
        if (self.nowPlayingItem) {
            [[NSStatusBar systemStatusBar] removeStatusItem:self.nowPlayingItem];
            self.nowPlayingItem = nil;
        }
        return;
    }
    now_playing::TrackInfo np = now_playing::GetNowPlaying();
    if (!self.nowPlayingItem) {
        self.nowPlayingItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
        self.nowPlayingItem.button.target = self;
        self.nowPlayingItem.button.action = @selector(nowPlayingItemClicked:);
        [self.nowPlayingItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    }
    bool isDark = ui_macos::IsDarkMenuBar();
    self.nowPlayingItem.button.image = ui_macos::RenderNowPlayingStatusImage(np.app, np.playing, isDark);
    self.nowPlayingItem.button.toolTip = np.app.empty() ? ToNS(T(L"Now Playing")) : ToNS(np.app);
}

- (void)refreshAllUI {
    [self refreshStatusItems];
    [self refreshMicItem];
    [self refreshMixerItem];
    [self refreshNowPlayingItem];
}

- (void)refreshMic {
    g_micState = (g_micIcon || g_micInStrip) ? audio_mute::GetMute(audio_mute::Flow::Capture) : -1;
    [self refreshMicItem];
    [self refreshStatusItems];
}

- (void)updateMicWatch {
    if (g_micIcon || g_micInStrip) {
        audio_mute::Watch([](bool deviceChanged) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (deviceChanged) audio_mute::Rebind();
                if (g_delegate) [g_delegate refreshMic];
            });
        });
    } else {
        audio_mute::Unwatch();
    }
}

- (void)updateAnimationTimer {
    if (g_animateCharging) {
        if (!self.animTimer) {
            __weak BatteryHubAppDelegate* weakSelf = self;
            self.animTimer = [NSTimer scheduledTimerWithTimeInterval:0.65
                                                             repeats:YES
                                                               block:^(NSTimer*) {
                BatteryHubAppDelegate* s = weakSelf;
                if (!s) return;
                bool anyCharging = false;
                for (const auto* e : OrderedEntries(true)) {
                    if (e->st.connected && !e->st.asleep && e->st.charging && !e->st.full && e->st.percent < 100) {
                        anyCharging = true;
                        break;
                    }
                }
                if (anyCharging) {
                    s.animPhase = (s.animPhase + 1) % 4;
                    [s refreshStatusItems];
                }
            }];
        }
    } else {
        [self.animTimer invalidate];
        self.animTimer = nil;
    }
}

- (void)onPollResults:(std::vector<DeviceStatus>)results {
    OnResultsMain(results);
}

- (void)bluetoothDidConnect:(IOBluetoothUserNotification*)notif device:(IOBluetoothDevice*)dev {
    (void)notif;
    (void)dev;
    RequestMonitor(refresh_policy::Mode::Arrival, DevicesWithLevel());
    RequestRefresh(2500);
}

- (void)applicationDidFinishLaunching:(NSNotification*)notification {
    (void)notification;
    g_delegate = self;

    SetupNotifications();

    g_wantWidget = macos_prefs::GetBool("TaskbarWidget", true);
    int styleVal = macos_prefs::GetInt("WidgetStyle", 0);
    g_stripStyle = (styleVal >= 0 && styleVal <= 3) ? (ui_macos::StripStyle)styleVal : ui_macos::StripStyle::Icon;
    g_floatingWidget = macos_prefs::GetBool("FloatingWidget", false);
    g_trayDeviceIcons = macos_prefs::GetBool("TrayDeviceIcons", false);
    g_hideLastKnown = macos_prefs::GetBool("HideLastKnownDevices", false);
    g_keepMouseLastKnown = macos_prefs::GetBool("KeepMouseLastKnown", false);
    g_showDisconnectedDevices = macos_prefs::GetBool("ShowDisconnectedDevices", false);
    g_dimSleeping = macos_prefs::GetBool("DimSleepingDevices", true);
    g_recordHistory = macos_prefs::GetBool("RecordBatteryHistory", true);
    g_brandColors = macos_prefs::GetBool("BrandColors", false);
    g_showPercentSign = macos_prefs::GetBool("ShowPercentSign", true);
    g_connectionIcons = macos_prefs::GetBool("ConnectionIcons", false);
    g_animateCharging = macos_prefs::GetBool("AnimateCharging", false);
    g_hoverChart = macos_prefs::GetBool("HoverCardChart", true);
    g_runtimeWidget = macos_prefs::GetBool("EstimatedRuntimeInWidget", false);
    g_trackSince = macos_prefs::GetBool("TrackSinceCharge", false);
    g_trackAwake = macos_prefs::GetBool("TrackAwakeTime", false);
    g_trackEmpty = macos_prefs::GetBool("TrackTimeToEmpty", false);
    g_chargedAlert = macos_prefs::GetBool("ChargedAlert", true);
    g_tieredAlerts = macos_prefs::GetBool("TieredAlerts", true);
    g_shortRuntimeAlert = macos_prefs::GetBool("ShortRuntimeAlert", true);
    g_autoDetect = macos_prefs::GetBool("AutoDetect", false);
    SetAutoDetectEnabled(g_autoDetect);
    g_chargeLimit = macos_prefs::GetInt("ChargeLimitAlert", 0);
    {
        int dt = macos_prefs::GetInt("DefaultAlertThreshold", alerts::kDefaultThreshold);
        g_defaultThreshold = alerts::ValidOverride(dt) ? dt : alerts::kDefaultThreshold;
    }
    g_idleMinutes = controller_idle::ValidInterval((uint32_t)macos_prefs::GetInt("IdleControllerDisconnectMinutes", 0));
    g_idleAwarePolling = macos_prefs::GetBool("IdleAwarePolling", false);
    g_pollIntervalMs = (uint32_t)std::clamp(macos_prefs::GetInt("PollIntervalSeconds", 60), 30, 86400) * 1000;
    g_micIcon = macos_prefs::GetBool("MicTrayIcon", false);
    g_micInStrip = macos_prefs::GetBool("MicInWidget", false);
    g_mixerIcon = macos_prefs::GetBool("MixerTrayIcon", false);
    g_nowPlayingEnabled = macos_prefs::GetBool("NowPlayingPanel", false);

    i18n::Init();
    LoadHidden();
    LoadOrder();
    LoadAliases();
    LoadAlertThresholds();
    device_prefs::Load();
    battery_history::Initialize(g_demo);
    battery_intelligence::Initialize(g_demo);
    LoadBindings();
    LoadUpdatesState();

    ui_macos::SetFloatingWidgetCallbacks(
        [](int clickId, const std::wstring& key) {
            if (clickId == 0x10000) {
                audio_mute::Toggle(audio_mute::Flow::Capture);
                if (g_delegate) [g_delegate refreshMic];
                return;
            }
            if (!key.empty()) OpenHistoryFor(key);
        },
        []() {
            if (g_delegate) [g_delegate popMainMenuFromButton:nil];
        },
        [](int mediaAction) {
            if (mediaAction == 0) now_playing::SendPrev();
            else if (mediaAction == 1) now_playing::SendPlayPause();
            else if (mediaAction == 2) now_playing::SendNext();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                if (g_delegate) [g_delegate refreshAllUI];
            });
        });

    [self updateMicWatch];
    [self refreshMic];
    [self refreshAllUI];
    [self updateAnimationTimer];
    ApplyHotkeys(true);

    // Scroll wheel on Volume Mixer status bar icon adjusts CoreAudio master volume
    __weak BatteryHubAppDelegate* weakSelf = self;
    self.scrollMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
                                                               handler:^NSEvent*(NSEvent* ev) {
        BatteryHubAppDelegate* s = weakSelf;
        if (s && g_mixerIcon && s.mixerItem && s.mixerItem.button && s.mixerItem.button.window) {
            NSPoint scrPt = [NSEvent mouseLocation];
            NSRect itemFrame = s.mixerItem.button.window.frame;
            if (NSPointInRect(scrPt, itemFrame)) {
                double dy = ev.hasPreciseScrollingDeltas ? ev.scrollingDeltaY : ev.scrollingDeltaY * 40.0;
                int delta = (int)std::lround(dy * 3.0);
                if (delta != 0) {
                    uint64_t now = GetTickCount64();
                    int base = (now - s.mixerWheelTick < 1000)
                        ? s.mixerWheelPct
                        : app_volume::ToPercent(audio_mute::MasterVolume());
                    if (now - s.mixerWheelTick >= 1000) s.mixerWheelRemainder = 0;
                    int rem = s.mixerWheelRemainder;
                    int pct = app_volume::ApplyWheel(base, delta, rem);
                    s.mixerWheelRemainder = rem;
                    s.mixerWheelTick = now;
                    s.mixerWheelPct = pct;
                    if (pct != base) audio_mute::SetMasterVolume(app_volume::ToScalar(pct));
                    if (audio_mute::MasterMuted() && pct > base) audio_mute::SetMasterMute(false);
                    [s refreshMixerItem];
                    ui_macos::RefreshVolumeMixerIfOpen();
                }
                return nil;
            }
        }
        return ev;
    }];

    // Sleep / Wake notifications
    NSNotificationCenter* wsnc = [[NSWorkspace sharedWorkspace] notificationCenter];
    [wsnc addObserverForName:NSWorkspaceWillSleepNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification*) {
        g_awakeBeforeSleep = AwakeDevices();
    }];
    [wsnc addObserverForName:NSWorkspaceDidWakeNotification
                      object:nil
                       queue:[NSOperationQueue mainQueue]
                  usingBlock:^(NSNotification*) {
        RequestMonitor(refresh_policy::Mode::Resume, std::move(g_awakeBeforeSleep));
        g_awakeBeforeSleep.clear();
        for (auto& src : g_sources) src->DevicesChanged();
        RequestRefresh(4000);
    }];

    // Bluetooth connect notifications
    @try {
        self.btConnectNotif = [IOBluetoothDevice registerForConnectNotifications:self
                                                                        selector:@selector(bluetoothDidConnect:device:)];
    } @catch (NSException*) {
    }

    // IOHIDManager hotplug watcher on main runloop
    self.hotplugHidManager = IOHIDManagerCreate(kCFAllocatorDefault, kIOHIDOptionsTypeNone);
    if (self.hotplugHidManager) {
        IOHIDManagerSetDeviceMatching(self.hotplugHidManager, nullptr);
        auto onHotplug = [](void*, IOReturn, void*, IOHIDDeviceRef) {
            RequestMonitor(refresh_policy::Mode::Arrival, DevicesWithLevel());
            for (auto& src : g_sources) src->DevicesChanged();
            RequestRefresh(2000);
        };
        IOHIDManagerRegisterDeviceMatchingCallback(self.hotplugHidManager, onHotplug, nullptr);
        IOHIDManagerRegisterDeviceRemovalCallback(self.hotplugHidManager, onHotplug, nullptr);
        IOHIDManagerScheduleWithRunLoop(self.hotplugHidManager, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
    }

    // Idle controller disconnector + HID push event listener
    if (!g_demo) {
        struct MainSink final : IRefreshSink {
            void RequestRefresh(std::uint32_t delayMs) override { ::RequestRefresh(delayMs); }
        };
        static MainSink mainSink;
        auto idle = std::make_unique<controller_idle::Disconnector>(
            [](const std::wstring& key, const std::wstring& name, int minutes) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    (void)key;
                    PostNotification(T(L"Controller disconnected"),
                                     TF(L"Disconnected {name} after {minutes} min idle",
                                        { { L"name", name }, { L"minutes", std::to_wstring(minutes) } }),
                                     true);
                });
            },
            [](const std::wstring& line) { TraceLine(line); });
        g_idleDisconnector = idle.get();
        g_sources.push_back(std::move(idle));
        for (auto& src : g_sources) src->Start(mainSink);
    }
    UpdateEventSources();

    // Automatic update timer (checked every 60s, actual network check respects updates::CheckSchedule)
    self.updateTimer = [NSTimer scheduledTimerWithTimeInterval:60.0 repeats:YES block:^(NSTimer*) {
        if (appversion::official && g_autoUpdate && !g_updateChecking && g_updateSchedule.Due(UnixNow())) {
            StartUpdateCheck(false);
        }
    }];

    g_workerThread = std::thread(WorkerLoop);

    // Handle startup window flags (--history, --report, --report-bug)
    if (g_openSupportOnStart) {
        ui_macos::ShowRequestSupportWindow();
    } else if (g_openBugOnStart) {
        ui_macos::ShowReportBugWindow(g_demo ? DemoDevices() : std::vector<DeviceStatus>{}, {});
    } else if (g_openHistoryOnStart) {
        if (g_demo) OpenHistoryFor(L"razer:demo");
        else OpenDashboardFor(L"");
    }
}

- (void)applicationWillTerminate:(NSNotification*)notification {
    (void)notification;
    if (self.scrollMonitor) {
        [NSEvent removeMonitor:self.scrollMonitor];
        self.scrollMonitor = nil;
    }
    [self.animTimer invalidate];
    self.animTimer = nil;
    [self.updateTimer invalidate];
    self.updateTimer = nil;

    if (self.btConnectNotif) {
        [(IOBluetoothUserNotification*)self.btConnectNotif unregister];
        self.btConnectNotif = nil;
    }
    if (self.hotplugHidManager) {
        IOHIDManagerUnscheduleFromRunLoop(self.hotplugHidManager, CFRunLoopGetMain(), kCFRunLoopDefaultMode);
        CFRelease(self.hotplugHidManager);
        self.hotplugHidManager = nullptr;
    }

    hotkeys_macos::UnregisterAll();
    audio_mute::Unwatch();
    for (auto& src : g_sources) src->Stop();
    g_sources.clear();
    g_hidListener = nullptr;
    g_idleDisconnector = nullptr;

    {
        std::lock_guard<std::mutex> lock(g_workerMu);
        g_workerStop = true;
        g_workerCv.notify_all();
    }
    if (g_workerThread.joinable()) g_workerThread.join();

    ShutdownDevices();
    battery_intelligence::Shutdown();
    ui_macos::CloseAllWindows();

    if (self.stripItem) { [[NSStatusBar systemStatusBar] removeStatusItem:self.stripItem]; self.stripItem = nil; }
    if (self.placeholderItem) { [[NSStatusBar systemStatusBar] removeStatusItem:self.placeholderItem]; self.placeholderItem = nil; }
    if (self.micItem) { [[NSStatusBar systemStatusBar] removeStatusItem:self.micItem]; self.micItem = nil; }
    if (self.mixerItem) { [[NSStatusBar systemStatusBar] removeStatusItem:self.mixerItem]; self.mixerItem = nil; }
    if (self.nowPlayingItem) { [[NSStatusBar systemStatusBar] removeStatusItem:self.nowPlayingItem]; self.nowPlayingItem = nil; }
    for (NSStatusItem* it in self.deviceItems) {
        [[NSStatusBar systemStatusBar] removeStatusItem:it];
    }
    [self.deviceItems removeAllObjects];

    SavePrefsIfDirty();
    if (!g_demo) DeleteStatusSnapshot();

    g_ipcStop = true;
    if (g_ipcListenFd >= 0) {
        ::shutdown(g_ipcListenFd, SHUT_RDWR);
        ::close(g_ipcListenFd);
        g_ipcListenFd = -1;
    }
    if (g_ipcThread.joinable()) g_ipcThread.join();
    std::string sockPath = SocketPath();
    if (!sockPath.empty()) ::unlink(sockPath.c_str());

    if (g_lockFd >= 0) {
        ::flock(g_lockFd, LOCK_UN);
        ::close(g_lockFd);
        g_lockFd = -1;
    }
}

@end

// ---- CLI Modes & Single-Instance IPC ------------------------------------------------------------

namespace {

int RunQuitIpc() {
    std::string lockPath = LockFilePath();
    int lfd = ::open(lockPath.c_str(), O_CREAT | O_RDWR, 0600);
    if (lfd >= 0) {
        if (::flock(lfd, LOCK_EX | LOCK_NB) == 0) {
            // No instance is holding the lock.
            ::flock(lfd, LOCK_UN);
            ::close(lfd);
            return 0;
        }
        ::close(lfd);
    }

    std::string sockPath = SocketPath();
    struct sockaddr_un addr{};
    addr.sun_family = AF_UNIX;
    if (sockPath.size() >= sizeof(addr.sun_path)) return 1;
    std::snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", sockPath.c_str());

    bool sent = false;
    for (int attempt = 0; attempt < 20; ++attempt) {
        int fd = ::socket(AF_UNIX, SOCK_STREAM, 0);
        if (fd < 0) break;
        if (::connect(fd, (struct sockaddr*)&addr, sizeof(addr)) == 0) {
            const char* cmd = "QUIT\n";
            ::send(fd, cmd, std::strlen(cmd), 0);
            char buf[32];
            struct pollfd pfd{ fd, POLLIN, 0 };
            if (::poll(&pfd, 1, 5000) > 0) {
                ::recv(fd, buf, sizeof(buf), 0);
            }
            ::close(fd);
            sent = true;
            break;
        }
        ::close(fd);
        ::usleep(50 * 1000);
    }
    if (!sent) return 1;

    // Wait until the lock file is released (up to 10 seconds).
    for (int i = 0; i < 200; ++i) {
        int fd = ::open(lockPath.c_str(), O_CREAT | O_RDWR, 0600);
        if (fd >= 0) {
            if (::flock(fd, LOCK_EX | LOCK_NB) == 0) {
                ::flock(fd, LOCK_UN);
                ::close(fd);
                return 0;
            }
            ::close(fd);
        }
        ::usleep(50 * 1000);
    }
    return 1;
}

bool AcquireLockAndStartIpc() {
    std::string lockPath = LockFilePath();
    g_lockFd = ::open(lockPath.c_str(), O_CREAT | O_RDWR, 0600);
    if (g_lockFd < 0) return false;
    if (::flock(g_lockFd, LOCK_EX | LOCK_NB) != 0) {
        ::close(g_lockFd);
        g_lockFd = -1;
        return false;
    }

    std::string sockPath = SocketPath();
    ::unlink(sockPath.c_str());
    g_ipcListenFd = ::socket(AF_UNIX, SOCK_STREAM, 0);
    if (g_ipcListenFd >= 0) {
        struct sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (sockPath.size() < sizeof(addr.sun_path)) {
            std::snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", sockPath.c_str());
            if (::bind(g_ipcListenFd, (struct sockaddr*)&addr, sizeof(addr)) == 0 && ::listen(g_ipcListenFd, 4) == 0) {
                g_ipcThread = std::thread([] {
                    while (!g_ipcStop.load()) {
                        struct pollfd pfd{ g_ipcListenFd, POLLIN, 0 };
                        int rc = ::poll(&pfd, 1, 250);
                        if (rc <= 0 || g_ipcStop.load()) continue;
                        int cfd = ::accept(g_ipcListenFd, nullptr, nullptr);
                        if (cfd < 0) continue;
                        char buf[64] = {};
                        ssize_t n = ::recv(cfd, buf, sizeof(buf) - 1, 0);
                        if (n > 0 && std::strncmp(buf, "QUIT", 4) == 0) {
                            const char* ack = "OK\n";
                            ::send(cfd, ack, std::strlen(ack), 0);
                            ::close(cfd);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                [NSApp terminate:nil];
                            });
                            break;
                        }
                        ::close(cfd);
                    }
                });
            } else {
                ::close(g_ipcListenFd);
                g_ipcListenFd = -1;
            }
        } else {
            ::close(g_ipcListenFd);
            g_ipcListenFd = -1;
        }
    }
    return true;
}

int RunEventsCli(int seconds) {
    auto writeLine = [](const std::wstring& s) {
        std::string u = WideToUtf8(s);
        std::printf("%s\n", u.c_str());
        std::fflush(stdout);
    };

    for (const HidColl& c : EnumHid()) {
        if (c.vid != 0x046D || c.page() != 0xFF00 || c.usage() != 0x0001 || c.outLen() != 7) continue;
        HidDev d;
        if (!d.Open(c)) continue;
        BYTE req[7];
        hidpp::NotificationFlagsRequest(req);
        d.Flush();
        std::wstring state = L"no answer (not a receiver?)";
        if (d.Write(std::vector<BYTE>(req, req + 7))) {
            std::vector<BYTE> r;
            for (uint64_t end = GetTickCount64() + 500; GetTickCount64() < end;) {
                std::uint32_t flags = 0;
                if (d.Read(r, 50) > 0 && hidpp::ParseNotificationFlags(r.data(), r.size(), flags)) {
                    state = (flags & hidpp::kWirelessNotifications)
                        ? L"on"
                        : L"OFF (connection events need G HUB, Options+ or Solaar to switch them on)";
                    break;
                }
            }
        }
        writeLine(L"receiver " + Hex4(c.vid) + L":" + Hex4(c.pid) + L" wireless notifications: " + state);
    }

    struct ConsoleSink final : IRefreshSink {
        std::function<void(const std::wstring&)> write;
        void RequestRefresh(std::uint32_t delayMs) override {
            write(L"  => refresh requested (in " + std::to_wstring(delayMs) + L" ms)");
        }
    } sink;
    sink.write = writeLine;

    HidEventListener listener(HidEventDecoders(), writeLine);
    if (!listener.Start(sink)) return 1;
    writeLine(L"listening for " + std::to_wstring(seconds) + L" s: switch a wireless device off and on...");
    ::sleep((unsigned)std::max(1, seconds));
    listener.Stop();
    return 0;
}

std::wstring FormatTextLine(const std::vector<DeviceStatus>& devices) {
    bool hideLast = macos_prefs::GetBool("HideLastKnownDevices", false);
    std::set<std::wstring> hidden;
    for (const auto& k : macos_prefs::GetStringList("HiddenDevices")) hidden.insert(k);
    std::vector<std::wstring> order = macos_prefs::GetStringList("DeviceOrder");

    std::vector<DeviceStatus> visible;
    for (const auto& s : devices) {
        if (hidden.count(s.key)) continue;
        if (hideLast && s.asleep) continue;
        if (!s.connected) continue;
        visible.push_back(s);
    }
    auto rank = [&](const DeviceStatus& s) {
        auto it = std::find(order.begin(), order.end(), s.key);
        return it == order.end() ? INT_MAX : (int)(it - order.begin());
    };
    std::stable_sort(visible.begin(), visible.end(), [&](const DeviceStatus& a, const DeviceStatus& b) {
        int ra = rank(a), rb = rank(b);
        if (ra != rb) return ra < rb;
        return a.name < b.name;
    });

    std::wstring out;
    for (const auto& s : visible) {
        if (!out.empty()) out += L"  ";
        out += s.name + L": ";
        if (!s.levelText.empty()) out += s.levelText;
        else if (s.percent >= 0) out += std::to_wstring(s.percent) + L"%";
        else out += L"?";
        if (s.charging) out += L" ⚡";
    }
    return out;
}

int RunDeviceListCli(bool jsonMode, bool textMode, bool demo) {
    std::vector<DeviceStatus> list = demo ? DemoDevices() : PollAllDevices();
    list.erase(std::remove_if(list.begin(), list.end(), [](const DeviceStatus& s) { return s.unsupported; }),
               list.end());

    if (jsonMode) {
        std::string json = DevicesToJson(list);
        std::fwrite(json.data(), 1, json.size(), stdout);
        std::fflush(stdout);
    } else if (textMode) {
        std::wstring line = FormatTextLine(list);
        if (!line.empty()) {
            std::string u = WideToUtf8(line);
            std::printf("%s\n", u.c_str());
        }
        std::fflush(stdout);
    } else {
        if (list.empty()) {
            std::printf("No devices with battery info found.\n");
        } else {
            for (const auto& s : list) {
                Accent accent = BrandOf(s);
                std::wstring line = s.name + L"  [" + s.via + L"]  " +
                    (accent != Accent::None ? L"{" + std::wstring(StyleOf(accent).name) + L"}  " : L"");
                if (!s.connected) line += L"off / not connected";
                else if (s.asleep) line += L"asleep";
                else if (!s.levelText.empty()) line += s.levelText;
                else if (s.percent >= 0) line += std::to_wstring(s.percent) + L"%";
                else line += L"unknown";
                if (!s.detail.empty()) line += L" (" + s.detail + L")";
                if (s.full || (s.charging && s.percent >= 100)) line += L", fully charged";
                else if (s.charging) line += L", charging";
                if (!s.note.empty() && s.percent < 0) line += L", " + s.note;
                if (s.millivolts) line += L", " + std::to_wstring(s.millivolts) + L" mV";
                line += L"   (" + s.key + L")";
                std::string u = WideToUtf8(line);
                std::printf("%s\n", u.c_str());
            }
        }
        std::fflush(stdout);
    }
    if (!demo) ShutdownDevices();
    return 0;
}

}  // namespace

int main(int argc, char* argv[]) {
    ::signal(SIGPIPE, SIG_IGN);

    bool flagHelp = false;
    bool flagList = false;
    bool flagJson = false;
    bool flagDump = false;
    bool flagText = false;
    bool flagEvents = false;
    int eventsSec = 60;
    bool flagQuit = false;

    for (int i = 1; i < argc; ++i) {
        const char* a = argv[i];
        if (std::strcmp(a, "--help") == 0 || std::strcmp(a, "-h") == 0) {
            flagHelp = true;
        } else if (std::strcmp(a, "--list") == 0) {
            flagList = true;
        } else if (std::strcmp(a, "--json") == 0) {
            flagJson = true;
        } else if (std::strcmp(a, "--dump") == 0) {
            flagDump = true;
        } else if (std::strcmp(a, "--text") == 0) {
            flagText = true;
        } else if (std::strcmp(a, "--events") == 0) {
            flagEvents = true;
            if (i + 1 < argc) {
                char* end = nullptr;
                long s = std::strtol(argv[i + 1], &end, 10);
                if (end != argv[i + 1] && *end == '\0' && s > 0) {
                    eventsSec = (int)std::min<long>(s, 86400);
                    ++i;
                }
            }
        } else if (std::strcmp(a, "--demo") == 0) {
            g_demo = true;
        } else if (std::strcmp(a, "--history") == 0) {
            g_openHistoryOnStart = true;
        } else if (std::strcmp(a, "--report") == 0) {
            g_openSupportOnStart = true;
        } else if (std::strcmp(a, "--report-bug") == 0) {
            g_openBugOnStart = true;
        } else if (std::strcmp(a, "--trace") == 0) {
            g_trace = true;
        } else if (std::strcmp(a, "--quit") == 0) {
            flagQuit = true;
        }
    }

    if (flagHelp) {
        std::printf(
            "BatteryHub %s (macOS)\n\n"
            "Usage: BatteryHub [options]\n"
            "  --list         Print devices and battery levels\n"
            "  --json         Print a JSON array of devices and battery levels\n"
            "  --text         Print compact one-line battery status\n"
            "  --dump         Print every HID collection and device diagnostics\n"
            "  --events [sec] Print push events from wireless receivers (default 60 s)\n"
            "  --demo         Show sample devices\n"
            "  --history      Open battery history on launch\n"
            "  --report       Open the \"Request support for a device\" window\n"
            "  --report-bug   Open the \"Report a bug\" window\n"
            "  --trace        Log every poll to ~/Library/Logs/BatteryHub-trace.log\n"
            "  --quit         Quit a running instance cleanly\n",
            appversion::text);
        return 0;
    }

    if (flagQuit) {
        return RunQuitIpc();
    }

    if (flagEvents) {
        return RunEventsCli(eventsSec);
    }

    if (flagDump) {
        std::wstring dump = DumpHidCollections();
        std::string u = WideToUtf8(dump);
        std::fwrite(u.data(), 1, u.size(), stdout);
        std::fflush(stdout);
        ShutdownDevices();
        return 0;
    }

    if (flagList || flagJson || flagText) {
        return RunDeviceListCli(flagJson, flagText, g_demo);
    }

    if (!AcquireLockAndStartIpc()) {
        // Another instance is already running for this $HOME.
        return 0;
    }

    @autoreleasepool {
        NSApplication* app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        BatteryHubAppDelegate* delegate = [[BatteryHubAppDelegate alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}

#endif  // __APPLE__

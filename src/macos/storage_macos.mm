#import "storage_macos.h"
#include "../demo_history.h"
#include "../drivers/logitech_g435_0acb.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <sys/stat.h>
#include <unistd.h>
#include <wchar.h>

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <ctime>
#include <cwchar>
#include <cwctype>
#include <fstream>
#include <map>
#include <mutex>
#include <sstream>
#include <unordered_map>

namespace {

std::wstring Utf8ToWide(const std::string& s) {
    std::wstring out;
    out.reserve(s.size());
    size_t i = 0;
    while (i < s.size()) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        unsigned int cp = 0;
        int len = 0;
        if (c < 0x80) { cp = c; len = 1; }
        else if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; len = 2; }
        else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; len = 3; }
        else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; len = 4; }
        else { cp = 0xFFFD; len = 1; }
        if (i + static_cast<size_t>(len) > s.size()) { cp = 0xFFFD; len = 1; }
        for (int k = 1; k < len; k++) {
            unsigned char d = static_cast<unsigned char>(s[i + k]);
            if ((d & 0xC0) != 0x80) { cp = 0xFFFD; break; }
            cp = (cp << 6) | (d & 0x3F);
        }
        out.push_back(static_cast<wchar_t>(cp));
        i += static_cast<size_t>(len);
    }
    return out;
}

std::string WideToUtf8(const std::wstring& s) {
    std::string out;
    out.reserve(s.size() * 2);
    for (wchar_t wc : s) {
        unsigned int cp = static_cast<unsigned int>(wc);
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x110000) {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xEF));
            out.push_back(static_cast<char>(0xBF));
            out.push_back(static_cast<char>(0xBD));
        }
    }
    return out;
}

std::string TrimTrailingSlash(std::string s) {
    while (s.size() > 1 && s.back() == '/') s.pop_back();
    return s;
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
        std::string part = slash == std::string::npos ? dir.substr(pos) : dir.substr(pos, slash - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur += '/';
            cur += part;
            ::mkdir(cur.c_str(), 0755);
        }
        if (slash == std::string::npos) break;
        pos = slash + 1;
    }
}

std::string AppSupportDirUtf8() {
    if (const char* localAppData = std::getenv("LOCALAPPDATA"); localAppData && *localAppData) {
        std::string base = TrimTrailingSlash(localAppData);
        return (base == "/") ? "/WirelessBattery" : (base + "/WirelessBattery");
    }
    if (const char* home = std::getenv("HOME"); home && *home) {
        std::string base = TrimTrailingSlash(home);
        return (base == "/") ? "/Library/Application Support/WirelessBattery"
                             : (base + "/Library/Application Support/WirelessBattery");
    }
    return "/tmp/WirelessBattery";
}

NSString* ToNSString(const std::wstring& s) {
    std::string u = WideToUtf8(s);
    if (u.empty()) return @"";
    NSString* ns = [[NSString alloc] initWithBytes:u.data() length:u.size() encoding:NSUTF8StringEncoding];
    return ns ? ns : @"";
}

std::wstring FromNSString(NSString* ns) {
    if (!ns) return {};
    const char* u = [ns UTF8String];
    return u ? Utf8ToWide(u) : std::wstring{};
}

std::string ExeDirUtf8() {
    uint32_t size = 0;
    _NSGetExecutablePath(nullptr, &size);
    if (size == 0) return {};
    std::string buf(size, '\0');
    if (_NSGetExecutablePath(buf.data(), &size) != 0) return {};
    char resolved[PATH_MAX] = {};
    const char* path = ::realpath(buf.c_str(), resolved) ? resolved : buf.c_str();
    std::string s(path);
    size_t slash = s.find_last_of('/');
    return slash == std::string::npos ? std::string{} : s.substr(0, slash);
}

bool ReadFileUtf8(const std::string& path, std::string& out, size_t maxBytes = 512 * 1024) {
    struct stat st{};
    if (::stat(path.c_str(), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 0 ||
        static_cast<size_t>(st.st_size) > maxBytes) {
        return false;
    }
    std::ifstream in(path, std::ios::binary);
    if (!in.is_open()) return false;
    out.resize(static_cast<size_t>(st.st_size));
    if (st.st_size > 0 && !in.read(out.data(), st.st_size)) {
        out.clear();
        return false;
    }
    return true;
}

bool WriteFileAtomic(const std::string& path, const std::string& bytes) {
    size_t slash = path.find_last_of('/');
    if (slash == std::string::npos || slash == 0) return false;
    EnsureDirRecursive(path.substr(0, slash));
    static std::atomic<uint64_t> tmpSeq{ 0 };
    const uint64_t seq = tmpSeq.fetch_add(1, std::memory_order_relaxed);
    std::string tmp = path + ".tmp." + std::to_string(::getpid()) + "." + std::to_string(seq);
    int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return false;
    size_t offset = 0;
    bool ok = true;
    while (offset < bytes.size()) {
        ssize_t n = ::write(fd, bytes.data() + offset, bytes.size() - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (n == 0) {
            ok = false;
            break;
        }
        offset += static_cast<size_t>(n);
    }
    if (::close(fd) != 0) ok = false;
    if (!ok || ::rename(tmp.c_str(), path.c_str()) != 0) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

}  // namespace

// ---- macos_prefs ---------------------------------------------------------------------------------

namespace macos_prefs {
namespace {

std::recursive_mutex g_prefsMu;
std::string g_loadedPath;
NSMutableDictionary<NSString*, id>* g_dict = nil;

std::string CurrentPrefsPathUtf8() {
    return AppSupportDirUtf8() + "/prefs.plist";
}

void EnsureLoadedLocked() {
    std::string path = CurrentPrefsPathUtf8();
    if (g_dict != nil && g_loadedPath == path) return;

    g_loadedPath = path;
    g_dict = nil;

    @autoreleasepool {
        NSString* nsPath = [NSString stringWithUTF8String:path.c_str()];
        NSData* data = nsPath ? [NSData dataWithContentsOfFile:nsPath options:NSDataReadingUncached error:nil] : nil;
        if (data && [data length] > 0) {
            id obj = [NSPropertyListSerialization propertyListWithData:data
                                                               options:NSPropertyListMutableContainersAndLeaves
                                                                format:nil
                                                                 error:nil];
            if ([obj isKindOfClass:[NSMutableDictionary class]]) {
                g_dict = (NSMutableDictionary<NSString*, id>*)obj;
            } else if ([obj isKindOfClass:[NSDictionary class]]) {
                g_dict = [(NSDictionary*)obj mutableCopy];
            }
        }
        if (g_dict == nil) {
            g_dict = [NSMutableDictionary dictionary];
        }
    }
}

void SaveLocked() {
    if (g_dict == nil || g_loadedPath.empty()) return;
    @autoreleasepool {
        size_t slash = g_loadedPath.find_last_of('/');
        if (slash != std::string::npos && slash > 0) {
            EnsureDirRecursive(g_loadedPath.substr(0, slash));
        }
        NSData* data = [NSPropertyListSerialization dataWithPropertyList:g_dict
                                                                format:NSPropertyListXMLFormat_v1_0
                                                               options:0
                                                                 error:nil];
        if (!data) return;
        NSString* nsPath = [NSString stringWithUTF8String:g_loadedPath.c_str()];
        if (nsPath) {
            [data writeToFile:nsPath options:NSDataWritingAtomic error:nil];
        }
    }
}

}  // namespace

std::wstring AppSupportDir() {
    return Utf8ToWide(AppSupportDirUtf8());
}

std::wstring PrefsPath() {
    return Utf8ToWide(CurrentPrefsPathUtf8());
}

bool GetBool(const char* key, bool defaultVal) {
    if (!key) return defaultVal;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        id v = k ? g_dict[k] : nil;
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber*)v boolValue];
        if ([v isKindOfClass:[NSString class]]) return [(NSString*)v boolValue];
        return defaultVal;
    }
}

void SetBool(const char* key, bool val) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (!k) return;
        g_dict[k] = @(val);
        SaveLocked();
    }
}

int GetInt(const char* key, int defaultVal) {
    if (!key) return defaultVal;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        id v = k ? g_dict[k] : nil;
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber*)v intValue];
        if ([v isKindOfClass:[NSString class]]) return [(NSString*)v intValue];
        return defaultVal;
    }
}

void SetInt(const char* key, int val) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (!k) return;
        g_dict[k] = @(val);
        SaveLocked();
    }
}

int64_t GetInt64(const char* key, int64_t defaultVal) {
    if (!key) return defaultVal;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        id v = k ? g_dict[k] : nil;
        if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber*)v longLongValue];
        if ([v isKindOfClass:[NSString class]]) return [(NSString*)v longLongValue];
        return defaultVal;
    }
}

void SetInt64(const char* key, int64_t val) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (!k) return;
        g_dict[k] = @(val);
        SaveLocked();
    }
}

std::wstring GetString(const char* key, const std::wstring& defaultVal) {
    if (!key) return defaultVal;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        id v = k ? g_dict[k] : nil;
        if ([v isKindOfClass:[NSString class]]) return FromNSString((NSString*)v);
        return defaultVal;
    }
}

void SetString(const char* key, const std::wstring& val) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (!k) return;
        g_dict[k] = ToNSString(val);
        SaveLocked();
    }
}

std::vector<std::wstring> GetStringList(const char* key) {
    std::vector<std::wstring> out;
    if (!key) return out;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        id v = k ? g_dict[k] : nil;
        if ([v isKindOfClass:[NSArray class]]) {
            for (id item in (NSArray*)v) {
                if ([item isKindOfClass:[NSString class]]) {
                    out.push_back(FromNSString((NSString*)item));
                }
            }
        }
    }
    return out;
}

void SetStringList(const char* key, const std::vector<std::wstring>& list) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (!k) return;
        NSMutableArray<NSString*>* arr = [NSMutableArray arrayWithCapacity:list.size()];
        for (const auto& item : list) {
            [arr addObject:ToNSString(item)];
        }
        g_dict[k] = arr;
        SaveLocked();
    }
}

bool HasKey(const char* key) {
    if (!key) return false;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        return k && g_dict[k] != nil;
    }
}

void RemoveKey(const char* key) {
    if (!key) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSString* k = [NSString stringWithUTF8String:key];
        if (k && g_dict[k] != nil) {
            [g_dict removeObjectForKey:k];
            SaveLocked();
        }
    }
}

ChargeRecord GetChargeRecord(const std::wstring& deviceKey) {
    ChargeRecord rec;
    if (deviceKey.empty()) return rec;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        id mapObj = g_dict[@"ChargeTracker"];
        if (![mapObj isKindOfClass:[NSDictionary class]]) return rec;
        id entryObj = ((NSDictionary*)mapObj)[ToNSString(deviceKey)];
        if (![entryObj isKindOfClass:[NSDictionary class]]) return rec;
        NSDictionary* entry = (NSDictionary*)entryObj;
        if ([entry[@"since"] isKindOfClass:[NSNumber class]])
            rec.since = [(NSNumber*)entry[@"since"] unsignedLongLongValue];
        if ([entry[@"awakeSec"] isKindOfClass:[NSNumber class]])
            rec.awakeSec = [(NSNumber*)entry[@"awakeSec"] unsignedLongLongValue];
        if ([entry[@"lastPct"] isKindOfClass:[NSNumber class]])
            rec.lastPct = [(NSNumber*)entry[@"lastPct"] longLongValue];
    }
    return rec;
}

void SetChargeRecord(const std::wstring& deviceKey, const ChargeRecord& rec) {
    if (deviceKey.empty()) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        NSMutableDictionary* tracker = nil;
        id existing = g_dict[@"ChargeTracker"];
        if ([existing isKindOfClass:[NSMutableDictionary class]]) {
            tracker = (NSMutableDictionary*)existing;
        } else if ([existing isKindOfClass:[NSDictionary class]]) {
            tracker = [(NSDictionary*)existing mutableCopy];
        } else {
            tracker = [NSMutableDictionary dictionary];
        }
        tracker[ToNSString(deviceKey)] = @{
            @"since": @(rec.since),
            @"awakeSec": @(rec.awakeSec),
            @"lastPct": @(rec.lastPct),
        };
        g_dict[@"ChargeTracker"] = tracker;
        SaveLocked();
    }
}

void RemoveChargeRecord(const std::wstring& deviceKey) {
    if (deviceKey.empty()) return;
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    @autoreleasepool {
        id existing = g_dict[@"ChargeTracker"];
        if (![existing isKindOfClass:[NSDictionary class]]) return;
        NSMutableDictionary* tracker = [existing isKindOfClass:[NSMutableDictionary class]]
            ? (NSMutableDictionary*)existing
            : [(NSDictionary*)existing mutableCopy];
        NSString* k = ToNSString(deviceKey);
        if (tracker[k] != nil) {
            [tracker removeObjectForKey:k];
            g_dict[@"ChargeTracker"] = tracker;
            SaveLocked();
        }
    }
}

void Flush() {
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    EnsureLoadedLocked();
    SaveLocked();
}

void ResetForTests() {
    std::lock_guard<std::recursive_mutex> lock(g_prefsMu);
    g_loadedPath.clear();
    g_dict = nil;
}

}  // namespace macos_prefs

// ---- device_prefs --------------------------------------------------------------------------------

namespace device_prefs {
namespace {

constexpr wchar_t kG435ReadDuringAudioPref[] = L"g435ReadDuringAudio";
std::recursive_mutex g_devicePrefsMu;
std::map<std::wstring, Prefs> g_prefs;
std::atomic<G435Monitoring> g_g435Monitoring{ G435Monitoring::Unset };

std::vector<std::wstring> Split(const std::wstring& s, wchar_t sep) {
    std::vector<std::wstring> out;
    size_t start = 0;
    for (;;) {
        size_t end = s.find(sep, start);
        out.push_back(s.substr(start, end == std::wstring::npos ? std::wstring::npos : end - start));
        if (end == std::wstring::npos) return out;
        start = end + 1;
    }
}

bool ToLong(const std::wstring& v, long long& out, int base = 10) {
    if (v.empty()) return false;
    wchar_t* tail = nullptr;
    long long n = std::wcstoll(v.c_str(), &tail, base);
    if (!tail || *tail) return false;
    out = n;
    return true;
}

}  // namespace

std::vector<std::wstring> Encode(const std::map<std::wstring, Prefs>& all) {
    std::vector<std::wstring> out;
    for (const auto& [key, p] : all) {
        if (p.Empty() || key.empty()) continue;
        std::wstring e = key;
        if (!p.icon.empty()) e += L"\ticon=" + p.icon;
        if (p.color >= 0) {
            wchar_t hex[8];
            std::swprintf(hex, 8, L"%06X", p.color & 0xFFFFFF);
            e += L"\tcolor=" + std::wstring(hex);
        }
        if (p.glow) e += L"\tglow=1";
        if (p.warn > 0) e += L"\twarn=" + std::to_wstring(p.warn);
        if (p.batteryOnly) e += L"\tonly=1";
        if (!p.joinTo.empty()) e += L"\tjoin=" + p.joinTo;
        if (p.lastSeen > 0) e += L"\tseen=" + std::to_wstring(p.lastSeen);
        for (const auto& [k, v] : p.extra) e += L"\t" + k + L"=" + v;
        out.push_back(std::move(e));
    }
    return out;
}

std::map<std::wstring, Prefs> Decode(const std::vector<std::wstring>& entries) {
    std::map<std::wstring, Prefs> out;
    for (const auto& entry : entries) {
        auto parts = Split(entry, L'\t');
        if (parts.empty() || parts[0].empty()) continue;
        Prefs p;
        for (size_t i = 1; i < parts.size(); i++) {
            size_t eq = parts[i].find(L'=');
            if (eq == std::wstring::npos || eq == 0) continue;
            std::wstring k = parts[i].substr(0, eq), v = parts[i].substr(eq + 1);
            long long n = 0;
            if (k == L"icon") p.icon = v;
            else if (k == L"color") { if (v.size() == 6 && ToLong(v, n, 16)) p.color = (int)n; }
            else if (k == L"glow") p.glow = (v == L"1");
            else if (k == L"warn") { if (ToLong(v, n) && n >= 1 && n <= 100) p.warn = (int)n; }
            else if (k == L"only") p.batteryOnly = (v == L"1");
            else if (k == L"join") p.joinTo = v;
            else if (k == L"seen") { if (ToLong(v, n) && n > 0) p.lastSeen = n; }
            else p.extra[k] = v;
        }
        if (!p.Empty()) out[parts[0]] = std::move(p);
    }
    return out;
}

void Load() {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    g_prefs.clear();
    g_g435Monitoring.store(G435Monitoring::Unset);
    std::vector<std::wstring> entries = macos_prefs::GetStringList("DevicePrefs");
    g_prefs = Decode(entries);
    if (const Prefs* prefs = Find(G435Acb::kDeviceKey)) {
        const auto it = prefs->extra.find(kG435ReadDuringAudioPref);
        if (it != prefs->extra.end()) {
            if (it->second == L"1") g_g435Monitoring.store(G435Monitoring::Continuous);
            else if (it->second == L"0") g_g435Monitoring.store(G435Monitoring::Quiet);
        }
    }
}

void Save() {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    macos_prefs::SetStringList("DevicePrefs", Encode(g_prefs));
}

Prefs& Get(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    return g_prefs[key];
}

const Prefs* Find(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    auto it = g_prefs.find(key);
    return it == g_prefs.end() ? nullptr : &it->second;
}

void Forget(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    g_prefs.erase(key);
    if (key == G435Acb::kDeviceKey) g_g435Monitoring.store(G435Monitoring::Unset);
    for (auto& [k, p] : g_prefs) {
        if (p.joinTo == key) p.joinTo.clear();
    }
}

const std::map<std::wstring, Prefs>& All() {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    return g_prefs;
}

int WarnLevel(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    const Prefs* p = Find(key);
    return p && p->warn > 0 ? p->warn : 15;
}

bool IsG435AcbDevice(const std::wstring& key) {
    return ::wcscasecmp(key.c_str(), G435Acb::kDeviceKey) == 0;
}

G435Monitoring GetG435Monitoring() { return g_g435Monitoring.load(); }

bool G435ReadDuringAudio() { return GetG435Monitoring() == G435Monitoring::Continuous; }

void SetG435ReadDuringAudio(bool enabled) {
    std::lock_guard<std::recursive_mutex> lock(g_devicePrefsMu);
    Get(G435Acb::kDeviceKey).extra[kG435ReadDuringAudioPref] = enabled ? L"1" : L"0";
    g_g435Monitoring.store(enabled ? G435Monitoring::Continuous : G435Monitoring::Quiet);
}

}  // namespace device_prefs

// ---- i18n ----------------------------------------------------------------------------------------

namespace {

struct LangSource {
    std::wstring code;
    std::wstring name;
    bool rtl = false;
    std::vector<std::string> texts;
};

std::recursive_mutex g_i18nMu;
std::map<std::wstring, LangSource> g_sources;
std::unordered_map<std::wstring, std::wstring> g_phrases;
std::wstring g_choice;
bool g_rtl = false;
std::string g_template;

std::wstring LowerW(std::wstring s) {
    for (auto& c : s) c = (wchar_t)std::towlower(c);
    return s;
}

std::wstring TrimW(const std::wstring& s) {
    size_t a = 0, b = s.size();
    while (a < b && (std::iswspace(s[a]) || s[a] == 0xFEFF)) a++;
    while (b > a && std::iswspace(s[b - 1])) b--;
    return s.substr(a, b - a);
}

std::wstring UnescapeW(const std::wstring& s) {
    std::wstring out;
    out.reserve(s.size());
    for (size_t i = 0; i < s.size(); i++) {
        if (s[i] == L'\\' && i + 1 < s.size()) {
            wchar_t n = s[++i];
            out += (n == L'n') ? L'\n' : n;
        } else {
            out += s[i];
        }
    }
    return out;
}

template <class Fn>
void ForEachLangLine(const std::string& utf8, Fn fn) {
    std::wstring text = Utf8ToWide(utf8);
    size_t pos = 0;
    while (pos <= text.size()) {
        size_t end = text.find(L'\n', pos);
        if (end == std::wstring::npos) end = text.size();
        std::wstring line = TrimW(text.substr(pos, end - pos));
        pos = end + 1;
        if (line.empty() || line[0] == L'#') continue;
        size_t eq = line.find(L" = ");
        if (eq == std::wstring::npos) continue;
        fn(TrimW(line.substr(0, eq)), TrimW(line.substr(eq + 3)));
    }
}

void AddLangSource(const std::string& utf8, const std::wstring& fallbackCode) {
    std::wstring code = fallbackCode, name;
    bool rtl = false;
    ForEachLangLine(utf8, [&](const std::wstring& k, const std::wstring& v) {
        if (k == L"@code") code = v;
        else if (k == L"@name") name = v;
        else if (k == L"@rtl") rtl = (v == L"1" || LowerW(v) == L"yes" || LowerW(v) == L"true");
    });
    if (code.empty() || LowerW(code) == L"en") return;
    LangSource& s = g_sources[LowerW(code)];
    if (s.code.empty()) s.code = code;
    if (!name.empty()) s.name = name;
    if (rtl) s.rtl = true;
    for (const auto& existing : s.texts) {
        if (existing == utf8) return;
    }
    s.texts.push_back(utf8);
}

void LoadLangFolder(const std::string& dirUtf8) {
    if (dirUtf8.empty()) return;
    @autoreleasepool {
        NSString* nsDir = [NSString stringWithUTF8String:dirUtf8.c_str()];
        if (!nsDir) return;
        BOOL isDir = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:nsDir isDirectory:&isDir] || !isDir) return;
        NSArray<NSString*>* items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:nsDir error:nil];
        if (!items) return;
        NSArray<NSString*>* sorted = [items sortedArrayUsingSelector:@selector(compare:)];
        for (NSString* file in sorted) {
            if (![[file pathExtension] isEqualToString:@"txt"]) continue;
            std::string fileUtf8 = [file UTF8String] ? [file UTF8String] : "";
            if (fileUtf8.size() <= 4) continue;
            std::string fullPath = dirUtf8 + "/" + fileUtf8;
            std::string data;
            if (!ReadFileUtf8(fullPath, data, 512 * 1024)) continue;
            if (fileUtf8 == "_template.txt") {
                if (g_template.empty()) g_template = data;
                continue;
            }
            if (fileUtf8[0] == '_') continue;
            std::string stem = fileUtf8.substr(0, fileUtf8.size() - 4);
            AddLangSource(data, Utf8ToWide(stem));
        }
    }
}

void LoadBuiltInLangs() {
    @autoreleasepool {
        NSString* resPath = [[NSBundle mainBundle] resourcePath];
        if (resPath) {
            std::string bundleLang = std::string([resPath UTF8String]) + "/lang";
            LoadLangFolder(bundleLang);
        }
    }
    std::string exeDir = ExeDirUtf8();
    if (!exeDir.empty()) {
        LoadLangFolder(exeDir + "/lang");
        LoadLangFolder(exeDir + "/../Resources/lang");
        LoadLangFolder(exeDir + "/../lang");
        LoadLangFolder(exeDir + "/../../lang");
    }
    LoadLangFolder("./lang");
}

std::string UserLangFolderUtf8() {
    return AppSupportDirUtf8() + "/lang";
}

std::wstring MatchLangTag(const std::wstring& raw) {
    std::wstring tag = LowerW(raw);
    for (wchar_t& c : tag) {
        if (c == L'_') c = L'-';
    }
    if (tag.empty()) return L"";
    if (tag.rfind(L"zh-", 0) == 0) {
        bool trad = tag.find(L"hant") != std::wstring::npos || tag.find(L"-tw") != std::wstring::npos ||
                    tag.find(L"-hk") != std::wstring::npos || tag.find(L"-mo") != std::wstring::npos;
        std::wstring want = trad ? L"zh-tw" : L"zh-cn";
        if (g_sources.count(want)) return want;
    }
    if (g_sources.count(tag)) return tag;
    std::wstring base = tag.substr(0, tag.find(L'-'));
    if (base == L"en") return L"";
    if (g_sources.count(base)) return base;
    for (const auto& [code, s] : g_sources) {
        if (code.rfind(base + L"-", 0) == 0) return code;
    }
    return L"";
}

std::wstring AutoLangCode() {
    @autoreleasepool {
        NSArray<NSString*>* preferred = [NSLocale preferredLanguages];
        for (NSString* lang in preferred) {
            std::wstring raw = FromNSString(lang);
            std::wstring lower = LowerW(raw);
            if (lower == L"en" || lower.rfind(L"en-", 0) == 0 || lower.rfind(L"en_", 0) == 0) {
                return L"";
            }
            std::wstring matched = MatchLangTag(raw);
            if (!matched.empty()) return matched;
        }
    }
    return L"";
}

void ApplyLang() {
    g_phrases.clear();
    g_rtl = false;
    std::wstring code = g_choice.empty() ? AutoLangCode() : LowerW(g_choice);
    auto it = g_sources.find(code);
    if (it == g_sources.end()) return;
    g_rtl = it->second.rtl;
    for (const std::string& text : it->second.texts) {
        ForEachLangLine(text, [](const std::wstring& k, const std::wstring& v) {
            if (!k.empty() && k[0] != L'@' && !v.empty()) {
                g_phrases[UnescapeW(k)] = UnescapeW(v);
            }
        });
    }
}

}  // namespace

namespace i18n {

void Init() {
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    g_sources.clear();
    g_template.clear();
    LoadBuiltInLangs();
    LoadLangFolder(UserLangFolderUtf8());
    g_choice = macos_prefs::GetString("Language", L"");
    ApplyLang();
}

std::vector<Language> Available() {
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    std::vector<Language> out{ { L"en", L"English" } };
    for (const auto& [code, s] : g_sources) {
        out.push_back({ s.code, s.name.empty() ? s.code : s.name });
    }
    std::sort(out.begin() + 1, out.end(), [](const Language& a, const Language& b) {
        return ::wcscasecmp(a.name.c_str(), b.name.c_str()) < 0;
    });
    return out;
}

std::wstring Choice() {
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    return g_choice;
}

void SetChoice(const std::wstring& code) {
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    g_choice = code;
    macos_prefs::SetString("Language", code);
    ApplyLang();
}

bool Rtl() {
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    return g_rtl;
}

void OpenUserFolder() {
    std::string dir = UserLangFolderUtf8();
    if (dir.empty()) return;
    EnsureDirRecursive(dir);
    std::string tmplPath = dir + "/_template.txt";
    if (!g_template.empty()) {
        WriteFileAtomic(tmplPath, g_template);
    }
    @autoreleasepool {
        NSString* nsDir = [NSString stringWithUTF8String:dir.c_str()];
        if (nsDir) {
            [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:nsDir isDirectory:YES]];
        }
    }
}

}  // namespace i18n

const wchar_t* T(const wchar_t* en) {
    if (!en) return L"";
    std::lock_guard<std::recursive_mutex> lock(g_i18nMu);
    if (g_phrases.empty()) return en;
    auto it = g_phrases.find(en);
    return it == g_phrases.end() ? en : it->second.c_str();
}

std::wstring T(const std::wstring& en) { return T(en.c_str()); }

std::wstring TF(const wchar_t* en, std::initializer_list<std::pair<const wchar_t*, std::wstring>> args) {
    std::wstring s = T(en);
    for (const auto& [name, value] : args) {
        std::wstring tag = L"{" + std::wstring(name) + L"}";
        for (size_t at = s.find(tag); at != std::wstring::npos; at = s.find(tag, at + value.size())) {
            s.replace(at, tag.size(), value);
        }
    }
    return s;
}

// ---- battery_history -----------------------------------------------------------------------------

namespace battery_history {
namespace {

std::recursive_mutex g_histMu;
Store g_store;
std::set<std::wstring> g_keysAtStartup;
bool g_demo = false;
std::string g_fileUtf8;
constexpr size_t kMaxFileBytes = 4 * 1024 * 1024;
constexpr size_t kCompactAfterBytes = 1024 * 1024;

int64_t UtcNow() { return static_cast<int64_t>(std::time(nullptr)); }

std::string HistoryPathUtf8() {
    return AppSupportDirUtf8() + "/battery_history.tsv";
}

bool RewriteLocked() {
    if (g_fileUtf8.empty()) return false;
    std::string bytes = g_store.Serialize();
    while (bytes.size() > 2 * 1024 * 1024 && !g_store.samples.empty()) {
        const size_t drop = std::max<size_t>(1, g_store.samples.size() / 8);
        g_store.samples.erase(g_store.samples.begin(), g_store.samples.begin() + drop);
        bytes = g_store.Serialize();
    }
    return WriteFileAtomic(g_fileUtf8, bytes);
}

template <class Change>
bool ChangeAndSaveLocked(Change change) {
    Store before = g_store;
    change(g_store);
    if (RewriteLocked()) return true;
    g_store = std::move(before);
    return false;
}

void AppendLocked(const Sample& s) {
    if (g_fileUtf8.empty()) return;
    const std::string line = Encode(s);
    if (line.empty()) return;
    size_t slash = g_fileUtf8.find_last_of('/');
    if (slash != std::string::npos && slash > 0) {
        EnsureDirRecursive(g_fileUtf8.substr(0, slash));
    }
    std::ofstream out(g_fileUtf8, std::ios::binary | std::ios::app);
    if (!out.is_open()) return;
    out.write(line.data(), static_cast<std::streamsize>(line.size()));
    out.flush();
    out.close();
    struct stat st{};
    if (::stat(g_fileUtf8.c_str(), &st) == 0 && static_cast<size_t>(st.st_size) > kCompactAfterBytes) {
        RewriteLocked();
    }
}

void LoadLocked() {
    if (g_fileUtf8.empty()) return;
    struct stat st{};
    if (::stat(g_fileUtf8.c_str(), &st) != 0) return;  // first run
    if (!S_ISREG(st.st_mode) || st.st_size < 0 || static_cast<size_t>(st.st_size) > kMaxFileBytes) {
        g_fileUtf8.clear();
        return;
    }
    std::string data;
    if (!ReadFileUtf8(g_fileUtf8, data, kMaxFileBytes)) return;
    g_store.Load(data, UtcNow());
    if (data != g_store.Serialize()) RewriteLocked();
}

std::wstring FormatRemaining(double hours) {
    const int total = static_cast<int>(std::round(hours));
    const int days = total / 24;
    const int hrs = total % 24;
    if (days > 0) {
        return TF(L"~{days} d {hours} h", {
            { L"days", std::to_wstring(days) },
            { L"hours", std::to_wstring(hrs) },
        });
    }
    return TF(L"~{hours} h", { { L"hours", std::to_wstring(total) } });
}

}  // namespace

void Initialize(bool demo) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    g_demo = demo;
    g_store = Store{};
    g_fileUtf8.clear();
    if (!demo) {
        g_fileUtf8 = HistoryPathUtf8();
        LoadLocked();
    }
    g_keysAtStartup.clear();
    for (const auto& s : g_store.samples) g_keysAtStartup.insert(s.key);
}

const std::set<std::wstring>& KeysAtStartup() {
    return g_keysAtStartup;
}

void Observe(const std::wstring& key, int percent, bool charging) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (g_demo) return;
    Sample s{ key, UtcNow(), percent, charging };
    if (g_store.Record(s)) {
        AppendLocked(s);
    }
}

bool Record(const Sample& sample) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (g_demo) return false;
    if (!g_store.Record(sample)) return false;
    AppendLocked(sample);
    return true;
}

std::vector<Sample> Query(const std::wstring& key, int64_t since, int64_t now) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (!g_demo) return g_store.For(key, since, now);
    auto points = DemoSamples(key, now);
    points.erase(std::remove_if(points.begin(), points.end(), [since, now](const Sample& s) {
        return s.timestamp < since || s.timestamp > now;
    }), points.end());
    std::stable_sort(points.begin(), points.end(), [](const Sample& a, const Sample& b) {
        return a.timestamp < b.timestamp;
    });
    return points;
}

Stats RuntimeStats(const std::wstring& key, int64_t since, int64_t now) {
    return Summarize(Query(key, since, now));
}

RuntimeEstimate EstimateRuntimeFor(const std::wstring& key, int64_t now) {
    if (key.empty()) return {};
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    const auto points = g_demo ? DemoSamples(key, now) : g_store.For(key, now - kRetentionSeconds, now);
    return EstimateRuntime(points, now);
}

double HoursRemaining(const std::wstring& key) {
    if (key.empty()) return -1;
    const RuntimeEstimate forecast = EstimateRuntimeFor(key, UtcNow());
    return forecast.state == RuntimeState::Ready ? forecast.hoursRemaining : -1;
}

std::wstring RemainingText(const std::wstring& key) {
    const double hours = HoursRemaining(key);
    return hours >= 0 ? FormatRemaining(hours) : L"";
}

std::wstring FormatHours(double hours) { return FormatRemaining(hours); }

double RoughHoursRemaining(const std::wstring& key) {
    if (key.empty()) return -1;
    const int64_t now = UtcNow();
    std::vector<Sample> points;
    {
        std::lock_guard<std::recursive_mutex> lock(g_histMu);
        points = g_demo ? DemoSamples(key, now) : g_store.For(key, now - kRetentionSeconds, now);
    }
    if (points.size() < 2) return -1;
    std::stable_sort(points.begin(), points.end(), [](const Sample& a, const Sample& b) {
        return a.timestamp < b.timestamp;
    });
    const Sample& latest = points.back();
    if (latest.charging || latest.percent <= 0 || now - latest.timestamp > 24 * 3600) return -1;
    size_t start = points.size() - 1;
    while (start > 0 && !points[start - 1].charging && points[start - 1].percent >= points[start].percent) --start;
    const double hours = static_cast<double>(latest.timestamp - points[start].timestamp) / 3600.0;
    const int drop = points[start].percent - latest.percent;
    if (hours < 1.0 || drop < 1) return -1;
    const double perHour = drop / hours;
    const double left = latest.percent / perHour;
    return std::isfinite(left) && left <= 90.0 * 24.0 ? left : -1;
}

std::vector<Point> Recent(const std::wstring& key, int hours) {
    std::vector<Point> out;
    if (key.empty() || hours <= 0) return out;
    const int64_t now = UtcNow();
    const auto points = Query(key, now - static_cast<int64_t>(hours) * 3600, now);
    for (const auto& s : points) {
        if (s.timestamp >= now - static_cast<int64_t>(hours) * 3600) {
            out.push_back({ s.timestamp - now, s.percent, s.charging });
        }
    }
    std::sort(out.begin(), out.end(), [](const Point& a, const Point& b) { return a.secondsAgo < b.secondsAgo; });
    return out;
}

std::wstring EstimatedRuntimeText(const std::wstring& key) {
    if (key.empty()) return {};
    return CompactRuntimeText(EstimateRuntimeFor(key, UtcNow()));
}

const Store& GetStore() {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    return g_store;
}

bool Clear(const std::wstring& key) { return ClearDevice(key); }

bool ClearDevice(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (g_demo) return true;
    bool any = false;
    for (const auto& s : g_store.samples) any |= (s.key == key);
    if (!any) return true;
    return ChangeAndSaveLocked([&](Store& s) { s.Clear(key); });
}

std::set<std::wstring> Keys() {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    std::set<std::wstring> out;
    for (const auto& s : g_store.samples) out.insert(s.key);
    return out;
}

long long LastReadingTime(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    long long t = 0;
    for (const auto& s : g_store.samples) {
        if (s.key == key && s.timestamp > t) t = s.timestamp;
    }
    return t;
}

std::wstring TimeToEmpty(const std::wstring& key) {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (g_demo) return {};
    const int64_t now = UtcNow();
    const RuntimeEstimate forecast = EstimateRuntime(g_store.For(key, now - kRetentionSeconds, now), now);
    if (forecast.state != RuntimeState::Ready || forecast.hoursRemaining <= 0) return {};
    return FormatRemaining(forecast.hoursRemaining);
}

bool ClearAll() {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (g_demo) return true;
    return ChangeAndSaveLocked([](Store& s) { s.samples.clear(); });
}

std::wstring HistoryFilePath() {
    std::lock_guard<std::recursive_mutex> lock(g_histMu);
    if (!g_fileUtf8.empty()) return Utf8ToWide(g_fileUtf8);
    return Utf8ToWide(HistoryPathUtf8());
}

}  // namespace battery_history

// ---- icon_image ----------------------------------------------------------------------------------

namespace icon_image {
namespace {

std::mutex g_iconMu;
std::map<std::pair<std::wstring, int>, std::vector<uint32_t>> g_iconCache;

bool DecodeImage(const std::wstring& path, int size, std::vector<uint32_t>& out) {
    if (path.empty() || size <= 0 || size > 512) return false;
    @autoreleasepool {
        NSString* nsPath = ToNSString(path);
        if (!nsPath || [nsPath length] == 0) return false;
        NSURL* url = [NSURL fileURLWithPath:nsPath];
        if (!url) return false;

        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, nullptr);
        if (!src) return false;

        size_t count = CGImageSourceGetCount(src);
        size_t bestIdx = 0;
        size_t bestW = 0;
        for (size_t i = 0; i < count && i < 32; i++) {
            CFDictionaryRef props = CGImageSourceCopyPropertiesAtIndex(src, i, nullptr);
            if (!props) continue;
            NSNumber* numW = (__bridge NSNumber*)CFDictionaryGetValue(props, kCGImagePropertyPixelWidth);
            NSNumber* numH = (__bridge NSNumber*)CFDictionaryGetValue(props, kCGImagePropertyPixelHeight);
            size_t w = numW ? [numW unsignedLongValue] : 0;
            size_t h = numH ? [numH unsignedLongValue] : 0;
            CFRelease(props);
            if (w == 0 || h == 0) continue;
            bool better = bestW == 0 || (bestW < (size_t)size ? w > bestW : (w >= (size_t)size && w < bestW));
            if (better) {
                bestIdx = i;
                bestW = w;
            }
        }

        CGImageRef img = count > 0 ? CGImageSourceCreateImageAtIndex(src, bestIdx, nullptr) : nullptr;
        CFRelease(src);
        if (!img) return false;

        size_t iw = CGImageGetWidth(img);
        size_t ih = CGImageGetHeight(img);
        if (iw == 0 || ih == 0) {
            CGImageRelease(img);
            return false;
        }

        uint32_t tw = static_cast<uint32_t>(size);
        uint32_t th = static_cast<uint32_t>(size);
        if (iw > ih) th = std::max<uint32_t>(1, static_cast<uint32_t>(static_cast<uint64_t>(size) * ih / iw));
        else if (ih > iw) tw = std::max<uint32_t>(1, static_cast<uint32_t>(static_cast<uint64_t>(size) * iw / ih));

        std::vector<uint32_t> buf(static_cast<size_t>(size) * size, 0);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef ctx = CGBitmapContextCreate(
            buf.data(), static_cast<size_t>(size), static_cast<size_t>(size), 8, static_cast<size_t>(size) * 4, cs,
            kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Host);
        CGColorSpaceRelease(cs);

        if (!ctx) {
            CGImageRelease(img);
            return false;
        }

        CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
        uint32_t ox = (static_cast<uint32_t>(size) - tw) / 2;
        uint32_t oy = (static_cast<uint32_t>(size) - th) / 2;
        CGContextDrawImage(ctx, CGRectMake(ox, oy, tw, th), img);
        CGContextRelease(ctx);
        CGImageRelease(img);

        // Un-premultiply to straight 0xAARRGGBB.
        for (uint32_t& px : buf) {
            uint32_t a = (px >> 24) & 0xFF;
            if (a == 0) {
                px = 0;
            } else if (a < 255) {
                uint32_t r = std::min<uint32_t>(255, (((px >> 16) & 0xFF) * 255 + a / 2) / a);
                uint32_t g = std::min<uint32_t>(255, (((px >> 8) & 0xFF) * 255 + a / 2) / a);
                uint32_t b = std::min<uint32_t>(255, ((px & 0xFF) * 255 + a / 2) / a);
                px = (a << 24) | (r << 16) | (g << 8) | b;
            }
        }

        out = std::move(buf);
        return true;
    }
}

}  // namespace

bool Load(const std::wstring& path, int size, std::vector<uint32_t>& argb) {
    if (path.empty() || size <= 0 || size > 512) return false;
    std::lock_guard<std::mutex> lock(g_iconMu);
    auto key = std::make_pair(path, size);
    auto it = g_iconCache.find(key);
    if (it == g_iconCache.end()) {
        std::vector<uint32_t> px;
        if (!DecodeImage(path, size, px)) px.clear();
        if (g_iconCache.size() > 64) g_iconCache.clear();
        it = g_iconCache.emplace(key, std::move(px)).first;
    }
    if (it->second.empty()) return false;
    argb = it->second;
    return true;
}

bool Readable(const std::wstring& path) {
    std::vector<uint32_t> px;
    return DecodeImage(path, 32, px);
}

void ClearCache() {
    std::lock_guard<std::mutex> lock(g_iconMu);
    g_iconCache.clear();
}

NSImage* LoadNSImage(const std::wstring& path, int size) {
    std::vector<uint32_t> argb;
    if (!Load(path, size, argb)) return nil;
    NSBitmapImageRep* rep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:nullptr
                      pixelsWide:size
                      pixelsHigh:size
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSCalibratedRGBColorSpace
                    bitmapFormat:NSBitmapFormatAlphaFirst
                     bytesPerRow:size * 4
                    bitsPerPixel:32];
    if (!rep) return nil;
    unsigned char* dst = [rep bitmapData];
    if (!dst) return nil;
    for (int i = 0; i < size * size; i++) {
        uint32_t px = argb[static_cast<size_t>(i)];
        uint8_t a = static_cast<uint8_t>((px >> 24) & 0xFF);
        uint8_t r = static_cast<uint8_t>((px >> 16) & 0xFF);
        uint8_t g = static_cast<uint8_t>((px >> 8) & 0xFF);
        uint8_t b = static_cast<uint8_t>(px & 0xFF);
        // NSBitmapImageRep with AlphaFirst expects premultiplied ARGB bytes in big-endian or RGBA?
        // Wait: on macOS NSBitmapFormatAlphaFirst is ARGB byte order [A, R, G, B] premultiplied.
        uint8_t pr = static_cast<uint8_t>((r * a + 127) / 255);
        uint8_t pg = static_cast<uint8_t>((g * a + 127) / 255);
        uint8_t pb = static_cast<uint8_t>((b * a + 127) / 255);
        dst[i * 4 + 0] = a;
        dst[i * 4 + 1] = pr;
        dst[i * 4 + 2] = pg;
        dst[i * 4 + 3] = pb;
    }
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
    [img addRepresentation:rep];
    return img;
}

}  // namespace icon_image

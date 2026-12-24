// Isolated sandbox tests for macOS storage, i18n, device_prefs, battery_history,
// battery_intelligence, status_json, and hotkeys_macos (SPEC.md §6.4).
#include "../src/macos/storage_macos.h"
#include "../src/macos/hotkeys_macos.h"
#include "../src/battery_intelligence.h"
#include "../src/drivers/logitech_g435_0acb.h"
#include "../src/platform_compat.h"
#include "../src/status_json.h"

#import <Carbon/Carbon.h>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <dirent.h>
#include <fstream>
#include <sstream>
#include <string>
#include <sys/stat.h>
#include <unistd.h>
#include <vector>

namespace {

void RemoveDirRecursive(const std::string& path) {
    DIR* dir = ::opendir(path.c_str());
    if (!dir) {
        ::unlink(path.c_str());
        return;
    }
    struct dirent* ent = nullptr;
    while ((ent = ::readdir(dir)) != nullptr) {
        std::string name = ent->d_name;
        if (name == "." || name == "..") continue;
        std::string full = path + "/" + name;
        struct stat st{};
        if (::lstat(full.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
            RemoveDirRecursive(full);
        } else {
            ::unlink(full.c_str());
        }
    }
    ::closedir(dir);
    ::rmdir(path.c_str());
}

void EnsureDir(const std::string& path) {
    for (size_t i = 1; i < path.size(); ++i) {
        if (path[i] == '/') ::mkdir(path.substr(0, i).c_str(), 0755);
    }
    ::mkdir(path.c_str(), 0755);
}

std::string ReadTextFile(const std::string& path) {
    std::ifstream in(path, std::ios::binary);
    if (!in.is_open()) return {};
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

void WriteTextFile(const std::string& path, const std::string& content) {
    size_t slash = path.find_last_of('/');
    if (slash != std::string::npos) EnsureDir(path.substr(0, slash));
    std::ofstream out(path, std::ios::binary | std::ios::trunc);
    assert(out.is_open());
    out << content;
    out.close();
}

struct SandboxGuard {
    std::string root;
    std::string homeDir;
    std::string localDir;
    std::string origHome;
    std::string origLocal;
    bool hadHome = false;
    bool hadLocal = false;

    SandboxGuard() {
        const char* h = std::getenv("HOME");
        if (h) { hadHome = true; origHome = h; }
        const char* l = std::getenv("LOCALAPPDATA");
        if (l) { hadLocal = true; origLocal = l; }

        const char* tmp = std::getenv("TMPDIR");
        std::string tmpDir = (tmp && *tmp) ? tmp : "/tmp";
        while (tmpDir.size() > 1 && tmpDir.back() == '/') tmpDir.pop_back();
        root = tmpDir + "/macos_storage_test_" + std::to_string(::getpid()) + "_" + std::to_string(GetTickCount64());
        homeDir = root + "/home";
        localDir = root + "/local";
        EnsureDir(homeDir);
        EnsureDir(localDir);
        ::setenv("HOME", homeDir.c_str(), 1);
        ::unsetenv("LOCALAPPDATA");
    }

    ~SandboxGuard() {
        if (hadHome) ::setenv("HOME", origHome.c_str(), 1);
        else ::unsetenv("HOME");
        if (hadLocal) ::setenv("LOCALAPPDATA", origLocal.c_str(), 1);
        else ::unsetenv("LOCALAPPDATA");
        RemoveDirRecursive(root);
    }
};

void TestSandboxPaths(const SandboxGuard& sb) {
    // Without LOCALAPPDATA, resolves to $HOME/Library/Application Support/WirelessBattery.
    ::unsetenv("LOCALAPPDATA");
    assert(macos_prefs::AppSupportDir() == Utf8ToWide(sb.homeDir + "/Library/Application Support/WirelessBattery"));
    assert(StatusSnapshotPath() == Utf8ToWide(sb.homeDir + "/Library/Application Support/WirelessBattery/status.json"));

    // With LOCALAPPDATA set, resolves to $LOCALAPPDATA/WirelessBattery.
    ::setenv("LOCALAPPDATA", sb.localDir.c_str(), 1);
    assert(macos_prefs::AppSupportDir() == Utf8ToWide(sb.localDir + "/WirelessBattery"));
    assert(macos_prefs::PrefsPath() == Utf8ToWide(sb.localDir + "/WirelessBattery/prefs.plist"));
    assert(StatusSnapshotPath() == Utf8ToWide(sb.localDir + "/WirelessBattery/status.json"));
}

void TestI18n(const SandboxGuard& sb) {
    macos_prefs::ResetForTests();

    // Install custom user language (RTL) and custom override inside sandboxed user lang folder.
    const std::string userLangDir = sb.localDir + "/WirelessBattery/lang";
    WriteTextFile(userLangDir + "/zz-rtl.txt",
                  "@code = zz-rtl\n"
                  "@name = Test RTL\n"
                  "@rtl = 1\n"
                  "Refresh now = RTL Refresh\\nLine2\n"
                  "{name} is at {percent}% = {percent}% : {name}\n");

    i18n::Init();
    auto langs = i18n::Available();
    assert(!langs.empty() && langs[0].code == L"en" && langs[0].name == L"English");

    bool hasBuiltInTr = false, hasUserRtl = false;
    for (const auto& l : langs) {
        if (l.code == L"tr") hasBuiltInTr = true;
        if (l.code == L"zz-rtl") hasUserRtl = true;
    }
    assert(hasBuiltInTr && hasUserRtl);

    // Built-in language + TF substitution
    i18n::SetChoice(L"tr");
    assert(i18n::Choice() == L"tr");
    assert(!i18n::Rtl());
    assert(std::wstring(T(L"Refresh now")) != L"Refresh now");
    std::wstring trFormatted = TF(L"{name} is at {percent}%", { { L"name", L"Mouse" }, { L"percent", L"40" } });
    assert(trFormatted.find(L"Mouse") != std::wstring::npos && trFormatted.find(L"40") != std::wstring::npos);

    // Fallback to English for unknown phrases
    assert(std::wstring(T(L"Untranslated Sentinel Phrase 12345")) == L"Untranslated Sentinel Phrase 12345");

    // RTL detection & newline unescaping from user file
    i18n::SetChoice(L"zz-rtl");
    assert(i18n::Rtl());
    assert(std::wstring(T(L"Refresh now")) == L"RTL Refresh\nLine2");
    assert(TF(L"{name} is at {percent}%", { { L"name", L"Headset" }, { L"percent", L"75" } }) == L"75% : Headset");

    // Built-in Arabic / Hebrew RTL check if present in ./lang
    for (const auto& l : langs) {
        if (l.code == L"ar" || l.code == L"he") {
            i18n::SetChoice(l.code);
            assert(i18n::Rtl());
            break;
        }
    }

    // Reset to automatic / English
    i18n::SetChoice(L"en");
    assert(!i18n::Rtl());
    assert(std::wstring(T(L"Refresh now")) == L"Refresh now");
    i18n::SetChoice(L"");
    assert(i18n::Choice().empty());
}

void TestMacosAndDevicePrefs() {
    macos_prefs::ResetForTests();

    macos_prefs::SetBool("TestBool", true);
    macos_prefs::SetInt("TestInt", -42);
    macos_prefs::SetInt64("TestInt64", 9876543210123LL);
    macos_prefs::SetString("TestStr", L"Wireless Mouse 🔋");
    macos_prefs::SetStringList("TestList", { L"alpha", L"beta\tgamma" });
    macos_prefs::SetChargeRecord(L"logi:unit:AABBCCDD", { 1700000000ULL, 3600ULL, 88 });
    macos_prefs::Flush();

    // Force reload from plist on disk
    macos_prefs::ResetForTests();
    assert(macos_prefs::HasKey("TestBool") && macos_prefs::GetBool("TestBool", false) == true);
    assert(macos_prefs::GetInt("TestInt", 0) == -42);
    assert(macos_prefs::GetInt64("TestInt64", 0) == 9876543210123LL);
    assert(macos_prefs::GetString("TestStr") == L"Wireless Mouse 🔋");
    assert((macos_prefs::GetStringList("TestList") == std::vector<std::wstring>{ L"alpha", L"beta\tgamma" }));
    auto cr = macos_prefs::GetChargeRecord(L"logi:unit:AABBCCDD");
    assert(cr.since == 1700000000ULL && cr.awakeSec == 3600ULL && cr.lastPct == 88);

    macos_prefs::RemoveChargeRecord(L"logi:unit:AABBCCDD");
    cr = macos_prefs::GetChargeRecord(L"logi:unit:AABBCCDD");
    assert(cr.since == 0 && cr.lastPct == -1);
    macos_prefs::RemoveKey("TestBool");
    assert(!macos_prefs::HasKey("TestBool") && macos_prefs::GetBool("TestBool", true) == true);

    // device_prefs Encode/Decode pure round-trip
    std::map<std::wstring, device_prefs::Prefs> raw;
    device_prefs::Prefs p1;
    p1.icon = L"/tmp/icon.png";
    p1.color = 0x1A2B3C;
    p1.glow = true;
    p1.warn = 25;
    p1.batteryOnly = true;
    p1.joinTo = L"dev:main";
    p1.lastSeen = 1700000123;
    p1.extra[L"futureField"] = L"xyz";
    raw[L"dev:sub"] = p1;
    raw[L"dev:empty"] = device_prefs::Prefs{};

    auto encoded = device_prefs::Encode(raw);
    assert(encoded.size() == 1);
    auto decoded = device_prefs::Decode(encoded);
    assert(decoded.size() == 1 && decoded.count(L"dev:sub") == 1);
    const auto& dp = decoded[L"dev:sub"];
    assert(dp.icon == L"/tmp/icon.png" && dp.color == 0x1A2B3C && dp.glow && dp.warn == 25);
    assert(dp.batteryOnly && dp.joinTo == L"dev:main" && dp.lastSeen == 1700000123);
    assert(dp.extra.at(L"futureField") == L"xyz");

    // device_prefs Load/Save/Find/Forget/WarnLevel/G435ReadDuringAudio
    device_prefs::Load();
    assert(device_prefs::WarnLevel(L"dev:main") == 15);
    device_prefs::Get(L"dev:main").warn = 30;
    device_prefs::Get(L"dev:sub") = p1;
    device_prefs::SetG435ReadDuringAudio(true);
    assert(device_prefs::IsG435AcbDevice(G435Acb::kDeviceKey));
    assert(device_prefs::G435ReadDuringAudio());
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Continuous);
    device_prefs::Save();

    macos_prefs::ResetForTests();
    device_prefs::Load();
    assert(device_prefs::WarnLevel(L"dev:main") == 30);
    assert(device_prefs::Find(L"dev:sub") && device_prefs::Find(L"dev:sub")->joinTo == L"dev:main");
    assert(device_prefs::G435ReadDuringAudio());

    device_prefs::SetG435ReadDuringAudio(false);
    assert(!device_prefs::G435ReadDuringAudio());
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Quiet);

    // Forget clears joined target references and G435 setting
    device_prefs::Forget(L"dev:main");
    assert(device_prefs::Find(L"dev:main") == nullptr);
    assert(device_prefs::Find(L"dev:sub")->joinTo.empty());
    device_prefs::Forget(G435Acb::kDeviceKey);
    assert(device_prefs::GetG435Monitoring() == device_prefs::G435Monitoring::Unset);
}

void TestHistoryAndIntelligence() {
    battery_history::Initialize(false);
    battery_intelligence::Initialize(false);
    assert(battery_history::ClearAll());

    const int64_t now = static_cast<int64_t>(std::time(nullptr));
    const std::wstring kMouse = L"logi:unit:HIST01";
    const std::wstring kHeadset = L"steelseries:HIST02";

    // Record discharging sequence for mouse + 1 sample for headset
    assert(battery_history::Record({ kMouse, now - 4 * 3600, 90, false }));
    assert(battery_history::Record({ kMouse, now - 3 * 3600, 82, false }));
    assert(battery_history::Record({ kMouse, now - 2 * 3600, 74, false }));
    assert(battery_history::Record({ kMouse, now - 1 * 3600, 66, false }));
    assert(battery_history::Record({ kMouse, now, 58, false }));
    assert(battery_history::Record({ kHeadset, now - 1800, 50, true }));

    auto q = battery_history::Query(kMouse, now - 5 * 3600, now);
    assert(q.size() == 5 && q.front().percent == 90 && q.back().percent == 58);

    auto stats = battery_history::RuntimeStats(kMouse, now - 5 * 3600, now);
    assert(stats.count == 5 && stats.first == 90 && stats.last == 58 && stats.lowest == 58 && stats.highest == 90);

    // Reload from TSV on disk and check KeysAtStartup()
    battery_history::Initialize(false);
    assert(battery_history::KeysAtStartup().count(kMouse) == 1);
    assert(battery_history::KeysAtStartup().count(kHeadset) == 1);
    assert(battery_history::Keys().count(kMouse) == 1);
    assert(battery_history::LastReadingTime(kMouse) == now);

    // battery_intelligence integration
    auto drain = battery_intelligence::CalculateDrainRate(
        kMouse, L"Test Mouse", battery_history::Query(kMouse, now - 5 * 3600, now), 58, false, now);
    assert(drain.hasData && drain.percentPerHour > 7.5 && drain.percentPerHour < 8.5);
    assert(drain.hoursRemaining > 6.5 && drain.hoursRemaining < 8.0);

    DeviceStatus ds;
    ds.key = kMouse;
    ds.name = L"Test Mouse";
    ds.kind = DeviceKind::Mouse;
    ds.percent = 58;
    ds.hasCapacity = true;
    ds.designCapacityMwh = 500;
    ds.fullChargeCapacityMwh = 450;
    battery_intelligence::ObserveDevice(ds, now);
    auto health = battery_intelligence::GetBatteryHealth(kMouse, ds);
    assert(health.supported && health.healthPercent == 90);

    // Charging session tracking via ObserveDevice
    ds.charging = true;
    ds.percent = 60;
    battery_intelligence::ObserveDevice(ds, now + 60);
    ds.percent = 100;
    ds.full = true;
    battery_intelligence::ObserveDevice(ds, now + 3660);
    ds.charging = false;
    ds.full = false;
    battery_intelligence::ObserveDevice(ds, now + 3720);
    auto sessions = battery_intelligence::GetChargingHistory(kMouse);
    assert(!sessions.empty() && sessions.back().completed && sessions.back().endPercent == 100);

    auto comparison = battery_intelligence::CompareConsumption({ ds }, battery_history::GetStore(), now);
    assert(comparison.size() == 1 && comparison[0].key == kMouse && comparison[0].hasData);

    // Clear one device, verify the other remains, then ClearAll
    assert(battery_history::Clear(kMouse));
    assert(battery_history::Keys().count(kMouse) == 0);
    assert(battery_history::Keys().count(kHeadset) == 1);
    assert(battery_history::ClearAll());
    assert(battery_history::Keys().empty());
    battery_intelligence::ClearChargingHistory(kMouse);
    battery_intelligence::Shutdown();

    // Demo mode must not touch TSV on disk
    battery_history::Initialize(true);
    assert(!battery_history::Record({ kMouse, now, 50, false }));
    battery_history::Initialize(false);
    assert(battery_history::Keys().empty());
}

void TestStatusJson(const SandboxGuard& sb) {
    const std::string expectedPath = sb.localDir + "/WirelessBattery/status.json";
    assert(StatusSnapshotPath() == Utf8ToWide(expectedPath));

    StatusDevice d1;
    d1.key = L"rog:1A94:ms";
    d1.name = L"ROG Harpe Ace";
    d1.via = L"2.4 GHz receiver";
    d1.kind = DeviceKind::Mouse;
    d1.percent = 12;

    StatusDevice d2;
    d2.key = L"corsair:1B27";
    d2.name = L"Corsair VOID";
    d2.via = L"2.4 GHz receiver";
    d2.kind = DeviceKind::Headset;
    d2.percent = -1;
    d2.lastPct = 42;
    d2.asleep = true;

    assert(WriteStatusSnapshot({ d1, d2 }, "snapshot", 15));
    std::string json = ReadTextFile(expectedPath);
    assert(!json.empty());
    assert(json.find("\"version\": 1") != std::string::npos);
    assert(json.find("\"source\": \"snapshot\"") != std::string::npos);
    assert(json.find("\"low\": true") != std::string::npos);
    assert(json.find("\"percent\": 42") != std::string::npos);
    assert(json.find("\"asleep\": true") != std::string::npos);
    assert(json.find("\"live\": false") != std::string::npos);

    // Ensure no temp files remain in WirelessBattery directory
    DIR* dir = ::opendir((sb.localDir + "/WirelessBattery").c_str());
    assert(dir != nullptr);
    struct dirent* ent = nullptr;
    while ((ent = ::readdir(dir)) != nullptr) {
        std::string name = ent->d_name;
        assert(name.find("status.json.tmp") == std::string::npos);
    }
    ::closedir(dir);

    assert(DeleteStatusSnapshot());
    struct stat st{};
    assert(::stat(expectedPath.c_str(), &st) != 0);
    // Deleting again when already absent stays true
    assert(DeleteStatusSnapshot());
}

void TestHotkeysMacos() {
    uint32_t code = 0xDEADBEEF;

    // 'A' genuinely maps to kVK_ANSI_A (0), and round-trips back to 'A'
    assert(hotkeys_macos::VkToMacKeyCode('A', code) && code == kVK_ANSI_A);
    assert(hotkeys_macos::MacKeyCodeToVk((uint16_t)code) == 'A');

    // Full round-trip across representative VK groups
    const unsigned vks[] = {
        'A', 'B', 'M', 'Z',
        '0', '5', '9',
        0x70, 0x74, 0x7B, 0x83,  // F1, F5, F12, F20
        0x08, 0x09, 0x0D, 0x1B, 0x20,
        0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2D, 0x2E,
        0x60, 0x69, 0x6A, 0x6B, 0x6D, 0x6E, 0x6F,
        0xBA, 0xBB, 0xBC, 0xBD, 0xBE, 0xBF, 0xC0, 0xDB, 0xDC, 0xDD, 0xDE,
        0xAD, 0xAE, 0xAF,
    };
    for (unsigned vk : vks) {
        uint32_t mac = 0xFFFF;
        assert(hotkeys_macos::VkToMacKeyCode(vk, mac));
        assert(hotkeys_macos::MacKeyCodeToVk((uint16_t)mac) == vk);
    }

    // Unmapped VKs MUST return false and MUST NOT default to 0 (kVK_ANSI_A)
    const unsigned unmapped[] = { 0, 0x13, 0x91, 0xE2, 0xFF, 0x1234 };
    for (unsigned vk : unmapped) {
        uint32_t sentinel = 0xCAFEBABE;
        assert(!hotkeys_macos::VkToMacKeyCode(vk, sentinel));
        assert(sentinel == 0xCAFEBABE);
        assert(!hotkeys_macos::IsComboAvailable({ hotkeys::kWin | hotkeys::kCtrl, vk }));
    }
    assert(hotkeys_macos::MacKeyCodeToVk(0xFFFF) == 0);

    // Modifier conversion & UI formatting
    uint32_t mods = hotkeys_macos::ModsToCarbonMods(hotkeys::kWin | hotkeys::kCtrl | hotkeys::kAlt | hotkeys::kShift);
    assert((mods & cmdKey) && (mods & controlKey) && (mods & optionKey) && (mods & shiftKey));
    assert(hotkeys_macos::MacComboText({ hotkeys::kWin | hotkeys::kShift, 'M' }) == L"⇧⌘M");

    // Catalog & search
    assert(!hotkeys_macos::MacCatalog().empty());
    assert(!hotkeys_macos::LookupMacCatalog({ hotkeys::kWin, ' ' }).empty());
    assert(!hotkeys_macos::SearchMacCatalog(L"Spotlight").empty());
    hotkeys_macos::UnregisterAll();
}

}  // namespace

int main() {
    SandboxGuard sb;
    TestSandboxPaths(sb);
    TestI18n(sb);
    TestMacosAndDevicePrefs();
    TestHistoryAndIntelligence();
    TestStatusJson(sb);
    TestHotkeysMacos();
    std::puts("macOS storage, i18n, history, intelligence, status_json, and hotkeys tests passed.");
    return 0;
}

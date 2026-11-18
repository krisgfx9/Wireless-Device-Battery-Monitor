#include "settings.h"

#include <windows.h>
#include <cwchar>
#include <set>
#include <vector>

namespace settings {

const wchar_t *kRunKey = L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
const wchar_t *kRunValue = L"WirelessBattery";

const wchar_t *kSettingsKey = L"Software\\WirelessBattery";

static std::wstring ExePath() {
    wchar_t p[MAX_PATH];
    GetModuleFileNameW(nullptr, p, MAX_PATH);
    return p;
}

// Devices the user chose to hide (by key), stored as a REG_MULTI_SZ.
static std::set<std::wstring> g_hidden;

void LoadHidden() {
    DWORD size = 0;
    if (RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, L"HiddenDevices",
                     RRF_RT_REG_MULTI_SZ, nullptr, nullptr,
                     &size) != ERROR_SUCCESS ||
        !size)
        return;
    std::vector<wchar_t> buf(size / sizeof(wchar_t) + 1, 0);
    if (RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, L"HiddenDevices",
                     RRF_RT_REG_MULTI_SZ, nullptr, buf.data(),
                     &size) != ERROR_SUCCESS)
        return;
    for (const wchar_t *p = buf.data(); *p; p += wcslen(p) + 1)
        g_hidden.insert(p);
}

static void SaveHidden() {
    std::wstring multi;
    for (const auto &k : g_hidden) {
        multi += k;
        multi.push_back(L'\0');
    }
    multi.push_back(L'\0');
    RegSetKeyValueW(HKEY_CURRENT_USER, kSettingsKey, L"HiddenDevices",
                    REG_MULTI_SZ, multi.data(),
                    (DWORD)(multi.size() * sizeof(wchar_t)));
}

bool IsHidden(const std::wstring &key) { return g_hidden.count(key) != 0; }


static bool LoadBoolSetting(const wchar_t *name, bool defaultVal) {
    DWORD v = defaultVal ? 1 : 0, sz = sizeof(v);
    RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, name, RRF_RT_REG_DWORD,
                 nullptr, &v, &sz);
    return v != 0;
}

static void SaveBoolSetting(const wchar_t *name, bool on) {
    DWORD v = on ? 1 : 0;
    RegSetKeyValueW(HKEY_CURRENT_USER, kSettingsKey, name, REG_DWORD, &v,
                    sizeof(v));
}

bool LoadWidgetMode() { return LoadBoolSetting(L"TaskbarWidget", true); }
void SaveWidgetMode(bool on) { SaveBoolSetting(L"TaskbarWidget", on); }
bool LoadHideLastKnown() {
    return LoadBoolSetting(L"HideLastKnownDevices", false);
}
void SaveHideLastKnown(bool on) {
    SaveBoolSetting(L"HideLastKnownDevices", on);
}

bool AutostartEnabled() {
    wchar_t buf[MAX_PATH * 2];
    DWORD sz = sizeof(buf);
    if (RegGetValueW(HKEY_CURRENT_USER, kRunKey, kRunValue, RRF_RT_REG_SZ,
                     nullptr, buf, &sz) != ERROR_SUCCESS)
        return false;
    return _wcsicmp(buf, (L"\"" + ExePath() + L"\"").c_str()) == 0;
}

void SetAutostart(bool on) {
    HKEY k;
    if (RegOpenKeyExW(HKEY_CURRENT_USER, kRunKey, 0, KEY_SET_VALUE, &k) !=
        ERROR_SUCCESS)
        return;
    if (on) {
        std::wstring v = L"\"" + ExePath() + L"\"";
        RegSetValueExW(k, kRunValue, 0, REG_SZ, (const BYTE *)v.c_str(),
                       (DWORD)((v.size() + 1) * sizeof(wchar_t)));
    } else {
        RegDeleteValueW(k, kRunValue);
    }
    RegCloseKey(k);
}

void ToggleHidden(const std::wstring &key) {
    if (!g_hidden.erase(key)) g_hidden.insert(key);
    SaveHidden();
}

} // namespace settings

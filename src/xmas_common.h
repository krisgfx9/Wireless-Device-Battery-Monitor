#pragma once
// What the Christmas greeting (src/greeting.cpp) needs: its settings and the screen's DPI. Header-only.
#include <windows.h>

namespace xmas_common {

constexpr const wchar_t* kSettingsKey = L"Software\\WirelessBattery";

// Settings: HKCU\Software\WirelessBattery, shared with the other Krispy apps.
inline DWORD Load(const wchar_t* name, DWORD def) {
    DWORD v = def, sz = sizeof(v);
    if (RegGetValueW(HKEY_CURRENT_USER, kSettingsKey, name, RRF_RT_REG_DWORD, nullptr, &v, &sz) != ERROR_SUCCESS) v = def;
    return v;
}
inline void Save(const wchar_t* name, DWORD v) {
    RegSetKeyValueW(HKEY_CURRENT_USER, kSettingsKey, name, REG_DWORD, &v, sizeof(v));
}

inline UINT MonitorDpi(HMONITOR mon) {
    UINT dpiX = 96, dpiY = 96;
    using GetDpiForMonitorFn = HRESULT(WINAPI*)(HMONITOR, int, UINT*, UINT*);
    static HMODULE sh = LoadLibraryExW(L"shcore.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (sh)
        if (auto f = (GetDpiForMonitorFn)(void*)GetProcAddress(sh, "GetDpiForMonitor")) f(mon, 0, &dpiX, &dpiY);
    return dpiX ? dpiX : 96;
}

}  // namespace xmas_common

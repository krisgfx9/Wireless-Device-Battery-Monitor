// Wireless Battery - tray app showing the battery level of wireless mice,
// headsets and Bluetooth devices.
#include <windows.h>
#include <shellapi.h>
#include <dbt.h>
#include <initguid.h>
#include <hidclass.h>

#include <algorithm>
#include <cstdio>
#include <map>
#include <string>
#include <vector>

#include "devices.h"
#include "widget.h"
#include "settings.h"

namespace {

constexpr UINT WM_TRAY = WM_APP + 1;
constexpr UINT WM_RESULTS = WM_APP + 2;
constexpr UINT WM_WIDGET_CLICK = WM_APP + 3;
constexpr UINT_PTR TIMER_DEBOUNCE = 1;
constexpr UINT_PTR TIMER_WIDGET = 2;
constexpr DWORD POLL_INTERVAL_MS = 60 * 1000;
constexpr int DEFAULT_BATTERY_GRACE_SEC = 180;
constexpr int LOW_BATTERY = 15;
constexpr UINT PLACEHOLDER_ID = 1;

enum MenuId : UINT {
    ID_REFRESH = 100,
    ID_AUTOSTART,
    ID_HIDE_LAST_KNOWN,
    ID_EXIT,
    ID_MODE_WIDGET,
    ID_MODE_TRAY,
    ID_DEVICE_FIRST = 1000
};

const wchar_t *kAppName = L"Wireless Battery";

HINSTANCE g_inst;
HWND g_hwnd;
HANDLE g_refreshEvt, g_stopEvt, g_worker;
UINT g_taskbarCreatedMsg;
bool g_lightTaskbar;
bool g_wantWidget =
    true; // user's choice: taskbar widget (default) or tray icons
bool g_useWidget = false; // what is actually shown right now
bool g_hideLastKnown =
    false; // hide (last known) / asleep devices from taskbar and tray

struct TrayEntry {
    UINT uid = 0;
    DeviceStatus st;
    int lastPct = -1;
    std::wstring lastLevelText;
    std::wstring lastBatteryTime;
    ULONGLONG lastBatteryTick = 0;
    bool missing = false;
    bool added = false;
    bool lowWarned = false;
    std::wstring
        iconSig; // what the current icon shows, to avoid needless redraws
    HICON icon = nullptr;
};
std::map<std::wstring, TrayEntry> g_entries;
bool g_placeholder = false;
HICON g_placeholderIcon = nullptr;

// ---- helpers
// ----------------------------------------------------------------------------------

UINT StableId(const std::wstring &key) {
    UINT h = 2166136261u;
    for (wchar_t c : key) {
        h ^= c;
        h *= 16777619u;
    }
    return (h & 0x7FFFFFFF) | 0x100;
}

bool ReadLightTaskbar() {
    DWORD v = 0, sz = sizeof(v);
    if (RegGetValueW(HKEY_CURRENT_USER,
                     L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Pe"
                     L"rsonalize",
                     L"SystemUsesLightTheme", RRF_RT_REG_DWORD, nullptr, &v,
                     &sz) == ERROR_SUCCESS)
        return v != 0;
    return false;
}

bool IsEntryHidden(const TrayEntry &e) {
    return settings::IsHidden(e.st.key) ||
           (g_hideLastKnown &&
            (e.st.asleep || (e.st.percent < 0 && e.lastPct >= 0)));
}

// ---- icon rendering
// ---------------------------------------------------------------------------
// Draws the percentage as large digits with a small level bar underneath. GDI
// text is rendered white-on-black into a scratch bitmap and its brightness is
// used as the alpha channel, which gives smooth edges on the transparent icon.

struct Rgb {
    BYTE r, g, b;
};

HICON RenderIcon(const std::wstring &text, int barPct, Rgb textColor,
                 Rgb barColor, bool dim) {
    HWND taskbar = FindWindowW(L"Shell_TrayWnd", nullptr);
    UINT dpi = taskbar ? GetDpiForWindow(taskbar) : 0;
    const int S =
        GetSystemMetricsForDpi(SM_CXSMICON, dpi ? dpi : GetDpiForSystem());
    const int barH = std::max(2, S / 8);
    const int textH = S - barH - 1;

    HDC dc = CreateCompatibleDC(nullptr);
    BITMAPINFO bi{};
    bi.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    bi.bmiHeader.biPlanes = 1;
    bi.bmiHeader.biBitCount = 32;
    bi.bmiHeader.biCompression = BI_RGB;

    // scratch bitmap for the glyphs
    const int W = S * 3, H = S * 2;
    bi.bmiHeader.biWidth = W;
    bi.bmiHeader.biHeight = -H;
    void *sbits = nullptr;
    HBITMAP scratch =
        CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &sbits, nullptr, 0);
    HGDIOBJ oldBmp = SelectObject(dc, scratch);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    auto *sp = static_cast<DWORD *>(sbits);

    int bx0 = 0, by0 = 0, bx1 = -1, by1 = -1;
    for (int fh = textH * 2; fh >= 6; fh--) {
        HFONT f = CreateFontW(-fh, 0, 0, 0, FW_BOLD, 0, 0, 0, DEFAULT_CHARSET,
                              OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                              ANTIALIASED_QUALITY, DEFAULT_PITCH, L"Segoe UI");
        HGDIOBJ oldF = SelectObject(dc, f);
        SetTextCharacterExtra(dc, text.size() >= 3 ? -1 : 0);
        memset(sbits, 0, (size_t)W * H * 4);
        TextOutW(dc, 2, 0, text.c_str(), (int)text.size());
        GdiFlush();
        SelectObject(dc, oldF);
        DeleteObject(f);
        bx0 = W;
        by0 = H;
        bx1 = -1;
        by1 = -1;
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++)
                if (sp[y * W + x] & 0xFF) {
                    bx0 = std::min(bx0, x);
                    bx1 = std::max(bx1, x);
                    by0 = std::min(by0, y);
                    by1 = std::max(by1, y);
                }
        if (bx1 < 0)
            break;
        if (bx1 - bx0 + 1 <= S && by1 - by0 + 1 <= textH)
            break;
    }

    // final icon bitmap
    bi.bmiHeader.biWidth = S;
    bi.bmiHeader.biHeight = -S;
    void *ibits = nullptr;
    HBITMAP color =
        CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &ibits, nullptr, 0);
    auto *ip = static_cast<DWORD *>(ibits);
    memset(ip, 0, (size_t)S * S * 4);
    const int alphaScale = dim ? 140 : 255;
    auto put = [&](int x, int y, Rgb c, int a) {
        if (x < 0 || y < 0 || x >= S || y >= S || a <= 0)
            return;
        a = a * alphaScale / 255;
        ip[y * S + x] = ((DWORD)a << 24) | ((DWORD)c.r << 16) |
                        ((DWORD)c.g << 8) | c.b; // straight alpha
    };
    if (bx1 >= 0) {
        int gw = bx1 - bx0 + 1, gh = by1 - by0 + 1;
        int ox = (S - gw) / 2, oy = (textH - gh) / 2;
        for (int y = 0; y < gh; y++)
            for (int x = 0; x < gw; x++)
                put(ox + x, oy + y, textColor,
                    sp[(by0 + y) * W + (bx0 + x)] & 0xFF);
    }
    // level bar: faint track + filled part
    int fill =
        barPct < 0 ? 0 : std::max(barPct > 0 ? 1 : 0, (barPct * S + 50) / 100);
    for (int y = S - barH; y < S; y++)
        for (int x = 0; x < S; x++) {
            if (x < fill)
                put(x, y, barColor, 255);
            else
                put(x, y, g_lightTaskbar ? Rgb{0, 0, 0} : Rgb{255, 255, 255},
                    70);
        }

    SelectObject(dc, oldBmp);
    DeleteObject(scratch);
    DeleteDC(dc);

    HBITMAP mask = CreateBitmap(S, S, 1, 1, nullptr);
    {
        HDC mdc = CreateCompatibleDC(nullptr);
        HGDIOBJ o = SelectObject(mdc, mask);
        PatBlt(mdc, 0, 0, S, S, BLACKNESS);
        SelectObject(mdc, o);
        DeleteDC(mdc);
    }
    ICONINFO ii{TRUE, 0, 0, mask, color};
    HICON icon = CreateIconIndirect(&ii);
    DeleteObject(mask);
    DeleteObject(color);
    return icon;
}

Rgb Foreground() { return g_lightTaskbar ? Rgb{0, 0, 0} : Rgb{255, 255, 255}; }

HICON IconFor(int pct, bool charging, bool dim) {
    Rgb fg = Foreground();
    Rgb bar = charging             ? Rgb{0, 170, 255}
              : pct <= LOW_BATTERY ? Rgb{232, 32, 48}
              : pct <= 30          ? Rgb{255, 150, 0}
                                   : Rgb{30, 190, 90};
    Rgb text =
        (!charging && pct >= 0 && pct <= LOW_BATTERY) ? Rgb{240, 50, 60} : fg;
    std::wstring t = pct < 0 ? L"?" : std::to_wstring(pct);
    return RenderIcon(t, pct, text, bar, dim);
}

// ---- tray management
// --------------------------------------------------------------------------

void CopyTip(wchar_t *dst, size_t cap, const std::wstring &s) {
    wcsncpy(dst, s.c_str(), cap - 1);
    dst[cap - 1] = 0;
}

std::wstring StatusText(const TrayEntry &e) {
    const auto &s = e.st;
    if (!s.connected)
        return L"off / not connected";
    std::wstring t;
    if (!s.levelText.empty() && s.percent >= 0)
        t = s.levelText;
    else if (s.percent >= 0)
        t = std::to_wstring(s.percent) + L"%";
    else if (e.lastPct >= 0) {
        t = e.lastLevelText.empty() ? std::to_wstring(e.lastPct) + L"%"
                                    : e.lastLevelText;
        t += L" (last known)";
    }
    else
        t = L"unknown";
    if (s.charging)
        t += L", charging";
    if (s.asleep)
        t += L", asleep";
    if (e.missing)
        t += L", no reading this scan";
    if (!e.lastBatteryTime.empty())
        t += L" | Last read: " + e.lastBatteryTime;
    return t;
}

void TrayCall(DWORD msg, UINT uid, HICON icon, const std::wstring &tip,
              const wchar_t *infoTitle = nullptr,
              const std::wstring &info = L"") {
    NOTIFYICONDATAW nid{sizeof(nid)};
    nid.hWnd = g_hwnd;
    nid.uID = uid;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
    nid.uCallbackMessage = WM_TRAY;
    nid.hIcon = icon;
    CopyTip(nid.szTip, ARRAYSIZE(nid.szTip), tip);
    if (infoTitle) {
        nid.uFlags |= NIF_INFO;
        CopyTip(nid.szInfoTitle, ARRAYSIZE(nid.szInfoTitle), infoTitle);
        CopyTip(nid.szInfo, ARRAYSIZE(nid.szInfo), info);
        nid.dwInfoFlags = NIIF_WARNING;
    }
    Shell_NotifyIconW(msg, &nid);
    if (msg == NIM_ADD) {
        nid.uVersion = NOTIFYICON_VERSION_4;
        Shell_NotifyIconW(NIM_SETVERSION, &nid);
    }
}

void TrayDelete(UINT uid) {
    NOTIFYICONDATAW nid{sizeof(nid)};
    nid.hWnd = g_hwnd;
    nid.uID = uid;
    Shell_NotifyIconW(NIM_DELETE, &nid);
}

void UpdatePlaceholder() {
    if (g_useWidget) {
        if (g_placeholder) {
            TrayDelete(PLACEHOLDER_ID);
            g_placeholder = false;
        }
        return;
    }
    bool any = false;
    for (auto &[k, e] : g_entries)
        any |= e.added;
    if (!any && !g_placeholder) {
        if (!g_placeholderIcon)
            g_placeholderIcon =
                RenderIcon(L"-", -1, Foreground(), Foreground(), true);
        TrayCall(NIM_ADD, PLACEHOLDER_ID, g_placeholderIcon,
                 L"Wireless Battery\nNo devices with battery info found");
        g_placeholder = true;
    } else if (any && g_placeholder) {
        TrayDelete(PLACEHOLDER_ID);
        g_placeholder = false;
    }
}

void ApplyEntry(TrayEntry &e) {
    const auto &s = e.st;
    bool visible = s.connected && !g_useWidget && !IsEntryHidden(e);
    if (!visible) {
        if (e.added) {
            TrayDelete(e.uid);
            e.added = false;
        }
        return;
    }
    int shown = s.percent >= 0 ? s.percent : e.lastPct;
    bool dim = s.percent < 0;
    std::wstring sig = std::to_wstring(shown) + (s.charging ? L"c" : L"") +
                       (dim ? L"d" : L"") + (g_lightTaskbar ? L"l" : L"k");
    if (sig != e.iconSig || !e.icon) {
        if (e.icon)
            DestroyIcon(e.icon);
        e.icon = IconFor(shown, s.charging, dim);
        e.iconSig = sig;
    }
    std::wstring tip = s.name + L"\n" + StatusText(e);

    const wchar_t *infoTitle = nullptr;
    std::wstring info;
    if (s.charging || shown > LOW_BATTERY + 10)
        e.lowWarned = false;
    if (!s.charging && s.percent >= 0 && s.percent <= LOW_BATTERY &&
        !e.lowWarned) {
        e.lowWarned = true;
        infoTitle = L"Low battery";
        info = s.name + L" is at " + std::to_wstring(s.percent) + L"%";
    }
    TrayCall(e.added ? NIM_MODIFY : NIM_ADD, e.uid, e.icon, tip, infoTitle,
             info);
    e.added = true;
}

int KindOrder(DeviceKind k) { // headset first, then mouse, ... (matches the
                              // left-to-right layout)
    switch (k) {
    case DeviceKind::Headset:
        return 0;
    case DeviceKind::Mouse:
        return 1;
    case DeviceKind::Keyboard:
        return 2;
    case DeviceKind::Gamepad:
        return 3;
    default:
        return 4;
    }
}

void UpdateWidget() {
    if (!g_useWidget)
        return;
    std::vector<const TrayEntry *> list;
    for (auto &[k, e] : g_entries)
        if (e.st.connected && !IsEntryHidden(e))
            list.push_back(&e);
    std::sort(list.begin(), list.end(),
              [](const TrayEntry *a, const TrayEntry *b) {
                  int ka = KindOrder(a->st.kind), kb = KindOrder(b->st.kind);
                  return ka != kb ? ka < kb : a->st.name < b->st.name;
              });
    std::vector<WidgetItem> items;
    std::wstring tip;
    for (auto *e : list) {
        WidgetItem it;
        it.kind = e->st.kind;
        it.percent = e->st.percent >= 0 ? e->st.percent : e->lastPct;
        it.text = e->st.percent >= 0 ? e->st.levelText : e->lastLevelText;
        it.charging = e->st.charging;
        it.dim = e->st.percent < 0;
        it.low = !it.charging && it.percent >= 0 && it.percent <= LOW_BATTERY;
        it.bluetooth = e->st.via == L"Bluetooth";
        items.push_back(it);
        if (!tip.empty())
            tip += L"\n";
        tip += e->st.name + L": " + StatusText(*e);
    }
    if (tip.empty())
        tip = L"Wireless Battery: no devices with battery info found";
    widget::SetItems(items, tip);
}

void OnResults(std::vector<DeviceStatus> &results) {
    const ULONGLONG now = GetTickCount64();
    SYSTEMTIME localTime{};
    GetLocalTime(&localTime);
    wchar_t timestamp[32];
    swprintf(timestamp, ARRAYSIZE(timestamp), L"%02u/%02u %02u:%02u:%02u",
             unsigned(localTime.wDay), unsigned(localTime.wMonth),
             unsigned(localTime.wHour), unsigned(localTime.wMinute),
             unsigned(localTime.wSecond));
    std::map<std::wstring, bool> seen;
    for (auto &s : results) {
        auto &e = g_entries[s.key];
        if (!e.uid)
            e.uid = StableId(s.key);
        e.st = s;
        e.missing = false;
        if (s.connected && !s.asleep && s.percent >= 0 && s.percent <= 100) {
            e.lastPct = s.percent;
            e.lastLevelText = s.levelText;
            e.lastBatteryTick = now;
            e.lastBatteryTime = timestamp;
        } else {
            e.st.percent = -1;
        }
        seen[s.key] = true;
    }
    for (auto it = g_entries.begin(); it != g_entries.end();) {
        auto &e = it->second;
        const int graceSec = e.st.graceSec > 0 ? e.st.graceSec
                                                : DEFAULT_BATTERY_GRACE_SEC;
        if (!e.st.connected || now - e.lastBatteryTick >= ULONGLONG(graceSec) * 1000) {
            e.lastPct = -1;
            e.lastLevelText.clear();
        }
        if (!seen.count(it->first) && e.st.connected && e.lastPct >= 0) {
            e.st.percent = -1;
            e.st.asleep = false;
            e.st.charging = false;
            e.missing = true;
        }
        if (!seen.count(it->first) && (!e.st.connected || e.lastPct < 0)) {
            if (it->second.added)
                TrayDelete(it->second.uid);
            if (it->second.icon)
                DestroyIcon(it->second.icon);
            it = g_entries.erase(it);
        } else {
            ApplyEntry(e);
            ++it;
        }
    }
    UpdatePlaceholder();
    UpdateWidget();
}

// Makes the actual display match the chosen mode; falls back to tray icons if
// the taskbar widget cannot be created (e.g. Explorer not ready yet). Called
// once a second.
void Reconcile() {
    bool alive = g_wantWidget && widget::Alive();
    if (g_wantWidget && !alive)
        alive = widget::Create(g_inst, g_hwnd, WM_WIDGET_CLICK, g_lightTaskbar);
    if (!g_wantWidget)
        widget::Destroy();
    bool changed = alive != g_useWidget;
    g_useWidget = alive;
    if (changed) {
        for (auto &[k, e] : g_entries)
            ApplyEntry(e);
        UpdatePlaceholder();
        UpdateWidget();
    } else if (g_useWidget) {
        widget::Reposition();
    }
}

void SetMode(bool useWidget) {
    g_wantWidget = useWidget;
    settings::SaveWidgetMode(useWidget);
    Reconcile();
}

void SetHideLastKnown(bool on) {
    g_hideLastKnown = on;
    settings::SaveHideLastKnown(on);
    for (auto &[k, e] : g_entries)
        ApplyEntry(e);
    UpdatePlaceholder();
    UpdateWidget();
}

void ReAddAll() {
    g_placeholder = false;
    for (auto &[k, e] : g_entries) {
        e.added = false;
        ApplyEntry(e);
    }
    UpdatePlaceholder();
}

void RedrawAll() {
    if (g_placeholderIcon) {
        DestroyIcon(g_placeholderIcon);
        g_placeholderIcon = nullptr;
        if (g_placeholder) {
            TrayDelete(PLACEHOLDER_ID);
            g_placeholder = false;
        }
    }
    for (auto &[k, e] : g_entries) {
        e.iconSig.clear();
        ApplyEntry(e);
    }
    UpdatePlaceholder();
}

void ShowMenu() {
    HMENU m = CreatePopupMenu();
    std::vector<std::wstring> keys; // menu id ID_DEVICE_FIRST + i -> device key
    if (g_entries.empty())
        AppendMenuW(m, MF_STRING | MF_GRAYED, 0,
                    L"No devices with battery info found");
    else
        AppendMenuW(m, MF_STRING | MF_GRAYED, 0,
                    L"Click a device to show or hide it");
    for (auto &[k, e] : g_entries) {
        std::wstring line =
            e.st.name + L":  " + StatusText(e) + L"   [" + e.st.via + L"]";
        AppendMenuW(m, MF_STRING | (settings::IsHidden(k) ? 0 : MF_CHECKED),
                    ID_DEVICE_FIRST + (UINT)keys.size(), line.c_str());
        keys.push_back(k);
    }
    AppendMenuW(m, MF_STRING | (g_hideLastKnown ? MF_CHECKED : 0),
                ID_HIDE_LAST_KNOWN, L"Hide last known / asleep devices");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING | (g_wantWidget ? MF_CHECKED : 0), ID_MODE_WIDGET,
                L"Show on the taskbar (icon + percentage)");
    AppendMenuW(m, MF_STRING | (!g_wantWidget ? MF_CHECKED : 0), ID_MODE_TRAY,
                L"Show as tray icons");
    CheckMenuRadioItem(m, ID_MODE_WIDGET, ID_MODE_TRAY,
                       g_wantWidget ? ID_MODE_WIDGET : ID_MODE_TRAY,
                       MF_BYCOMMAND);
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, ID_REFRESH, L"Refresh now");
    AppendMenuW(m, MF_STRING | (settings::AutostartEnabled() ? MF_CHECKED : 0),
                ID_AUTOSTART, L"Start with Windows");
    AppendMenuW(m, MF_SEPARATOR, 0, nullptr);
    AppendMenuW(m, MF_STRING, ID_EXIT, L"Exit");
    POINT pt;
    GetCursorPos(&pt);
    SetForegroundWindow(g_hwnd);
    UINT cmd = TrackPopupMenu(m, TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
                              pt.x, pt.y, 0, g_hwnd, nullptr);
    PostMessageW(g_hwnd, WM_NULL, 0, 0);
    DestroyMenu(m);
    switch (cmd) {
    case ID_REFRESH:
        SetEvent(g_refreshEvt);
        break;
    case ID_AUTOSTART:
        settings::SetAutostart(!settings::AutostartEnabled());
        break;
    case ID_HIDE_LAST_KNOWN:
        SetHideLastKnown(!g_hideLastKnown);
        break;
    case ID_MODE_WIDGET:
        SetMode(true);
        break;
    case ID_MODE_TRAY:
        SetMode(false);
        break;
    case ID_EXIT:
        DestroyWindow(g_hwnd);
        break;
    default:
        if (cmd >= ID_DEVICE_FIRST && cmd < ID_DEVICE_FIRST + keys.size()) {
            const std::wstring &key = keys[cmd - ID_DEVICE_FIRST];
            settings::ToggleHidden(key);
            auto it = g_entries.find(key);
            if (it != g_entries.end())
                ApplyEntry(it->second);
            UpdatePlaceholder();
            UpdateWidget();
        }
    }
}

// ---- worker thread
// ----------------------------------------------------------------------------

DWORD WINAPI Worker(LPVOID) {
    for (;;) {
        auto *v = new std::vector<DeviceStatus>(PollAllDevices());
        if (!PostMessageW(g_hwnd, WM_RESULTS, 0, (LPARAM)v))
            delete v;
        HANDLE hs[2] = {g_stopEvt, g_refreshEvt};
        if (WaitForMultipleObjects(2, hs, FALSE, POLL_INTERVAL_MS) ==
            WAIT_OBJECT_0)
            return 0;
    }
}

void RefreshSoon(UINT ms) { SetTimer(g_hwnd, TIMER_DEBOUNCE, ms, nullptr); }

LRESULT CALLBACK WndProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    if (msg == g_taskbarCreatedMsg && msg != 0) { // Explorer restarted
        widget::Destroy();
        g_useWidget = false;
        ReAddAll();
        Reconcile();
        return 0;
    }
    switch (msg) {
    case WM_RESULTS: {
        auto *v = reinterpret_cast<std::vector<DeviceStatus> *>(lp);
        OnResults(*v);
        delete v;
        return 0;
    }
    case WM_TRAY:
        switch (LOWORD(lp)) {
        case WM_CONTEXTMENU:
        case NIN_SELECT:
        case NIN_KEYSELECT:
            ShowMenu();
            break;
        }
        return 0;
    case WM_WIDGET_CLICK:
        ShowMenu();
        return 0;
    case WM_ENDSESSION: // sign-out / shutdown / installer restart manager
        if (wp)
            DestroyWindow(h);
        return 0;
    case WM_DEVICECHANGE:
        if (wp == DBT_DEVICEARRIVAL || wp == DBT_DEVICEREMOVECOMPLETE)
            RefreshSoon(2500);
        return TRUE;
    case WM_POWERBROADCAST:
        if (wp == PBT_APMRESUMEAUTOMATIC)
            RefreshSoon(5000);
        return TRUE;
    case WM_TIMER:
        if (wp == TIMER_DEBOUNCE) {
            KillTimer(h, TIMER_DEBOUNCE);
            SetEvent(g_refreshEvt);
        }
        if (wp == TIMER_WIDGET)
            Reconcile();
        return 0;
    case WM_SETTINGCHANGE:
        if (lp && !lstrcmpW((LPCWSTR)lp, L"ImmersiveColorSet")) {
            bool light = ReadLightTaskbar();
            if (light != g_lightTaskbar) {
                g_lightTaskbar = light;
                RedrawAll();
                widget::SetLightTheme(light);
            }
        }
        return 0;
    case WM_DESTROY:
        KillTimer(h, TIMER_WIDGET);
        widget::Destroy();
        SetEvent(g_stopEvt);
        if (g_worker)
            WaitForSingleObject(g_worker, 5000);
        for (auto &[k, e] : g_entries) {
            if (e.added)
                TrayDelete(e.uid);
            if (e.icon)
                DestroyIcon(e.icon);
        }
        if (g_placeholder)
            TrayDelete(PLACEHOLDER_ID);
        PostQuitMessage(0);
        return 0;
    }
    return DefWindowProcW(h, msg, wp, lp);
}

// `WirelessBattery.exe --list` prints what it finds, `--dump` every HID
// collection.
int ListToConsole(bool dump) {
    HANDLE out = GetStdHandle(STD_OUTPUT_HANDLE);
    if (!out || out == INVALID_HANDLE_VALUE) {
        if (AttachConsole(ATTACH_PARENT_PROCESS))
            out = CreateFileW(L"CONOUT$", GENERIC_WRITE, FILE_SHARE_WRITE,
                              nullptr, OPEN_EXISTING, 0, nullptr);
    }
    auto write = [&](const std::wstring &s) {
        int n = WideCharToMultiByte(CP_UTF8, 0, s.c_str(), (int)s.size(),
                                    nullptr, 0, nullptr, nullptr);
        std::string u(n, 0);
        WideCharToMultiByte(CP_UTF8, 0, s.c_str(), (int)s.size(), u.data(), n,
                            nullptr, nullptr);
        DWORD w;
        WriteFile(out, u.data(), (DWORD)u.size(), &w, nullptr);
    };
    if (dump) {
        write(DumpHidCollections());
        return 0;
    }
    auto list = PollAllDevices();
    if (list.empty())
        write(L"No devices with battery info found.\n");
    for (auto &s : list) {
        std::wstring line = s.name + L"  [" + s.via + L"]  ";
        if (!s.connected)
            line += L"off / not connected";
        else if (s.asleep)
            line += L"asleep";
        else if (!s.levelText.empty())
            line += s.levelText;
        else if (s.percent >= 0)
            line += std::to_wstring(s.percent) + L"%";
        else
            line += L"unknown";
        if (s.charging)
            line += L", charging";
        if (s.millivolts)
            line += L", " + std::to_wstring(s.millivolts) + L" mV";
        write(line + L"   (" + s.key + L")\n");
    }
    return 0;
}

} // namespace

int WINAPI wWinMain(HINSTANCE inst, HINSTANCE, PWSTR cmdLine, int) {
    if (cmdLine && wcsstr(cmdLine, L"--list"))
        return ListToConsole(false);
    if (cmdLine && wcsstr(cmdLine, L"--dump"))
        return ListToConsole(true);
    if (cmdLine &&
        wcsstr(
            cmdLine,
            L"--quit")) { // used by the installer before upgrading/uninstalling
        if (HWND w = FindWindowW(L"WirelessBatteryWnd", nullptr)) {
            PostMessageW(w, WM_CLOSE, 0, 0);
            for (int i = 0;
                 i < 50 && FindWindowW(L"WirelessBatteryWnd", nullptr); i++)
                Sleep(100);
        }
        return 0;
    }
    g_inst = inst;

    HANDLE mutex = CreateMutexW(nullptr, TRUE, L"Local\\WirelessBatteryTray");
    if (GetLastError() == ERROR_ALREADY_EXISTS)
        return 0;

    g_lightTaskbar = ReadLightTaskbar();
    g_taskbarCreatedMsg = RegisterWindowMessageW(L"TaskbarCreated");

    WNDCLASSEXW wc{sizeof(wc)};
    wc.lpfnWndProc = WndProc;
    wc.hInstance = inst;
    wc.lpszClassName = L"WirelessBatteryWnd";
    RegisterClassExW(&wc);
    // A hidden top-level window (not message-only) so it receives the
    // TaskbarCreated broadcast.
    g_hwnd =
        CreateWindowExW(WS_EX_TOOLWINDOW, wc.lpszClassName, kAppName, WS_POPUP,
                        0, 0, 0, 0, nullptr, nullptr, inst, nullptr);
    if (!g_hwnd)
        return 1;

    DEV_BROADCAST_DEVICEINTERFACE_W filter{sizeof(filter)};
    filter.dbcc_devicetype = DBT_DEVTYP_DEVICEINTERFACE;
    filter.dbcc_classguid = GUID_DEVINTERFACE_HID;
    HDEVNOTIFY notify = RegisterDeviceNotificationW(
        g_hwnd, &filter, DEVICE_NOTIFY_WINDOW_HANDLE);

    g_refreshEvt = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    g_stopEvt = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    g_wantWidget = settings::LoadWidgetMode();
    g_hideLastKnown = settings::LoadHideLastKnown();
    settings::LoadHidden();
    Reconcile();
    UpdatePlaceholder(); // something to click on until the first poll finishes
    SetTimer(g_hwnd, TIMER_WIDGET, 1000, nullptr);
    g_worker = CreateThread(nullptr, 0, Worker, nullptr, 0, nullptr);

    MSG m;
    while (GetMessageW(&m, nullptr, 0, 0) > 0) {
        TranslateMessage(&m);
        DispatchMessageW(&m);
    }
    // drain results posted after shutdown started
    while (PeekMessageW(&m, nullptr, WM_RESULTS, WM_RESULTS, PM_REMOVE))
        delete reinterpret_cast<std::vector<DeviceStatus> *>(m.lParam);
    if (notify)
        UnregisterDeviceNotification(notify);
    if (g_worker)
        CloseHandle(g_worker);
    ReleaseMutex(mutex);
    return 0;
}

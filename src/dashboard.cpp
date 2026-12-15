#ifndef NOMINMAX
#define NOMINMAX
#endif
#include "dashboard.h"
#include "battery_intelligence.h"
#include "brands.h"
#include "alert_rules.h"
#include "device_aliases.h"
#include "i18n.h"
#include "ui_motion.h"

#include <windows.h>
#include <commctrl.h>
#include <algorithm>
#include <cmath>
#include <ctime>
#include <map>
#include <vector>
#include <string>

namespace dashboard {
namespace {

const wchar_t kDashboardClass[] = L"BatteryHubDashboardWindow";
HWND g_dashWnd = nullptr;

constexpr UINT_PTR kAnimTimer = 1;
constexpr DWORD kViewEnterTotalMs = ui_motion::kStaggerMaxDelayMs + ui_motion::kStaggerItemDurMs;

int g_selectedTab = 0; // 0: Overview, 1: Details, 2: Comparison, 3: Charging History
int g_selectedDeviceIndex = 0;
DeviceKind g_filterKind = DeviceKind::Other;
int g_hoverTab = -1;
int g_hoverCard = -1;
int g_hoverRow = -1;
int g_tableRowCount = 0;
bool g_trackingMouse = false;

ui_motion::Tween g_tabSlide;
double g_tabHover[4] = {};
std::vector<double> g_cardHover;
std::vector<double> g_rowHover;
std::map<std::wstring, double> g_displayPct;
ULONGLONG g_viewEnterTick = 0;
ULONGLONG g_lastStepTick = 0;
UINT g_timerInterval = 0;

std::vector<DeviceStatus> g_devices;
battery_history::Store g_store;

// Graphite neutral ramp + single accent + toned semantic colors
struct Palette {
    COLORREF bg, panel, card, hover, border, grid, text, muted, subtle, blue, green, red, orange, activeTab, btnBg;
};
constexpr Palette kDark = {
    RGB(20, 20, 21), RGB(25, 25, 27), RGB(32, 32, 35), RGB(38, 38, 42), RGB(44, 44, 48), RGB(35, 35, 39),
    RGB(237, 237, 237), RGB(161, 161, 166), RGB(120, 120, 126), RGB(88, 166, 255), RGB(76, 195, 138),
    RGB(229, 72, 77), RGB(230, 155, 56), RGB(38, 38, 42), RGB(25, 25, 27)
};
constexpr Palette kLight = {
    RGB(246, 246, 248), RGB(255, 255, 255), RGB(242, 242, 245), RGB(236, 236, 240), RGB(224, 224, 228), RGB(232, 232, 236),
    RGB(23, 23, 23), RGB(82, 82, 88), RGB(115, 115, 122), RGB(0, 103, 192), RGB(22, 163, 74),
    RGB(220, 38, 38), RGB(202, 118, 12), RGB(255, 255, 255), RGB(242, 242, 245)
};

bool g_light = false;
bool AppsUseLightTheme() {
    DWORD v = 1, sz = sizeof(v);
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize",
                 L"AppsUseLightTheme", RRF_RT_REG_DWORD, nullptr, &v, &sz);
    return v != 0;
}
const Palette& P() { return g_light ? kLight : kDark; }

HFONT g_fontRegular = nullptr;
HFONT g_fontMedium = nullptr;
HFONT g_fontTitle = nullptr;
HFONT g_fontValue = nullptr;
HFONT g_fontSmall = nullptr;
HFONT g_fontIcon = nullptr;
HFONT g_fontIconSmall = nullptr;

int Ui(HWND w, int logical) {
    UINT dpi = w ? GetDpiForWindow(w) : 96;
    return MulDiv(logical, dpi ? static_cast<int>(dpi) : 96, 96);
}

void ApplyTheme(HWND w) {
    g_light = AppsUseLightTheme();
    HMODULE lib = LoadLibraryExW(L"dwmapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!lib) return;
    using AttributeFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);
    auto fn = reinterpret_cast<AttributeFn>(GetProcAddress(lib, "DwmSetWindowAttribute"));
    if (fn) {
        BOOL dark = !g_light;
        if (FAILED(fn(w, 20, &dark, sizeof(dark)))) fn(w, 19, &dark, sizeof(dark));
        int corner = 2;  // DWMWCP_ROUND on Windows 11
        fn(w, 33, &corner, sizeof(corner));
    }
    FreeLibrary(lib);
}

HFONT CreateFontWithFallback(HWND w, int points, int weight, const wchar_t* preferred, const wchar_t* fallback) {
    HDC dc = GetDC(w);
    int dpi = dc ? GetDeviceCaps(dc, LOGPIXELSY) : 96;
    for (const wchar_t* face : { preferred, fallback }) {
        HFONT f = CreateFontW(-MulDiv(points, dpi, 72), 0, 0, 0, weight, FALSE, FALSE, FALSE,
                              DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                              CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, face);
        wchar_t got[LF_FACESIZE] = {};
        if (dc) {
            HGDIOBJ old = SelectObject(dc, f);
            GetTextFaceW(dc, LF_FACESIZE, got);
            SelectObject(dc, old);
        }
        if (!_wcsicmp(got, face) || face == fallback) {
            if (dc) ReleaseDC(w, dc);
            return f;
        }
        DeleteObject(f);
    }
    if (dc) ReleaseDC(w, dc);
    return nullptr;
}

void CreateFonts(HWND w) {
    g_fontRegular = CreateFontWithFallback(w, 10, FW_NORMAL, L"Segoe UI Variable Text", L"Segoe UI");
    g_fontMedium = CreateFontWithFallback(w, 10, FW_MEDIUM, L"Segoe UI Variable Text", L"Segoe UI");
    g_fontTitle = CreateFontWithFallback(w, 13, FW_SEMIBOLD, L"Segoe UI Variable Display", L"Segoe UI");
    g_fontValue = CreateFontWithFallback(w, 22, FW_MEDIUM, L"Segoe UI Variable Display", L"Segoe UI");
    g_fontSmall = CreateFontWithFallback(w, 9, FW_NORMAL, L"Segoe UI Variable Text", L"Segoe UI");
    g_fontIcon = CreateFontWithFallback(w, 13, FW_NORMAL, L"Segoe Fluent Icons", L"Segoe MDL2 Assets");
    g_fontIconSmall = CreateFontWithFallback(w, 11, FW_NORMAL, L"Segoe Fluent Icons", L"Segoe MDL2 Assets");
}

void DestroyFonts() {
    for (HFONT* f : { &g_fontRegular, &g_fontMedium, &g_fontTitle, &g_fontValue, &g_fontSmall, &g_fontIcon, &g_fontIconSmall }) {
        if (*f) { DeleteObject(*f); *f = nullptr; }
    }
}

void RoundedRect(HDC dc, const RECT& r, COLORREF fill, COLORREF outline, int radius = 12) {
    HBRUSH brush = CreateSolidBrush(fill);
    HPEN pen = CreatePen(PS_SOLID, 1, outline);
    HGDIOBJ oldBrush = SelectObject(dc, brush);
    HGDIOBJ oldPen = SelectObject(dc, pen);
    RoundRect(dc, r.left, r.top, r.right, r.bottom, radius, radius);
    SelectObject(dc, oldPen);
    SelectObject(dc, oldBrush);
    DeleteObject(pen);
    DeleteObject(brush);
}

void Hairline(HDC dc, int x1, int y1, int x2, int y2, COLORREF color) {
    HPEN pen = CreatePen(PS_SOLID, 1, color);
    HGDIOBJ old = SelectObject(dc, pen);
    MoveToEx(dc, x1, y1, nullptr);
    LineTo(dc, x2, y2);
    SelectObject(dc, old);
    DeleteObject(pen);
}

void StatusDot(HDC dc, int cx, int cy, int r, COLORREF color) {
    HBRUSH br = CreateSolidBrush(color);
    HGDIOBJ oldP = SelectObject(dc, GetStockObject(NULL_PEN));
    HGDIOBJ oldB = SelectObject(dc, br);
    Ellipse(dc, cx - r, cy - r, cx + r + 1, cy + r + 1);
    SelectObject(dc, oldB);
    SelectObject(dc, oldP);
    DeleteObject(br);
}

void Text(HDC dc, const std::wstring& str, RECT r, COLORREF color, UINT flags = DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS) {
    SetTextColor(dc, color);
    SetBkMode(dc, TRANSPARENT);
    DrawTextW(dc, str.c_str(), static_cast<int>(str.size()), &r, flags | DT_NOPREFIX);
}

// Sparkline helper: draws a quiet 1px battery history trend line inside rect
void DrawSparkline(HDC dc, const RECT& rect, const std::vector<battery_history::Sample>& samples, COLORREF color, int thickness = 2) {
    if (samples.size() < 2) return;
    int w = rect.right - rect.left;
    int h = rect.bottom - rect.top;
    if (w <= 10 || h <= 10) return;

    HPEN pen = CreatePen(PS_SOLID, thickness, color);
    HGDIOBJ oldPen = SelectObject(dc, pen);

    size_t count = samples.size();
    for (size_t i = 1; i < count; ++i) {
        int x1 = rect.left + static_cast<int>((i - 1) * w / (count - 1));
        int y1 = rect.bottom - static_cast<int>(samples[i - 1].percent * h / 100);
        int x2 = rect.left + static_cast<int>(i * w / (count - 1));
        int y2 = rect.bottom - static_cast<int>(samples[i].percent * h / 100);
        y1 = std::clamp(y1, static_cast<int>(rect.top), static_cast<int>(rect.bottom));
        y2 = std::clamp(y2, static_cast<int>(rect.top), static_cast<int>(rect.bottom));
        MoveToEx(dc, x1, y1, nullptr);
        LineTo(dc, x2, y2);
    }
    SelectObject(dc, oldPen);
    DeleteObject(pen);
}

// Draw a battery progress bar (accepts fractional percent for smooth glides).
void DrawProgressBar(HDC dc, const RECT& r, double percent, COLORREF barColor, COLORREF trackColor) {
    int rad = std::max(2, static_cast<int>(r.bottom - r.top));
    RoundedRect(dc, r, trackColor, trackColor, rad);
    if (percent > 0.2) {
        int totalW = static_cast<int>(r.right - r.left);
        int fillW = std::clamp(static_cast<int>(std::lround(totalW * percent / 100.0)), rad, totalW);
        RECT fillRect{ r.left, r.top, r.left + fillW, r.bottom };
        RoundedRect(dc, fillRect, barColor, barColor, rad);
    }
}

bool AnyChargingVisible() {
    if (g_selectedTab == 0) {
        for (const auto& d : g_devices)
            if (d.connected && d.charging && !d.full) return true;
    } else if (g_selectedTab == 1 && !g_devices.empty() && g_selectedDeviceIndex >= 0 &&
               g_selectedDeviceIndex < static_cast<int>(g_devices.size())) {
        const auto& d = g_devices[g_selectedDeviceIndex];
        return d.connected && d.charging && !d.full;
    }
    return false;
}

bool StepDashboardMotion(ULONGLONG now, bool applyInstantOnly) {
    const bool allowAnim = ui_motion::AnimationsEnabled();
    if (g_cardHover.size() != g_devices.size()) g_cardHover.assign(g_devices.size(), 0.0);
    if (g_rowHover.size() < 32) g_rowHover.resize(32, 0.0);

    if (!allowAnim || applyInstantOnly) {
        if (!allowAnim) {
            g_tabSlide.Snap(static_cast<double>(g_selectedTab));
            g_viewEnterTick = 0;
            for (int i = 0; i < 4; ++i) g_tabHover[i] = (g_hoverTab == i) ? 1.0 : 0.0;
            for (size_t i = 0; i < g_cardHover.size(); ++i) g_cardHover[i] = (g_hoverCard == static_cast<int>(i)) ? 1.0 : 0.0;
            for (size_t i = 0; i < g_rowHover.size(); ++i) g_rowHover[i] = (g_hoverRow == static_cast<int>(i)) ? 1.0 : 0.0;
            for (const auto& d : g_devices) g_displayPct[d.key] = static_cast<double>(std::max(0, d.percent));
        }
        return false;
    }

    double dt = g_lastStepTick ? std::clamp((now - g_lastStepTick) / 1000.0, 0.004, 0.05) : 0.016;
    g_lastStepTick = now;

    bool fast = g_tabSlide.Step(now);
    if (g_viewEnterTick && now - g_viewEnterTick < kViewEnterTotalMs) fast = true;
    else g_viewEnterTick = 0;

    for (int i = 0; i < 4; ++i)
        fast |= ui_motion::StepApproach(g_tabHover[i], (g_hoverTab == i) ? 1.0 : 0.0, dt, g_hoverTab == i ? 22.0 : 15.0, 0.005);
    for (size_t i = 0; i < g_cardHover.size(); ++i)
        fast |= ui_motion::StepApproach(g_cardHover[i], (g_hoverCard == static_cast<int>(i)) ? 1.0 : 0.0, dt,
                                        g_hoverCard == static_cast<int>(i) ? 22.0 : 14.0, 0.005);
    for (size_t i = 0; i < g_rowHover.size(); ++i)
        fast |= ui_motion::StepApproach(g_rowHover[i], (g_hoverRow == static_cast<int>(i)) ? 1.0 : 0.0, dt,
                                        g_hoverRow == static_cast<int>(i) ? 24.0 : 15.0, 0.005);
    for (const auto& d : g_devices) {
        double target = static_cast<double>(std::max(0, d.percent));
        auto it = g_displayPct.find(d.key);
        if (it == g_displayPct.end()) g_displayPct[d.key] = target;
        else fast |= ui_motion::StepApproach(it->second, target, dt, 14.0, 0.15);
    }
    return fast;
}

void SyncAnimTimer(HWND w) {
    if (!w || !IsWindow(w) || !IsWindowVisible(w) || IsIconic(w) || !ui_motion::AnimationsEnabled()) {
        if (g_timerInterval) { KillTimer(w, kAnimTimer); g_timerInterval = 0; }
        g_lastStepTick = 0;
        return;
    }
    const ULONGLONG now = GetTickCount64();
    bool fast = g_tabSlide.active || (g_viewEnterTick && now - g_viewEnterTick < kViewEnterTotalMs);
    for (int i = 0; i < 4 && !fast; ++i)
        if (std::abs(g_tabHover[i] - (g_hoverTab == i ? 1.0 : 0.0)) > 0.005) fast = true;
    for (size_t i = 0; i < g_cardHover.size() && !fast; ++i)
        if (std::abs(g_cardHover[i] - (g_hoverCard == static_cast<int>(i) ? 1.0 : 0.0)) > 0.005) fast = true;
    for (size_t i = 0; i < g_rowHover.size() && !fast; ++i)
        if (std::abs(g_rowHover[i] - (g_hoverRow == static_cast<int>(i) ? 1.0 : 0.0)) > 0.005) fast = true;
    for (const auto& d : g_devices) {
        if (fast) break;
        auto it = g_displayPct.find(d.key);
        if (it != g_displayPct.end() && std::abs(it->second - std::max(0, d.percent)) > 0.15) fast = true;
    }

    UINT want = fast ? 16 : (AnyChargingVisible() ? 66 : 0);
    if (want == 0) {
        if (g_timerInterval) { KillTimer(w, kAnimTimer); g_timerInterval = 0; }
        g_lastStepTick = 0;
    } else if (want != g_timerInterval) {
        if (want == 16 && !g_lastStepTick) g_lastStepTick = now;
        SetTimer(w, kAnimTimer, want, nullptr);
        g_timerInterval = want;
    }
}

void TriggerViewEntrance(HWND w) {
    if (ui_motion::AnimationsEnabled()) {
        g_viewEnterTick = GetTickCount64();
        SyncAnimTimer(w);
    } else {
        g_viewEnterTick = 0;
    }
}

std::wstring KindToString(DeviceKind k) {
    switch (k) {
        case DeviceKind::Mouse: return T(L"Mouse");
        case DeviceKind::Headset: return T(L"Headset");
        case DeviceKind::Keyboard: return T(L"Keyboard");
        case DeviceKind::Gamepad: return T(L"Gamepad");
        case DeviceKind::Phone: return T(L"Phone");
        case DeviceKind::Microphone: return T(L"Microphone");
        default: return T(L"Device");
    }
}

wchar_t KindGlyph(DeviceKind k) {
    switch (k) {
        case DeviceKind::Mouse: return 0xE962;
        case DeviceKind::Headset: return 0xE7F6;
        case DeviceKind::Keyboard: return 0xE765;
        case DeviceKind::Gamepad: return 0xE7FC;
        case DeviceKind::Phone: return 0xE8EA;
        case DeviceKind::Microphone: return 0xE720;
        default: return 0xE772;
    }
}

struct NavTab {
    RECT rect{};
    const wchar_t* title = nullptr;
};

std::vector<NavTab> CalcTabs(HWND w, int width) {
    const int navH = Ui(w, 56);
    const int tabH = Ui(w, 32);
    const int tabY = (navH - tabH) / 2;
    const int gap = Ui(w, 8);
    const int pad = Ui(w, 24);
    const wchar_t* titles[] = { L"Overview", L"Device details", L"Comparison", L"Charging history" };
    int x = Ui(w, 176);
    int avail = std::max(Ui(w, 360), width - x - pad);
    int tabW = std::min(Ui(w, 140), (avail - 3 * gap) / 4);
    std::vector<NavTab> out(4);
    for (int i = 0; i < 4; ++i) {
        out[i].rect = RECT{ x, tabY, x + tabW, tabY + tabH };
        out[i].title = titles[i];
        x += tabW + gap;
    }
    return out;
}

struct OverviewGrid {
    int pad = 0, gap = 0, cardW = 0, cardH = 0, cols = 1;
};

OverviewGrid CalcOverviewGrid(HWND w, const RECT& area) {
    OverviewGrid g;
    g.pad = Ui(w, 24);
    g.gap = Ui(w, 16);
    g.cardH = Ui(w, 152);
    int availW = std::max(Ui(w, 280), static_cast<int>(area.right - area.left) - 2 * g.pad);
    g.cols = std::max(1, (availW + g.gap) / (Ui(w, 340) + g.gap));
    g.cardW = (availW - (g.cols - 1) * g.gap) / g.cols;
    return g;
}

RECT OverviewCardRect(const RECT& area, const OverviewGrid& g, size_t index) {
    int col = static_cast<int>(index % g.cols);
    int row = static_cast<int>(index / g.cols);
    int left = area.left + g.pad + col * (g.cardW + g.gap);
    int top = area.top + g.pad + row * (g.cardH + g.gap);
    return RECT{ left, top, left + g.cardW, top + g.cardH };
}

// ---------------- Paint View Tabs ----------------

void PaintOverview(HWND w, HDC dc, const RECT& area, int64_t now) {
    if (g_devices.empty()) {
        RECT r = area;
        SelectObject(dc, g_fontRegular);
        Text(dc, T(L"No devices connected or previously detected"), r, P().muted, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
        return;
    }

    const OverviewGrid g = CalcOverviewGrid(w, area);
    const int cardPad = Ui(w, 16);
    const ULONGLONG tick = GetTickCount64();
    const bool animOn = ui_motion::AnimationsEnabled();
    const double enterElapsed = g_viewEnterTick && animOn ? static_cast<double>(tick - g_viewEnterTick) : 1000.0;
    const double pulse = animOn ? ui_motion::EaseBreath((tick % 2400) / 2400.0) : 0.0;

    for (size_t i = 0; i < g_devices.size(); ++i) {
        const auto& d = g_devices[i];
        RECT cardRect = OverviewCardRect(area, g, i);
        if (cardRect.bottom > area.bottom + Ui(w, 80)) break;

        double enter = g_viewEnterTick && animOn ? ui_motion::StaggerProgress(enterElapsed, static_cast<int>(i)) : 1.0;
        OffsetRect(&cardRect, 0, static_cast<int>(std::lround(Ui(w, 8) * (1.0 - enter))));
        auto fade = [&](COLORREF c) { return enter >= 0.999 ? c : ui_motion::BlendColor(P().bg, c, enter); };

        bool isSelected = (static_cast<int>(i) == g_selectedDeviceIndex);
        double cardHover = (i < g_cardHover.size()) ? g_cardHover[i] : (static_cast<int>(i) == g_hoverCard ? 1.0 : 0.0);
        COLORREF cardBg = fade(ui_motion::BlendColor(P().panel, P().hover, cardHover));
        COLORREF borderCol = fade(isSelected ? P().blue : ui_motion::BlendColor(P().border, P().text, 0.14 * cardHover));
        RoundedRect(dc, cardRect, cardBg, borderCol, Ui(w, 12));

        // Optional brand indicator only when the device has a brand accent
        Accent acc = BrandOf(d);
        BrandColor bc = AccentColor(acc, g_light);
        COLORREF brandCol = acc != Accent::None ? RGB(bc.r, bc.g, bc.b) : P().muted;
        int contentLeft = cardRect.left + cardPad;
        if (acc != Accent::None) {
            RECT brandBar{ cardRect.left + Ui(w, 8), cardRect.top + cardPad, cardRect.left + Ui(w, 11), cardRect.bottom - cardPad };
            RoundedRect(dc, brandBar, fade(brandCol), fade(brandCol), Ui(w, 3));
        }

        // Status label + dot
        std::wstring statusStr;
        COLORREF statusColor = P().muted;
        if (!d.connected) {
            statusStr = L"Disconnected";
            statusColor = P().muted;
        } else if (d.full || (d.charging && d.percent >= 100)) {
            statusStr = L"Fully charged";
            statusColor = P().green;
        } else if (d.charging) {
            statusStr = L"Charging";
            statusColor = ui_motion::BlendColor(P().blue, P().text, 0.25 * pulse);
        } else if (d.asleep) {
            statusStr = L"Sleeping";
            statusColor = P().orange;
        } else if (d.percent >= 0 && d.percent <= 20) {
            statusStr = L"Low battery";
            statusColor = P().red;
        } else if (d.percent >= 0) {
            statusStr = L"Connected";
            statusColor = P().green;
        } else {
            statusStr = L"Unavailable";
            statusColor = P().muted;
        }

        // Header: fixed-width icon box + device name + right-aligned status dot/label
        const int iconBox = Ui(w, 20);
        SelectObject(dc, g_fontIcon);
        Text(dc, std::wstring(1, KindGlyph(d.kind)),
             RECT{ contentLeft, cardRect.top + cardPad, contentLeft + iconBox, cardRect.top + cardPad + Ui(w, 24) },
             fade(acc != Accent::None ? brandCol : P().muted), DT_CENTER | DT_SINGLELINE | DT_VCENTER);

        SelectObject(dc, g_fontMedium);
        RECT nameRect{ contentLeft + iconBox + Ui(w, 8), cardRect.top + cardPad, cardRect.right - Ui(w, 128), cardRect.top + cardPad + Ui(w, 24) };
        Text(dc, d.name, nameRect, fade(P().text));

        SelectObject(dc, g_fontSmall);
        RECT badgeRect{ cardRect.right - Ui(w, 124), cardRect.top + cardPad, cardRect.right - cardPad - Ui(w, 12), cardRect.top + cardPad + Ui(w, 24) };
        Text(dc, statusStr, badgeRect, fade(statusColor), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
        StatusDot(dc, cardRect.right - cardPad - Ui(w, 4), cardRect.top + cardPad + Ui(w, 12), Ui(w, 3), fade(statusColor));

        // Subtitle: connection method
        RECT viaRect{ contentLeft + iconBox + Ui(w, 8), cardRect.top + cardPad + Ui(w, 22), cardRect.right - cardPad, cardRect.top + cardPad + Ui(w, 40) };
        Text(dc, d.via, viaRect, fade(P().subtle));

        // Battery level + bar + quiet 7d sparkline
        int pct = d.percent;
        double barPct = pct >= 0 ? (g_displayPct.count(d.key) ? g_displayPct[d.key] : static_cast<double>(pct)) : 0.0;
        COLORREF pctColor = fade((!d.charging && pct >= 0 && pct <= 20) ? P().red : (d.charging ? P().blue : P().text));
        SelectObject(dc, g_fontValue);
        std::wstring pctStr = pct >= 0 ? (std::to_wstring(pct) + L"%") : L"—";
        RECT pctRect{ contentLeft, cardRect.top + Ui(w, 60), contentLeft + Ui(w, 84), cardRect.top + Ui(w, 96) };
        Text(dc, pctStr, pctRect, pctColor);

        RECT barRect{ contentLeft + Ui(w, 88), cardRect.top + Ui(w, 76), cardRect.right - Ui(w, 108), cardRect.top + Ui(w, 80) };
        COLORREF baseFill = d.charging ? ui_motion::BlendColor(P().blue, P().text, d.full ? 0.0 : 0.14 * pulse)
                          : (pct <= 20 ? P().red : (pct <= 35 ? P().orange : P().green));
        DrawProgressBar(dc, barRect, barPct, fade(baseFill), fade(P().grid));

        auto samples = g_store.For(d.key, now - 86400 * 7, now);
        RECT sparkRect{ cardRect.right - Ui(w, 96), cardRect.top + Ui(w, 64), cardRect.right - cardPad, cardRect.top + Ui(w, 92) };
        DrawSparkline(dc, sparkRect, samples, fade(baseFill), 1);

        // Bottom metadata line: multi-battery breakdown or drain/runtime summary
        int infoY = cardRect.bottom - cardPad - Ui(w, 20);
        if (!d.batteries.empty()) {
            SelectObject(dc, g_fontSmall);
            std::wstring compStr;
            for (size_t b = 0; b < d.batteries.size(); ++b) {
                if (b > 0) compStr += L"  ·  ";
                compStr += d.batteries[b].name + L" " +
                           (d.batteries[b].percent >= 0 ? (std::to_wstring(d.batteries[b].percent) + L"%") : L"—");
            }
            Text(dc, compStr, RECT{ contentLeft, infoY - Ui(w, 20), cardRect.right - cardPad, infoY }, fade(P().text));
        }

        auto drain = battery_intelligence::CalculateDrainRate(d.key, d.name, samples, d.percent, d.charging, now);
        std::wstring statsLine;
        if (drain.hasData) {
            statsLine = TF(L"Drain: {rate} · Remaining: ~{hrs} h", {
                { L"rate", drain.rateLabel },
                { L"hrs", std::to_wstring(static_cast<int>(std::round(drain.hoursRemaining))) }
            });
        } else if (d.charging) {
            statsLine = L"Charging — runtime estimate paused";
        } else {
            statsLine = drain.statusReason;
        }
        SelectObject(dc, g_fontSmall);
        Text(dc, statsLine, RECT{ contentLeft, infoY, cardRect.right - cardPad, infoY + Ui(w, 20) }, fade(P().muted));
    }
}

void PaintDetails(HWND w, HDC dc, const RECT& area, int64_t now) {
    if (g_devices.empty() || g_selectedDeviceIndex >= static_cast<int>(g_devices.size())) {
        RECT r = area;
        SelectObject(dc, g_fontRegular);
        Text(dc, T(L"No device selected"), r, P().muted, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
        return;
    }

    const auto& d = g_devices[g_selectedDeviceIndex];
    auto samples = g_store.For(d.key, now - 86400 * 30, now);
    auto drain = battery_intelligence::CalculateDrainRate(d.key, d.name, samples, d.percent, d.charging, now);
    auto fullRun = battery_intelligence::EstimateFullChargeRuntime(d.key, samples, now);
    auto health = battery_intelligence::GetBatteryHealth(d.key, d);
    auto chargeList = battery_intelligence::GetChargingHistory(d.key);

    const int pad = Ui(w, 24);
    const int gap = Ui(w, 16);
    const ULONGLONG tick = GetTickCount64();
    const bool animOn = ui_motion::AnimationsEnabled();
    const double enterElapsed = g_viewEnterTick && animOn ? static_cast<double>(tick - g_viewEnterTick) : 1000.0;
    const double pulse = animOn ? ui_motion::EaseBreath((tick % 2400) / 2400.0) : 0.0;
    auto staggerFor = [&](int idx) {
        return (g_viewEnterTick && animOn) ? ui_motion::StaggerProgress(enterElapsed, idx) : 1.0;
    };
    auto cardShift = [&](RECT& r, double st) { OffsetRect(&r, 0, static_cast<int>(std::lround(Ui(w, 8) * (1.0 - st)))); };
    auto fadeC = [&](COLORREF c, double st) { return st >= 0.999 ? c : ui_motion::BlendColor(P().bg, c, st); };
    int y = area.top + pad;

    // Header Card: Device Identity & Status
    const double s0 = staggerFor(0);
    RECT headCard{ area.left + pad, y, area.right - pad, y + Ui(w, 88) };
    cardShift(headCard, s0);
    RoundedRect(dc, headCard, fadeC(P().panel, s0), fadeC(P().border, s0), Ui(w, 12));

    const int hy = headCard.top;
    const int iconBox = Ui(w, 28);
    SelectObject(dc, g_fontIcon);
    Text(dc, std::wstring(1, KindGlyph(d.kind)),
         RECT{ headCard.left + Ui(w, 20), hy + Ui(w, 16), headCard.left + Ui(w, 20) + iconBox, hy + Ui(w, 48) },
         fadeC(P().muted, s0), DT_CENTER | DT_SINGLELINE | DT_VCENTER);

    SelectObject(dc, g_fontTitle);
    RECT nameRect{ headCard.left + Ui(w, 20) + iconBox + Ui(w, 8), hy + Ui(w, 16), headCard.right - Ui(w, 160), hy + Ui(w, 46) };
    Text(dc, d.name, nameRect, fadeC(P().text, s0));

    SelectObject(dc, g_fontSmall);
    std::wstring sub = KindToString(d.kind) + L"  ·  " + d.via + L"  ·  " +
                       (d.connected ? T(L"Connected") : T(L"Disconnected")) +
                       (d.charging ? (L"  ·  " + std::wstring(T(L"Charging"))) : L"");
    RECT subRect{ headCard.left + Ui(w, 20) + iconBox + Ui(w, 8), hy + Ui(w, 48), headCard.right - Ui(w, 160), hy + Ui(w, 68) };
    Text(dc, sub, subRect, fadeC(P().muted, s0));

    // Large battery %
    SelectObject(dc, g_fontValue);
    std::wstring pctStr = d.percent >= 0 ? (std::to_wstring(d.percent) + L"%") : L"—";
    COLORREF liveBlue = d.charging && !d.full ? ui_motion::BlendColor(P().blue, P().text, 0.22 * pulse) : P().blue;
    COLORREF pctColor = d.charging ? liveBlue : (d.percent >= 0 && d.percent <= 20 ? P().red : P().text);
    RECT bigPctRect{ headCard.right - Ui(w, 140), hy + Ui(w, 16), headCard.right - Ui(w, 20), hy + Ui(w, 72) };
    Text(dc, pctStr, bigPctRect, fadeC(pctColor, s0), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);

    y += Ui(w, 88) + gap;

    // Two-column layout for details
    int colW = (area.right - area.left - 2 * pad - gap) / 2;
    int leftX = area.left + pad;
    int leftY = y;

    // 1. Drain Rate Card
    const double s1 = staggerFor(1);
    RECT drainCard{ leftX, leftY, leftX + colW, leftY + Ui(w, 128) };
    cardShift(drainCard, s1);
    RoundedRect(dc, drainCard, fadeC(P().panel, s1), fadeC(P().border, s1), Ui(w, 12));
    SelectObject(dc, g_fontMedium);
    Text(dc, L"Battery drain rate", RECT{ drainCard.left + Ui(w, 16), drainCard.top + Ui(w, 12), drainCard.right - Ui(w, 16), drainCard.top + Ui(w, 32) }, fadeC(P().muted, s1));

    if (drain.hasData) {
        SelectObject(dc, g_fontValue);
        Text(dc, drain.rateLabel, RECT{ drainCard.left + Ui(w, 16), drainCard.top + Ui(w, 36), drainCard.right - Ui(w, 16), drainCard.top + Ui(w, 72) }, fadeC(P().blue, s1));
        SelectObject(dc, g_fontSmall);
        Text(dc, drain.summaryMessage, RECT{ drainCard.left + Ui(w, 16), drainCard.top + Ui(w, 76), drainCard.right - Ui(w, 16), drainCard.top + Ui(w, 116) }, fadeC(P().muted, s1), DT_LEFT | DT_WORDBREAK);
    } else {
        SelectObject(dc, g_fontRegular);
        std::wstring msg = drain.statusReason.empty() ? L"Insufficient reliable history" : drain.statusReason;
        Text(dc, msg, RECT{ drainCard.left + Ui(w, 16), drainCard.top + Ui(w, 44), drainCard.right - Ui(w, 16), drainCard.top + Ui(w, 88) }, fadeC(P().muted, s1), DT_LEFT | DT_WORDBREAK);
    }
    leftY += Ui(w, 128) + gap;

    // 2. Full-Charge Runtime & Battery Health Card
    const double s2 = staggerFor(2);
    RECT runtimeCard{ leftX, leftY, leftX + colW, leftY + Ui(w, 148) };
    cardShift(runtimeCard, s2);
    RoundedRect(dc, runtimeCard, fadeC(P().panel, s2), fadeC(P().border, s2), Ui(w, 12));
    SelectObject(dc, g_fontMedium);
    Text(dc, L"Full-charge runtime & health", RECT{ runtimeCard.left + Ui(w, 16), runtimeCard.top + Ui(w, 12), runtimeCard.right - Ui(w, 16), runtimeCard.top + Ui(w, 32) }, fadeC(P().muted, s2));

    SelectObject(dc, g_fontRegular);
    std::wstring runStr = fullRun.hasEstimate ? fullRun.displayLabel : L"Estimated runtime: collecting data";
    Text(dc, runStr, RECT{ runtimeCard.left + Ui(w, 16), runtimeCard.top + Ui(w, 36), runtimeCard.right - Ui(w, 16), runtimeCard.top + Ui(w, 58) }, fadeC(P().text, s2));

    if (fullRun.hasEstimate) {
        SelectObject(dc, g_fontSmall);
        std::wstring sessDetail = fullRun.recentLabel + L"  ·  " + fullRun.averageLabel;
        Text(dc, sessDetail, RECT{ runtimeCard.left + Ui(w, 16), runtimeCard.top + Ui(w, 60), runtimeCard.right - Ui(w, 16), runtimeCard.top + Ui(w, 80) }, fadeC(P().muted, s2));
    }

    SelectObject(dc, g_fontRegular);
    std::wstring healthStr = TF(L"Battery health: {status}", { { L"status", health.displayText } });
    if (health.supported && health.designCapacityMwh > 0) {
        healthStr += TF(L" ({full}/{design} mWh)", {
            { L"full", std::to_wstring(health.fullChargeCapacityMwh) },
            { L"design", std::to_wstring(health.designCapacityMwh) }
        });
    }
    Text(dc, healthStr, RECT{ runtimeCard.left + Ui(w, 16), runtimeCard.top + Ui(w, 88), runtimeCard.right - Ui(w, 16), runtimeCard.top + Ui(w, 112) },
         fadeC(health.supported ? P().green : P().muted, s2));

    SelectObject(dc, g_fontSmall);
    Text(dc, L"Health tracking applies only when hardware reports capacity data",
         RECT{ runtimeCard.left + Ui(w, 16), runtimeCard.top + Ui(w, 116), runtimeCard.right - Ui(w, 16), runtimeCard.top + Ui(w, 136) }, fadeC(P().subtle, s2));

    leftY += Ui(w, 148) + gap;

    // Multi-battery component card if applicable
    if (!d.batteries.empty()) {
        const double s3 = staggerFor(3);
        int compH = Ui(w, 44) + static_cast<int>(d.batteries.size()) * Ui(w, 24);
        RECT compCard{ leftX, leftY, leftX + colW, leftY + compH };
        cardShift(compCard, s3);
        RoundedRect(dc, compCard, fadeC(P().panel, s3), fadeC(P().border, s3), Ui(w, 12));
        SelectObject(dc, g_fontMedium);
        Text(dc, L"Battery components", RECT{ compCard.left + Ui(w, 16), compCard.top + Ui(w, 12), compCard.right - Ui(w, 16), compCard.top + Ui(w, 32) }, fadeC(P().muted, s3));

        int cy = compCard.top + Ui(w, 36);
        SelectObject(dc, g_fontRegular);
        for (const auto& b : d.batteries) {
            std::wstring pctText = b.percent >= 0 ? (std::to_wstring(b.percent) + L"%") : L"—";
            if (b.charging) pctText += L" (charging)";
            Text(dc, b.name, RECT{ compCard.left + Ui(w, 16), cy, compCard.right - Ui(w, 130), cy + Ui(w, 22) }, fadeC(P().text, s3));
            Text(dc, pctText, RECT{ compCard.right - Ui(w, 126), cy, compCard.right - Ui(w, 16), cy + Ui(w, 22) },
                 fadeC(b.charging ? P().blue : P().text, s3), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
            cy += Ui(w, 24);
        }
    }

    // Right Column: Battery History & Charging Log
    int rightX = leftX + colW + gap;
    int rightY = y;

    // 1. History Chart Card
    RECT chartCard{ rightX, rightY, rightX + colW, rightY + Ui(w, 200) };
    cardShift(chartCard, s1);
    RoundedRect(dc, chartCard, fadeC(P().panel, s1), fadeC(P().border, s1), Ui(w, 12));
    SelectObject(dc, g_fontMedium);
    Text(dc, L"Battery history (last 7 days)", RECT{ chartCard.left + Ui(w, 16), chartCard.top + Ui(w, 12), chartCard.right - Ui(w, 16), chartCard.top + Ui(w, 32) }, fadeC(P().muted, s1));

    RECT plotArea{ chartCard.left + Ui(w, 16), chartCard.top + Ui(w, 40), chartCard.right - Ui(w, 16), chartCard.bottom - Ui(w, 32) };
    RoundedRect(dc, plotArea, fadeC(P().card, s1), fadeC(P().grid, s1), Ui(w, 8));
    for (int i = 1; i <= 3; ++i) {
        int gy = plotArea.top + (plotArea.bottom - plotArea.top) * i / 4;
        Hairline(dc, plotArea.left + 1, gy, plotArea.right - 1, gy, fadeC(P().grid, s1));
    }
    DrawSparkline(dc, plotArea, samples, fadeC(P().blue, s1), 2);

    SelectObject(dc, g_fontSmall);
    Text(dc, T(L"7 days ago"), RECT{ plotArea.left, chartCard.bottom - Ui(w, 26), plotArea.left + Ui(w, 100), chartCard.bottom - Ui(w, 6) }, fadeC(P().subtle, s1));
    Text(dc, T(L"Now"), RECT{ plotArea.right - Ui(w, 60), chartCard.bottom - Ui(w, 26), plotArea.right, chartCard.bottom - Ui(w, 6) }, fadeC(P().subtle, s1), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);

    rightY += Ui(w, 200) + gap;

    // 2. Charging Sessions for this Device
    RECT chgCard{ rightX, rightY, rightX + colW, rightY + Ui(w, 184) };
    cardShift(chgCard, s2);
    RoundedRect(dc, chgCard, fadeC(P().panel, s2), fadeC(P().border, s2), Ui(w, 12));
    SelectObject(dc, g_fontMedium);
    Text(dc, L"Recent charging sessions", RECT{ chgCard.left + Ui(w, 16), chgCard.top + Ui(w, 12), chgCard.right - Ui(w, 16), chgCard.top + Ui(w, 32) }, fadeC(P().muted, s2));

    SelectObject(dc, g_fontSmall);
    int rowY = chgCard.top + Ui(w, 40);
    if (chargeList.empty()) {
        Text(dc, L"No charging sessions recorded yet", RECT{ chgCard.left + Ui(w, 16), rowY, chgCard.right - Ui(w, 16), rowY + Ui(w, 24) }, fadeC(P().muted, s2));
    } else {
        const int c1 = chgCard.left + Ui(w, 16);
        const int c2 = chgCard.left + Ui(w, 88);
        const int c3 = chgCard.left + Ui(w, 188);
        const int c4 = chgCard.left + Ui(w, 256);
        const int cEnd = chgCard.right - Ui(w, 16);
        Text(dc, L"Date", RECT{ c1, rowY, c2 - Ui(w, 4), rowY + Ui(w, 20) }, fadeC(P().subtle, s2));
        Text(dc, L"Range", RECT{ c2, rowY, c3 - Ui(w, 4), rowY + Ui(w, 20) }, fadeC(P().subtle, s2));
        Text(dc, L"Duration", RECT{ c3, rowY, c4 - Ui(w, 4), rowY + Ui(w, 20) }, fadeC(P().subtle, s2), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
        Text(dc, L"Status", RECT{ c4 + Ui(w, 8), rowY, cEnd, rowY + Ui(w, 20) }, fadeC(P().subtle, s2), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
        rowY += Ui(w, 24);
        Hairline(dc, c1, rowY - Ui(w, 2), cEnd, rowY - Ui(w, 2), fadeC(P().grid, s2));

        size_t showCount = std::min<size_t>(chargeList.size(), 4);
        for (size_t s = 0; s < showCount; ++s) {
            const auto& sess = chargeList[s];
            std::time_t t = static_cast<std::time_t>(sess.startTime);
            std::tm tmVal{};
            localtime_s(&tmVal, &t);
            wchar_t dateBuf[32]{};
            wcsftime(dateBuf, 32, L"%b %d", &tmVal);

            std::wstring range = std::to_wstring(sess.startPercent) + L"% -> " + std::to_wstring(sess.endPercent) + L"%";
            std::wstring dur = std::to_wstring(sess.durationMinutes) + L" min";
            std::wstring status = sess.completed ? L"Completed" : L"Interrupted";

            Text(dc, dateBuf, RECT{ c1, rowY, c2 - Ui(w, 4), rowY + Ui(w, 24) }, fadeC(P().muted, s2));
            Text(dc, range, RECT{ c2, rowY, c3 - Ui(w, 4), rowY + Ui(w, 24) }, fadeC(P().text, s2));
            Text(dc, dur, RECT{ c3, rowY, c4 - Ui(w, 4), rowY + Ui(w, 24) }, fadeC(P().text, s2), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
            Text(dc, status, RECT{ c4 + Ui(w, 8), rowY, cEnd, rowY + Ui(w, 24) }, fadeC(sess.completed ? P().green : P().muted, s2), DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
            rowY += Ui(w, 26);
        }
    }
}

void PaintComparison(HWND w, HDC dc, const RECT& area, int64_t now) {
    const int pad = Ui(w, 24);
    int y = area.top + pad;

    SelectObject(dc, g_fontTitle);
    Text(dc, L"Battery consumption comparison", RECT{ area.left + pad, y, area.right - pad, y + Ui(w, 28) }, P().text);

    SelectObject(dc, g_fontSmall);
    Text(dc, L"Compare percentage drain across devices over comparable observation windows",
         RECT{ area.left + pad, y + Ui(w, 30), area.right - pad, y + Ui(w, 48) }, P().muted);

    y += Ui(w, 60);

    auto list = battery_intelligence::CompareConsumption(g_devices, g_store, now, g_filterKind);

    // Quiet notice banner
    RECT alertBox{ area.left + pad, y, area.right - pad, y + Ui(w, 44) };
    RoundedRect(dc, alertBox, P().card, P().border, Ui(w, 8));
    SelectObject(dc, g_fontSmall);
    Text(dc, L"Comparisons are percentage-based (%/day). Larger batteries may consume more mWh per percentage point.",
         RECT{ alertBox.left + Ui(w, 16), alertBox.top + Ui(w, 6), alertBox.right - Ui(w, 16), alertBox.bottom - Ui(w, 6) },
         P().muted, DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);

    y += Ui(w, 56);

    const int headH = Ui(w, 32);
    const int rowH = Ui(w, 40);
    const size_t limit = std::min<size_t>(list.size(), 10);
    g_tableRowCount = static_cast<int>(limit);
    const int tableH = headH + std::max<int>(1, static_cast<int>(limit)) * rowH;
    RECT tableBox{ area.left + pad, y, area.right - pad, y + tableH };
    RoundedRect(dc, tableBox, P().panel, P().border, Ui(w, 12));

    const int c1 = tableBox.left + Ui(w, 16);
    const int c2 = tableBox.left + Ui(w, 260);
    const int c3 = tableBox.left + Ui(w, 380);
    const int c4 = tableBox.left + Ui(w, 540);
    const int cEnd = tableBox.right - Ui(w, 16);

    SelectObject(dc, g_fontSmall);
    Text(dc, L"Device", RECT{ c1, y, c2 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Category", RECT{ c2, y, c3 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Drain rate", RECT{ c3, y, c4 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Estimated full runtime", RECT{ c4, y, cEnd, y + headH }, P().subtle, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
    y += headH;
    Hairline(dc, tableBox.left + 1, y, tableBox.right - 1, y, P().border);

    if (list.empty()) {
        SelectObject(dc, g_fontRegular);
        Text(dc, L"No device data available yet", RECT{ c1, y, cEnd, y + rowH }, P().muted, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
        return;
    }

    SelectObject(dc, g_fontRegular);
    for (size_t i = 0; i < limit; ++i) {
        const auto& item = list[i];
        double rowHover = (i < g_rowHover.size()) ? g_rowHover[i] : (static_cast<int>(i) == g_hoverRow ? 1.0 : 0.0);
        COLORREF zebra = (i % 2 == 1) ? ui_motion::BlendColor(P().panel, P().card, 0.35) : P().panel;
        COLORREF rowBg = ui_motion::BlendColor(zebra, P().hover, rowHover);
        if (rowBg != P().panel) {
            RECT hr{ tableBox.left + 2, y + 1, tableBox.right - 2, y + rowH - 1 };
            RoundedRect(dc, hr, rowBg, rowBg, Ui(w, 6));
        }
        Text(dc, item.name, RECT{ c1, y, c2 - Ui(w, 8), y + rowH }, P().text);
        Text(dc, KindToString(item.kind), RECT{ c2, y, c3 - Ui(w, 8), y + rowH }, P().muted);
        Text(dc, item.rateText, RECT{ c3, y, c4 - Ui(w, 8), y + rowH }, item.hasData ? P().blue : P().muted);
        Text(dc, item.runtimeText, RECT{ c4, y, cEnd, y + rowH }, item.hasData ? P().green : P().muted, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
        y += rowH;
        if (i + 1 < limit) Hairline(dc, tableBox.left + Ui(w, 16), y, tableBox.right - Ui(w, 16), y, P().grid);
    }
}

void PaintChargingHistory(HWND w, HDC dc, const RECT& area) {
    const int pad = Ui(w, 24);
    int y = area.top + pad;

    SelectObject(dc, g_fontTitle);
    Text(dc, L"Charging session history", RECT{ area.left + pad, y, area.right - pad, y + Ui(w, 28) }, P().text);

    SelectObject(dc, g_fontSmall);
    Text(dc, L"Locally recorded charging sessions across wireless devices",
         RECT{ area.left + pad, y + Ui(w, 30), area.right - pad, y + Ui(w, 48) }, P().muted);

    y += Ui(w, 60);

    auto sessions = battery_intelligence::GetAllChargingHistory();
    const int headH = Ui(w, 32);
    const int rowH = Ui(w, 36);
    const size_t limit = std::min<size_t>(sessions.size(), 12);
    g_tableRowCount = static_cast<int>(limit);
    const int tableH = headH + std::max<int>(1, static_cast<int>(limit)) * rowH;

    RECT tableBox{ area.left + pad, y, area.right - pad, y + tableH };
    RoundedRect(dc, tableBox, P().panel, P().border, Ui(w, 12));

    const int c1 = tableBox.left + Ui(w, 16);
    const int c2 = tableBox.left + Ui(w, 152);
    const int c3 = tableBox.left + Ui(w, 384);
    const int c4 = tableBox.left + Ui(w, 536);
    const int c5 = tableBox.left + Ui(w, 624);
    const int cEnd = tableBox.right - Ui(w, 16);

    SelectObject(dc, g_fontSmall);
    Text(dc, L"Date & time", RECT{ c1, y, c2 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Device", RECT{ c2, y, c3 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Charge range", RECT{ c3, y, c4 - Ui(w, 8), y + headH }, P().subtle);
    Text(dc, L"Duration", RECT{ c4, y, c5 - Ui(w, 8), y + headH }, P().subtle, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
    Text(dc, L"Outcome", RECT{ c5, y, cEnd, y + headH }, P().subtle, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
    y += headH;
    Hairline(dc, tableBox.left + 1, y, tableBox.right - 1, y, P().border);

    if (sessions.empty()) {
        SelectObject(dc, g_fontRegular);
        Text(dc, L"No charging sessions recorded yet. Plug in a device to record history.",
             RECT{ c1, y, cEnd, y + rowH }, P().muted, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
        return;
    }

    SelectObject(dc, g_fontRegular);
    for (size_t i = 0; i < limit; ++i) {
        const auto& s = sessions[i];
        double rowHover = (i < g_rowHover.size()) ? g_rowHover[i] : (static_cast<int>(i) == g_hoverRow ? 1.0 : 0.0);
        COLORREF zebra = (i % 2 == 1) ? ui_motion::BlendColor(P().panel, P().card, 0.35) : P().panel;
        COLORREF rowBg = ui_motion::BlendColor(zebra, P().hover, rowHover);
        if (rowBg != P().panel) {
            RECT hr{ tableBox.left + 2, y + 1, tableBox.right - 2, y + rowH - 1 };
            RoundedRect(dc, hr, rowBg, rowBg, Ui(w, 6));
        }

        std::time_t t = static_cast<std::time_t>(s.startTime);
        std::tm tmVal{};
        localtime_s(&tmVal, &t);
        wchar_t dateBuf[64]{};
        wcsftime(dateBuf, 64, L"%Y-%m-%d %H:%M", &tmVal);

        std::wstring levelStr = std::to_wstring(s.startPercent) + L"% -> " + std::to_wstring(s.endPercent) + L"% (+" +
                                std::to_wstring(s.endPercent - s.startPercent) + L"%)";
        std::wstring durStr = std::to_wstring(s.durationMinutes) + L" min";
        std::wstring outStr = s.completed ? L"Completed" : L"Interrupted";

        Text(dc, dateBuf, RECT{ c1, y, c2 - Ui(w, 8), y + rowH }, P().muted);
        Text(dc, s.deviceName, RECT{ c2, y, c3 - Ui(w, 8), y + rowH }, P().text);
        Text(dc, levelStr, RECT{ c3, y, c4 - Ui(w, 8), y + rowH }, P().text);
        Text(dc, durStr, RECT{ c4, y, c5 - Ui(w, 8), y + rowH }, P().text, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);
        Text(dc, outStr, RECT{ c5, y, cEnd, y + rowH }, s.completed ? P().green : P().orange, DT_RIGHT | DT_SINGLELINE | DT_VCENTER);

        y += rowH;
        if (i + 1 < limit) Hairline(dc, tableBox.left + Ui(w, 16), y, tableBox.right - Ui(w, 16), y, P().grid);
    }
}

// ---------------- Main Paint & WndProc ----------------

void PaintDashboard(HWND w) {
    PAINTSTRUCT ps{};
    HDC screen = BeginPaint(w, &ps);
    RECT bounds{};
    GetClientRect(w, &bounds);
    int width = bounds.right, height = bounds.bottom;
    if (width <= 0 || height <= 0) { EndPaint(w, &ps); return; }

    HDC memDC = CreateCompatibleDC(screen);
    HBITMAP memBitmap = CreateCompatibleBitmap(screen, width, height);
    HGDIOBJ oldBmp = SelectObject(memDC, memBitmap);

    HBRUSH bgBrush = CreateSolidBrush(P().bg);
    FillRect(memDC, &bounds, bgBrush);
    DeleteObject(bgBrush);

    int navH = Ui(w, 56);
    RECT navRect{ 0, 0, width, navH };
    HBRUSH navBrush = CreateSolidBrush(P().panel);
    FillRect(memDC, &navRect, navBrush);
    DeleteObject(navBrush);
    Hairline(memDC, 0, navH - 1, width, navH - 1, P().border);

    // Product wordmark on Top-Left
    SelectObject(memDC, g_fontTitle);
    Text(memDC, L"BatteryHub", RECT{ Ui(w, 24), 0, Ui(w, 168), navH }, P().text);

    // Tab buttons in navigation bar
    const auto tabs = CalcTabs(w, width);
    for (int i = 0; i < 4; ++i) {
        const RECT& tabR = tabs[i].rect;
        bool isActive = (i == g_selectedTab);
        double hoverAmt = std::clamp(g_tabHover[i], 0.0, 1.0);
        COLORREF baseBg = isActive ? P().activeTab : P().panel;
        COLORREF tabBg = ui_motion::BlendColor(baseBg, P().hover, isActive ? 0.0 : hoverAmt);
        COLORREF tabBorder = isActive ? P().border : ui_motion::BlendColor(tabBg, P().border, 0.35 * hoverAmt);
        RoundedRect(memDC, tabR, tabBg, tabBorder, Ui(w, 8));
        SelectObject(memDC, isActive ? g_fontMedium : g_fontRegular);
        COLORREF txtCol = isActive ? P().text : ui_motion::BlendColor(P().muted, P().text, 0.55 * hoverAmt);
        Text(memDC, tabs[i].title, tabR, txtCol, DT_CENTER | DT_SINGLELINE | DT_VCENTER);
    }
    {   // Gliding active tab underline
        double pos = std::clamp(g_tabSlide.value, 0.0, 3.0);
        int i0 = std::clamp(static_cast<int>(std::floor(pos)), 0, 3);
        int i1 = std::clamp(i0 + 1, 0, 3);
        double frac = pos - i0;
        int indL = static_cast<int>(std::lround(ui_motion::Lerp((double)tabs[i0].rect.left, (double)tabs[i1].rect.left, frac))) + Ui(w, 12);
        int indR = static_cast<int>(std::lround(ui_motion::Lerp((double)tabs[i0].rect.right, (double)tabs[i1].rect.right, frac))) - Ui(w, 12);
        int indY = tabs[i0].rect.bottom - 2;
        if (indR > indL) {
            Hairline(memDC, indL, indY, indR, indY, P().blue);
            Hairline(memDC, indL, indY - 1, indR, indY - 1, P().blue);
        }
    }

    // View Content Area
    RECT contentArea{ 0, navH, width, height };
    int64_t now = static_cast<int64_t>(std::time(nullptr));

    switch (g_selectedTab) {
        case 0: PaintOverview(w, memDC, contentArea, now); break;
        case 1: PaintDetails(w, memDC, contentArea, now); break;
        case 2: PaintComparison(w, memDC, contentArea, now); break;
        case 3: PaintChargingHistory(w, memDC, contentArea); break;
    }

    BitBlt(screen, 0, 0, width, height, memDC, 0, 0, SRCCOPY);
    SelectObject(memDC, oldBmp);
    DeleteObject(memBitmap);
    DeleteDC(memDC);
    EndPaint(w, &ps);
}

void UpdateHover(HWND w, int x, int y) {
    RECT client{};
    GetClientRect(w, &client);
    const int navH = Ui(w, 56);
    int nextTab = -1, nextCard = -1, nextRow = -1;

    if (y < navH) {
        const auto tabs = CalcTabs(w, client.right);
        POINT pt{ x, y };
        for (int i = 0; i < 4; ++i) {
            if (PtInRect(&tabs[i].rect, pt)) { nextTab = i; break; }
        }
    } else if (g_selectedTab == 0 && !g_devices.empty()) {
        RECT area{ 0, navH, client.right, client.bottom };
        const OverviewGrid g = CalcOverviewGrid(w, area);
        POINT pt{ x, y };
        for (size_t i = 0; i < g_devices.size(); ++i) {
            RECT cardRect = OverviewCardRect(area, g, i);
            if (cardRect.bottom > area.bottom + Ui(w, 80)) break;
            if (PtInRect(&cardRect, pt)) { nextCard = static_cast<int>(i); break; }
        }
    } else if (g_selectedTab == 2 || g_selectedTab == 3) {
        const int pad = Ui(w, 24);
        const int tableTop = navH + pad + Ui(w, 60) + (g_selectedTab == 2 ? Ui(w, 56) : 0) + Ui(w, 32);
        const int rowH = g_selectedTab == 2 ? Ui(w, 40) : Ui(w, 36);
        if (x >= pad && x <= client.right - pad && y >= tableTop && g_tableRowCount > 0) {
            int r = (y - tableTop) / rowH;
            if (r >= 0 && r < g_tableRowCount) nextRow = r;
        }
    }

    if (nextTab != g_hoverTab || nextCard != g_hoverCard || nextRow != g_hoverRow) {
        g_hoverTab = nextTab;
        g_hoverCard = nextCard;
        g_hoverRow = nextRow;
        if (!ui_motion::AnimationsEnabled()) {
            StepDashboardMotion(GetTickCount64(), true);
            InvalidateRect(w, nullptr, FALSE);
        } else {
            SyncAnimTimer(w);
        }
    }
}

void SwitchTab(HWND w, int nextTab) {
    nextTab = std::clamp(nextTab, 0, 3);
    if (nextTab == g_selectedTab) return;
    g_selectedTab = nextTab;
    g_hoverCard = g_hoverRow = -1;
    g_tableRowCount = 0;
    std::fill(g_cardHover.begin(), g_cardHover.end(), 0.0);
    std::fill(g_rowHover.begin(), g_rowHover.end(), 0.0);
    g_tabSlide.SetTarget(static_cast<double>(nextTab), ui_motion::kTabGlideMs, GetTickCount64(), false,
                         ui_motion::AnimationsEnabled());
    TriggerViewEntrance(w);
    InvalidateRect(w, nullptr, FALSE);
}

void OnClick(HWND w, int x, int y) {
    int navH = Ui(w, 56);
    RECT client{};
    GetClientRect(w, &client);
    if (y < navH) {
        const auto tabs = CalcTabs(w, client.right);
        POINT pt{ x, y };
        for (int i = 0; i < 4; ++i) {
            if (PtInRect(&tabs[i].rect, pt)) {
                SwitchTab(w, i);
                return;
            }
        }
    } else if (g_selectedTab == 0) {
        RECT area{ 0, navH, client.right, client.bottom };
        const OverviewGrid g = CalcOverviewGrid(w, area);
        POINT pt{ x, y };
        for (size_t i = 0; i < g_devices.size(); ++i) {
            RECT cardRect = OverviewCardRect(area, g, i);
            if (cardRect.bottom > area.bottom + Ui(w, 80)) break;
            if (PtInRect(&cardRect, pt)) {
                g_selectedDeviceIndex = static_cast<int>(i);
                SwitchTab(w, 1);
                return;
            }
        }
    }
}

LRESULT CALLBACK DashboardProc(HWND w, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_CREATE: {
            ApplyTheme(w);
            CreateFonts(w);
            g_tabSlide.Snap(static_cast<double>(g_selectedTab));
            TriggerViewEntrance(w);
            return 0;
        }
        case WM_TIMER: {
            if (wp == kAnimTimer) {
                StepDashboardMotion(GetTickCount64(), false);
                SyncAnimTimer(w);
                InvalidateRect(w, nullptr, FALSE);
            }
            return 0;
        }
        case WM_KEYDOWN: {
            if (wp == VK_ESCAPE) { DestroyWindow(w); return 0; }
            if (wp == VK_LEFT) { SwitchTab(w, (g_selectedTab + 3) % 4); return 0; }
            if (wp == VK_RIGHT) { SwitchTab(w, (g_selectedTab + 1) % 4); return 0; }
            if (wp >= '1' && wp <= '4') { SwitchTab(w, static_cast<int>(wp - '1')); return 0; }
            break;
        }
        case WM_DPICHANGED: {
            DestroyFonts();
            CreateFonts(w);
            if (auto* suggested = reinterpret_cast<const RECT*>(lp)) {
                SetWindowPos(w, nullptr, suggested->left, suggested->top,
                             suggested->right - suggested->left, suggested->bottom - suggested->top,
                             SWP_NOZORDER | SWP_NOACTIVATE);
            }
            InvalidateRect(w, nullptr, FALSE);
            return 0;
        }
        case WM_SETTINGCHANGE: {
            if (lp && !lstrcmpW(reinterpret_cast<LPCWSTR>(lp), L"ImmersiveColorSet")) {
                ApplyTheme(w);
                InvalidateRect(w, nullptr, TRUE);
            }
            break;
        }
        case WM_MOUSEMOVE: {
            if (!g_trackingMouse) {
                TRACKMOUSEEVENT t{ sizeof(t), TME_LEAVE, w, 0 };
                g_trackingMouse = TrackMouseEvent(&t) != FALSE;
            }
            UpdateHover(w, (short)LOWORD(lp), (short)HIWORD(lp));
            return 0;
        }
        case WM_MOUSELEAVE: {
            g_trackingMouse = false;
            if (g_hoverTab != -1 || g_hoverCard != -1 || g_hoverRow != -1) {
                g_hoverTab = g_hoverCard = g_hoverRow = -1;
                if (!ui_motion::AnimationsEnabled()) {
                    StepDashboardMotion(GetTickCount64(), true);
                    InvalidateRect(w, nullptr, FALSE);
                } else {
                    SyncAnimTimer(w);
                }
            }
            return 0;
        }
        case WM_LBUTTONDOWN: {
            OnClick(w, (short)LOWORD(lp), (short)HIWORD(lp));
            return 0;
        }
        case WM_GETMINMAXINFO: {
            auto* info = reinterpret_cast<MINMAXINFO*>(lp);
            if (info) {
                info->ptMinTrackSize.x = Ui(w, 820);
                info->ptMinTrackSize.y = Ui(w, 580);
            }
            return 0;
        }
        case WM_SIZE: {
            SyncAnimTimer(w);
            InvalidateRect(w, nullptr, FALSE);
            return 0;
        }
        case WM_SHOWWINDOW: {
            SyncAnimTimer(w);
            break;
        }
        case WM_PAINT: {
            PaintDashboard(w);
            return 0;
        }
        case WM_ERASEBKGND: return 1;
        case WM_CLOSE: {
            DestroyWindow(w);
            return 0;
        }
        case WM_DESTROY: {
            if (g_timerInterval) { KillTimer(w, kAnimTimer); g_timerInterval = 0; }
            g_dashWnd = nullptr;
            g_trackingMouse = false;
            g_hoverTab = g_hoverCard = g_hoverRow = -1;
            std::fill(std::begin(g_tabHover), std::end(g_tabHover), 0.0);
            g_cardHover.clear();
            g_rowHover.clear();
            g_tableRowCount = 0;
            g_viewEnterTick = 0;
            g_lastStepTick = 0;
            DestroyFonts();
            return 0;
        }
    }
    return DefWindowProcW(w, msg, wp, lp);
}

} // namespace

void Show(HWND owner) {
    if (g_dashWnd && IsWindow(g_dashWnd)) {
        ShowWindow(g_dashWnd, SW_RESTORE);
        SetForegroundWindow(g_dashWnd);
        InvalidateRect(g_dashWnd, nullptr, TRUE);
        return;
    }

    HINSTANCE inst = GetModuleHandleW(nullptr);
    WNDCLASSEXW wc{ sizeof(wc) };
    wc.hInstance = inst;
    wc.lpfnWndProc = DashboardProc;
    wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wc.hbrBackground = nullptr;
    wc.lpszClassName = kDashboardClass;
    RegisterClassExW(&wc);

    RECT bounds{ 0, 0, 960, 680 };
    AdjustWindowRectEx(&bounds, WS_OVERLAPPEDWINDOW, FALSE, WS_EX_APPWINDOW);

    g_dashWnd = CreateWindowExW(WS_EX_APPWINDOW, kDashboardClass, T(L"BatteryHub Dashboard"),
                                WS_OVERLAPPEDWINDOW, CW_USEDEFAULT, CW_USEDEFAULT,
                                bounds.right - bounds.left, bounds.bottom - bounds.top,
                                owner, nullptr, inst, nullptr);

    if (!g_dashWnd) return;
    ShowWindow(g_dashWnd, SW_SHOWNORMAL);
    UpdateWindow(g_dashWnd);
    SetForegroundWindow(g_dashWnd);
}

void Close() {
    if (g_dashWnd && IsWindow(g_dashWnd)) {
        DestroyWindow(g_dashWnd);
    }
}

bool IsOpen() {
    return g_dashWnd && IsWindow(g_dashWnd);
}

void UpdateDevices(const std::vector<DeviceStatus>& devices, const battery_history::Store& store) {
    g_devices = devices;
    g_store = store;
    if (g_selectedDeviceIndex >= static_cast<int>(g_devices.size())) {
        g_selectedDeviceIndex = 0;
    }
    if (g_dashWnd && IsWindow(g_dashWnd)) {
        SyncAnimTimer(g_dashWnd);
        InvalidateRect(g_dashWnd, nullptr, FALSE);
    }
}

void SelectDevice(const std::wstring& key) {
    for (size_t i = 0; i < g_devices.size(); ++i) {
        if (g_devices[i].key == key) {
            g_selectedDeviceIndex = static_cast<int>(i);
            if (g_dashWnd && IsWindow(g_dashWnd)) SwitchTab(g_dashWnd, 1);
            else { g_selectedTab = 1; g_tabSlide.Snap(1.0); }
            break;
        }
    }
}

} // namespace dashboard

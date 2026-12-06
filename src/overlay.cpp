#include "overlay.h"
#include "metrics_fps.h"

#include <algorithm>
#include <cstdio>
#include <string>
#include <vector>

namespace {

HWND g_wnd = nullptr;
HWND g_notify = nullptr;
HINSTANCE g_inst = nullptr;
overlay::Options g_opt{};
bool g_visible = false;
HudMetrics g_last{};
const wchar_t* kClass = L"WirelessBatteryHud";

struct Rgb {
    int r, g, b;
};

struct Mask {
    int w = 0, h = 0;
    std::vector<BYTE> a;
};

HFONT MakeFont(int px, int weight, const wchar_t* face, const wchar_t* fallback) {
    for (const wchar_t* f : {face, fallback}) {
        HFONT h = CreateFontW(-px, 0, 0, 0, weight, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS,
                              CLIP_DEFAULT_PRECIS, ANTIALIASED_QUALITY, DEFAULT_PITCH, f);
        HDC dc = CreateCompatibleDC(nullptr);
        HGDIOBJ o = SelectObject(dc, h);
        wchar_t got[LF_FACESIZE] = {};
        GetTextFaceW(dc, LF_FACESIZE, got);
        SelectObject(dc, o);
        DeleteDC(dc);
        if (!_wcsicmp(got, f) || f == fallback) return h;
        DeleteObject(h);
    }
    return nullptr;
}

Mask RenderMask(const std::wstring& s, HFONT font) {
    Mask m;
    if (s.empty()) return m;
    HDC dc = CreateCompatibleDC(nullptr);
    HGDIOBJ of = SelectObject(dc, font);
    SIZE sz{};
    GetTextExtentPoint32W(dc, s.c_str(), (int)s.size(), &sz);
    int W = sz.cx + 8, H = sz.cy + 8;
    BITMAPINFO bi{};
    bi.bmiHeader = {sizeof(BITMAPINFOHEADER), W, -H, 1, 32, BI_RGB};
    void* bits = nullptr;
    HBITMAP bmp = CreateDIBSection(dc, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
    HGDIOBJ ob = SelectObject(dc, bmp);
    memset(bits, 0, (size_t)W * H * 4);
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(255, 255, 255));
    TextOutW(dc, 4, 4, s.c_str(), (int)s.size());
    GdiFlush();
    auto* p = static_cast<DWORD*>(bits);
    int x0 = W, y0 = H, x1 = -1, y1 = -1;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++)
            if (p[y * W + x] & 0xFF) {
                x0 = std::min(x0, x);
                x1 = std::max(x1, x);
                y0 = std::min(y0, y);
                y1 = std::max(y1, y);
            }
    if (x1 >= 0) {
        m.w = x1 - x0 + 1;
        m.h = y1 - y0 + 1;
        m.a.resize((size_t)m.w * m.h);
        for (int y = 0; y < m.h; y++)
            for (int x = 0; x < m.w; x++) m.a[y * m.w + x] = (BYTE)(p[(y0 + y) * W + x0 + x] & 0xFF);
    }
    SelectObject(dc, ob);
    SelectObject(dc, of);
    DeleteObject(bmp);
    DeleteDC(dc);
    return m;
}

struct Canvas {
    int w, h;
    std::vector<DWORD> px;
    Canvas(int w_, int h_) : w(w_), h(h_), px((size_t)w_ * h_, 0) {}
    void Blend(int x, int y, Rgb c, int a) {
        if (x < 0 || y < 0 || x >= w || y >= h || a <= 0) return;
        DWORD d = px[y * w + x];
        int inv = 255 - a;
        int da = d >> 24, dr = (d >> 16) & 255, dg = (d >> 8) & 255, db = d & 255;
        int oa = a + da * inv / 255;
        int orr = c.r * a / 255 + dr * inv / 255;
        int og = c.g * a / 255 + dg * inv / 255;
        int ob = c.b * a / 255 + db * inv / 255;
        px[y * w + x] = ((DWORD)oa << 24) | ((DWORD)orr << 16) | ((DWORD)og << 8) | (DWORD)ob;
    }
    void FillRect(int x0, int y0, int x1, int y1, Rgb c, int a) {
        for (int y = y0; y < y1; y++)
            for (int x = x0; x < x1; x++) Blend(x, y, c, a);
    }
    void Draw(const Mask& m, int x, int y, Rgb c, int alpha) {
        for (int j = 0; j < m.h; j++)
            for (int i = 0; i < m.w; i++) Blend(x + i, y + j, c, m.a[j * m.w + i] * alpha / 255);
    }
};

struct Piece {
    Mask m;
    Rgb color;
    int gapAfter = 0;
};

int FontPx() {
    switch (g_opt.size) {
        case 1: return 12;
        case 2: return 15;
        default: return 10;  // Cortex-small-ish
    }
}

std::wstring FormatNet(double mbps) {
    if (mbps < 0) return L"--";
    wchar_t b[32];
    if (mbps < 1.0)
        swprintf(b, 32, L"↓%.2fKB/s", mbps * 1024.0);
    else
        swprintf(b, 32, L"↓%.1fMB/s", mbps);
    return b;
}

std::wstring FormatPlay(DWORD sec) {
    DWORD m = sec / 60, s = sec % 60;
    DWORD h = m / 60;
    m %= 60;
    wchar_t b[32];
    if (h)
        swprintf(b, 32, L"%02u:%02u:%02u", h, m, s);
    else
        swprintf(b, 32, L"%02u:%02u", m, s);
    return b;
}

void AddPair(std::vector<Piece>& out, HFONT font, const std::wstring& label, const std::wstring& value,
             Rgb labelC, Rgb valueC, int gap) {
    out.push_back({RenderMask(label + L" ", font), labelC, 2});
    out.push_back({RenderMask(value, font), valueC, gap});
}

std::vector<Piece> BuildPieces(int& width, int& height) {
    const Rgb labelC{180, 180, 180};
    const Rgb valueC{GetRValue(g_opt.valueColor), GetGValue(g_opt.valueColor), GetBValue(g_opt.valueColor)};
    HFONT font = MakeFont(FontPx(), 600, L"Segoe UI Variable Text", L"Segoe UI");
    std::vector<Piece> out;
    const HudMetrics& m = g_last;
    const int gap = 10;

    auto add = [&](const std::wstring& label, const std::wstring& value) {
        AddPair(out, font, label, value, labelC, valueC, gap);
    };
    if (g_opt.showFps) {
        add(L"FPS", m.fps >= 0 ? std::to_wstring(m.fps) : L"--");
    }
    if (g_opt.showTime) {
        wchar_t t[16];
        swprintf(t, 16, L"%02d:%02d:%02d", m.localTime.wHour, m.localTime.wMinute, m.localTime.wSecond);
        AddPair(out, font, L"Time", t, labelC, valueC, gap);
    }
    if (g_opt.showPlaytime) AddPair(out, font, L"Playtime", FormatPlay(m.playtimeSec), labelC, valueC, gap);
    if (g_opt.showNet) AddPair(out, font, L"Network", FormatNet(m.netDownMBps), labelC, valueC, gap);
    if (g_opt.showCpu) {
        std::wstring v = m.cpuPct >= 0 ? std::to_wstring(m.cpuPct) + L"%" : L"--";
        if (m.cpuTempC >= 0) v += L" | " + std::to_wstring(m.cpuTempC) + L"°C";
        AddPair(out, font, L"CPU", v, labelC, valueC, gap);
    }
    if (g_opt.showGpu) {
        std::wstring v = m.gpuPct >= 0 ? std::to_wstring(m.gpuPct) + L"%" : L"--";
        if (m.gpuTempC >= 0) v += L" | " + std::to_wstring(m.gpuTempC) + L"°C";
        AddPair(out, font, L"GPU", v, labelC, valueC, gap);
    }
    if (g_opt.showRam && m.ramUsedMB >= 0 && m.ramTotalMB > 0) {
        wchar_t b[48];
        swprintf(b, 48, L"%.1f / %.1f GB", m.ramUsedMB / 1024.0, m.ramTotalMB / 1024.0);
        AddPair(out, font, L"RAM", b, labelC, valueC, gap);
    }
    if (!out.empty()) out.back().gapAfter = 0;

    DeleteObject(font);

    int maxH = 0, w = 8;
    for (auto& p : out) {
        w += p.m.w + p.gapAfter;
        maxH = std::max(maxH, p.m.h);
    }
    width = w + 4;
    height = maxH + 6;
    return out;
}

POINT CornerPos(int W, int H, HMONITOR* outMon = nullptr) {
    // Bind HUD + FPS to the same monitor (primary for now; corner is on this screen).
    HMONITOR mon = MonitorFromWindow(g_notify ? g_notify : GetDesktopWindow(), MONITOR_DEFAULTTOPRIMARY);
    if (outMon) *outMon = mon;
    fps::SetMonitor(mon);
    MONITORINFO mi{sizeof(mi)};
    GetMonitorInfoW(mon, &mi);
    RECT r = mi.rcMonitor;
    // Flush to the monitor edge (Cortex sits on the rim; no leftover inset after shrink).
    const int pad = 0;
    int x = r.left + pad, y = r.top + pad;
    int col = g_opt.corner % 3, row = g_opt.corner / 3;
    if (col == 1) x = r.left + (r.right - r.left - W) / 2;
    if (col == 2) x = r.right - W - pad;
    if (row == 1) y = r.top + (r.bottom - r.top - H) / 2;
    if (row == 2) y = r.bottom - H - pad;
    return {x, y};
}

void Paint() {
    if (!g_wnd || !g_visible) return;
    int W = 0, H = 0;
    auto pieces = BuildPieces(W, H);
    if (W < 8 || H < 8) return;
    Canvas cv(W, H);
    // Cortex-like dark olive translucent bar
    cv.FillRect(0, 0, W, H, Rgb{32, 40, 24}, 170);

    int x = 6;
    for (auto& p : pieces) {
        cv.Draw(p.m, x, (H - p.m.h) / 2, p.color, 255);
        x += p.m.w + p.gapAfter;
    }

    HDC screen = GetDC(nullptr);
    HDC mem = CreateCompatibleDC(screen);
    BITMAPINFO bi{};
    bi.bmiHeader = {sizeof(BITMAPINFOHEADER), W, -H, 1, 32, BI_RGB};
    void* bits = nullptr;
    HBITMAP bmp = CreateDIBSection(mem, &bi, DIB_RGB_COLORS, &bits, nullptr, 0);
    memcpy(bits, cv.px.data(), (size_t)W * H * 4);
    HGDIOBJ ob = SelectObject(mem, bmp);
    SIZE sz{W, H};
    POINT src{0, 0};
    POINT dst = CornerPos(W, H);
    BLENDFUNCTION bf{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
    SetWindowPos(g_wnd, HWND_TOPMOST, dst.x, dst.y, W, H, SWP_NOACTIVATE);
    UpdateLayeredWindow(g_wnd, screen, &dst, &sz, mem, &src, 0, &bf, ULW_ALPHA);
    SelectObject(mem, ob);
    DeleteObject(bmp);
    DeleteDC(mem);
    ReleaseDC(nullptr, screen);
}

LRESULT CALLBACK HudProc(HWND h, UINT msg, WPARAM wp, LPARAM lp) {
    switch (msg) {
        case WM_MOUSEACTIVATE:
            return MA_NOACTIVATE;
        case WM_NCHITTEST:
            return HTTRANSPARENT;  // click-through
    }
    return DefWindowProcW(h, msg, wp, lp);
}

}  // namespace

namespace overlay {

bool Create(HINSTANCE inst, HWND notifyWnd) {
    Destroy();
    g_inst = inst;
    g_notify = notifyWnd;
    static bool registered = false;
    if (!registered) {
        WNDCLASSEXW wc{sizeof(wc)};
        wc.lpfnWndProc = HudProc;
        wc.hInstance = inst;
        wc.lpszClassName = kClass;
        wc.hCursor = LoadCursorW(nullptr, IDC_ARROW);
        registered = RegisterClassExW(&wc) != 0;
    }
    g_wnd = CreateWindowExW(
        WS_EX_LAYERED | WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT,
        kClass, L"", WS_POPUP, 0, 0, 1, 1, nullptr, nullptr, inst, nullptr);
    return g_wnd != nullptr;
}

void Destroy() {
    if (g_wnd) {
        DestroyWindow(g_wnd);
        g_wnd = nullptr;
    }
    g_visible = false;
}

bool Alive() { return g_wnd && IsWindow(g_wnd); }

void SetOptions(const Options& opt) { g_opt = opt; }

Options GetOptions() { return g_opt; }

void SetVisible(bool on) {
    if (!Alive() && on && g_inst) Create(g_inst, g_notify);
    g_visible = on && Alive();
    if (!Alive()) return;
    if (g_visible) {
        metrics::ResetPlaytime();
        ShowWindow(g_wnd, SW_SHOWNOACTIVATE);
        Tick();
    } else {
        ShowWindow(g_wnd, SW_HIDE);
    }
}

bool Visible() { return g_visible && Alive(); }

void Toggle() { SetVisible(!Visible()); }

void Tick() {
    if (!Visible()) return;
    g_last = metrics::Sample();
    Paint();
}

}

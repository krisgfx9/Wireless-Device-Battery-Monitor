#pragma once

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <algorithm>
#include <cmath>

namespace ui_motion {

// Standard Windows 11-aligned asymmetric motion timings (ms).
constexpr DWORD kHoverInMs = 125;
constexpr DWORD kHoverOutMs = 175;
constexpr DWORD kOpenMs = 175;
constexpr DWORD kCloseMs = 110;
constexpr DWORD kTabGlideMs = 190;
constexpr DWORD kValueMs = 200;
constexpr int kStaggerStepMs = 24;
constexpr int kStaggerMaxDelayMs = 96;
constexpr int kStaggerItemDurMs = 165;

inline bool AnimationsEnabled() {
    BOOL enabled = TRUE;
    if (SystemParametersInfoW(SPI_GETCLIENTAREAANIMATION, 0, &enabled, 0)) return enabled != FALSE;
    return true;
}

// Critically damped exponential settle normalized onto [0, 1] -> [0, 1]:
// snappy takeoff with smooth deceleration and zero cartoonish bounce.
inline double EaseSettle(double t) {
    t = std::clamp(t, 0.0, 1.0);
    if (t <= 0.0) return 0.0;
    if (t >= 1.0) return 1.0;
    constexpr double k = 6.8;
    static const double norm = 1.0 - (1.0 + k) * std::exp(-k);
    return std::clamp((1.0 - (1.0 + k * t) * std::exp(-k * t)) / norm, 0.0, 1.0);
}

// Crisp exit curve for dismissals and quick retreats.
inline double EaseExit(double t) {
    t = std::clamp(t, 0.0, 1.0);
    double u = 1.0 - t;
    return 1.0 - std::pow(u, 2.4);
}

// Smooth sinusoidal wave on [0, 1] for subtle living charging indicators.
inline double EaseBreath(double phase01) {
    constexpr double kTwoPi = 6.28318530717958647692;
    double p = phase01 - std::floor(phase01);
    return 0.5 * (1.0 - std::cos(kTwoPi * p));
}

inline double Lerp(double a, double b, double t) { return a + (b - a) * std::clamp(t, 0.0, 1.0); }

inline COLORREF BlendColor(COLORREF a, COLORREF b, double t) {
    t = std::clamp(t, 0.0, 1.0);
    int r = (int)std::lround(GetRValue(a) + (GetRValue(b) - (int)GetRValue(a)) * t);
    int g = (int)std::lround(GetGValue(a) + (GetGValue(b) - (int)GetGValue(a)) * t);
    int bl = (int)std::lround(GetBValue(a) + (GetBValue(b) - (int)GetBValue(a)) * t);
    return RGB(std::clamp(r, 0, 255), std::clamp(g, 0, 255), std::clamp(bl, 0, 255));
}

// Capped entrance stagger progress in [0, 1] for card/row index given elapsed ms.
inline double StaggerProgress(double elapsedMs, int index, int stepMs = kStaggerStepMs,
                              int maxDelayMs = kStaggerMaxDelayMs, int itemDurMs = kStaggerItemDurMs) {
    int delay = std::min(std::max(0, index) * stepMs, maxDelayMs);
    if (itemDurMs <= 0) return elapsedMs >= delay ? 1.0 : 0.0;
    double raw = (elapsedMs - delay) / (double)itemDurMs;
    return EaseSettle(raw);
}

// Self-stopping reversible tween that preserves instantaneous value on reversal.
struct Tween {
    double value = 0.0;
    double start = 0.0;
    double target = 0.0;
    ULONGLONG startTick = 0;
    DWORD durationMs = 0;
    bool easeExit = false;
    bool active = false;

    void Snap(double v) {
        value = start = target = v;
        active = false;
        durationMs = 0;
    }

    double EvaluateAt(ULONGLONG now) const {
        if (!active || durationMs == 0) return target;
        double elapsed = now > startTick ? (double)(now - startTick) : 0.0;
        double t = elapsed / (double)durationMs;
        if (t >= 1.0) return target;
        double e = easeExit ? EaseExit(t) : EaseSettle(t);
        return start + (target - start) * e;
    }

    // Returns true if an animation started (caller should ensure its timer is running).
    bool SetTarget(double nextTarget, DWORD fullDurMs, ULONGLONG now, bool exitCurve = false, bool allowAnim = true) {
        double cur = active ? EvaluateAt(now) : value;
        if (std::abs(nextTarget - target) < 1e-6 && (!active || easeExit == exitCurve)) return active;
        value = cur;
        if (!allowAnim || fullDurMs == 0 || std::abs(nextTarget - cur) < 1e-4) {
            Snap(nextTarget);
            return false;
        }
        start = cur;
        target = nextTarget;
        startTick = now;
        // Scale duration cleanly when reversing partway so motion speed feels consistent.
        double span = std::clamp(std::abs(nextTarget - cur), 0.15, 1.0);
        durationMs = std::max<DWORD>(35, (DWORD)std::lround(fullDurMs * span));
        easeExit = exitCurve;
        active = true;
        return true;
    }

    // Advances to `now`. Returns true while still animating; false once settled.
    bool Step(ULONGLONG now) {
        if (!active) return false;
        double elapsed = now > startTick ? (double)(now - startTick) : 0.0;
        if (durationMs == 0 || elapsed >= (double)durationMs) {
            Snap(target);
            return false;
        }
        value = EvaluateAt(now);
        return true;
    }
};

// Exponential smoothing step toward `target` for continuous frame loops; snaps cleanly when within `eps`.
inline bool StepApproach(double& current, double target, double dtSec, double speed = 18.0, double eps = 0.002) {
    double diff = target - current;
    if (std::abs(diff) <= eps) {
        current = target;
        return false;
    }
    double factor = 1.0 - std::exp(-speed * std::clamp(dtSec, 0.001, 0.1));
    current += diff * factor;
    if (std::abs(target - current) <= eps) {
        current = target;
        return false;
    }
    return true;
}

inline void ApplyDialogChrome(HWND hwnd, bool darkTitleBar) {
    if (!hwnd) return;
    if (HMODULE lib = LoadLibraryExW(L"dwmapi.dll", nullptr, LOAD_LIBRARY_SEARCH_SYSTEM32)) {
        using AttrFn = HRESULT(WINAPI*)(HWND, DWORD, LPCVOID, DWORD);
        if (auto fn = reinterpret_cast<AttrFn>(GetProcAddress(lib, "DwmSetWindowAttribute"))) {
            BOOL dark = darkTitleBar ? TRUE : FALSE;
            if (FAILED(fn(hwnd, 20, &dark, sizeof(dark)))) fn(hwnd, 19, &dark, sizeof(dark));
            int corner = 2;  // DWMWCP_ROUND on Windows 11
            fn(hwnd, 33, &corner, sizeof(corner));
        }
        FreeLibrary(lib);
    }
}

// Lightweight dialog fade-in controller that cleans up WS_EX_LAYERED upon completion.
struct DialogFadeIn {
    static constexpr UINT_PTR kTimerId = 9001;
    static constexpr DWORD kDurMs = 115;
    ULONGLONG startTick = 0;
    bool active = false;

    void Begin(HWND hwnd) {
        if (!hwnd || !AnimationsEnabled()) return;
        LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
        SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex | WS_EX_LAYERED);
        SetLayeredWindowAttributes(hwnd, 0, 0, LWA_ALPHA);
        startTick = GetTickCount64();
        active = true;
        SetTimer(hwnd, kTimerId, 16, nullptr);
    }

    bool HandleTimer(HWND hwnd, WPARAM wp) {
        if (wp != kTimerId || !active) return false;
        double t = (double)(GetTickCount64() - startTick) / (double)kDurMs;
        if (t >= 1.0) {
            KillTimer(hwnd, kTimerId);
            active = false;
            SetLayeredWindowAttributes(hwnd, 0, 255, LWA_ALPHA);
            LONG_PTR ex = GetWindowLongPtrW(hwnd, GWL_EXSTYLE);
            if (ex & WS_EX_LAYERED) SetWindowLongPtrW(hwnd, GWL_EXSTYLE, ex & ~WS_EX_LAYERED);
        } else {
            BYTE a = (BYTE)std::clamp<int>((int)std::lround(255.0 * EaseSettle(t)), 0, 255);
            SetLayeredWindowAttributes(hwnd, 0, a, LWA_ALPHA);
        }
        return true;
    }

    void Stop(HWND hwnd) {
        if (active && hwnd) KillTimer(hwnd, kTimerId);
        active = false;
    }
};

}  // namespace ui_motion

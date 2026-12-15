#include "../src/ui_motion.h"
#include <cassert>
#include <cmath>
#include <cstdio>

static bool Near(double a, double b, double tol = 1e-4) {
    return std::abs(a - b) <= tol;
}

int main() {
    // 1. EaseSettle & EaseExit boundaries and monotonicity (no overshoot)
    {
        assert(Near(ui_motion::EaseSettle(-0.2), 0.0));
        assert(Near(ui_motion::EaseSettle(0.0), 0.0));
        assert(Near(ui_motion::EaseSettle(1.0), 1.0));
        assert(Near(ui_motion::EaseSettle(1.5), 1.0));
        assert(Near(ui_motion::EaseExit(0.0), 0.0));
        assert(Near(ui_motion::EaseExit(1.0), 1.0));

        double prevS = 0.0, prevE = 0.0;
        for (int i = 1; i <= 20; ++i) {
            double t = i / 20.0;
            double s = ui_motion::EaseSettle(t);
            double e = ui_motion::EaseExit(t);
            assert(s >= prevS && s <= 1.0);
            assert(e >= prevE && e <= 1.0);
            prevS = s;
            prevE = e;
        }
        // Damped settle decelerates strongly in second half (past 80% by midpoint).
        assert(ui_motion::EaseSettle(0.5) > 0.80);
    }

    // 2. EaseBreath smoothness and periodicity
    {
        assert(Near(ui_motion::EaseBreath(0.0), 0.0));
        assert(Near(ui_motion::EaseBreath(0.5), 1.0));
        assert(Near(ui_motion::EaseBreath(1.0), 0.0));
        assert(Near(ui_motion::EaseBreath(0.25), 0.5));
    }

    // 3. Capped entrance stagger
    {
        assert(Near(ui_motion::StaggerProgress(0.0, 0), 0.0));
        assert(Near(ui_motion::StaggerProgress(10.0, 2), 0.0));
        assert(ui_motion::StaggerProgress(60.0, 0) > ui_motion::StaggerProgress(60.0, 2));
        // Indices beyond cap share maxDelayMs (96ms + 165ms = 261ms).
        assert(Near(ui_motion::StaggerProgress(180.0, 4), ui_motion::StaggerProgress(180.0, 12)));
        assert(Near(ui_motion::StaggerProgress(270.0, 12), 1.0));
    }

    // 4. Tween reversible mid-transition continuity and self-stopping finish
    {
        ui_motion::Tween tw;
        tw.Snap(0.0);
        assert(!tw.active);

        assert(tw.SetTarget(1.0, 160, 1000, false, true));
        assert(tw.active);
        assert(tw.Step(1080));
        double mid = tw.value;
        assert(mid > 0.5 && mid < 1.0);

        // Reverse mid-flight back to 0.0: must start seamlessly from `mid`, never snap.
        assert(tw.SetTarget(0.0, 120, 1080, true, true));
        assert(Near(tw.start, mid));
        assert(tw.durationMs >= 35 && tw.durationMs <= 120);
        assert(tw.Step(1080 + tw.durationMs / 2));
        assert(tw.value < mid && tw.value >= 0.0);

        // Once duration elapses, Step stops cleanly and snaps exactly to target.
        assert(!tw.Step(1080 + tw.durationMs + 5));
        assert(!tw.active);
        assert(Near(tw.value, 0.0));
    }

    // 5. Reduced-motion bypass
    {
        ui_motion::Tween tw;
        tw.Snap(0.0);
        assert(!tw.SetTarget(1.0, 160, 5000, false, false));
        assert(!tw.active);
        assert(Near(tw.value, 1.0));
    }

    // 6. StepApproach convergence and BlendColor
    {
        double cur = 0.0;
        int steps = 0;
        while (ui_motion::StepApproach(cur, 1.0, 0.016, 20.0, 0.005) && steps < 200) {
            ++steps;
        }
        assert(steps > 0 && steps < 60);
        assert(Near(cur, 1.0));

        COLORREF c0 = RGB(20, 40, 60);
        COLORREF c1 = RGB(120, 140, 160);
        assert(ui_motion::BlendColor(c0, c1, 0.0) == c0);
        assert(ui_motion::BlendColor(c0, c1, 1.0) == c1);
        assert(ui_motion::BlendColor(c0, c1, 0.5) == RGB(70, 90, 110));
    }

    std::printf("UI_MOTION_TESTS_PASSED\n");
    return 0;
}

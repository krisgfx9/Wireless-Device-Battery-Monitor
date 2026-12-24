#ifdef __APPLE__

#import "ui_macos.h"
#import "audio_macos.h"
#import "storage_macos.h"

#include "../app_version.h"
#include "../app_volume_model.h"
#include "../battery_intelligence.h"
#include "../coarse_level.h"
#include "../demo_history.h"
#include "../device_prefs.h"
#include "../hid.h"
#include "../history_model.h"
#include "../i18n.h"
#include "../labels.h"
#include "../platform_compat.h"
#include "../runtime_estimate.h"

#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cmath>
#include <cstdio>
#include <ctime>
#include <map>
#include <set>
#include <sstream>
#include <string>
#include <vector>

namespace {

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

NSColor* ColorFromRgb(int rgb, CGFloat alpha = 1.0) {
    CGFloat r = ((rgb >> 16) & 0xFF) / 255.0;
    CGFloat g = ((rgb >> 8) & 0xFF) / 255.0;
    CGFloat b = (rgb & 0xFF) / 255.0;
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:alpha];
}

NSColor* AccentOrFallback(const ui_macos::StripItem& it, bool brandColors, bool isDarkBar) {
    if (it.color >= 0) return ColorFromRgb(it.color);
    if (brandColors && it.accent != Accent::None) {
        BrandColor bc = AccentColor(it.accent, !isDarkBar);
        return [NSColor colorWithSRGBRed:bc.r / 255.0 green:bc.g / 255.0 blue:bc.b / 255.0 alpha:1.0];
    }
    return isDarkBar ? [NSColor whiteColor] : [NSColor blackColor];
}

NSColor* BarColorForItem(const ui_macos::StripItem& it, bool brandColors, bool isDarkBar) {
    if (it.alert) return [NSColor colorWithSRGBRed:0.91 green:0.13 blue:0.19 alpha:1.0];
    if (it.charging && !it.full && it.percent < 100) {
        return [NSColor colorWithSRGBRed:0.10 green:0.65 blue:1.00 alpha:1.0];
    }
    if (it.low) return [NSColor colorWithSRGBRed:0.91 green:0.13 blue:0.19 alpha:1.0];
    if (it.color >= 0) return ColorFromRgb(it.color);
    if (brandColors && it.accent != Accent::None) {
        BrandColor bc = AccentColor(it.accent, !isDarkBar);
        return [NSColor colorWithSRGBRed:bc.r / 255.0 green:bc.g / 255.0 blue:bc.b / 255.0 alpha:1.0];
    }
    if (it.percent >= 0 && it.percent <= 30) {
        return [NSColor colorWithSRGBRed:1.0 green:0.59 blue:0.0 alpha:1.0];
    }
    return [NSColor colorWithSRGBRed:0.12 green:0.75 blue:0.35 alpha:1.0];
}

// ---- Vector Icon Drawing (Zero Segoe Font Dependency, Retina Crisp) ----------------------------

void DrawDeviceSilhouette(DeviceKind kind, bool bluetooth, NSRect rect, NSColor* color, wchar_t customGlyph = 0) {
    [color setStroke];
    [color setFill];

    if (customGlyph == 0xE720 || customGlyph == 0xEC54 || kind == DeviceKind::Microphone) {
        // Microphone
        CGFloat cx = NSMidX(rect), cy = NSMidY(rect);
        CGFloat mw = rect.size.width * 0.34, mh = rect.size.height * 0.50;
        NSBezierPath* cap = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(cx - mw * 0.5, cy - mh * 0.25, mw, mh)
                                                           xRadius:mw * 0.5
                                                           yRadius:mw * 0.5];
        [cap fill];
        NSBezierPath* cradle = [NSBezierPath bezierPath];
        [cradle setLineWidth:1.3];
        [cradle appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy + rect.size.height * 0.02)
                                           radius:rect.size.width * 0.28
                                       startAngle:180
                                         endAngle:360];
        [cradle moveToPoint:NSMakePoint(cx, cy - rect.size.height * 0.26)];
        [cradle lineToPoint:NSMakePoint(cx, NSMinY(rect) + 1.2)];
        [cradle moveToPoint:NSMakePoint(cx - rect.size.width * 0.2, NSMinY(rect) + 1.2)];
        [cradle lineToPoint:NSMakePoint(cx + rect.size.width * 0.2, NSMinY(rect) + 1.2)];
        [cradle stroke];
        if (customGlyph == 0xEC54) {
            NSBezierPath* slash = [NSBezierPath bezierPath];
            [slash setLineWidth:1.6];
            [slash moveToPoint:NSMakePoint(NSMinX(rect) + 1.5, NSMinY(rect) + 1.5)];
            [slash lineToPoint:NSMakePoint(NSMaxX(rect) - 1.5, NSMaxY(rect) - 1.5)];
            [slash stroke];
        }
        return;
    }

    if (customGlyph >= 0xE74F && customGlyph <= 0xE995) {
        // Speaker / volume glyph
        CGFloat sx = NSMinX(rect) + rect.size.width * 0.12;
        CGFloat cy = NSMidY(rect);
        NSBezierPath* cone = [NSBezierPath bezierPath];
        [cone moveToPoint:NSMakePoint(sx, cy - rect.size.height * 0.16)];
        [cone lineToPoint:NSMakePoint(sx + rect.size.width * 0.18, cy - rect.size.height * 0.16)];
        [cone lineToPoint:NSMakePoint(sx + rect.size.width * 0.42, cy - rect.size.height * 0.34)];
        [cone lineToPoint:NSMakePoint(sx + rect.size.width * 0.42, cy + rect.size.height * 0.34)];
        [cone lineToPoint:NSMakePoint(sx + rect.size.width * 0.18, cy + rect.size.height * 0.16)];
        [cone lineToPoint:NSMakePoint(sx, cy + rect.size.height * 0.16)];
        [cone closePath];
        [cone fill];

        if (customGlyph == 0xE74F) {
            NSBezierPath* x = [NSBezierPath bezierPath];
            [x setLineWidth:1.4];
            CGFloat rx = NSMaxX(rect) - rect.size.width * 0.34;
            CGFloat rw = rect.size.width * 0.24;
            [x moveToPoint:NSMakePoint(rx, cy - rw * 0.5)];
            [x lineToPoint:NSMakePoint(rx + rw, cy + rw * 0.5)];
            [x moveToPoint:NSMakePoint(rx + rw, cy - rw * 0.5)];
            [x lineToPoint:NSMakePoint(rx, cy + rw * 0.5)];
            [x stroke];
        } else {
            int waves = (customGlyph == 0xE992) ? 0 : (customGlyph == 0xE993) ? 1 : (customGlyph == 0xE994) ? 2 : 3;
            CGFloat ox = sx + rect.size.width * 0.46;
            for (int w = 1; w <= waves; ++w) {
                NSBezierPath* arc = [NSBezierPath bezierPath];
                [arc setLineWidth:1.2];
                [arc appendBezierPathWithArcWithCenter:NSMakePoint(ox, cy)
                                                radius:rect.size.width * (0.11 * w)
                                            startAngle:-42
                                              endAngle:42];
                [arc stroke];
            }
        }
        return;
    }

    CGFloat x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height;
    switch (kind) {
        case DeviceKind::Mouse: {
            NSRect body = NSMakeRect(x + w * 0.24, y + h * 0.08, w * 0.52, h * 0.84);
            NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:body xRadius:w * 0.26 yRadius:w * 0.26];
            [p setLineWidth:1.35];
            [p stroke];
            NSBezierPath* wheel = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(NSMidX(body) - 1.0, NSMaxY(body) - h * 0.30, 2.0, h * 0.16)
                                                                 xRadius:1.0
                                                                 yRadius:1.0];
            [wheel fill];
            break;
        }
        case DeviceKind::Headset: {
            NSBezierPath* band = [NSBezierPath bezierPath];
            [band setLineWidth:1.45];
            [band appendBezierPathWithArcWithCenter:NSMakePoint(x + w * 0.5, y + h * 0.44)
                                             radius:w * 0.36
                                         startAngle:0
                                           endAngle:180];
            [band stroke];
            NSBezierPath* leftCup = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + w * 0.08, y + h * 0.14, w * 0.22, h * 0.40)
                                                                   xRadius:2.2
                                                                   yRadius:2.2];
            NSBezierPath* rightCup = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + w * 0.70, y + h * 0.14, w * 0.22, h * 0.40)
                                                                    xRadius:2.2
                                                                    yRadius:2.2];
            [leftCup fill];
            [rightCup fill];
            break;
        }
        case DeviceKind::Keyboard: {
            NSRect kb = NSMakeRect(x + w * 0.06, y + h * 0.22, w * 0.88, h * 0.56);
            NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:kb xRadius:2.0 yRadius:2.0];
            [p setLineWidth:1.3];
            [p stroke];
            for (int r = 0; r < 2; ++r) {
                for (int c = 0; c < 4; ++c) {
                    NSRect key = NSMakeRect(NSMinX(kb) + w * (0.10 + c * 0.18),
                                            NSMinY(kb) + h * (0.30 - r * 0.16),
                                            w * 0.12, h * 0.09);
                    [[NSBezierPath bezierPathWithRect:key] fill];
                }
            }
            NSRect space = NSMakeRect(NSMinX(kb) + w * 0.22, NSMinY(kb) + h * 0.06, w * 0.44, h * 0.08);
            [[NSBezierPath bezierPathWithRect:space] fill];
            break;
        }
        case DeviceKind::Gamepad: {
            NSBezierPath* gp = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x + w * 0.08, y + h * 0.24, w * 0.84, h * 0.52)
                                                               xRadius:h * 0.24
                                                               yRadius:h * 0.24];
            [gp setLineWidth:1.35];
            [gp stroke];
            // D-pad & action dots
            NSBezierPath* dpad = [NSBezierPath bezierPath];
            [dpad setLineWidth:1.2];
            [dpad moveToPoint:NSMakePoint(x + w * 0.24, y + h * 0.50)];
            [dpad lineToPoint:NSMakePoint(x + w * 0.40, y + h * 0.50)];
            [dpad moveToPoint:NSMakePoint(x + w * 0.32, y + h * 0.40)];
            [dpad lineToPoint:NSMakePoint(x + w * 0.32, y + h * 0.60)];
            [dpad stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + w * 0.66, y + h * 0.52, 2.2, 2.2)] fill];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + w * 0.72, y + h * 0.42, 2.2, 2.2)] fill];
            break;
        }
        case DeviceKind::Phone: {
            NSRect ph = NSMakeRect(x + w * 0.26, y + h * 0.08, w * 0.48, h * 0.84);
            NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:ph xRadius:2.2 yRadius:2.2];
            [p setLineWidth:1.3];
            [p stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(ph) - 1.0, NSMinY(ph) + 1.5, 2.0, 2.0)] fill];
            break;
        }
        case DeviceKind::Speaker: {
            NSRect sp = NSMakeRect(x + w * 0.22, y + h * 0.10, w * 0.56, h * 0.80);
            NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:sp xRadius:2.0 yRadius:2.0];
            [p setLineWidth:1.3];
            [p stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(sp) - w * 0.15, y + h * 0.22, w * 0.30, w * 0.30)] stroke];
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(NSMidX(sp) - w * 0.08, y + h * 0.62, w * 0.16, w * 0.16)] fill];
            break;
        }
        default: {
            if (bluetooth) {
                NSBezierPath* bt = [NSBezierPath bezierPath];
                [bt setLineWidth:1.3];
                CGFloat cx = x + w * 0.50;
                [bt moveToPoint:NSMakePoint(cx, y + h * 0.12)];
                [bt lineToPoint:NSMakePoint(cx, y + h * 0.88)];
                [bt lineToPoint:NSMakePoint(cx + w * 0.22, y + h * 0.68)];
                [bt lineToPoint:NSMakePoint(cx - w * 0.20, y + h * 0.34)];
                [bt moveToPoint:NSMakePoint(cx - w * 0.20, y + h * 0.66)];
                [bt lineToPoint:NSMakePoint(cx + w * 0.22, y + h * 0.32)];
                [bt lineToPoint:NSMakePoint(cx, y + h * 0.12)];
                [bt stroke];
            } else {
                // Clean battery outline
                NSRect bat = NSMakeRect(x + w * 0.12, y + h * 0.25, w * 0.70, h * 0.50);
                NSBezierPath* p = [NSBezierPath bezierPathWithRoundedRect:bat xRadius:2.0 yRadius:2.0];
                [p setLineWidth:1.3];
                [p stroke];
                NSRect tip = NSMakeRect(NSMaxX(bat), NSMidY(bat) - h * 0.12, w * 0.08, h * 0.24);
                [[NSBezierPath bezierPathWithRect:tip] fill];
                NSRect fill = NSMakeRect(NSMinX(bat) + 2.0, NSMinY(bat) + 2.0, (bat.size.width - 4.0) * 0.65, bat.size.height - 4.0);
                [[NSBezierPath bezierPathWithRect:fill] fill];
            }
            break;
        }
    }
}

void DrawConnectionBadge(int link, NSRect rect, NSColor* color) {
    [color setStroke];
    [color setFill];
    CGFloat x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height;
    if (link == 2) {
        // Small Bluetooth rune
        NSBezierPath* bt = [NSBezierPath bezierPath];
        [bt setLineWidth:1.05];
        CGFloat cx = x + w * 0.5;
        [bt moveToPoint:NSMakePoint(cx, y + 1.0)];
        [bt lineToPoint:NSMakePoint(cx, y + h - 1.0)];
        [bt lineToPoint:NSMakePoint(cx + w * 0.28, y + h * 0.68)];
        [bt lineToPoint:NSMakePoint(cx - w * 0.25, y + h * 0.34)];
        [bt moveToPoint:NSMakePoint(cx - w * 0.25, y + h * 0.66)];
        [bt lineToPoint:NSMakePoint(cx + w * 0.28, y + h * 0.32)];
        [bt lineToPoint:NSMakePoint(cx, y + 1.0)];
        [bt stroke];
    } else if (link == 1) {
        // 2.4 GHz wireless wave dot
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x + w * 0.38, y + 1.5, 2.2, 2.2)] fill];
        for (int i = 1; i <= 2; ++i) {
            NSBezierPath* arc = [NSBezierPath bezierPath];
            [arc setLineWidth:1.0];
            [arc appendBezierPathWithArcWithCenter:NSMakePoint(x + w * 0.5, y + 2.5)
                                            radius:i * 2.3
                                        startAngle:40
                                          endAngle:140];
            [arc stroke];
        }
    } else if (link == 3) {
        // USB plug
        NSBezierPath* u = [NSBezierPath bezierPath];
        [u setLineWidth:1.0];
        [u moveToPoint:NSMakePoint(x + w * 0.5, y + 1.0)];
        [u lineToPoint:NSMakePoint(x + w * 0.5, y + h - 1.5)];
        [u moveToPoint:NSMakePoint(x + w * 0.28, y + h * 0.35)];
        [u lineToPoint:NSMakePoint(x + w * 0.72, y + h * 0.35)];
        [u stroke];
        [[NSBezierPath bezierPathWithRect:NSMakeRect(x + w * 0.35, y + h - 3.5, w * 0.30, 2.2)] fill];
    }
}

void DrawBoltOrCheck(bool full, NSRect rect, NSColor* color) {
    [color setFill];
    [color setStroke];
    CGFloat x = rect.origin.x, y = rect.origin.y, w = rect.size.width, h = rect.size.height;
    if (full) {
        NSBezierPath* chk = [NSBezierPath bezierPath];
        [chk setLineWidth:1.5];
        [chk moveToPoint:NSMakePoint(x + w * 0.15, y + h * 0.48)];
        [chk lineToPoint:NSMakePoint(x + w * 0.42, y + h * 0.22)];
        [chk lineToPoint:NSMakePoint(x + w * 0.85, y + h * 0.76)];
        [chk stroke];
    } else {
        NSBezierPath* bolt = [NSBezierPath bezierPath];
        [bolt moveToPoint:NSMakePoint(x + w * 0.58, y + h * 0.90)];
        [bolt lineToPoint:NSMakePoint(x + w * 0.18, y + h * 0.46)];
        [bolt lineToPoint:NSMakePoint(x + w * 0.48, y + h * 0.46)];
        [bolt lineToPoint:NSMakePoint(x + w * 0.38, y + h * 0.10)];
        [bolt lineToPoint:NSMakePoint(x + w * 0.82, y + h * 0.54)];
        [bolt lineToPoint:NSMakePoint(x + w * 0.52, y + h * 0.54)];
        [bolt closePath];
        [bolt fill];
    }
}

NSString* DisplayStringForItem(const ui_macos::StripItem& it, bool showPercentSign) {
    if (it.budLeft >= 0 || it.budRight >= 0 || it.budCase >= 0) {
        std::wstring s;
        if (it.budLeft >= 0) s += L"L " + std::to_wstring(it.budLeft) + (showPercentSign ? L"%" : L"");
        if (it.budRight >= 0) {
            if (!s.empty()) s += L" ";
            s += L"R " + std::to_wstring(it.budRight) + (showPercentSign ? L"%" : L"");
        }
        if (it.budCase >= 0) {
            if (!s.empty()) s += L" ";
            s += L"C " + std::to_wstring(it.budCase) + (showPercentSign ? L"%" : L"");
        }
        return ToNS(s);
    }
    if (!it.text.empty()) return ToNS(it.text);
    if (it.percent >= 0) {
        return [NSString stringWithFormat:@"%d%s", it.percent, showPercentSign ? "%" : ""];
    }
    return @"?";
}

}  // namespace

// ---- History Window Controller ------------------------------------------------------------------

@interface HistoryChartView : NSView
@property (nonatomic, assign) BOOL demo;
@property (nonatomic, assign) int days;
@property (nonatomic, assign) BOOL darkTheme;
- (void)setSamples:(const std::vector<battery_history::Sample>&)samples;
@end

@implementation HistoryChartView {
    std::vector<battery_history::Sample> _samples;
    NSTrackingArea* _tracking;
    NSPoint _hoverPt;
    BOOL _hovering;
}

- (void)setSamples:(const std::vector<battery_history::Sample>&)samples {
    _samples = samples;
    [self setNeedsDisplay:YES];
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:self.bounds
                                             options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow
                                               owner:self
                                            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseMoved:(NSEvent*)event {
    _hoverPt = [self convertPoint:event.locationInWindow fromView:nil];
    _hovering = YES;
    [self setNeedsDisplay:YES];
}

- (void)mouseExited:(NSEvent*)event {
    (void)event;
    _hovering = NO;
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    BOOL dark = _darkTheme;

    NSColor* bg = dark ? [NSColor colorWithSRGBRed:0.06 green:0.09 blue:0.15 alpha:1.0]
                       : [NSColor colorWithSRGBRed:0.98 green:0.985 blue:0.995 alpha:1.0];
    NSColor* border = dark ? [NSColor colorWithSRGBRed:0.18 green:0.25 blue:0.33 alpha:1.0]
                           : [NSColor colorWithSRGBRed:0.82 green:0.84 blue:0.88 alpha:1.0];
    NSColor* grid = dark ? [NSColor colorWithSRGBRed:0.16 green:0.22 blue:0.29 alpha:1.0]
                         : [NSColor colorWithSRGBRed:0.89 green:0.91 blue:0.93 alpha:1.0];
    NSColor* muted = dark ? [NSColor colorWithSRGBRed:0.65 green:0.71 blue:0.79 alpha:1.0]
                          : [NSColor colorWithSRGBRed:0.36 green:0.41 blue:0.47 alpha:1.0];
    NSColor* blue = dark ? [NSColor colorWithSRGBRed:0.36 green:0.65 blue:1.00 alpha:1.0]
                         : [NSColor colorWithSRGBRed:0.00 green:0.40 blue:0.75 alpha:1.0];
    NSColor* green = dark ? [NSColor colorWithSRGBRed:0.23 green:0.84 blue:0.62 alpha:1.0]
                          : [NSColor colorWithSRGBRed:0.06 green:0.54 blue:0.24 alpha:1.0];

    NSBezierPath* panel = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(b, 0.5, 0.5) xRadius:12 yRadius:12];
    [bg setFill];
    [panel fill];
    [border setStroke];
    [panel setLineWidth:1.0];
    [panel stroke];

    CGFloat padL = 46, padR = 18, padT = 16, padB = 28;
    NSRect plot = NSMakeRect(padL, padB, std::max<CGFloat>(40, b.size.width - padL - padR),
                             std::max<CGFloat>(40, b.size.height - padT - padB));

    NSDictionary* axisAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName: muted
    };

    for (int pct = 0; pct <= 100; pct += 25) {
        CGFloat y = NSMinY(plot) + plot.size.height * (pct / 100.0);
        NSBezierPath* line = [NSBezierPath bezierPath];
        [line moveToPoint:NSMakePoint(NSMinX(plot), y)];
        [line lineToPoint:NSMakePoint(NSMaxX(plot), y)];
        [grid setStroke];
        [line setLineWidth:1.0];
        [line stroke];

        NSString* lbl = [NSString stringWithFormat:@"%d%%", pct];
        NSSize sz = [lbl sizeWithAttributes:axisAttrs];
        [lbl drawAtPoint:NSMakePoint(NSMinX(plot) - sz.width - 8, y - sz.height * 0.5) withAttributes:axisAttrs];
    }

    int64_t now = (int64_t)std::time(nullptr);
    int64_t since = now - (int64_t)_days * 86400;
    CGFloat span = (CGFloat)std::max<int64_t>(60, now - since);

    // X-axis labels
    NSString* leftLbl = _days == 1 ? ToNS(T(L"24 hours ago"))
                      : _days == 7 ? ToNS(T(L"7 days ago"))
                                   : ToNS(T(L"30 days ago"));
    NSString* rightLbl = ToNS(T(L"Now"));
    [leftLbl drawAtPoint:NSMakePoint(NSMinX(plot), 6) withAttributes:axisAttrs];
    NSSize rsz = [rightLbl sizeWithAttributes:axisAttrs];
    [rightLbl drawAtPoint:NSMakePoint(NSMaxX(plot) - rsz.width, 6) withAttributes:axisAttrs];

    if (_samples.empty()) {
        NSString* emptyMsg = ToNS(T(L"No readings recorded in this period yet."));
        NSDictionary* emptyAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:13],
            NSForegroundColorAttributeName: muted
        };
        NSSize esz = [emptyMsg sizeWithAttributes:emptyAttrs];
        [emptyMsg drawAtPoint:NSMakePoint(NSMidX(plot) - esz.width * 0.5, NSMidY(plot) - esz.height * 0.5)
               withAttributes:emptyAttrs];
        return;
    }

    auto pointFor = [&](const battery_history::Sample& s) -> NSPoint {
        CGFloat t = std::clamp((CGFloat)(s.timestamp - since) / span, 0.0, 1.0);
        CGFloat x = NSMinX(plot) + t * plot.size.width;
        CGFloat y = NSMinY(plot) + (std::clamp(s.percent, 0, 100) / 100.0) * plot.size.height;
        return NSMakePoint(x, y);
    };

    // Draw curve segments: green while charging, blue while discharging, dashed across >4h gaps
    for (size_t i = 1; i < _samples.size(); ++i) {
        const auto& a = _samples[i - 1];
        const auto& c = _samples[i];
        NSPoint p1 = pointFor(a);
        NSPoint p2 = pointFor(c);
        int64_t gap = c.timestamp - a.timestamp;
        NSBezierPath* seg = [NSBezierPath bezierPath];
        [seg moveToPoint:p1];
        [seg lineToPoint:p2];
        if (gap > 4 * 3600) {
            CGFloat dash[2] = { 4.0, 4.0 };
            [seg setLineDash:dash count:2 phase:0.0];
            [muted setStroke];
            [seg setLineWidth:1.2];
        } else {
            [(c.charging || a.charging) ? green : blue setStroke];
            [seg setLineWidth:2.2];
        }
        [seg stroke];
    }

    // Draw points
    for (const auto& s : _samples) {
        NSPoint p = pointFor(s);
        NSColor* c = s.charging ? green : blue;
        [c setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(p.x - 2.5, p.y - 2.5, 5.0, 5.0)] fill];
    }

    // Hover callout
    if (_hovering && NSPointInRect(_hoverPt, plot)) {
        size_t bestIdx = 0;
        CGFloat bestDist = 1e9;
        for (size_t i = 0; i < _samples.size(); ++i) {
            NSPoint p = pointFor(_samples[i]);
            CGFloat d = std::fabs(p.x - _hoverPt.x);
            if (d < bestDist) {
                bestDist = d;
                bestIdx = i;
            }
        }
        if (bestDist < 28.0) {
            const auto& s = _samples[bestIdx];
            NSPoint p = pointFor(s);
            [muted setStroke];
            NSBezierPath* guide = [NSBezierPath bezierPath];
            [guide moveToPoint:NSMakePoint(p.x, NSMinY(plot))];
            [guide lineToPoint:NSMakePoint(p.x, NSMaxY(plot))];
            [guide setLineWidth:1.0];
            [guide stroke];

            std::time_t tt = (std::time_t)s.timestamp;
            struct tm tmv{};
            localtime_r(&tt, &tmv);
            char buf[32];
            std::strftime(buf, sizeof(buf), "%b %d %H:%M", &tmv);
            NSString* tip = [NSString stringWithFormat:@"%s  •  %d%%%s", buf, s.percent, s.charging ? " ⚡" : ""];
            NSDictionary* tipAttrs = @{
                NSFontAttributeName: [NSFont boldSystemFontOfSize:11],
                NSForegroundColorAttributeName: dark ? [NSColor whiteColor] : [NSColor blackColor]
            };
            NSSize tsz = [tip sizeWithAttributes:tipAttrs];
            CGFloat tx = std::clamp(p.x - tsz.width * 0.5 - 6, NSMinX(plot), NSMaxX(plot) - tsz.width - 12);
            CGFloat ty = std::min(NSMaxY(plot) - tsz.height - 10, p.y + 10);
            NSRect tipBox = NSMakeRect(tx, ty, tsz.width + 12, tsz.height + 6);
            [bg setFill];
            [[NSBezierPath bezierPathWithRoundedRect:tipBox xRadius:6 yRadius:6] fill];
            [border setStroke];
            [[NSBezierPath bezierPathWithRoundedRect:tipBox xRadius:6 yRadius:6] stroke];
            [tip drawAtPoint:NSMakePoint(tx + 6, ty + 3) withAttributes:tipAttrs];
        }
    }
}
@end

@interface HistoryWindowController : NSWindowController <NSWindowDelegate>
@property (nonatomic, assign) std::wstring deviceKey;
@property (nonatomic, assign) std::wstring displayName;
@property (nonatomic, assign) BOOL demo;
@property (nonatomic, assign) int days;
@property (nonatomic, copy) void (^onOpenDashboard)(const std::wstring&);
@property (nonatomic, copy) void (^onHistoryCleared)(void);
@end

static HistoryWindowController* g_historyController = nil;

@implementation HistoryWindowController {
    NSSegmentedControl* _rangeSeg;
    NSButton* _clearBtn;
    NSButton* _dashBtn;
    NSTextField* _titleLabel;
    NSTextField* _subtitleLabel;
    NSTextField* _statValues[5];
    NSTextField* _etaValueLabel;
    NSTextField* _etaDetailLabel;
    HistoryChartView* _chartView;
}

- (instancetype)initWithKey:(const std::wstring&)key name:(const std::wstring&)name demo:(BOOL)demo {
    NSRect frame = NSMakeRect(0, 0, 820, 560);
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                          NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    self = [super initWithWindow:win];
    if (self) {
        _deviceKey = key;
        _displayName = name;
        _demo = demo;
        _days = 7;
        win.delegate = self;
        win.minSize = NSMakeSize(680, 480);
        win.title = [NSString stringWithFormat:@"%@ — %@", ToNS(T(L"Battery history")), ToNS(name)];
        [win center];
        [self buildUI];
        [self reloadData];
    }
    return self;
}

- (void)buildUI {
    NSView* root = self.window.contentView;

    _rangeSeg = [NSSegmentedControl segmentedControlWithLabels:@[
        ToNS(T(L"24 hours")), ToNS(T(L"7 days")), ToNS(T(L"30 days"))
    ] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(rangeChanged:)];
    _rangeSeg.selectedSegment = 1;
    _rangeSeg.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_rangeSeg];

    _clearBtn = [NSButton buttonWithTitle:ToNS(T(L"Clear history")) target:self action:@selector(clearClicked:)];
    _clearBtn.bezelStyle = NSBezelStyleRounded;
    _clearBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_clearBtn];

    _dashBtn = [NSButton buttonWithTitle:ToNS(T(L"Return to dashboard")) target:self action:@selector(dashClicked:)];
    _dashBtn.bezelStyle = NSBezelStyleRounded;
    _dashBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_dashBtn];

    _titleLabel = [NSTextField labelWithString:@""];
    _titleLabel.font = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
    _titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_titleLabel];

    _subtitleLabel = [NSTextField labelWithString:_demo ? ToNS(T(L"Demo readings (not saved)")) : @""];
    _subtitleLabel.font = [NSFont systemFontOfSize:12];
    _subtitleLabel.textColor = [NSColor secondaryLabelColor];
    _subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_subtitleLabel];

    NSStackView* cardsStack = [[NSStackView alloc] init];
    cardsStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    cardsStack.distribution = NSStackViewDistributionFillEqually;
    cardsStack.spacing = 10;
    cardsStack.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:cardsStack];

    const wchar_t* titles[5] = { L"Latest", L"Lowest", L"Highest", L"Change", L"Readings" };
    for (int i = 0; i < 5; ++i) {
        NSBox* card = [[NSBox alloc] init];
        card.boxType = NSBoxCustom;
        card.cornerRadius = 10;
        card.borderWidth = 1;
        card.borderColor = [NSColor separatorColor];
        card.fillColor = [NSColor controlBackgroundColor];
        card.contentViewMargins = NSMakeSize(10, 8);

        NSTextField* lbl = [NSTextField labelWithString:ToNS(T(titles[i]))];
        lbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        lbl.textColor = [NSColor secondaryLabelColor];
        lbl.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField* val = [NSTextField labelWithString:@"—"];
        val.font = [NSFont monospacedDigitSystemFontOfSize:19 weight:NSFontWeightBold];
        val.translatesAutoresizingMaskIntoConstraints = NO;
        _statValues[i] = val;

        [card.contentView addSubview:lbl];
        [card.contentView addSubview:val];
        [NSLayoutConstraint activateConstraints:@[
            [lbl.topAnchor constraintEqualToAnchor:card.contentView.topAnchor],
            [lbl.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
            [lbl.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
            [val.topAnchor constraintEqualToAnchor:lbl.bottomAnchor constant:4],
            [val.leadingAnchor constraintEqualToAnchor:card.contentView.leadingAnchor],
            [val.trailingAnchor constraintEqualToAnchor:card.contentView.trailingAnchor],
            [val.bottomAnchor constraintEqualToAnchor:card.contentView.bottomAnchor],
        ]];
        [cardsStack addArrangedSubview:card];
    }

    NSBox* etaCard = [[NSBox alloc] init];
    etaCard.boxType = NSBoxCustom;
    etaCard.cornerRadius = 10;
    etaCard.borderWidth = 1;
    etaCard.borderColor = [NSColor separatorColor];
    etaCard.fillColor = [NSColor controlBackgroundColor];
    etaCard.contentViewMargins = NSMakeSize(12, 8);
    etaCard.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:etaCard];

    NSTextField* etaTitle = [NSTextField labelWithString:ToNS(T(L"Estimated time to empty"))];
    etaTitle.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
    etaTitle.textColor = [NSColor secondaryLabelColor];
    etaTitle.translatesAutoresizingMaskIntoConstraints = NO;

    _etaValueLabel = [NSTextField labelWithString:@"—"];
    _etaValueLabel.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
    _etaValueLabel.translatesAutoresizingMaskIntoConstraints = NO;

    _etaDetailLabel = [NSTextField labelWithString:@""];
    _etaDetailLabel.font = [NSFont systemFontOfSize:11];
    _etaDetailLabel.textColor = [NSColor secondaryLabelColor];
    _etaDetailLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [etaCard.contentView addSubview:etaTitle];
    [etaCard.contentView addSubview:_etaValueLabel];
    [etaCard.contentView addSubview:_etaDetailLabel];
    [NSLayoutConstraint activateConstraints:@[
        [etaTitle.topAnchor constraintEqualToAnchor:etaCard.contentView.topAnchor],
        [etaTitle.leadingAnchor constraintEqualToAnchor:etaCard.contentView.leadingAnchor],
        [_etaValueLabel.topAnchor constraintEqualToAnchor:etaTitle.bottomAnchor constant:2],
        [_etaValueLabel.leadingAnchor constraintEqualToAnchor:etaCard.contentView.leadingAnchor],
        [_etaDetailLabel.centerYAnchor constraintEqualToAnchor:_etaValueLabel.centerYAnchor],
        [_etaDetailLabel.leadingAnchor constraintEqualToAnchor:_etaValueLabel.trailingAnchor constant:12],
        [_etaDetailLabel.trailingAnchor constraintLessThanOrEqualToAnchor:etaCard.contentView.trailingAnchor],
        [_etaValueLabel.bottomAnchor constraintEqualToAnchor:etaCard.contentView.bottomAnchor],
    ]];

    _chartView = [[HistoryChartView alloc] init];
    _chartView.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_chartView];

    [NSLayoutConstraint activateConstraints:@[
        [_rangeSeg.topAnchor constraintEqualToAnchor:root.topAnchor constant:16],
        [_rangeSeg.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [_clearBtn.centerYAnchor constraintEqualToAnchor:_rangeSeg.centerYAnchor],
        [_clearBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [_titleLabel.topAnchor constraintEqualToAnchor:_rangeSeg.bottomAnchor constant:14],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [_dashBtn.centerYAnchor constraintEqualToAnchor:_titleLabel.centerYAnchor],
        [_dashBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_dashBtn.leadingAnchor constant:-12],

        [_subtitleLabel.topAnchor constraintEqualToAnchor:_titleLabel.bottomAnchor constant:2],
        [_subtitleLabel.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],

        [cardsStack.topAnchor constraintEqualToAnchor:_subtitleLabel.bottomAnchor constant:12],
        [cardsStack.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [cardsStack.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [etaCard.topAnchor constraintEqualToAnchor:cardsStack.bottomAnchor constant:10],
        [etaCard.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [etaCard.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [_chartView.topAnchor constraintEqualToAnchor:etaCard.bottomAnchor constant:12],
        [_chartView.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [_chartView.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [_chartView.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-20],
    ]];
}

- (void)reloadData {
    int64_t now = (int64_t)std::time(nullptr);
    int64_t since = now - (int64_t)_days * 86400;
    std::vector<battery_history::Sample> points;
    std::vector<battery_history::Sample> forecastPoints;
    if (_demo) {
        forecastPoints = battery_history::DemoSamples(_deviceKey, now);
        for (const auto& s : forecastPoints) {
            if (s.timestamp >= since) points.push_back(s);
        }
    } else {
        points = battery_history::Query(_deviceKey, since, now);
        forecastPoints = battery_history::Query(_deviceKey, now - battery_history::kRetentionSeconds, now);
    }

    auto stats = battery_history::Summarize(points);
    auto forecast = battery_history::EstimateRuntime(forecastPoints, now);

    _titleLabel.stringValue = [NSString stringWithFormat:@"%@  •  %@", ToNS(T(L"Battery history")), ToNS(_displayName)];
    _subtitleLabel.stringValue = _demo ? ToNS(T(L"Demo readings (not saved)")) : @"";
    _clearBtn.enabled = (!_demo && !points.empty());

    _statValues[0].stringValue = stats.count ? [NSString stringWithFormat:@"%d%%", stats.last] : @"—";
    _statValues[1].stringValue = stats.count ? [NSString stringWithFormat:@"%d%%", stats.lowest] : @"—";
    _statValues[2].stringValue = stats.count ? [NSString stringWithFormat:@"%d%%", stats.highest] : @"—";

    if (stats.count >= 2) {
        int ch = stats.last - stats.first;
        _statValues[3].stringValue = [NSString stringWithFormat:@"%s%d %@", ch > 0 ? "+" : "", ch, ToNS(T(L"pp"))];
        _statValues[3].textColor = ch < 0 ? [NSColor systemRedColor]
                                 : ch > 0 ? [NSColor systemGreenColor]
                                          : [NSColor labelColor];
    } else {
        _statValues[3].stringValue = @"—";
        _statValues[3].textColor = [NSColor labelColor];
    }
    _statValues[4].stringValue = [NSString stringWithFormat:@"%zu", stats.count];

    switch (forecast.state) {
        case battery_history::RuntimeState::Ready:
            _etaValueLabel.stringValue = ToNS(battery_history::FormatHours(forecast.hoursRemaining));
            _etaValueLabel.textColor = [NSColor systemBlueColor];
            _etaDetailLabel.stringValue = [NSString stringWithFormat:@"~%.1f%%/h (%zu readings)",
                                           forecast.percentPerHour, forecast.sampleCount];
            break;
        case battery_history::RuntimeState::Charging:
            _etaValueLabel.stringValue = ToNS(T(L"Charging"));
            _etaValueLabel.textColor = [NSColor systemGreenColor];
            _etaDetailLabel.stringValue = ToNS(T(L"Runtime estimate pauses while charging."));
            break;
        case battery_history::RuntimeState::Stale:
            _etaValueLabel.stringValue = ToNS(T(L"Stale reading"));
            _etaValueLabel.textColor = [NSColor secondaryLabelColor];
            _etaDetailLabel.stringValue = ToNS(T(L"Waiting for a recent reading."));
            break;
        case battery_history::RuntimeState::Flat:
            _etaValueLabel.stringValue = ToNS(T(L"Collecting data"));
            _etaValueLabel.textColor = [NSColor secondaryLabelColor];
            _etaDetailLabel.stringValue = ToNS(T(L"Discharge drop too small for an estimate yet."));
            break;
        default:
            _etaValueLabel.stringValue = ToNS(T(L"Insufficient data"));
            _etaValueLabel.textColor = [NSColor secondaryLabelColor];
            _etaDetailLabel.stringValue = ToNS(T(L"Needs at least 4 discharge readings over 2 hours."));
            break;
    }

    NSAppearanceName best = [self.window.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]];
    _chartView.darkTheme = [best isEqualToString:NSAppearanceNameDarkAqua];
    _chartView.days = _days;
    _chartView.demo = _demo;
    [_chartView setSamples:points];
}

- (void)rangeChanged:(id)sender {
    (void)sender;
    NSInteger idx = _rangeSeg.selectedSegment;
    _days = (idx == 0) ? 1 : (idx == 2) ? 30 : 7;
    [self reloadData];
}

- (void)clearClicked:(id)sender {
    (void)sender;
    if (_demo) return;
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = ToNS(T(L"Battery history"));
    alert.informativeText = ToNS(TF(L"Clear battery history for {name}? This cannot be undone.",
                                    { { L"name", _displayName } }));
    [alert addButtonWithTitle:ToNS(T(L"Clear"))];
    [alert addButtonWithTitle:ToNS(T(L"Cancel"))];
    alert.alertStyle = NSAlertStyleWarning;
    if ([alert runModal] == NSAlertFirstButtonReturn) {
        battery_history::ClearDevice(_deviceKey);
        [self reloadData];
        if (self.onHistoryCleared) self.onHistoryCleared();
    }
}

- (void)dashClicked:(id)sender {
    (void)sender;
    if (self.onOpenDashboard) self.onOpenDashboard(_deviceKey);
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    if (g_historyController == self) g_historyController = nil;
}
@end

// ---- Device Dashboard Window Controller ---------------------------------------------------------

@interface DashboardSparklineView : NSView
@property (nonatomic, strong) NSColor* lineColor;
- (void)setSamples:(const std::vector<battery_history::Sample>&)samples;
@end

@implementation DashboardSparklineView {
    std::vector<battery_history::Sample> _samples;
}
- (void)setSamples:(const std::vector<battery_history::Sample>&)samples {
    _samples = samples;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 2, 2);
    if (_samples.size() < 2 || b.size.width <= 8 || b.size.height <= 8) return;
    NSBezierPath* path = [NSBezierPath bezierPath];
    size_t n = _samples.size();
    for (size_t i = 0; i < n; ++i) {
        CGFloat x = NSMinX(b) + ((CGFloat)i / (CGFloat)(n - 1)) * b.size.width;
        CGFloat y = NSMinY(b) + (std::clamp(_samples[i].percent, 0, 100) / 100.0) * b.size.height;
        if (i == 0) [path moveToPoint:NSMakePoint(x, y)];
        else [path lineToPoint:NSMakePoint(x, y)];
    }
    [(_lineColor ? _lineColor : [NSColor systemBlueColor]) setStroke];
    [path setLineWidth:1.8];
    [path stroke];
}
@end

@interface DashboardCardButton : NSView
@property (nonatomic, assign) std::wstring deviceKey;
@property (nonatomic, copy) void (^onSelect)(const std::wstring&);
@end

@implementation DashboardCardButton
- (void)mouseUp:(NSEvent*)event {
    (void)event;
    if (self.onSelect) self.onSelect(_deviceKey);
}
@end

@interface DashboardWindowController : NSWindowController <NSWindowDelegate, NSTabViewDelegate>
@property (nonatomic, assign) BOOL demo;
@property (nonatomic, copy) void (^onShowHistory)(const std::wstring&);
- (void)updateDevices:(const std::vector<DeviceStatus>&)devices aliases:(const aliases::AliasMap&)aliases;
- (void)selectDeviceKey:(const std::wstring&)key;
@end

static DashboardWindowController* g_dashboardController = nil;

@implementation DashboardWindowController {
    NSTabView* _tabs;
    // Overview
    NSScrollView* _overviewScroll;
    NSView* _overviewContent;
    // Details
    NSPopUpButton* _devicePopup;
    NSTextField* _detailTitle;
    NSTextField* _detailSub;
    NSTextField* _detailPercent;
    NSTextField* _drainValue;
    NSTextField* _drainSummary;
    NSTextField* _runtimeValue;
    NSTextField* _runtimeDetail;
    NSTextField* _healthValue;
    NSTextField* _componentsLabel;
    HistoryChartView* _detailChart;
    NSStackView* _detailChargeStack;
    NSButton* _openHistoryBtn;
    // Comparison
    NSPopUpButton* _kindFilterPopup;
    NSStackView* _comparisonRows;
    // Charging history
    NSStackView* _allChargeRows;

    std::vector<DeviceStatus> _devices;
    aliases::AliasMap _aliases;
    std::wstring _selectedKey;
    DeviceKind _filterKind;
}

- (instancetype)initWithDemo:(BOOL)demo {
    NSRect frame = NSMakeRect(0, 0, 940, 660);
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                          NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    self = [super initWithWindow:win];
    if (self) {
        _demo = demo;
        _filterKind = DeviceKind::Other;
        win.delegate = self;
        win.minSize = NSMakeSize(780, 560);
        win.title = ToNS(T(L"BatteryHub Dashboard"));
        [win center];
        [self buildUI];
    }
    return self;
}

- (void)buildUI {
    NSView* root = self.window.contentView;
    _tabs = [[NSTabView alloc] init];
    _tabs.delegate = self;
    _tabs.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_tabs];
    [NSLayoutConstraint activateConstraints:@[
        [_tabs.topAnchor constraintEqualToAnchor:root.topAnchor constant:12],
        [_tabs.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:14],
        [_tabs.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-14],
        [_tabs.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-14],
    ]];

    // Tab 1: Overview
    NSTabViewItem* tOverview = [[NSTabViewItem alloc] initWithIdentifier:@"overview"];
    tOverview.label = ToNS(T(L"Overview"));
    _overviewScroll = [[NSScrollView alloc] init];
    _overviewScroll.hasVerticalScroller = YES;
    _overviewScroll.drawsBackground = NO;
    _overviewContent = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 880, 560)];
    _overviewScroll.documentView = _overviewContent;
    tOverview.view = _overviewScroll;
    [_tabs addTabViewItem:tOverview];

    // Tab 2: Device Details
    NSTabViewItem* tDetails = [[NSTabViewItem alloc] initWithIdentifier:@"details"];
    tDetails.label = ToNS(T(L"Device Details"));
    tDetails.view = [self buildDetailsTab];
    [_tabs addTabViewItem:tDetails];

    // Tab 3: Battery Comparison
    NSTabViewItem* tCompare = [[NSTabViewItem alloc] initWithIdentifier:@"comparison"];
    tCompare.label = ToNS(T(L"Battery Comparison"));
    tCompare.view = [self buildComparisonTab];
    [_tabs addTabViewItem:tCompare];

    // Tab 4: Charging History
    NSTabViewItem* tCharge = [[NSTabViewItem alloc] initWithIdentifier:@"charging"];
    tCharge.label = ToNS(T(L"Charging History"));
    tCharge.view = [self buildChargingHistoryTab];
    [_tabs addTabViewItem:tCharge];
}

- (NSView*)buildDetailsTab {
    NSView* v = [[NSView alloc] init];

    _devicePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    _devicePopup.target = self;
    _devicePopup.action = @selector(detailDeviceChanged:);
    _devicePopup.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_devicePopup];

    _openHistoryBtn = [NSButton buttonWithTitle:ToNS(T(L"Battery history...")) target:self action:@selector(openHistoryClicked:)];
    _openHistoryBtn.bezelStyle = NSBezelStyleRounded;
    _openHistoryBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_openHistoryBtn];

    NSBox* headBox = [[NSBox alloc] init];
    headBox.boxType = NSBoxCustom;
    headBox.cornerRadius = 10;
    headBox.borderColor = [NSColor separatorColor];
    headBox.fillColor = [NSColor controlBackgroundColor];
    headBox.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:headBox];

    _detailTitle = [NSTextField labelWithString:@"—"];
    _detailTitle.font = [NSFont systemFontOfSize:18 weight:NSFontWeightSemibold];
    _detailTitle.translatesAutoresizingMaskIntoConstraints = NO;
    _detailSub = [NSTextField labelWithString:@""];
    _detailSub.font = [NSFont systemFontOfSize:12];
    _detailSub.textColor = [NSColor secondaryLabelColor];
    _detailSub.translatesAutoresizingMaskIntoConstraints = NO;
    _detailPercent = [NSTextField labelWithString:@"—"];
    _detailPercent.font = [NSFont monospacedDigitSystemFontOfSize:26 weight:NSFontWeightBold];
    _detailPercent.alignment = NSTextAlignmentRight;
    _detailPercent.translatesAutoresizingMaskIntoConstraints = NO;

    [headBox.contentView addSubview:_detailTitle];
    [headBox.contentView addSubview:_detailSub];
    [headBox.contentView addSubview:_detailPercent];
    [NSLayoutConstraint activateConstraints:@[
        [_detailTitle.topAnchor constraintEqualToAnchor:headBox.contentView.topAnchor constant:10],
        [_detailTitle.leadingAnchor constraintEqualToAnchor:headBox.contentView.leadingAnchor constant:14],
        [_detailSub.topAnchor constraintEqualToAnchor:_detailTitle.bottomAnchor constant:4],
        [_detailSub.leadingAnchor constraintEqualToAnchor:_detailTitle.leadingAnchor],
        [_detailSub.bottomAnchor constraintEqualToAnchor:headBox.contentView.bottomAnchor constant:-10],
        [_detailPercent.centerYAnchor constraintEqualToAnchor:headBox.contentView.centerYAnchor],
        [_detailPercent.trailingAnchor constraintEqualToAnchor:headBox.contentView.trailingAnchor constant:-14],
        [_detailTitle.trailingAnchor constraintLessThanOrEqualToAnchor:_detailPercent.leadingAnchor constant:-12],
    ]];

    // Drain + Runtime/Health cards side-by-side
    NSBox* drainBox = [[NSBox alloc] init];
    drainBox.boxType = NSBoxCustom;
    drainBox.cornerRadius = 10;
    drainBox.borderColor = [NSColor separatorColor];
    drainBox.fillColor = [NSColor controlBackgroundColor];
    drainBox.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:drainBox];

    NSTextField* drainTitle = [NSTextField labelWithString:ToNS(T(L"Battery Drain Rate"))];
    drainTitle.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    drainTitle.textColor = [NSColor secondaryLabelColor];
    drainTitle.translatesAutoresizingMaskIntoConstraints = NO;
    _drainValue = [NSTextField labelWithString:@"—"];
    _drainValue.font = [NSFont systemFontOfSize:16 weight:NSFontWeightBold];
    _drainValue.textColor = [NSColor systemBlueColor];
    _drainValue.translatesAutoresizingMaskIntoConstraints = NO;
    _drainSummary = [NSTextField wrappingLabelWithString:@""];
    _drainSummary.font = [NSFont systemFontOfSize:12];
    _drainSummary.translatesAutoresizingMaskIntoConstraints = NO;
    [drainBox.contentView addSubview:drainTitle];
    [drainBox.contentView addSubview:_drainValue];
    [drainBox.contentView addSubview:_drainSummary];
    [NSLayoutConstraint activateConstraints:@[
        [drainTitle.topAnchor constraintEqualToAnchor:drainBox.contentView.topAnchor constant:10],
        [drainTitle.leadingAnchor constraintEqualToAnchor:drainBox.contentView.leadingAnchor constant:12],
        [_drainValue.topAnchor constraintEqualToAnchor:drainTitle.bottomAnchor constant:4],
        [_drainValue.leadingAnchor constraintEqualToAnchor:drainTitle.leadingAnchor],
        [_drainSummary.topAnchor constraintEqualToAnchor:_drainValue.bottomAnchor constant:4],
        [_drainSummary.leadingAnchor constraintEqualToAnchor:drainTitle.leadingAnchor],
        [_drainSummary.trailingAnchor constraintEqualToAnchor:drainBox.contentView.trailingAnchor constant:-12],
        [_drainSummary.bottomAnchor constraintLessThanOrEqualToAnchor:drainBox.contentView.bottomAnchor constant:-10],
    ]];

    NSBox* runBox = [[NSBox alloc] init];
    runBox.boxType = NSBoxCustom;
    runBox.cornerRadius = 10;
    runBox.borderColor = [NSColor separatorColor];
    runBox.fillColor = [NSColor controlBackgroundColor];
    runBox.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:runBox];

    NSTextField* runTitle = [NSTextField labelWithString:ToNS(T(L"Full-Charge Runtime & Battery Health"))];
    runTitle.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    runTitle.textColor = [NSColor secondaryLabelColor];
    runTitle.translatesAutoresizingMaskIntoConstraints = NO;
    _runtimeValue = [NSTextField labelWithString:@"—"];
    _runtimeValue.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    _runtimeValue.translatesAutoresizingMaskIntoConstraints = NO;
    _runtimeDetail = [NSTextField labelWithString:@""];
    _runtimeDetail.font = [NSFont systemFontOfSize:11];
    _runtimeDetail.textColor = [NSColor secondaryLabelColor];
    _runtimeDetail.translatesAutoresizingMaskIntoConstraints = NO;
    _healthValue = [NSTextField labelWithString:@""];
    _healthValue.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _healthValue.translatesAutoresizingMaskIntoConstraints = NO;
    _componentsLabel = [NSTextField labelWithString:@""];
    _componentsLabel.font = [NSFont systemFontOfSize:11];
    _componentsLabel.textColor = [NSColor secondaryLabelColor];
    _componentsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [runBox.contentView addSubview:runTitle];
    [runBox.contentView addSubview:_runtimeValue];
    [runBox.contentView addSubview:_runtimeDetail];
    [runBox.contentView addSubview:_healthValue];
    [runBox.contentView addSubview:_componentsLabel];
    [NSLayoutConstraint activateConstraints:@[
        [runTitle.topAnchor constraintEqualToAnchor:runBox.contentView.topAnchor constant:10],
        [runTitle.leadingAnchor constraintEqualToAnchor:runBox.contentView.leadingAnchor constant:12],
        [_runtimeValue.topAnchor constraintEqualToAnchor:runTitle.bottomAnchor constant:4],
        [_runtimeValue.leadingAnchor constraintEqualToAnchor:runTitle.leadingAnchor],
        [_runtimeValue.trailingAnchor constraintEqualToAnchor:runBox.contentView.trailingAnchor constant:-12],
        [_runtimeDetail.topAnchor constraintEqualToAnchor:_runtimeValue.bottomAnchor constant:2],
        [_runtimeDetail.leadingAnchor constraintEqualToAnchor:runTitle.leadingAnchor],
        [_healthValue.topAnchor constraintEqualToAnchor:_runtimeDetail.bottomAnchor constant:6],
        [_healthValue.leadingAnchor constraintEqualToAnchor:runTitle.leadingAnchor],
        [_componentsLabel.topAnchor constraintEqualToAnchor:_healthValue.bottomAnchor constant:4],
        [_componentsLabel.leadingAnchor constraintEqualToAnchor:runTitle.leadingAnchor],
        [_componentsLabel.bottomAnchor constraintLessThanOrEqualToAnchor:runBox.contentView.bottomAnchor constant:-10],
    ]];

    _detailChart = [[HistoryChartView alloc] init];
    _detailChart.days = 7;
    _detailChart.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_detailChart];

    NSBox* chgBox = [[NSBox alloc] init];
    chgBox.boxType = NSBoxCustom;
    chgBox.cornerRadius = 10;
    chgBox.borderColor = [NSColor separatorColor];
    chgBox.fillColor = [NSColor controlBackgroundColor];
    chgBox.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:chgBox];

    NSTextField* chgTitle = [NSTextField labelWithString:ToNS(T(L"Recent Charging Sessions"))];
    chgTitle.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    chgTitle.textColor = [NSColor secondaryLabelColor];
    chgTitle.translatesAutoresizingMaskIntoConstraints = NO;
    _detailChargeStack = [[NSStackView alloc] init];
    _detailChargeStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _detailChargeStack.alignment = NSLayoutAttributeLeading;
    _detailChargeStack.spacing = 4;
    _detailChargeStack.translatesAutoresizingMaskIntoConstraints = NO;
    [chgBox.contentView addSubview:chgTitle];
    [chgBox.contentView addSubview:_detailChargeStack];
    [NSLayoutConstraint activateConstraints:@[
        [chgTitle.topAnchor constraintEqualToAnchor:chgBox.contentView.topAnchor constant:8],
        [chgTitle.leadingAnchor constraintEqualToAnchor:chgBox.contentView.leadingAnchor constant:12],
        [_detailChargeStack.topAnchor constraintEqualToAnchor:chgTitle.bottomAnchor constant:6],
        [_detailChargeStack.leadingAnchor constraintEqualToAnchor:chgTitle.leadingAnchor],
        [_detailChargeStack.trailingAnchor constraintEqualToAnchor:chgBox.contentView.trailingAnchor constant:-12],
        [_detailChargeStack.bottomAnchor constraintLessThanOrEqualToAnchor:chgBox.contentView.bottomAnchor constant:-8],
    ]];

    [NSLayoutConstraint activateConstraints:@[
        [_devicePopup.topAnchor constraintEqualToAnchor:v.topAnchor constant:10],
        [_devicePopup.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:12],
        [_devicePopup.widthAnchor constraintGreaterThanOrEqualToConstant:260],
        [_openHistoryBtn.centerYAnchor constraintEqualToAnchor:_devicePopup.centerYAnchor],
        [_openHistoryBtn.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-12],

        [headBox.topAnchor constraintEqualToAnchor:_devicePopup.bottomAnchor constant:10],
        [headBox.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:12],
        [headBox.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-12],

        [drainBox.topAnchor constraintEqualToAnchor:headBox.bottomAnchor constant:10],
        [drainBox.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:12],
        [drainBox.widthAnchor constraintEqualToAnchor:runBox.widthAnchor],
        [drainBox.heightAnchor constraintEqualToConstant:116],

        [runBox.topAnchor constraintEqualToAnchor:headBox.bottomAnchor constant:10],
        [runBox.leadingAnchor constraintEqualToAnchor:drainBox.trailingAnchor constant:12],
        [runBox.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-12],
        [runBox.heightAnchor constraintEqualToAnchor:drainBox.heightAnchor],

        [_detailChart.topAnchor constraintEqualToAnchor:drainBox.bottomAnchor constant:10],
        [_detailChart.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:12],
        [_detailChart.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-12],
        [_detailChart.heightAnchor constraintGreaterThanOrEqualToConstant:180],

        [chgBox.topAnchor constraintEqualToAnchor:_detailChart.bottomAnchor constant:10],
        [chgBox.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:12],
        [chgBox.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-12],
        [chgBox.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-12],
        [chgBox.heightAnchor constraintEqualToConstant:115],
    ]];
    return v;
}

- (NSView*)buildComparisonTab {
    NSView* v = [[NSView alloc] init];

    NSTextField* title = [NSTextField labelWithString:ToNS(T(L"Battery Consumption Comparison"))];
    title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:title];

    _kindFilterPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_kindFilterPopup addItemsWithTitles:@[
        ToNS(T(L"All devices")),
        ToNS(T(L"Mouse")),
        ToNS(T(L"Headset")),
        ToNS(T(L"Keyboard")),
        ToNS(T(L"Gamepad")),
        ToNS(T(L"Phone")),
    ]];
    _kindFilterPopup.target = self;
    _kindFilterPopup.action = @selector(filterKindChanged:);
    _kindFilterPopup.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:_kindFilterPopup];

    NSTextField* notice = [NSTextField wrappingLabelWithString:ToNS(T(L"Notice: Comparisons are percentage-based (%/day). Devices with larger battery capacities may consume more energy (mWh) per percentage point."))];
    notice.font = [NSFont systemFontOfSize:11];
    notice.textColor = [NSColor secondaryLabelColor];
    notice.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:notice];

    NSScrollView* scroll = [[NSScrollView alloc] init];
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:scroll];

    _comparisonRows = [[NSStackView alloc] init];
    _comparisonRows.orientation = NSUserInterfaceLayoutOrientationVertical;
    _comparisonRows.alignment = NSLayoutAttributeLeading;
    _comparisonRows.spacing = 6;
    _comparisonRows.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = _comparisonRows;

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:v.topAnchor constant:12],
        [title.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:14],
        [_kindFilterPopup.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [_kindFilterPopup.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-14],

        [notice.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6],
        [notice.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:14],
        [notice.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-14],

        [scroll.topAnchor constraintEqualToAnchor:notice.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:14],
        [scroll.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-14],
        [scroll.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-12],

        [_comparisonRows.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-18],
    ]];
    return v;
}

- (NSView*)buildChargingHistoryTab {
    NSView* v = [[NSView alloc] init];

    NSTextField* title = [NSTextField labelWithString:ToNS(T(L"Charging Session History"))];
    title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightSemibold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:title];

    NSScrollView* scroll = [[NSScrollView alloc] init];
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [v addSubview:scroll];

    _allChargeRows = [[NSStackView alloc] init];
    _allChargeRows.orientation = NSUserInterfaceLayoutOrientationVertical;
    _allChargeRows.alignment = NSLayoutAttributeLeading;
    _allChargeRows.spacing = 6;
    _allChargeRows.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = _allChargeRows;

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:v.topAnchor constant:12],
        [title.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:14],
        [scroll.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10],
        [scroll.leadingAnchor constraintEqualToAnchor:v.leadingAnchor constant:14],
        [scroll.trailingAnchor constraintEqualToAnchor:v.trailingAnchor constant:-14],
        [scroll.bottomAnchor constraintEqualToAnchor:v.bottomAnchor constant:-12],
        [_allChargeRows.widthAnchor constraintEqualToAnchor:scroll.widthAnchor constant:-18],
    ]];
    return v;
}

- (std::wstring)displayNameFor:(const DeviceStatus&)d {
    return aliases::DisplayName(_aliases, d.key, d.name);
}

- (void)updateDevices:(const std::vector<DeviceStatus>&)devices aliases:(const aliases::AliasMap&)aliases {
    _devices = devices;
    _aliases = aliases;
    if (_selectedKey.empty() && !_devices.empty()) _selectedKey = _devices[0].key;
    [self refreshAllTabs];
}

- (void)selectDeviceKey:(const std::wstring&)key {
    _selectedKey = key;
    [_tabs selectTabViewItemAtIndex:1];
    [self refreshAllTabs];
}

- (void)refreshAllTabs {
    int64_t now = (int64_t)std::time(nullptr);
    [self refreshOverview:now];
    [self refreshDetails:now];
    [self refreshComparison:now];
    [self refreshAllCharging];
}

- (void)refreshOverview:(int64_t)now {
    for (NSView* sub in [_overviewContent.subviews copy]) [sub removeFromSuperview];

    CGFloat w = std::max<CGFloat>(600, _overviewScroll.bounds.size.width - 20);
    CGFloat pad = 12;
    CGFloat cardW = 395, cardH = 148;
    int cols = std::max(1, (int)((w - pad) / (cardW + pad)));
    int rows = (int)((_devices.size() + cols - 1) / cols);
    CGFloat totalH = std::max<CGFloat>(480, pad + rows * (cardH + pad));
    _overviewContent.frame = NSMakeRect(0, 0, w, totalH);

    if (_devices.empty()) {
        NSTextField* empty = [NSTextField labelWithString:ToNS(T(L"No devices connected or previously detected."))];
        empty.textColor = [NSColor secondaryLabelColor];
        empty.frame = NSMakeRect(20, totalH - 60, 460, 24);
        [_overviewContent addSubview:empty];
        return;
    }

    __weak DashboardWindowController* weakSelf = self;
    for (size_t i = 0; i < _devices.size(); ++i) {
        const auto& d = _devices[i];
        int col = (int)(i % cols);
        int row = (int)(i / cols);
        CGFloat x = pad + col * (cardW + pad);
        CGFloat y = totalH - pad - (row + 1) * cardH - row * pad;

        DashboardCardButton* card = [[DashboardCardButton alloc] initWithFrame:NSMakeRect(x, y, cardW, cardH)];
        card.deviceKey = d.key;
        card.wantsLayer = YES;
        card.layer.cornerRadius = 10;
        card.layer.borderWidth = (d.key == _selectedKey) ? 2.0 : 1.0;
        card.layer.borderColor = (d.key == _selectedKey) ? [NSColor systemBlueColor].CGColor : [NSColor separatorColor].CGColor;
        card.layer.backgroundColor = [NSColor controlBackgroundColor].CGColor;
        card.onSelect = ^(const std::wstring& k) {
            [weakSelf selectDeviceKey:k];
        };

        Accent acc = BrandOf(d);
        BrandColor bc = AccentColor(acc, true);
        NSColor* brandCol = acc != Accent::None
            ? [NSColor colorWithSRGBRed:bc.r / 255.0 green:bc.g / 255.0 blue:bc.b / 255.0 alpha:1.0]
            : [NSColor systemBlueColor];

        NSView* strip = [[NSView alloc] initWithFrame:NSMakeRect(8, 12, 4, cardH - 24)];
        strip.wantsLayer = YES;
        strip.layer.cornerRadius = 2;
        strip.layer.backgroundColor = brandCol.CGColor;
        [card addSubview:strip];

        NSTextField* title = [NSTextField labelWithString:ToNS([self displayNameFor:d])];
        title.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        title.frame = NSMakeRect(20, cardH - 32, cardW - 140, 20);
        [card addSubview:title];

        NSString* statusStr = !d.connected ? ToNS(T(L"Disconnected"))
                            : (d.full || (d.charging && d.percent >= 100)) ? ToNS(T(L"Fully charged"))
                            : d.charging ? ToNS(T(L"Charging"))
                            : d.asleep ? ToNS(T(L"Sleeping"))
                            : (d.percent >= 0 && d.percent <= 20) ? ToNS(T(L"Low battery"))
                            : d.percent >= 0 ? ToNS(T(L"Connected")) : ToNS(T(L"Reading unavailable"));
        NSTextField* badge = [NSTextField labelWithString:statusStr];
        badge.font = [NSFont systemFontOfSize:11 weight:NSFontWeightMedium];
        badge.alignment = NSTextAlignmentRight;
        badge.textColor = !d.connected ? [NSColor secondaryLabelColor]
                        : d.charging ? [NSColor systemBlueColor]
                        : (d.percent >= 0 && d.percent <= 20) ? [NSColor systemRedColor]
                                                              : [NSColor systemGreenColor];
        badge.frame = NSMakeRect(cardW - 125, cardH - 31, 112, 18);
        [card addSubview:badge];

        NSTextField* via = [NSTextField labelWithString:ToNS(T(d.via))];
        via.font = [NSFont systemFontOfSize:11];
        via.textColor = [NSColor secondaryLabelColor];
        via.frame = NSMakeRect(20, cardH - 48, cardW - 36, 16);
        [card addSubview:via];

        NSTextField* pctLbl = [NSTextField labelWithString:d.percent >= 0 ? [NSString stringWithFormat:@"%d%%", d.percent] : @"—"];
        pctLbl.font = [NSFont monospacedDigitSystemFontOfSize:24 weight:NSFontWeightBold];
        pctLbl.frame = NSMakeRect(20, cardH - 86, 78, 30);
        [card addSubview:pctLbl];

        NSProgressIndicator* bar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(102, cardH - 76, 165, 12)];
        bar.indeterminate = NO;
        bar.minValue = 0;
        bar.maxValue = 100;
        bar.doubleValue = std::max(0, d.percent);
        [card addSubview:bar];

        std::vector<battery_history::Sample> samples = _demo
            ? battery_history::DemoSamples(d.key, now)
            : battery_history::Query(d.key, now - 7 * 86400, now);

        DashboardSparklineView* spark = [[DashboardSparklineView alloc] initWithFrame:NSMakeRect(cardW - 110, cardH - 88, 95, 34)];
        spark.lineColor = d.charging ? [NSColor systemBlueColor] : [NSColor systemGreenColor];
        [spark setSamples:samples];
        [card addSubview:spark];

        auto drain = battery_intelligence::CalculateDrainRate(d.key, [self displayNameFor:d], samples, d.percent, d.charging, now);
        std::wstring statsLine = drain.hasData
            ? TF(L"Drain: {rate} · Remaining: ~{hrs} h",
                 { { L"rate", drain.rateLabel }, { L"hrs", std::to_wstring((int)std::round(drain.hoursRemaining)) } })
            : (d.charging ? T(L"Currently charging · Runtime estimate paused")
                          : TF(L"Drain: {reason}", { { L"reason", drain.statusReason } }));
        NSTextField* statsLbl = [NSTextField labelWithString:ToNS(statsLine)];
        statsLbl.font = [NSFont systemFontOfSize:11];
        statsLbl.textColor = [NSColor secondaryLabelColor];
        statsLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        statsLbl.frame = NSMakeRect(20, 24, cardW - 36, 16);
        [card addSubview:statsLbl];

        NSTextField* hint = [NSTextField labelWithString:ToNS(T(L"Click card for full device details →"))];
        hint.font = [NSFont systemFontOfSize:10];
        hint.textColor = [NSColor systemBlueColor];
        hint.alignment = NSTextAlignmentRight;
        hint.frame = NSMakeRect(20, 6, cardW - 32, 14);
        [card addSubview:hint];

        [_overviewContent addSubview:card];
    }
}

- (void)refreshDetails:(int64_t)now {
    [_devicePopup removeAllItems];
    int selIdx = 0;
    for (size_t i = 0; i < _devices.size(); ++i) {
        [_devicePopup addItemWithTitle:ToNS([self displayNameFor:_devices[i]])];
        if (_devices[i].key == _selectedKey) selIdx = (int)i;
    }
    if (_devices.empty()) {
        _detailTitle.stringValue = ToNS(T(L"No device selected."));
        _detailSub.stringValue = @"";
        _detailPercent.stringValue = @"—";
        _openHistoryBtn.enabled = NO;
        return;
    }
    [_devicePopup selectItemAtIndex:selIdx];
    const auto& d = _devices[(size_t)selIdx];
    _selectedKey = d.key;
    _openHistoryBtn.enabled = YES;

    _detailTitle.stringValue = ToNS([self displayNameFor:d]);
    _detailSub.stringValue = [NSString stringWithFormat:@"%@  •  %@%@",
                              ToNS(T(d.via)),
                              d.connected ? ToNS(T(L"Connected")) : ToNS(T(L"Disconnected")),
                              d.charging ? [NSString stringWithFormat:@"  •  %@", ToNS(T(L"Charging"))] : @""];
    _detailPercent.stringValue = d.percent >= 0 ? [NSString stringWithFormat:@"%d%%", d.percent] : @"—";

    std::vector<battery_history::Sample> samples = _demo
        ? battery_history::DemoSamples(d.key, now)
        : battery_history::Query(d.key, now - 30 * 86400, now);

    auto drain = battery_intelligence::CalculateDrainRate(d.key, [self displayNameFor:d], samples, d.percent, d.charging, now);
    if (drain.hasData) {
        _drainValue.stringValue = ToNS(drain.rateLabel);
        _drainSummary.stringValue = ToNS(drain.summaryMessage);
    } else {
        _drainValue.stringValue = @"—";
        _drainSummary.stringValue = ToNS(drain.statusReason.empty() ? T(L"Insufficient reliable history.") : drain.statusReason);
    }

    auto fullRun = battery_intelligence::EstimateFullChargeRuntime(d.key, samples, now);
    _runtimeValue.stringValue = ToNS(fullRun.hasEstimate
        ? fullRun.displayLabel
        : TF(L"Estimated full-charge runtime: {runtime}", { { L"runtime", T(L"Collecting data") } }));
    _runtimeDetail.stringValue = fullRun.hasEstimate
        ? [NSString stringWithFormat:@"%@  •  %@", ToNS(fullRun.recentLabel), ToNS(fullRun.averageLabel)]
        : @"";

    auto health = battery_intelligence::GetBatteryHealth(d.key, d);
    std::wstring healthStr = TF(L"Battery Health: {status}", { { L"status", health.displayText } });
    if (health.supported && health.designCapacityMwh > 0) {
        healthStr += TF(L" ({full}/{design} mWh)", {
            { L"full", std::to_wstring(health.fullChargeCapacityMwh) },
            { L"design", std::to_wstring(health.designCapacityMwh) }
        });
    }
    _healthValue.stringValue = ToNS(healthStr);
    _healthValue.textColor = health.supported ? [NSColor systemGreenColor] : [NSColor secondaryLabelColor];

    if (!d.batteries.empty()) {
        std::wstring comp;
        for (size_t i = 0; i < d.batteries.size(); ++i) {
            if (i > 0) comp += L"   ";
            comp += d.batteries[i].name + L": " +
                    (d.batteries[i].percent >= 0 ? std::to_wstring(d.batteries[i].percent) + L"%" : L"—");
        }
        _componentsLabel.stringValue = ToNS(comp);
    } else {
        _componentsLabel.stringValue = @"";
    }

    NSAppearanceName best = [self.window.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]];
    _detailChart.darkTheme = [best isEqualToString:NSAppearanceNameDarkAqua];
    _detailChart.days = 7;
    _detailChart.demo = _demo;
    std::vector<battery_history::Sample> last7;
    for (const auto& s : samples) {
        if (s.timestamp >= now - 7 * 86400) last7.push_back(s);
    }
    [_detailChart setSamples:last7];

    for (NSView* sub in [_detailChargeStack.arrangedSubviews copy]) {
        [_detailChargeStack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    auto sessions = battery_intelligence::GetChargingHistory(d.key);
    if (sessions.empty()) {
        NSTextField* none = [NSTextField labelWithString:ToNS(T(L"No charging sessions recorded yet."))];
        none.textColor = [NSColor secondaryLabelColor];
        [_detailChargeStack addArrangedSubview:none];
    } else {
        size_t limit = std::min<size_t>(sessions.size(), 4);
        for (size_t i = 0; i < limit; ++i) {
            const auto& sess = sessions[i];
            std::time_t tt = (std::time_t)sess.startTime;
            struct tm tmv{};
            localtime_r(&tt, &tmv);
            char dateBuf[32];
            std::strftime(dateBuf, sizeof(dateBuf), "%b %d %H:%M", &tmv);
            NSString* line = [NSString stringWithFormat:@"%s   •   %d%% → %d%%   •   %d min   •   %@",
                              dateBuf, sess.startPercent, sess.endPercent, sess.durationMinutes,
                              sess.completed ? ToNS(T(L"Completed")) : ToNS(T(L"Interrupted"))];
            NSTextField* row = [NSTextField labelWithString:line];
            row.font = [NSFont systemFontOfSize:12];
            [_detailChargeStack addArrangedSubview:row];
        }
    }
}

- (void)refreshComparison:(int64_t)now {
    for (NSView* sub in [_comparisonRows.arrangedSubviews copy]) {
        [_comparisonRows removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }

    battery_history::Store store;
    if (_demo) {
        for (const auto& d : _devices) {
            for (const auto& s : battery_history::DemoSamples(d.key, now)) {
                store.samples.push_back(s);
            }
        }
    } else {
        store = battery_history::GetStore();
    }

    auto entries = battery_intelligence::CompareConsumption(_devices, store, now, _filterKind);
    if (entries.empty()) {
        NSTextField* none = [NSTextField labelWithString:ToNS(T(L"No devices match the selected category."))];
        none.textColor = [NSColor secondaryLabelColor];
        [_comparisonRows addArrangedSubview:none];
        return;
    }
    for (const auto& item : entries) {
        NSBox* row = [[NSBox alloc] init];
        row.boxType = NSBoxCustom;
        row.cornerRadius = 6;
        row.borderColor = [NSColor separatorColor];
        row.fillColor = [NSColor controlBackgroundColor];
        row.translatesAutoresizingMaskIntoConstraints = NO;

        std::wstring dname = aliases::DisplayName(_aliases, item.key, item.name);
        NSTextField* nameLbl = [NSTextField labelWithString:ToNS(dname)];
        nameLbl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        nameLbl.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField* rateLbl = [NSTextField labelWithString:ToNS(item.rateText)];
        rateLbl.textColor = item.hasData ? [NSColor systemBlueColor] : [NSColor secondaryLabelColor];
        rateLbl.translatesAutoresizingMaskIntoConstraints = NO;
        NSTextField* runLbl = [NSTextField labelWithString:ToNS(item.runtimeText)];
        runLbl.alignment = NSTextAlignmentRight;
        runLbl.textColor = item.hasData ? [NSColor systemGreenColor] : [NSColor secondaryLabelColor];
        runLbl.translatesAutoresizingMaskIntoConstraints = NO;

        [row.contentView addSubview:nameLbl];
        [row.contentView addSubview:rateLbl];
        [row.contentView addSubview:runLbl];
        [NSLayoutConstraint activateConstraints:@[
            [row.heightAnchor constraintEqualToConstant:36],
            [nameLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [nameLbl.leadingAnchor constraintEqualToAnchor:row.contentView.leadingAnchor constant:12],
            [nameLbl.widthAnchor constraintEqualToConstant:280],
            [rateLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [rateLbl.leadingAnchor constraintEqualToAnchor:nameLbl.trailingAnchor constant:12],
            [runLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [runLbl.trailingAnchor constraintEqualToAnchor:row.contentView.trailingAnchor constant:-12],
        ]];
        [_comparisonRows addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:_comparisonRows.widthAnchor].active = YES;
    }
}

- (void)refreshAllCharging {
    for (NSView* sub in [_allChargeRows.arrangedSubviews copy]) {
        [_allChargeRows removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    auto sessions = battery_intelligence::GetAllChargingHistory();
    if (sessions.empty()) {
        NSTextField* none = [NSTextField labelWithString:ToNS(T(L"No charging sessions recorded yet. Plug in a device to record history."))];
        none.textColor = [NSColor secondaryLabelColor];
        [_allChargeRows addArrangedSubview:none];
        return;
    }
    size_t limit = std::min<size_t>(sessions.size(), 40);
    for (size_t i = 0; i < limit; ++i) {
        const auto& s = sessions[i];
        std::time_t tt = (std::time_t)s.startTime;
        struct tm tmv{};
        localtime_r(&tt, &tmv);
        char dateBuf[32];
        std::strftime(dateBuf, sizeof(dateBuf), "%Y-%m-%d %H:%M", &tmv);

        NSBox* row = [[NSBox alloc] init];
        row.boxType = NSBoxCustom;
        row.cornerRadius = 6;
        row.borderColor = [NSColor separatorColor];
        row.fillColor = [NSColor controlBackgroundColor];
        row.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField* dateLbl = [NSTextField labelWithString:[NSString stringWithUTF8String:dateBuf]];
        dateLbl.textColor = [NSColor secondaryLabelColor];
        dateLbl.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField* devLbl = [NSTextField labelWithString:ToNS(s.deviceName)];
        devLbl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
        devLbl.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField* lvlLbl = [NSTextField labelWithString:[NSString stringWithFormat:@"%d%% → %d%% (%d min)",
                                                            s.startPercent, s.endPercent, s.durationMinutes]];
        lvlLbl.translatesAutoresizingMaskIntoConstraints = NO;

        NSTextField* stLbl = [NSTextField labelWithString:s.completed ? ToNS(T(L"Completed")) : ToNS(T(L"Interrupted"))];
        stLbl.alignment = NSTextAlignmentRight;
        stLbl.textColor = s.completed ? [NSColor systemGreenColor] : [NSColor systemOrangeColor];
        stLbl.translatesAutoresizingMaskIntoConstraints = NO;

        [row.contentView addSubview:dateLbl];
        [row.contentView addSubview:devLbl];
        [row.contentView addSubview:lvlLbl];
        [row.contentView addSubview:stLbl];
        [NSLayoutConstraint activateConstraints:@[
            [row.heightAnchor constraintEqualToConstant:36],
            [dateLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [dateLbl.leadingAnchor constraintEqualToAnchor:row.contentView.leadingAnchor constant:10],
            [dateLbl.widthAnchor constraintEqualToConstant:130],
            [devLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [devLbl.leadingAnchor constraintEqualToAnchor:dateLbl.trailingAnchor constant:10],
            [devLbl.widthAnchor constraintEqualToConstant:230],
            [lvlLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [lvlLbl.leadingAnchor constraintEqualToAnchor:devLbl.trailingAnchor constant:10],
            [stLbl.centerYAnchor constraintEqualToAnchor:row.contentView.centerYAnchor],
            [stLbl.trailingAnchor constraintEqualToAnchor:row.contentView.trailingAnchor constant:-10],
        ]];
        [_allChargeRows addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:_allChargeRows.widthAnchor].active = YES;
    }
}

- (void)detailDeviceChanged:(id)sender {
    (void)sender;
    NSInteger idx = _devicePopup.indexOfSelectedItem;
    if (idx >= 0 && (size_t)idx < _devices.size()) {
        _selectedKey = _devices[(size_t)idx].key;
        [self refreshDetails:(int64_t)std::time(nullptr)];
    }
}

- (void)filterKindChanged:(id)sender {
    (void)sender;
    NSInteger idx = _kindFilterPopup.indexOfSelectedItem;
    switch (idx) {
        case 1: _filterKind = DeviceKind::Mouse; break;
        case 2: _filterKind = DeviceKind::Headset; break;
        case 3: _filterKind = DeviceKind::Keyboard; break;
        case 4: _filterKind = DeviceKind::Gamepad; break;
        case 5: _filterKind = DeviceKind::Phone; break;
        default: _filterKind = DeviceKind::Other; break;
    }
    [self refreshComparison:(int64_t)std::time(nullptr)];
}

- (void)openHistoryClicked:(id)sender {
    (void)sender;
    if (!_selectedKey.empty() && self.onShowHistory) {
        self.onShowHistory(_selectedKey);
    }
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    if (g_dashboardController == self) g_dashboardController = nil;
}
@end

// ---- Floating Desktop Widget (NSPanel + Hover Card + Now Playing) ------------------------------

@interface HoverCardChartView : NSView
@property (nonatomic, assign) double hoursLeft;
@property (nonatomic, assign) int currentPercent;
- (void)setTrend:(const std::vector<std::pair<long long, int>>&)trend;
@end

@implementation HoverCardChartView {
    std::vector<std::pair<long long, int>> _trend;
}
- (void)setTrend:(const std::vector<std::pair<long long, int>>&)trend {
    _trend = trend;
    [self setNeedsDisplay:YES];
}
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = NSInsetRect(self.bounds, 4, 4);
    [[NSColor colorWithCalibratedWhite:0.5 alpha:0.15] setStroke];
    [[NSBezierPath bezierPathWithRoundedRect:b xRadius:4 yRadius:4] stroke];

    if (_trend.size() < 2) return;
    NSBezierPath* path = [NSBezierPath bezierPath];
    constexpr double kWindowSec = 24.0 * 3600.0;
    BOOL first = YES;
    for (const auto& pt : _trend) {
        double frac = std::clamp(1.0 + (double)pt.first / kWindowSec, 0.0, 1.0);
        CGFloat x = NSMinX(b) + frac * b.size.width;
        CGFloat y = NSMinY(b) + (std::clamp(pt.second, 0, 100) / 100.0) * b.size.height;
        if (first) { [path moveToPoint:NSMakePoint(x, y)]; first = NO; }
        else [path lineToPoint:NSMakePoint(x, y)];
    }
    [[NSColor systemBlueColor] setStroke];
    [path setLineWidth:1.6];
    [path stroke];
}
@end

@interface FloatingHoverCardPanel : NSPanel
@property (nonatomic, strong) NSTextField* nameLabel;
@property (nonatomic, strong) NSTextField* statusLabel;
@property (nonatomic, strong) NSTextField* infoLabel;
@property (nonatomic, strong) HoverCardChartView* chartView;
@end

@implementation FloatingHoverCardPanel
- (instancetype)init {
    self = [super initWithContentRect:NSMakeRect(0, 0, 260, 150)
                            styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                              backing:NSBackingStoreBuffered
                                defer:NO];
    if (self) {
        self.opaque = NO;
        self.backgroundColor = [NSColor clearColor];
        self.level = NSFloatingWindowLevel + 1;
        self.hasShadow = YES;
        self.ignoresMouseEvents = YES;
        self.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorTransient;

        NSVisualEffectView* fx = [[NSVisualEffectView alloc] initWithFrame:self.contentView.bounds];
        fx.material = NSVisualEffectMaterialPopover;
        fx.state = NSVisualEffectStateActive;
        fx.wantsLayer = YES;
        fx.layer.cornerRadius = 10;
        fx.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self.contentView addSubview:fx];

        _nameLabel = [NSTextField labelWithString:@""];
        _nameLabel.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        _nameLabel.frame = NSMakeRect(12, 122, 236, 18);
        [fx addSubview:_nameLabel];

        _statusLabel = [NSTextField labelWithString:@""];
        _statusLabel.font = [NSFont systemFontOfSize:12];
        _statusLabel.frame = NSMakeRect(12, 102, 236, 16);
        [fx addSubview:_statusLabel];

        _infoLabel = [NSTextField wrappingLabelWithString:@""];
        _infoLabel.font = [NSFont systemFontOfSize:11];
        _infoLabel.textColor = [NSColor secondaryLabelColor];
        _infoLabel.frame = NSMakeRect(12, 62, 236, 36);
        [fx addSubview:_infoLabel];

        _chartView = [[HoverCardChartView alloc] initWithFrame:NSMakeRect(12, 10, 236, 48)];
        [fx addSubview:_chartView];
    }
    return self;
}
@end

@interface FloatingWidgetView : NSView
@property (nonatomic, copy) void (^onClickItem)(int clickId, const std::wstring& key);
@property (nonatomic, copy) void (^onRightClick)(void);
@property (nonatomic, copy) void (^onMediaAction)(int action);
@property (nonatomic, copy) void (^onHoverItem)(NSInteger idx, NSRect screenRect);
@property (nonatomic, copy) void (^onHoverExit)(void);
@end

@implementation FloatingWidgetView {
    std::vector<ui_macos::StripItem> _items;
    std::vector<NSRect> _itemRects;
    NSRect _prevRect, _playRect, _nextRect;
    ui_macos::StripStyle _style;
    BOOL _showPercentSign;
    BOOL _connectionIcons;
    BOOL _animateCharging;
    int _animPhase;
    BOOL _brandColors;
    BOOL _showNowPlaying;
    std::wstring _nowPlayingApp;
    BOOL _nowPlayingPlaying;
    NSTrackingArea* _tracking;
}

- (void)updateItems:(const std::vector<ui_macos::StripItem>&)items
              style:(ui_macos::StripStyle)style
    showPercentSign:(BOOL)showPercentSign
    connectionIcons:(BOOL)connectionIcons
    animateCharging:(BOOL)animateCharging
          animPhase:(int)animPhase
        brandColors:(BOOL)brandColors
     showNowPlaying:(BOOL)showNowPlaying
      nowPlayingApp:(const std::wstring&)app
  nowPlayingPlaying:(BOOL)playing {
    _items = items;
    _style = style;
    _showPercentSign = showPercentSign;
    _connectionIcons = connectionIcons;
    _animateCharging = animateCharging;
    _animPhase = animPhase;
    _brandColors = brandColors;
    _showNowPlaying = showNowPlaying;
    _nowPlayingApp = app;
    _nowPlayingPlaying = playing;
    [self setNeedsDisplay:YES];
}

- (NSSize)intrinsicSize {
    CGFloat w = 12;
    if (_items.empty()) {
        w += 150;
    } else {
        for (const auto& it : _items) {
            NSString* txt = DisplayStringForItem(it, _showPercentSign);
            NSSize tsz = [txt sizeWithAttributes:@{ NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold] }];
            w += 22 + tsz.width + (_connectionIcons && it.link > 0 ? 12 : 0) + (it.charging ? 11 : 0) + 12;
        }
    }
    if (_showNowPlaying) w += 76;
    return NSMakeSize(std::max<CGFloat>(w, 100), 34);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];
    if (_tracking) [self removeTrackingArea:_tracking];
    _tracking = [[NSTrackingArea alloc] initWithRect:self.bounds
                                             options:NSTrackingMouseMoved | NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways
                                               owner:self
                                            userInfo:nil];
    [self addTrackingArea:_tracking];
}

- (void)mouseMoved:(NSEvent*)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    for (size_t i = 0; i < _itemRects.size(); ++i) {
        if (NSPointInRect(pt, _itemRects[i])) {
            if (self.onHoverItem) {
                NSRect winRect = [self convertRect:_itemRects[i] toView:nil];
                NSRect scrRect = [self.window convertRectToScreen:winRect];
                self.onHoverItem((NSInteger)i, scrRect);
            }
            return;
        }
    }
    if (self.onHoverExit) self.onHoverExit();
}

- (void)mouseExited:(NSEvent*)event {
    (void)event;
    if (self.onHoverExit) self.onHoverExit();
}

- (void)mouseUp:(NSEvent*)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (_showNowPlaying) {
        if (NSPointInRect(pt, _prevRect) && self.onMediaAction) { self.onMediaAction(0); return; }
        if (NSPointInRect(pt, _playRect) && self.onMediaAction) { self.onMediaAction(1); return; }
        if (NSPointInRect(pt, _nextRect) && self.onMediaAction) { self.onMediaAction(2); return; }
    }
    for (size_t i = 0; i < _itemRects.size() && i < _items.size(); ++i) {
        if (NSPointInRect(pt, _itemRects[i])) {
            if (self.onClickItem) self.onClickItem(_items[i].clickId, _items[i].key);
            return;
        }
    }
    if (self.onRightClick) self.onRightClick();
}

- (void)rightMouseUp:(NSEvent*)event {
    (void)event;
    if (self.onRightClick) self.onRightClick();
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    _itemRects.clear();
    NSAppearanceName best = [self.effectiveAppearance bestMatchFromAppearancesWithNames:@[
        NSAppearanceNameDarkAqua, NSAppearanceNameAqua
    ]];
    BOOL dark = [best isEqualToString:NSAppearanceNameDarkAqua];
    NSColor* fg = dark ? [NSColor whiteColor] : [NSColor blackColor];

    CGFloat x = 10;
    CGFloat cy = NSMidY(self.bounds);
    NSDictionary* fontAttrsBase = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold]
    };

    if (_items.empty()) {
        NSMutableDictionary* attrs = [fontAttrsBase mutableCopy];
        attrs[NSForegroundColorAttributeName] = [NSColor secondaryLabelColor];
        [ToNS(T(L"No devices")) drawAtPoint:NSMakePoint(x, cy - 8) withAttributes:attrs];
    } else {
        for (const auto& it : _items) {
            CGFloat itemStart = x;
            CGFloat alpha = it.dim ? 0.45 : 1.0;
            NSColor* accentCol = [AccentOrFallback(it, _brandColors, dark) colorWithAlphaComponent:alpha];
            NSColor* barCol = [BarColorForItem(it, _brandColors, dark) colorWithAlphaComponent:alpha];

            NSRect iconRect = NSMakeRect(x, cy - 8, 16, 16);
            if (!it.iconFile.empty()) {
                NSImage* custom = icon_image::LoadNSImage(it.iconFile, 16);
                if (custom) {
                    [custom drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:alpha];
                } else {
                    DrawDeviceSilhouette(it.kind, it.bluetooth, iconRect, accentCol, it.glyph);
                }
            } else {
                DrawDeviceSilhouette(it.kind, it.bluetooth, iconRect, accentCol, it.glyph);
            }
            x += 20;

            NSString* txt = DisplayStringForItem(it, _showPercentSign);
            NSMutableDictionary* attrs = [fontAttrsBase mutableCopy];
            attrs[NSForegroundColorAttributeName] = it.alert ? barCol : (it.low ? barCol : [fg colorWithAlphaComponent:alpha]);
            NSSize tsz = [txt sizeWithAttributes:attrs];
            [txt drawAtPoint:NSMakePoint(x, cy - tsz.height * 0.5) withAttributes:attrs];
            x += tsz.width + 3;

            if (it.charging) {
                DrawBoltOrCheck(it.full || it.percent >= 100, NSMakeRect(x, cy - 5, 9, 10), barCol);
                x += 11;
            }
            if (_connectionIcons && it.link > 0) {
                DrawConnectionBadge(it.link, NSMakeRect(x, cy - 5, 10, 10), [fg colorWithAlphaComponent:0.75 * alpha]);
                x += 12;
            }
            // Small bar under item
            if (it.percent >= 0) {
                NSRect track = NSMakeRect(itemStart, 3, (x - itemStart - 2), 2.0);
                [[fg colorWithAlphaComponent:0.2] setFill];
                [NSBezierPath fillRect:track];
                int fillPct = (_animateCharging && it.charging && !it.full) ? ((_animPhase % 4 + 1) * 25) : it.percent;
                NSRect fill = NSMakeRect(itemStart, 3, track.size.width * std::clamp(fillPct, 0, 100) / 100.0, 2.0);
                [barCol setFill];
                [NSBezierPath fillRect:fill];
            }
            _itemRects.push_back(NSMakeRect(itemStart, 0, x - itemStart, self.bounds.size.height));
            x += 10;
        }
    }

    if (_showNowPlaying) {
        x += 4;
        NSDictionary* ctrlAttrs = @{
            NSFontAttributeName: [NSFont systemFontOfSize:12 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: fg
        };
        _prevRect = NSMakeRect(x, cy - 10, 20, 20);
        [@"⏮" drawAtPoint:NSMakePoint(x + 2, cy - 8) withAttributes:ctrlAttrs];
        x += 22;
        _playRect = NSMakeRect(x, cy - 10, 20, 20);
        [(_nowPlayingPlaying ? @"⏸" : @"▶") drawAtPoint:NSMakePoint(x + 3, cy - 8) withAttributes:ctrlAttrs];
        x += 22;
        _nextRect = NSMakeRect(x, cy - 10, 20, 20);
        [@"⏭" drawAtPoint:NSMakePoint(x + 2, cy - 8) withAttributes:ctrlAttrs];
    }
}
@end

@interface FloatingWidgetPanel : NSPanel
@end

@implementation FloatingWidgetPanel
- (void)mouseUp:(NSEvent*)event {
    [super mouseUp:event];
    NSRect frame = self.frame;
    macos_prefs::SetInt("FloatingWidgetX", (int)std::lround(frame.origin.x));
    macos_prefs::SetInt("FloatingWidgetY", (int)std::lround(frame.origin.y));
}
@end

static FloatingWidgetPanel* g_floatingPanel = nil;
static FloatingWidgetView* g_floatingView = nil;
static FloatingHoverCardPanel* g_hoverCard = nil;
static std::vector<ui_macos::StripItem> g_floatingItems;
static bool g_floatingHoverChart = true;
static std::function<void(int, const std::wstring&)> g_floatClickCb;
static std::function<void()> g_floatMenuCb;
static std::function<void(int)> g_floatMediaCb;

// ---- Volume Mixer Popover / Window --------------------------------------------------------------

@interface VolumeMixerViewController : NSViewController
- (void)reloadData;
@end

static NSPopover* g_mixerPopover = nil;
static NSPanel* g_mixerPanel = nil;
static VolumeMixerViewController* g_mixerVC = nil;

@interface VolumeDeviceRowTag : NSObject
@property (nonatomic, assign) std::wstring deviceId;
@property (nonatomic, assign) BOOL isMaster;
@end
@implementation VolumeDeviceRowTag
@end

@implementation VolumeMixerViewController {
    NSStackView* _stack;
    NSScrollView* _scroll;
    NSMutableArray<VolumeDeviceRowTag*>* _tags;
}

- (void)loadView {
    NSView* root = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 360)];
    self.view = root;
    _tags = [NSMutableArray array];

    NSTextField* title = [NSTextField labelWithString:ToNS(T(L"Volume mixer"))];
    title.font = [NSFont systemFontOfSize:14 weight:NSFontWeightSemibold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:title];

    _scroll = [[NSScrollView alloc] init];
    _scroll.hasVerticalScroller = YES;
    _scroll.drawsBackground = NO;
    _scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:_scroll];

    _stack = [[NSStackView alloc] init];
    _stack.orientation = NSUserInterfaceLayoutOrientationVertical;
    _stack.alignment = NSLayoutAttributeLeading;
    _stack.spacing = 8;
    _stack.translatesAutoresizingMaskIntoConstraints = NO;
    _scroll.documentView = _stack;

    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:root.topAnchor constant:12],
        [title.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:14],
        [_scroll.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:10],
        [_scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:12],
        [_scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-12],
        [_scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-12],
        [_stack.widthAnchor constraintEqualToAnchor:_scroll.widthAnchor constant:-14],
    ]];
    [self reloadData];
}

- (void)reloadData {
    for (NSView* sub in [_stack.arrangedSubviews copy]) {
        [_stack removeArrangedSubview:sub];
        [sub removeFromSuperview];
    }
    [_tags removeAllObjects];

    float masterVol = audio_mute::MasterVolume();
    bool masterMuted = audio_mute::MasterMuted();
    [self addSliderRowTitle:ToNS(T(L"Master output"))
                   subtitle:@""
                     volume:masterVol
                      muted:masterMuted
                  isDefault:YES
                   isMaster:YES
                   deviceId:L""
                 canSetMute:true
               canSetVolume:true];

    auto devices = audio_mute::ActiveAudioDevices();
    if (!devices.empty()) {
        NSBox* sep = [[NSBox alloc] init];
        sep.boxType = NSBoxSeparator;
        [_stack addArrangedSubview:sep];
        [sep.widthAnchor constraintEqualToAnchor:_stack.widthAnchor].active = YES;
    }

    for (const auto& d : devices) {
        NSString* sub = d.capture ? ToNS(T(L"Input")) : ToNS(T(L"Output"));
        [self addSliderRowTitle:ToNS(d.name)
                       subtitle:sub
                         volume:d.volume
                          muted:d.muted
                      isDefault:d.isDefault
                       isMaster:NO
                       deviceId:d.id
                     canSetMute:d.canSetMute
                   canSetVolume:d.canSetVolume];
    }
}

- (void)addSliderRowTitle:(NSString*)title
                 subtitle:(NSString*)subtitle
                   volume:(float)volume
                    muted:(BOOL)muted
                isDefault:(BOOL)isDefault
                 isMaster:(BOOL)isMaster
                 deviceId:(const std::wstring&)deviceId
               canSetMute:(bool)canSetMute
             canSetVolume:(bool)canSetVolume {
    NSView* row = [[NSView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    VolumeDeviceRowTag* tag = [[VolumeDeviceRowTag alloc] init];
    tag.isMaster = isMaster;
    tag.deviceId = deviceId;
    [_tags addObject:tag];
    NSInteger tagIndex = (NSInteger)_tags.count - 1;

    NSTextField* nameLbl = [NSTextField labelWithString:title];
    nameLbl.font = [NSFont systemFontOfSize:12 weight:isMaster ? NSFontWeightSemibold : NSFontWeightMedium];
    nameLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    nameLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:nameLbl];

    NSButton* defBtn = nil;
    if (!isMaster) {
        defBtn = [NSButton buttonWithTitle:isDefault ? @"✓" : ToNS(T(L"Default"))
                                    target:self
                                    action:@selector(defaultClicked:)];
        defBtn.bezelStyle = NSBezelStyleInline;
        defBtn.font = [NSFont systemFontOfSize:10];
        defBtn.tag = tagIndex;
        defBtn.enabled = !isDefault;
        defBtn.translatesAutoresizingMaskIntoConstraints = NO;
        [row addSubview:defBtn];
    }

    NSButton* muteBtn = [NSButton buttonWithTitle:muted ? @"🔇" : @"🔊" target:self action:@selector(muteClicked:)];
    muteBtn.bezelStyle = NSBezelStyleInline;
    muteBtn.tag = tagIndex;
    muteBtn.enabled = canSetMute;
    muteBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:muteBtn];

    NSSlider* slider = [NSSlider sliderWithValue:app_volume::ToPercent(volume)
                                        minValue:0
                                        maxValue:100
                                          target:self
                                          action:@selector(sliderChanged:)];
    slider.tag = tagIndex;
    slider.enabled = canSetVolume;
    slider.continuous = YES;
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:slider];

    NSTextField* pctLbl = [NSTextField labelWithString:[NSString stringWithFormat:@"%d%%", app_volume::ToPercent(volume)]];
    pctLbl.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    pctLbl.alignment = NSTextAlignmentRight;
    pctLbl.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:pctLbl];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [nameLbl.topAnchor constraintEqualToAnchor:row.topAnchor],
        [nameLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [muteBtn.topAnchor constraintEqualToAnchor:nameLbl.bottomAnchor constant:4],
        [muteBtn.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [muteBtn.widthAnchor constraintEqualToConstant:28],
        [slider.centerYAnchor constraintEqualToAnchor:muteBtn.centerYAnchor],
        [slider.leadingAnchor constraintEqualToAnchor:muteBtn.trailingAnchor constant:6],
        [pctLbl.centerYAnchor constraintEqualToAnchor:muteBtn.centerYAnchor],
        [pctLbl.leadingAnchor constraintEqualToAnchor:slider.trailingAnchor constant:6],
        [pctLbl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [pctLbl.widthAnchor constraintEqualToConstant:36],
    ]];
    if (defBtn) {
        [NSLayoutConstraint activateConstraints:@[
            [defBtn.centerYAnchor constraintEqualToAnchor:nameLbl.centerYAnchor],
            [defBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [nameLbl.trailingAnchor constraintLessThanOrEqualToAnchor:defBtn.leadingAnchor constant:-6],
        ]];
        if (subtitle.length > 0) nameLbl.stringValue = [NSString stringWithFormat:@"%@ (%@)", title, subtitle];
    } else {
        [nameLbl.trailingAnchor constraintEqualToAnchor:row.trailingAnchor].active = YES;
    }

    [_stack addArrangedSubview:row];
    [row.widthAnchor constraintEqualToAnchor:_stack.widthAnchor].active = YES;
}

- (void)sliderChanged:(NSSlider*)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)_tags.count) return;
    VolumeDeviceRowTag* tag = _tags[(NSUInteger)sender.tag];
    float scalar = app_volume::ToScalar((int)std::lround(sender.doubleValue));
    if (tag.isMaster) {
        audio_mute::SetMasterVolume(scalar);
    } else {
        audio_mute::SetDeviceVolume(tag.deviceId, scalar);
    }
}

- (void)muteClicked:(NSButton*)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)_tags.count) return;
    VolumeDeviceRowTag* tag = _tags[(NSUInteger)sender.tag];
    if (tag.isMaster) {
        audio_mute::SetMasterMute(!audio_mute::MasterMuted());
    } else {
        int cur = audio_mute::GetDeviceMute(tag.deviceId);
        if (cur >= 0) audio_mute::SetDeviceMute(tag.deviceId, cur == 0);
    }
    [self reloadData];
}

- (void)defaultClicked:(NSButton*)sender {
    if (sender.tag < 0 || sender.tag >= (NSInteger)_tags.count) return;
    VolumeDeviceRowTag* tag = _tags[(NSUInteger)sender.tag];
    audio_mute::SetDefault(tag.deviceId);
    [self reloadData];
}
@end

// ---- Request Support & Report Bug Windows -------------------------------------------------------

namespace {

struct SupportCandidate {
    USHORT vid = 0;
    USHORT pid = 0;
    std::wstring name;
    std::vector<std::wstring> hid;
    bool vendor = false, mouse = false, keyboard = false, gamepad = false, audio = false;
    const wchar_t* Type() const {
        if (gamepad) return L"controller";
        if (audio) return L"headset";
        if (mouse) return L"mouse";
        if (keyboard) return L"keyboard";
        return L"other";
    }
};

std::vector<SupportCandidate> GatherSupportCandidates() {
    std::map<uint32_t, SupportCandidate> byId;
    for (const auto& c : EnumHid()) {
        if (!c.vid) continue;
        uint32_t key = ((uint32_t)c.vid << 16) | c.pid;
        auto& d = byId[key];
        d.vid = c.vid;
        d.pid = c.pid;
        if (d.name.empty()) d.name = HidProduct(c);
        wchar_t line[64];
        std::swprintf(line, 64, L"if%d %04X:%04X %u/%u/%u",
                      c.iface, c.page(), c.usage(), c.inLen(), c.outLen(), c.featLen());
        d.hid.push_back(line);
        if (c.page() >= 0xFF00) d.vendor = true;
        if (c.page() == 0x01 && c.usage() == 0x02) d.mouse = true;
        if (c.page() == 0x01 && c.usage() == 0x06) d.keyboard = true;
        if (c.page() == 0x01 && (c.usage() == 0x04 || c.usage() == 0x05)) d.gamepad = true;
        if (c.page() == 0x0B) d.audio = true;
    }
    std::vector<SupportCandidate> out;
    for (auto& [k, d] : byId) {
        if (d.name.empty()) d.name = L"Unknown device";
        out.push_back(std::move(d));
    }
    std::stable_sort(out.begin(), out.end(), [](const SupportCandidate& a, const SupportCandidate& b) {
        bool ia = a.vendor || a.audio, ib = b.vendor || b.audio;
        if (ia != ib) return ia;
        return a.name < b.name;
    });
    return out;
}

std::string JsonQuoteStr(const std::wstring& w) {
    std::string u = WideToUtf8(w);
    std::string out = "\"";
    for (unsigned char ch : u) {
        switch (ch) {
            case '"': out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\n': out += "\\n"; break;
            case '\r': break;
            case '\t': out += "\\t"; break;
            default:
                if (ch < 0x20) {
                    char esc[8];
                    std::snprintf(esc, sizeof(esc), "\\u%04x", ch);
                    out += esc;
                } else {
                    out += (char)ch;
                }
        }
    }
    out += "\"";
    return out;
}

}  // namespace

@interface ReportWindowController : NSWindowController <NSWindowDelegate, NSTextFieldDelegate>
@property (nonatomic, assign) BOOL bugMode;
@end

static ReportWindowController* g_supportController = nil;
static ReportWindowController* g_bugController = nil;

@implementation ReportWindowController {
    NSPopUpButton* _devicePopup;
    NSTextField* _modelField;
    NSPopUpButton* _typePopup;
    NSTextField* _nameOrStepsField;
    NSTextField* _notesField;
    NSButton* _diagCheck;
    NSTextView* _previewText;
    NSButton* _sendBtn;
    std::vector<SupportCandidate> _candidates;
    std::vector<DeviceStatus> _bugDevices;
    std::vector<std::wstring> _bugUnsupported;
}

- (instancetype)initSupport {
    NSRect frame = NSMakeRect(0, 0, 560, 540);
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    self = [super initWithWindow:win];
    if (self) {
        _bugMode = NO;
        _candidates = GatherSupportCandidates();
        win.delegate = self;
        win.title = ToNS(T(L"Request support for a device"));
        [win center];
        [self buildSupportUI];
        [self refreshPreview];
    }
    return self;
}

- (instancetype)initBugWithDevices:(const std::vector<DeviceStatus>&)devices
                       unsupported:(const std::vector<std::wstring>&)unsupported {
    NSRect frame = NSMakeRect(0, 0, 560, 540);
    NSWindow* win = [[NSWindow alloc] initWithContentRect:frame
                                                styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    self = [super initWithWindow:win];
    if (self) {
        _bugMode = YES;
        _bugDevices = devices;
        _bugUnsupported = unsupported;
        win.delegate = self;
        win.title = ToNS(T(L"Report a bug"));
        [win center];
        [self buildBugUI];
        [self refreshPreview];
    }
    return self;
}

- (void)buildSupportUI {
    NSView* root = self.window.contentView;
    CGFloat y = 492;
    auto addLabel = [&](NSString* text, CGFloat top) {
        NSTextField* l = [NSTextField labelWithString:text];
        l.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        l.frame = NSMakeRect(20, top, 520, 18);
        [root addSubview:l];
    };

    addLabel(ToNS(T(L"Detected device:")), y);
    _devicePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(20, y - 28, 520, 26) pullsDown:NO];
    for (const auto& c : _candidates) {
        [_devicePopup addItemWithTitle:[NSString stringWithFormat:@"%@ (%04X:%04X)", ToNS(c.name), c.vid, c.pid]];
    }
    [_devicePopup addItemWithTitle:ToNS(T(L"Other / not listed"))];
    _devicePopup.target = self;
    _devicePopup.action = @selector(supportDeviceChanged:);
    [root addSubview:_devicePopup];
    y -= 66;

    addLabel(ToNS(T(L"Device model:")), y);
    _modelField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y - 26, 360, 24)];
    _modelField.delegate = self;
    [root addSubview:_modelField];

    _typePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(390, y - 27, 150, 26) pullsDown:NO];
    [_typePopup addItemsWithTitles:@[ @"mouse", @"keyboard", @"headset", @"controller", @"other" ]];
    _typePopup.target = self;
    _typePopup.action = @selector(previewTrigger:);
    [root addSubview:_typePopup];
    y -= 62;

    addLabel(ToNS(T(L"Your name (optional):")), y);
    _nameOrStepsField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y - 26, 520, 24)];
    _nameOrStepsField.delegate = self;
    [root addSubview:_nameOrStepsField];
    y -= 60;

    addLabel(ToNS(T(L"Notes (optional):")), y);
    _notesField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y - 26, 520, 24)];
    _notesField.delegate = self;
    [root addSubview:_notesField];
    y -= 58;

    addLabel(ToNS(T(L"Preview (what will be sent / copied):")), y);
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 58, 520, y - 64)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    _previewText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 500, y - 64)];
    _previewText.editable = NO;
    _previewText.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    scroll.documentView = _previewText;
    [root addSubview:scroll];

    NSButton* copyBtn = [NSButton buttonWithTitle:ToNS(T(L"Copy info")) target:self action:@selector(copyClicked:)];
    copyBtn.bezelStyle = NSBezelStyleRounded;
    copyBtn.frame = NSMakeRect(20, 16, 110, 30);
    [root addSubview:copyBtn];

    NSButton* ghBtn = [NSButton buttonWithTitle:ToNS(T(L"Open GitHub...")) target:self action:@selector(githubClicked:)];
    ghBtn.bezelStyle = NSBezelStyleRounded;
    ghBtn.frame = NSMakeRect(138, 16, 140, 30);
    [root addSubview:ghBtn];

    _sendBtn = [NSButton buttonWithTitle:ToNS(T(L"Send request")) target:self action:@selector(sendClicked:)];
    _sendBtn.bezelStyle = NSBezelStyleRounded;
    _sendBtn.keyEquivalent = @"\r";
    _sendBtn.frame = NSMakeRect(410, 16, 130, 30);
    [root addSubview:_sendBtn];

    [self supportDeviceChanged:nil];
}

- (void)buildBugUI {
    NSView* root = self.window.contentView;
    CGFloat y = 492;
    auto addLabel = [&](NSString* text, CGFloat top) {
        NSTextField* l = [NSTextField labelWithString:text];
        l.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        l.frame = NSMakeRect(20, top, 520, 18);
        [root addSubview:l];
    };

    addLabel(ToNS(T(L"What happened? (short summary):")), y);
    _modelField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y - 26, 520, 24)];
    _modelField.delegate = self;
    [root addSubview:_modelField];
    y -= 60;

    addLabel(ToNS(T(L"Device (optional):")), y);
    _devicePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(20, y - 28, 520, 26) pullsDown:NO];
    [_devicePopup addItemWithTitle:ToNS(T(L"None / general"))];
    for (const auto& d : _bugDevices) [_devicePopup addItemWithTitle:ToNS(d.name)];
    for (const auto& u : _bugUnsupported) [_devicePopup addItemWithTitle:ToNS(u)];
    _devicePopup.target = self;
    _devicePopup.action = @selector(previewTrigger:);
    [root addSubview:_devicePopup];
    y -= 64;

    addLabel(ToNS(T(L"Steps to reproduce (optional):")), y);
    _nameOrStepsField = [[NSTextField alloc] initWithFrame:NSMakeRect(20, y - 46, 520, 44)];
    _nameOrStepsField.delegate = self;
    [root addSubview:_nameOrStepsField];
    y -= 80;

    _diagCheck = [NSButton checkboxWithTitle:ToNS(T(L"Include diagnostic info (app version, macOS version, device list)"))
                                      target:self
                                      action:@selector(previewTrigger:)];
    _diagCheck.state = NSControlStateValueOn;
    _diagCheck.frame = NSMakeRect(20, y - 10, 520, 22);
    [root addSubview:_diagCheck];
    y -= 36;

    addLabel(ToNS(T(L"Preview (what will be sent / copied):")), y);
    NSScrollView* scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 58, 520, y - 64)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    _previewText = [[NSTextView alloc] initWithFrame:NSMakeRect(0, 0, 500, y - 64)];
    _previewText.editable = NO;
    _previewText.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    scroll.documentView = _previewText;
    [root addSubview:scroll];

    NSButton* copyBtn = [NSButton buttonWithTitle:ToNS(T(L"Copy info")) target:self action:@selector(copyClicked:)];
    copyBtn.bezelStyle = NSBezelStyleRounded;
    copyBtn.frame = NSMakeRect(20, 16, 110, 30);
    [root addSubview:copyBtn];

    NSButton* ghBtn = [NSButton buttonWithTitle:ToNS(T(L"Open GitHub...")) target:self action:@selector(githubClicked:)];
    ghBtn.bezelStyle = NSBezelStyleRounded;
    ghBtn.frame = NSMakeRect(138, 16, 140, 30);
    [root addSubview:ghBtn];

    _sendBtn = [NSButton buttonWithTitle:ToNS(T(L"Send report")) target:self action:@selector(sendClicked:)];
    _sendBtn.bezelStyle = NSBezelStyleRounded;
    _sendBtn.keyEquivalent = @"\r";
    _sendBtn.frame = NSMakeRect(410, 16, 130, 30);
    [root addSubview:_sendBtn];
}

- (void)supportDeviceChanged:(id)sender {
    (void)sender;
    NSInteger idx = _devicePopup.indexOfSelectedItem;
    if (idx >= 0 && (size_t)idx < _candidates.size()) {
        const auto& c = _candidates[(size_t)idx];
        _modelField.stringValue = ToNS(c.name);
        [_typePopup selectItemWithTitle:ToNS(c.Type())];
    }
    [self refreshPreview];
}

- (void)controlTextDidChange:(NSNotification*)obj {
    (void)obj;
    [self refreshPreview];
}

- (void)previewTrigger:(id)sender {
    (void)sender;
    [self refreshPreview];
}

- (NSString*)diagnosticSummary {
    NSOperatingSystemVersion os = [NSProcessInfo processInfo].operatingSystemVersion;
    NSString* osStr = [NSString stringWithFormat:@"macOS %ld.%ld.%ld",
                       (long)os.majorVersion, (long)os.minorVersion, (long)os.patchVersion];
    if (!_bugMode) {
        NSInteger idx = _devicePopup.indexOfSelectedItem;
        const SupportCandidate* c = (idx >= 0 && (size_t)idx < _candidates.size()) ? &_candidates[(size_t)idx] : nullptr;
        NSMutableString* s = [NSMutableString stringWithFormat:@"[Sent from BatteryHub %s, %@] ", appversion::text, osStr];
        if (!c) {
            [s appendString:@"Device not in list."];
        } else {
            [s appendFormat:@"IDs %04X:%04X.", c->vid, c->pid];
            if (!c->hid.empty()) {
                [s appendString:@" HID:"];
                for (size_t i = 0; i < c->hid.size(); ++i) {
                    [s appendFormat:@"%s%@", i ? ", " : " ", ToNS(c->hid[i])];
                }
                [s appendString:@"."];
            }
        }
        if (_notesField.stringValue.length > 0) {
            [s appendFormat:@" %@", _notesField.stringValue];
        }
        return s;
    }

    NSMutableString* diag = [NSMutableString stringWithFormat:@"BatteryHub %s | %@", appversion::text, osStr];
    for (const auto& d : _bugDevices) {
        [diag appendFormat:@"\n- %@ [%@] %d%%%s",
         ToNS(d.name), ToNS(d.via), d.percent, d.charging ? " charging" : ""];
    }
    for (const auto& u : _bugUnsupported) {
        [diag appendFormat:@"\n- (unsupported) %@", ToNS(u)];
    }
    return diag;
}

- (std::string)payloadJson {
    if (!_bugMode) {
        std::wstring name = FromNS(_nameOrStepsField.stringValue);
        std::wstring model = FromNS(_modelField.stringValue);
        std::wstring type = FromNS(_typePopup.titleOfSelectedItem);
        std::wstring notes = FromNS([self diagnosticSummary]);
        std::string j = "{";
        if (!name.empty()) j += "\"name\":" + JsonQuoteStr(name) + ",";
        j += "\"model\":" + JsonQuoteStr(model) +
             ",\"type\":" + JsonQuoteStr(type) +
             ",\"notes\":" + JsonQuoteStr(notes) + "}";
        return j;
    }
    std::wstring summary = FromNS(_modelField.stringValue);
    std::wstring device = (_devicePopup.indexOfSelectedItem > 0) ? FromNS(_devicePopup.titleOfSelectedItem) : std::wstring{};
    std::wstring steps = FromNS(_nameOrStepsField.stringValue);
    std::wstring diag = (_diagCheck.state == NSControlStateValueOn) ? FromNS([self diagnosticSummary]) : std::wstring{};
    std::string j = "{\"type\":\"bug\",\"summary\":" + JsonQuoteStr(summary);
    if (!device.empty()) j += ",\"device\":" + JsonQuoteStr(device);
    if (!steps.empty()) j += ",\"steps\":" + JsonQuoteStr(steps);
    if (!diag.empty()) j += ",\"diagnostics\":" + JsonQuoteStr(diag);
    j += "}";
    return j;
}

- (void)refreshPreview {
    if (!_bugMode) {
        _previewText.string = [NSString stringWithFormat:@"Model: %@\nType: %@\nNotes: %@",
                               _modelField.stringValue, _typePopup.titleOfSelectedItem, [self diagnosticSummary]];
    } else {
        NSMutableString* s = [NSMutableString stringWithFormat:@"Summary: %@\n", _modelField.stringValue];
        if (_devicePopup.indexOfSelectedItem > 0) [s appendFormat:@"Device: %@\n", _devicePopup.titleOfSelectedItem];
        if (_nameOrStepsField.stringValue.length > 0) [s appendFormat:@"Steps: %@\n", _nameOrStepsField.stringValue];
        if (_diagCheck.state == NSControlStateValueOn) [s appendFormat:@"\n%@", [self diagnosticSummary]];
        _previewText.string = s;
    }
}

- (void)copyClicked:(id)sender {
    (void)sender;
    NSPasteboard* pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:_previewText.string forType:NSPasteboardTypeString];
}

- (void)githubClicked:(id)sender {
    (void)sender;
    [self copyClicked:nil];
    NSString* url = _bugMode
        ? @"https://github.com/krisgfx9/Wireless-Device-Battery-Monitor/issues/new?template=bug-report.yml"
        : @"https://github.com/krisgfx9/Wireless-Device-Battery-Monitor/issues/new?template=device-request.yml";
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
}

- (void)sendClicked:(id)sender {
    (void)sender;
    if (_modelField.stringValue.length == 0) {
        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = self.window.title;
        alert.informativeText = ToNS(_bugMode ? T(L"Please enter a short summary first.")
                                              : T(L"Please enter the device model first."));
        [alert runModal];
        return;
    }
    _sendBtn.enabled = NO;
    std::string body = [self payloadJson];
    NSMutableURLRequest* req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:@"https://krisgfx.com/tools/api/requests"]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:15.0];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    req.HTTPBody = [NSData dataWithBytes:body.data() length:body.size()];

    __weak ReportWindowController* weakSelf = self;
    NSURLSessionDataTask* task = [[NSURLSession sharedSession] dataTaskWithRequest:req
        completionHandler:^(NSData* data, NSURLResponse* response, NSError* error) {
            (void)data;
            NSInteger status = [response isKindOfClass:[NSHTTPURLResponse class]]
                ? ((NSHTTPURLResponse*)response).statusCode : 0;
            dispatch_async(dispatch_get_main_queue(), ^{
                ReportWindowController* s = weakSelf;
                if (!s) return;
                s->_sendBtn.enabled = YES;
                NSAlert* alert = [[NSAlert alloc] init];
                alert.messageText = s.window.title;
                if (!error && status >= 200 && status < 300) {
                    alert.informativeText = ToNS(T(L"Thank you! Your submission was sent."));
                    [alert runModal];
                    [s close];
                } else {
                    alert.informativeText = ToNS(T(L"Could not reach the server. You can copy the info and submit via GitHub instead."));
                    [alert runModal];
                }
            });
        }];
    [task resume];
}

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    if (g_supportController == self) g_supportController = nil;
    if (g_bugController == self) g_bugController = nil;
}
@end

// ---- Rename Dialog Helper -----------------------------------------------------------------------

@interface RenameController : NSObject <NSTextFieldDelegate>
@property (nonatomic, strong) NSTextField* inputField;
@property (nonatomic, strong) NSTextField* previewLabel;
@property (nonatomic, copy) NSString* originalName;
@end

@implementation RenameController
- (void)updatePreview {
    _previewLabel.stringValue = [NSString stringWithFormat:@"%@ %@",
                                 ToNS(T(L"Preview:")), _inputField.stringValue];
}
- (void)controlTextDidChange:(NSNotification*)obj {
    (void)obj;
    [self updatePreview];
}
- (void)resetClicked:(id)sender {
    (void)sender;
    _inputField.stringValue = _originalName ? _originalName : @"";
    [self updatePreview];
}
@end

namespace ui_macos {

bool IsDarkMenuBar() {
    @autoreleasepool {
        if (!NSApp) return true;
        NSAppearanceName best = [NSApp.effectiveAppearance bestMatchFromAppearancesWithNames:@[
            NSAppearanceNameDarkAqua, NSAppearanceNameAqua
        ]];
        return [best isEqualToString:NSAppearanceNameDarkAqua];
    }
}

NSImage* RenderStripImage(const std::vector<StripItem>& items,
                          StripStyle style,
                          bool showPercentSign,
                          bool connectionIcons,
                          bool animateCharging,
                          int animPhase,
                          bool brandColors,
                          bool isDarkBar,
                          int warnOverride) {
    (void)warnOverride;
    if (items.empty()) return RenderPlaceholderStatusImage(isDarkBar);

    NSDictionary* mainAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightSemibold]
    };
    NSDictionary* compactAttrs = @{
        NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:8.5 weight:NSFontWeightBold]
    };
    NSDictionary* subAttrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:7.5 weight:NSFontWeightBold]
    };

    struct Layout {
        CGFloat x;
        CGFloat w;
        NSString* text;
        NSSize tsz;
    };
    std::vector<Layout> layouts;
    layouts.reserve(items.size());
    CGFloat totalW = 4.0;
    const CGFloat H = 22.0;

    for (size_t i = 0; i < items.size(); ++i) {
        const auto& it = items[i];
        Layout l;
        l.x = totalW;
        l.text = DisplayStringForItem(it, showPercentSign);
        if (style == StripStyle::CompactPercent) {
            l.tsz = [l.text sizeWithAttributes:compactAttrs];
            l.w = std::max<CGFloat>(18.0, l.tsz.width + 2.0);
        } else if (style == StripStyle::CompactBar) {
            bool hasCustomText = !it.text.empty();
            l.tsz = hasCustomText ? [l.text sizeWithAttributes:compactAttrs] : NSMakeSize(16, 8);
            l.w = std::max<CGFloat>(18.0, l.tsz.width + 2.0);
        } else if (style == StripStyle::Ring) {
            l.w = 20.0;
        } else {
            l.tsz = [l.text sizeWithAttributes:mainAttrs];
            l.w = 16.0 + 3.0 + l.tsz.width;
            if (it.charging) l.w += 9.0;
            if (connectionIcons && it.link > 0) l.w += 10.0;
        }
        if (!it.label.empty()) l.w += 8.0;
        layouts.push_back(l);
        totalW += l.w + (i + 1 < items.size() ? 7.0 : 4.0);
    }

    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(std::ceil(totalW), H)];
    [img lockFocusFlipped:NO];

    NSColor* fg = isDarkBar ? [NSColor whiteColor] : [NSColor blackColor];
    for (size_t i = 0; i < items.size(); ++i) {
        const auto& it = items[i];
        const auto& l = layouts[i];
        CGFloat alpha = it.dim ? 0.45 : 1.0;
        NSColor* accentCol = [AccentOrFallback(it, brandColors, isDarkBar) colorWithAlphaComponent:alpha];
        NSColor* barCol = [BarColorForItem(it, brandColors, isDarkBar) colorWithAlphaComponent:alpha];

        auto drawGlow = [&](NSRect r) {
            if (!it.glow) return;
            [[barCol colorWithAlphaComponent:0.25 * alpha] setFill];
            [[NSBezierPath bezierPathWithOvalInRect:NSInsetRect(r, -2, -2)] fill];
        };

        auto drawIconIn = [&](NSRect r) {
            drawGlow(r);
            if (!it.iconFile.empty()) {
                NSImage* custom = icon_image::LoadNSImage(it.iconFile, (int)std::ceil(r.size.width));
                if (custom) {
                    [custom drawInRect:r fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:alpha];
                    return;
                }
            }
            DrawDeviceSilhouette(it.kind, it.bluetooth, r, accentCol, it.glyph);
        };

        if (style == StripStyle::Ring) {
            CGFloat cx = l.x + 10.0, cy = H * 0.5;
            CGFloat r = 8.5;
            NSBezierPath* track = [NSBezierPath bezierPath];
            [track setLineWidth:2.0];
            [[fg colorWithAlphaComponent:0.20 * alpha] setStroke];
            [track appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy) radius:r startAngle:0 endAngle:360];
            [track stroke];

            if (it.percent >= 0) {
                int fillPct = (animateCharging && it.charging && !it.full) ? ((animPhase % 4 + 1) * 25) : it.percent;
                CGFloat sweep = 360.0 * std::clamp(fillPct, 0, 100) / 100.0;
                if (sweep > 0.5) {
                    NSBezierPath* arc = [NSBezierPath bezierPath];
                    [arc setLineWidth:2.2];
                    [arc setLineCapStyle:NSLineCapStyleRound];
                    [barCol setStroke];
                    [arc appendBezierPathWithArcWithCenter:NSMakePoint(cx, cy)
                                                    radius:r
                                                startAngle:90.0
                                                  endAngle:90.0 - sweep
                                                 clockwise:YES];
                    [arc stroke];
                }
            }
            drawIconIn(NSMakeRect(cx - 5.0, cy - 5.0, 10.0, 10.0));
        } else if (style == StripStyle::CompactPercent || style == StripStyle::CompactBar) {
            CGFloat cx = l.x + l.w * 0.5;
            drawIconIn(NSMakeRect(cx - 5.5, 9.5, 11.0, 11.0));
            if (style == StripStyle::CompactBar && it.text.empty() && it.percent >= 0) {
                NSRect track = NSMakeRect(l.x + 1.0, 3.0, l.w - 2.0, 3.0);
                [[fg colorWithAlphaComponent:0.22 * alpha] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:track xRadius:1.5 yRadius:1.5] fill];
                int fillPct = (animateCharging && it.charging && !it.full) ? ((animPhase % 4 + 1) * 25) : it.percent;
                NSRect fill = NSMakeRect(track.origin.x, track.origin.y, track.size.width * std::clamp(fillPct, 0, 100) / 100.0, 3.0);
                [barCol setFill];
                [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:1.5 yRadius:1.5] fill];
            } else {
                NSMutableDictionary* attrs = [compactAttrs mutableCopy];
                attrs[NSForegroundColorAttributeName] = (it.alert || it.low) ? barCol : [fg colorWithAlphaComponent:alpha];
                [l.text drawAtPoint:NSMakePoint(cx - l.tsz.width * 0.5, 0.5) withAttributes:attrs];
            }
        } else {
            CGFloat cx = l.x;
            drawIconIn(NSMakeRect(cx, 4.0, 14.0, 14.0));
            if (!it.label.empty()) {
                NSMutableDictionary* la = [subAttrs mutableCopy];
                la[NSForegroundColorAttributeName] = [fg colorWithAlphaComponent:0.75 * alpha];
                [ToNS(it.label) drawAtPoint:NSMakePoint(cx + 12.0, 1.0) withAttributes:la];
                cx += 7.0;
            }
            cx += 16.0;
            NSMutableDictionary* attrs = [mainAttrs mutableCopy];
            attrs[NSForegroundColorAttributeName] = (it.alert || it.low) ? barCol : [fg colorWithAlphaComponent:alpha];
            [l.text drawAtPoint:NSMakePoint(cx, (H - l.tsz.height) * 0.5) withAttributes:attrs];
            cx += l.tsz.width + 2.0;

            if (it.charging) {
                DrawBoltOrCheck(it.full || it.percent >= 100, NSMakeRect(cx, 6.0, 8.0, 10.0), barCol);
                cx += 9.0;
            }
            if (connectionIcons && it.link > 0) {
                DrawConnectionBadge(it.link, NSMakeRect(cx, 6.0, 9.0, 10.0), [fg colorWithAlphaComponent:0.75 * alpha]);
            }

            if (it.percent >= 0) {
                NSRect track = NSMakeRect(l.x, 1.0, l.w, 1.8);
                [[fg colorWithAlphaComponent:0.18 * alpha] setFill];
                [NSBezierPath fillRect:track];
                int fillPct = (animateCharging && it.charging && !it.full) ? ((animPhase % 4 + 1) * 25) : it.percent;
                NSRect fill = NSMakeRect(l.x, 1.0, l.w * std::clamp(fillPct, 0, 100) / 100.0, 1.8);
                [barCol setFill];
                [NSBezierPath fillRect:fill];
            }
        }
    }

    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderDeviceStatusImage(const StripItem& item,
                                 bool deviceGlyphMode,
                                 bool brandColors,
                                 bool isDarkBar,
                                 int warnLevel) {
    (void)warnLevel;
    const CGFloat S = 20.0;
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(S, S)];
    [img lockFocusFlipped:NO];

    CGFloat alpha = item.dim ? 0.45 : 1.0;
    NSColor* fg = (isDarkBar ? [NSColor whiteColor] : [NSColor blackColor]);
    NSColor* accentCol = [AccentOrFallback(item, brandColors, isDarkBar) colorWithAlphaComponent:alpha];
    NSColor* barCol = [BarColorForItem(item, brandColors, isDarkBar) colorWithAlphaComponent:alpha];

    if (deviceGlyphMode) {
        NSRect iconRect = NSMakeRect(3.0, 5.0, 14.0, 14.0);
        if (!item.iconFile.empty()) {
            NSImage* custom = icon_image::LoadNSImage(item.iconFile, 14);
            if (custom) [custom drawInRect:iconRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:alpha];
            else DrawDeviceSilhouette(item.kind, item.bluetooth, iconRect, accentCol, item.glyph);
        } else {
            DrawDeviceSilhouette(item.kind, item.bluetooth, iconRect, accentCol, item.glyph);
        }
    } else {
        NSString* lbl = item.percent >= 0
            ? (!item.text.empty() ? ToNS(coarse_level::IconLabel(item.text)) : [NSString stringWithFormat:@"%d", item.percent])
            : @"?";
        if (lbl.length == 0) lbl = @"?";
        NSDictionary* attrs = @{
            NSFontAttributeName: [NSFont monospacedDigitSystemFontOfSize:(lbl.length >= 3 ? 9.5 : 11.5) weight:NSFontWeightBold],
            NSForegroundColorAttributeName: item.low ? barCol : accentCol
        };
        NSSize tsz = [lbl sizeWithAttributes:attrs];
        [lbl drawAtPoint:NSMakePoint((S - tsz.width) * 0.5, 4.5) withAttributes:attrs];
    }

    // Level bar at bottom
    NSRect track = NSMakeRect(1.5, 1.5, S - 3.0, 2.5);
    [[fg colorWithAlphaComponent:0.22 * alpha] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:1.0 yRadius:1.0] fill];
    if (item.percent >= 0) {
        NSRect fill = NSMakeRect(track.origin.x, track.origin.y, track.size.width * std::clamp(item.percent, 0, 100) / 100.0, track.size.height);
        [barCol setFill];
        [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:1.0 yRadius:1.0] fill];
    }

    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderPlaceholderStatusImage(bool isDarkBar) {
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(20, 20)];
    [img lockFocusFlipped:NO];
    NSColor* fg = [isDarkBar ? [NSColor whiteColor] : [NSColor blackColor] colorWithAlphaComponent:0.6];
    DrawDeviceSilhouette(DeviceKind::Other, false, NSMakeRect(2, 2, 16, 16), fg, 0);
    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderMicStatusImage(int micState, bool isDarkBar) {
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(20, 20)];
    [img lockFocusFlipped:NO];
    NSColor* fg = isDarkBar ? [NSColor whiteColor] : [NSColor blackColor];
    NSColor* red = [NSColor colorWithSRGBRed:0.91 green:0.13 blue:0.19 alpha:1.0];
    NSColor* green = [NSColor colorWithSRGBRed:0.12 green:0.75 blue:0.35 alpha:1.0];
    wchar_t g = (micState > 0) ? 0xEC54 : 0xE720;
    NSColor* col = (micState > 0) ? red : (micState == 0) ? fg : [fg colorWithAlphaComponent:0.45];
    DrawDeviceSilhouette(DeviceKind::Microphone, false, NSMakeRect(2, 4, 16, 15), col, g);

    NSRect track = NSMakeRect(2, 1.5, 16, 2.2);
    [[fg colorWithAlphaComponent:0.20] setFill];
    [NSBezierPath fillRect:track];
    if (micState >= 0) {
        [(micState > 0 ? red : green) setFill];
        [NSBezierPath fillRect:track];
    }
    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderMixerStatusImage(bool present, int percent, bool muted, bool isDarkBar) {
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(20, 20)];
    [img lockFocusFlipped:NO];
    NSColor* fg = isDarkBar ? [NSColor whiteColor] : [NSColor blackColor];
    NSColor* red = [NSColor colorWithSRGBRed:0.91 green:0.13 blue:0.19 alpha:1.0];
    wchar_t glyph = !present ? 0xE767
                  : muted    ? 0xE74F
                  : (percent <= 0) ? 0xE992
                  : (percent < 34) ? 0xE993
                  : (percent < 67) ? 0xE994 : 0xE995;
    NSColor* col = !present ? [fg colorWithAlphaComponent:0.45] : muted ? red : fg;
    DrawDeviceSilhouette(DeviceKind::Other, false, NSMakeRect(2, 4, 16, 15), col, glyph);

    NSRect track = NSMakeRect(2, 1.5, 16, 2.2);
    [[fg colorWithAlphaComponent:0.20] setFill];
    [NSBezierPath fillRect:track];
    if (present && !muted && percent > 0) {
        [fg setFill];
        [NSBezierPath fillRect:NSMakeRect(2, 1.5, 16.0 * std::clamp(percent, 0, 100) / 100.0, 2.2)];
    } else if (present && muted) {
        [red setFill];
        [NSBezierPath fillRect:track];
    }
    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderNowPlayingStatusImage(const std::wstring& appName, bool playing, bool isDarkBar) {
    NSString* txt = appName.empty()
        ? (playing ? @"♫ ▶" : @"♫")
        : [NSString stringWithFormat:@"%@ %@", playing ? @"▶" : @"⏸", ToNS(appName)];
    if (txt.length > 18) txt = [[txt substringToIndex:17] stringByAppendingString:@"…"];
    NSDictionary* attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:11.5 weight:NSFontWeightMedium],
        NSForegroundColorAttributeName: isDarkBar ? [NSColor whiteColor] : [NSColor blackColor]
    };
    NSSize sz = [txt sizeWithAttributes:attrs];
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(std::ceil(sz.width) + 8, 22)];
    [img lockFocusFlipped:NO];
    [txt drawAtPoint:NSMakePoint(4, (22 - sz.height) * 0.5) withAttributes:attrs];
    [img unlockFocus];
    [img setTemplate:NO];
    return img;
}

NSImage* RenderMenuDeviceIcon(DeviceKind kind, bool bluetooth, bool isDarkMenu) {
    NSImage* img = [[NSImage alloc] initWithSize:NSMakeSize(16, 16)];
    [img lockFocusFlipped:NO];
    NSColor* fg = isDarkMenu ? [NSColor whiteColor] : [NSColor blackColor];
    DrawDeviceSilhouette(kind, bluetooth, NSMakeRect(1, 1, 14, 14), fg, 0);
    [img unlockFocus];
    [img setTemplate:YES];
    return img;
}

// ---- History Window API -------------------------------------------------------------------------

void ShowHistoryWindow(const std::wstring& key,
                       const std::wstring& displayName,
                       bool demo,
                       std::function<void(const std::wstring& key)> onOpenDashboard,
                       std::function<void()> onHistoryCleared) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        if (g_historyController) {
            [g_historyController close];
            g_historyController = nil;
        }
        g_historyController = [[HistoryWindowController alloc] initWithKey:key name:displayName demo:demo];
        g_historyController.onOpenDashboard = ^(const std::wstring& k) {
            if (onOpenDashboard) onOpenDashboard(k);
        };
        g_historyController.onHistoryCleared = ^{
            if (onHistoryCleared) onHistoryCleared();
        };
        [g_historyController showWindow:nil];
        [g_historyController.window makeKeyAndOrderFront:nil];
    }
}

void RefreshHistoryWindowIfOpen() {
    @autoreleasepool {
        if (g_historyController && g_historyController.window.visible) {
            [g_historyController reloadData];
        }
    }
}

void CloseHistoryWindow() {
    @autoreleasepool {
        if (g_historyController) {
            [g_historyController close];
            g_historyController = nil;
        }
    }
}

// ---- Dashboard Window API -----------------------------------------------------------------------

void ShowDashboardWindow(bool demo,
                         std::function<void(const std::wstring& key)> onShowHistory) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        if (!g_dashboardController) {
            g_dashboardController = [[DashboardWindowController alloc] initWithDemo:demo];
        }
        g_dashboardController.demo = demo;
        g_dashboardController.onShowHistory = ^(const std::wstring& k) {
            if (onShowHistory) onShowHistory(k);
        };
        [g_dashboardController showWindow:nil];
        [g_dashboardController.window makeKeyAndOrderFront:nil];
    }
}

void UpdateDashboardDevices(const std::vector<DeviceStatus>& devices,
                            const aliases::AliasMap& aliases) {
    @autoreleasepool {
        if (g_dashboardController) {
            [g_dashboardController updateDevices:devices aliases:aliases];
        }
    }
}

void SelectDashboardDevice(const std::wstring& key) {
    @autoreleasepool {
        if (g_dashboardController) {
            [g_dashboardController selectDeviceKey:key];
        }
    }
}

bool IsDashboardOpen() {
    return g_dashboardController != nil && g_dashboardController.window.visible;
}

void CloseDashboardWindow() {
    @autoreleasepool {
        if (g_dashboardController) {
            [g_dashboardController close];
            g_dashboardController = nil;
        }
    }
}

// ---- Floating Desktop Widget API ----------------------------------------------------------------

void SetFloatingWidgetCallbacks(std::function<void(int clickId, const std::wstring& key)> onClickItem,
                                std::function<void()> onOpenMenu,
                                std::function<void(int mediaAction)> onMediaAction) {
    g_floatClickCb = std::move(onClickItem);
    g_floatMenuCb = std::move(onOpenMenu);
    g_floatMediaCb = std::move(onMediaAction);
}

void ShowFloatingWidget(bool show) {
    @autoreleasepool {
        if (!show) {
            if (g_hoverCard) [g_hoverCard orderOut:nil];
            if (g_floatingPanel) [g_floatingPanel orderOut:nil];
            return;
        }
        if (!g_floatingPanel) {
            NSScreen* mainScr = [NSScreen mainScreen];
            NSRect vis = mainScr ? mainScr.visibleFrame : NSMakeRect(0, 0, 1280, 800);
            int x = macos_prefs::HasKey("FloatingWidgetX") ? macos_prefs::GetInt("FloatingWidgetX", 40)
                                                           : (int)(NSMaxX(vis) - 240);
            int y = macos_prefs::HasKey("FloatingWidgetY") ? macos_prefs::GetInt("FloatingWidgetY", 40)
                                                           : (int)(NSMinY(vis) + 24);
            g_floatingPanel = [[FloatingWidgetPanel alloc] initWithContentRect:NSMakeRect(x, y, 200, 34)
                                                                     styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                                       backing:NSBackingStoreBuffered
                                                                         defer:NO];
            g_floatingPanel.opaque = NO;
            g_floatingPanel.backgroundColor = [NSColor clearColor];
            g_floatingPanel.level = NSFloatingWindowLevel;
            g_floatingPanel.hasShadow = YES;
            g_floatingPanel.movableByWindowBackground = YES;
            g_floatingPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;

            NSVisualEffectView* fx = [[NSVisualEffectView alloc] initWithFrame:g_floatingPanel.contentView.bounds];
            fx.material = NSVisualEffectMaterialHUDWindow;
            fx.state = NSVisualEffectStateActive;
            fx.wantsLayer = YES;
            fx.layer.cornerRadius = 10;
            fx.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            [g_floatingPanel.contentView addSubview:fx];

            g_floatingView = [[FloatingWidgetView alloc] initWithFrame:fx.bounds];
            g_floatingView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            g_floatingView.onClickItem = ^(int cid, const std::wstring& k) {
                if (g_floatClickCb) g_floatClickCb(cid, k);
            };
            g_floatingView.onRightClick = ^{
                if (g_floatMenuCb) g_floatMenuCb();
            };
            g_floatingView.onMediaAction = ^(int act) {
                if (g_floatMediaCb) g_floatMediaCb(act);
            };
            g_floatingView.onHoverItem = ^(NSInteger idx, NSRect scrRect) {
                if (idx < 0 || (size_t)idx >= g_floatingItems.size()) return;
                const auto& it = g_floatingItems[(size_t)idx];
                if (!g_hoverCard) g_hoverCard = [[FloatingHoverCardPanel alloc] init];
                g_hoverCard.nameLabel.stringValue = ToNS(it.name);
                std::wstring pctPart = it.percent >= 0 ? (std::to_wstring(it.percent) + L"%") : L"—";
                std::wstring st = it.status.empty() ? pctPart : (pctPart + L"  •  " + it.status);
                g_hoverCard.statusLabel.stringValue = ToNS(st);
                std::wstring info;
                for (size_t k = 0; k < it.info.size(); ++k) {
                    if (k > 0) info += L"\n";
                    info += it.info[k];
                }
                g_hoverCard.infoLabel.stringValue = ToNS(info);
                BOOL showChart = g_floatingHoverChart && it.trend.size() >= 2;
                g_hoverCard.chartView.hidden = !showChart;
                if (showChart) [g_hoverCard.chartView setTrend:it.trend];
                CGFloat cardH = showChart ? 150 : 96;
                CGFloat cardX = std::max<CGFloat>(8, NSMidX(scrRect) - 130);
                CGFloat cardY = NSMaxY(scrRect) + 8;
                NSScreen* scr = g_floatingPanel.screen ? g_floatingPanel.screen : [NSScreen mainScreen];
                if (scr && cardY + cardH > NSMaxY(scr.visibleFrame)) {
                    cardY = NSMinY(scrRect) - cardH - 8;
                }
                [g_hoverCard setFrame:NSMakeRect(cardX, cardY, 260, cardH) display:YES];
                [g_hoverCard orderFrontRegardless];
            };
            g_floatingView.onHoverExit = ^{
                if (g_hoverCard) [g_hoverCard orderOut:nil];
            };
            [fx addSubview:g_floatingView];
        }
        [g_floatingPanel orderFrontRegardless];
    }
}

bool IsFloatingWidgetVisible() {
    return g_floatingPanel != nil && g_floatingPanel.visible;
}

void UpdateFloatingWidget(const std::vector<StripItem>& items,
                          StripStyle style,
                          bool showPercentSign,
                          bool connectionIcons,
                          bool animateCharging,
                          int animPhase,
                          bool brandColors,
                          bool hoverChart,
                          bool showNowPlaying,
                          const std::wstring& nowPlayingApp,
                          bool nowPlayingPlaying) {
    @autoreleasepool {
        g_floatingItems = items;
        g_floatingHoverChart = hoverChart;
        if (!g_floatingPanel || !g_floatingView) return;
        [g_floatingView updateItems:items
                              style:style
                    showPercentSign:showPercentSign
                    connectionIcons:connectionIcons
                    animateCharging:animateCharging
                          animPhase:animPhase
                        brandColors:brandColors
                     showNowPlaying:showNowPlaying
                      nowPlayingApp:nowPlayingApp
                  nowPlayingPlaying:nowPlayingPlaying];
        NSSize sz = [g_floatingView intrinsicSize];
        NSRect f = g_floatingPanel.frame;
        if (std::fabs(f.size.width - sz.width) > 1.0 || std::fabs(f.size.height - sz.height) > 1.0) {
            f.size = sz;
            [g_floatingPanel setFrame:f display:YES];
        }
    }
}

// ---- Volume Mixer Popover / Window API ----------------------------------------------------------

void ShowVolumeMixer(NSStatusItem* anchorItem) {
    @autoreleasepool {
        if (!g_mixerVC) g_mixerVC = [[VolumeMixerViewController alloc] init];
        [g_mixerVC reloadData];

        if (anchorItem && anchorItem.button) {
            if (!g_mixerPopover) {
                g_mixerPopover = [[NSPopover alloc] init];
                g_mixerPopover.behavior = NSPopoverBehaviorTransient;
                g_mixerPopover.contentViewController = g_mixerVC;
                g_mixerPopover.contentSize = NSMakeSize(340, 360);
            }
            [g_mixerPopover showRelativeToRect:anchorItem.button.bounds
                                        ofView:anchorItem.button
                                 preferredEdge:NSRectEdgeMinY];
            return;
        }

        [NSApp activateIgnoringOtherApps:YES];
        if (!g_mixerPanel) {
            g_mixerPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 340, 360)
                                                      styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskUtilityWindow
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
            g_mixerPanel.title = ToNS(T(L"Volume mixer"));
            g_mixerPanel.contentViewController = g_mixerVC;
            [g_mixerPanel center];
        }
        [g_mixerPanel makeKeyAndOrderFront:nil];
    }
}

void ToggleVolumeMixer(NSStatusItem* anchorItem) {
    @autoreleasepool {
        if (g_mixerPopover && g_mixerPopover.shown) {
            [g_mixerPopover performClose:nil];
            return;
        }
        if (g_mixerPanel && g_mixerPanel.visible) {
            [g_mixerPanel orderOut:nil];
            return;
        }
        ShowVolumeMixer(anchorItem);
    }
}

void ToggleVolumeMixerStandalone() {
    ToggleVolumeMixer(nil);
}

void CloseVolumeMixer() {
    @autoreleasepool {
        if (g_mixerPopover && g_mixerPopover.shown) [g_mixerPopover performClose:nil];
        if (g_mixerPanel) [g_mixerPanel orderOut:nil];
    }
}

void RefreshVolumeMixerIfOpen() {
    @autoreleasepool {
        BOOL open = (g_mixerPopover && g_mixerPopover.shown) || (g_mixerPanel && g_mixerPanel.visible);
        if (open && g_mixerVC) [g_mixerVC reloadData];
    }
}

// ---- Modal Dialogs ------------------------------------------------------------------------------

bool PromptRenameDevice(const std::wstring& currentName,
                        const std::wstring& originalName,
                        std::wstring& outName) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        RenameController* ctrl = [[RenameController alloc] init];
        ctrl.originalName = ToNS(originalName);

        NSView* acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 340, 68)];
        ctrl.inputField = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 38, 250, 24)];
        ctrl.inputField.stringValue = ToNS(currentName);
        ctrl.inputField.delegate = ctrl;
        [acc addSubview:ctrl.inputField];

        NSButton* resetBtn = [NSButton buttonWithTitle:ToNS(T(L"Reset")) target:ctrl action:@selector(resetClicked:)];
        resetBtn.bezelStyle = NSBezelStyleRounded;
        resetBtn.frame = NSMakeRect(258, 36, 82, 28);
        [acc addSubview:resetBtn];

        ctrl.previewLabel = [NSTextField labelWithString:[NSString stringWithFormat:@"%@ %@",
                                                          ToNS(T(L"Preview:")), ToNS(currentName)]];
        ctrl.previewLabel.font = [NSFont systemFontOfSize:11];
        ctrl.previewLabel.textColor = [NSColor secondaryLabelColor];
        ctrl.previewLabel.frame = NSMakeRect(0, 10, 340, 18);
        [acc addSubview:ctrl.previewLabel];

        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = ToNS(T(L"Rename device"));
        alert.informativeText = ToNS(T(L"Device display name:"));
        alert.accessoryView = acc;
        [alert addButtonWithTitle:ToNS(T(L"Save"))];
        [alert addButtonWithTitle:ToNS(T(L"Cancel"))];
        [alert.window setInitialFirstResponder:ctrl.inputField];

        for (;;) {
            NSModalResponse resp = [alert runModal];
            if (resp != NSAlertFirstButtonReturn) return false;
            std::wstring candidate = aliases::Trim(FromNS(ctrl.inputField.stringValue));
            if (aliases::ValidName(candidate)) {
                outName = candidate;
                return true;
            }
            NSAlert* err = [[NSAlert alloc] init];
            err.messageText = ToNS(T(L"Rename device"));
            err.informativeText = ToNS(T(L"Enter a name (1-64 characters)."));
            [err runModal];
        }
    }
}

bool PromptCustomOffset(int currentValue,
                        int minValue,
                        int maxValue,
                        const std::wstring& title,
                        const std::wstring& prompt,
                        int& outValue) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        NSView* acc = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 34)];
        NSTextField* field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 160, 24)];
        field.stringValue = [NSString stringWithFormat:@"%d", currentValue];
        [acc addSubview:field];

        NSStepper* stepper = [[NSStepper alloc] initWithFrame:NSMakeRect(168, 3, 20, 26)];
        stepper.minValue = minValue;
        stepper.maxValue = maxValue;
        stepper.integerValue = std::clamp(currentValue, minValue, maxValue);
        stepper.target = field;
        stepper.action = @selector(takeIntegerValueFrom:);
        [acc addSubview:stepper];

        NSAlert* alert = [[NSAlert alloc] init];
        alert.messageText = ToNS(title);
        alert.informativeText = ToNS(prompt);
        alert.accessoryView = acc;
        [alert addButtonWithTitle:ToNS(T(L"Save"))];
        [alert addButtonWithTitle:ToNS(T(L"Cancel"))];
        [alert.window setInitialFirstResponder:field];

        for (;;) {
            if ([alert runModal] != NSAlertFirstButtonReturn) return false;
            std::wstring raw = FromNS(field.stringValue);
            wchar_t* end = nullptr;
            long val = std::wcstol(raw.c_str(), &end, 10);
            while (end && *end == L' ') ++end;
            if (!raw.empty() && end && *end == 0 && val >= minValue && val <= maxValue) {
                outValue = (int)val;
                return true;
            }
            NSAlert* err = [[NSAlert alloc] init];
            err.messageText = ToNS(title);
            err.informativeText = ToNS(TF(L"Enter a whole number from {min} to {max}.", {
                { L"min", std::to_wstring(minValue) },
                { L"max", std::to_wstring(maxValue) }
            }));
            [err runModal];
        }
    }
}

// ---- Request Support & Report Bug Windows -------------------------------------------------------

void ShowRequestSupportWindow() {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        if (!g_supportController) {
            g_supportController = [[ReportWindowController alloc] initSupport];
        }
        [g_supportController showWindow:nil];
        [g_supportController.window makeKeyAndOrderFront:nil];
    }
}

void ShowReportBugWindow(const std::vector<DeviceStatus>& devices,
                         const std::vector<std::wstring>& unsupportedNames) {
    @autoreleasepool {
        [NSApp activateIgnoringOtherApps:YES];
        if (g_bugController) [g_bugController close];
        g_bugController = [[ReportWindowController alloc] initBugWithDevices:devices unsupported:unsupportedNames];
        [g_bugController showWindow:nil];
        [g_bugController.window makeKeyAndOrderFront:nil];
    }
}

void CloseAllWindows() {
    CloseHistoryWindow();
    CloseDashboardWindow();
    CloseVolumeMixer();
    ShowFloatingWidget(false);
    @autoreleasepool {
        if (g_supportController) { [g_supportController close]; g_supportController = nil; }
        if (g_bugController) { [g_bugController close]; g_bugController = nil; }
    }
}

}  // namespace ui_macos

#endif  // __APPLE__

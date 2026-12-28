// Exercise the private coverage mask without depending on a particular Windows font version.
#include "../src/krispy_ui.cpp"
#include <cassert>

int main() {
    using namespace kui;
    // A one-sample stroke has the same coverage in either direction, even on a padded bitmap.
    constexpr int n = kTextScale, stride = n + 3;
    static_assert(n > 1);
    for (int offset = 0; offset < n; ++offset) {
        std::uint32_t row[n * stride]{}, column[n * stride]{};
        for (int i = 0; i < n; ++i) {
            row[offset * stride + i] = column[i * stride + offset] = 0x00ffffff;
            row[i * stride + n] = column[i * stride + n] = 0x00ffffff;
        }
        assert(TextCoverage(row, stride) == (255 + n / 2) / n);
        assert(TextCoverage(column, stride) == TextCoverage(row, stride));
    }

    for (float scale : { 1.0f, 1.25f, 1.5f, 2.0f }) {
        Canvas c(640, 160, scale);
        c.Clear(0);
        const std::wstring label = L"2.4 GHz \u63a5\u6536\u5668";
        const float width = c.Width(label, 12, 400);
        assert(width > 0 && c.Text(label, 8, 4, width, 20, 12, 400, X(0xffffff)) == width);
        assert(c.Text(label, 8, 28, width / 2, 20, 12, 400, X(0xffffff)) < width);
        assert(std::any_of(c.px, c.px + c.w * c.h, [](std::uint32_t v) { return (v >> 24) > 0 && (v >> 24) < 255; }));

        const Ink digits = DrawInk(L"78", c.P(40), 700, true, 2, -0.8f * scale);
        assert(digits.ascent > 2 && digits.ascent < digits.h);
        assert(std::any_of(digits.a.begin(), digits.a.end(), [](unsigned char a) { return a != 0; }));
        Trim();
    }
}

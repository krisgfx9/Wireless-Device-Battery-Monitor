#pragma once
// Pure C++17 parser for `system_profiler SPBluetoothDataType -json` output on macOS.
// Kept free of Foundation/Objective-C dependencies so it compiles in portable unit tests.
#include <cctype>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cwctype>
#include <string>
#include <vector>

#include "../devices.h"
#include "../drivers/battery_sanity.h"
#include "../platform_compat.h"

namespace bt_profiler {

struct SpBtDevice {
    std::wstring name;
    uint64_t addr = 0;
    std::wstring addrHexLower;
    uint16_t vid = 0;
    uint16_t pid = 0;
    std::wstring minorType;
    int single = -1;
    int left = -1;
    int right = -1;
    int casePct = -1;

    bool HasAnyBattery() const {
        return single >= 0 || left >= 0 || right >= 0 || casePct >= 0;
    }
};

struct SanitizedBtBattery {
    int single = -1;
    int left = -1;
    int right = -1;
    int casePct = -1;

    bool HasDual() const { return left >= 0 || right >= 0 || casePct >= 0; }
    bool HasAny() const { return single >= 0 || HasDual(); }
};

inline SanitizedBtBattery SanitizeGenericLevels(int single, int left, int right, int casePct,
                                                bool charging = false) {
    SanitizedBtBattery out;
    out.single = battery_sanity::GenericLevel(single, charging);
    out.left = battery_sanity::GenericLevel(left, charging);
    out.right = battery_sanity::GenericLevel(right, charging);
    out.casePct = battery_sanity::GenericLevel(casePct, charging);
    return out;
}

inline std::wstring FormatMacLower(uint64_t addr) {
    if (!addr) return {};
    wchar_t buf[20];
    std::swprintf(buf, 20, L"%012llx", static_cast<unsigned long long>(addr & 0xFFFFFFFFFFFFULL));
    return buf;
}

inline uint64_t ParseMacAddress(const std::string& s) {
    uint64_t val = 0;
    int digits = 0;
    for (unsigned char ch : s) {
        if (std::isxdigit(ch)) {
            int nib = (ch >= '0' && ch <= '9')   ? (ch - '0')
                      : (ch >= 'A' && ch <= 'F') ? (ch - 'A' + 10)
                                                 : (ch - 'a' + 10);
            val = (val << 4) | static_cast<uint64_t>(nib);
            ++digits;
            if (digits > 12) return 0;
        } else if (ch == ':' || ch == '-' || std::isspace(ch)) {
            continue;
        } else {
            return 0;
        }
    }
    return digits == 12 ? (val & 0xFFFFFFFFFFFFULL) : 0;
}

inline int ParsePercentValue(const std::string& s) {
    size_t i = 0;
    size_t n = s.size();
    while (i < n && std::isspace(static_cast<unsigned char>(s[i]))) ++i;
    if (i >= n || s[i] == '-') return -1;

    int val = 0;
    bool hasDigit = false;
    while (i < n && std::isdigit(static_cast<unsigned char>(s[i]))) {
        hasDigit = true;
        val = val * 10 + (s[i] - '0');
        if (val > 100) return -1;
        ++i;
    }
    if (!hasDigit) return -1;

    while (i < n && std::isspace(static_cast<unsigned char>(s[i]))) ++i;
    if (i < n && s[i] == '%') {
        ++i;
        while (i < n && std::isspace(static_cast<unsigned char>(s[i]))) ++i;
    }
    if (i != n) return -1;
    return val;
}

inline uint16_t ParseHexOrDecU16(const std::string& s) {
    size_t i = 0;
    size_t n = s.size();
    while (i < n && std::isspace(static_cast<unsigned char>(s[i]))) ++i;
    while (n > i && std::isspace(static_cast<unsigned char>(s[n - 1]))) --n;
    if (i >= n) return 0;

    bool isHex = false;
    if (i + 2 <= n && s[i] == '0' && (s[i + 1] == 'x' || s[i + 1] == 'X')) {
        isHex = true;
        i += 2;
        if (i >= n) return 0;
    }

    unsigned long val = 0;
    for (; i < n; ++i) {
        unsigned char ch = static_cast<unsigned char>(s[i]);
        unsigned int digit = 0;
        if (ch >= '0' && ch <= '9') {
            digit = static_cast<unsigned int>(ch - '0');
        } else if (isHex && ch >= 'a' && ch <= 'f') {
            digit = static_cast<unsigned int>(ch - 'a' + 10);
        } else if (isHex && ch >= 'A' && ch <= 'F') {
            digit = static_cast<unsigned int>(ch - 'A' + 10);
        } else {
            return 0;
        }
        val = val * (isHex ? 16UL : 10UL) + digit;
        if (val > 0xFFFFUL) return 0;
    }
    return static_cast<uint16_t>(val);
}

inline DeviceKind MapMinorType(const std::wstring& minorType) {
    std::wstring low = minorType;
    for (auto& ch : low) ch = static_cast<wchar_t>(std::towlower(ch));
    auto has = [&](const wchar_t* needle) { return low.find(needle) != std::wstring::npos; };

    if (has(L"microphone") || has(L"microfone")) return DeviceKind::Microphone;
    if (has(L"speaker") || has(L"loudspeaker") || has(L"hifi") || has(L"alto-falante")) {
        return DeviceKind::Speaker;
    }
    if (has(L"headphone") || has(L"headset") || has(L"earbud") || has(L"hands-free") ||
        has(L"handsfree") || has(L"auscultador")) {
        return DeviceKind::Headset;
    }
    if (has(L"phone") || has(L"cellular") || has(L"telefone")) return DeviceKind::Phone;
    if (has(L"fone") || has(L"audio")) return DeviceKind::Headset;
    if (has(L"mouse") || has(L"trackpad") || has(L"pointing") || has(L"digitizer") ||
        has(L"rato")) {
        return DeviceKind::Mouse;
    }
    if (has(L"keyboard") || has(L"teclado")) return DeviceKind::Keyboard;
    if (has(L"gamepad") || has(L"joystick") || has(L"controller") || has(L"controle") ||
        has(L"comando")) {
        return DeviceKind::Gamepad;
    }
    return DeviceKind::Other;
}

namespace detail {

class JsonCursor {
public:
    static constexpr int kMaxDepth = 64;

    explicit JsonCursor(const std::string& input) : s_(input) {}

    void SkipWs() {
        while (pos_ < s_.size()) {
            char c = s_[pos_];
            if (c == ' ' || c == '\t' || c == '\r' || c == '\n') ++pos_;
            else break;
        }
    }

    char Peek() const {
        return pos_ < s_.size() ? s_[pos_] : '\0';
    }

    bool Consume(char expected) {
        SkipWs();
        if (pos_ < s_.size() && s_[pos_] == expected) {
            ++pos_;
            return true;
        }
        return false;
    }

    bool AtEnd() {
        SkipWs();
        return pos_ >= s_.size();
    }

    bool ParseString(std::string& out) {
        SkipWs();
        if (pos_ >= s_.size() || s_[pos_] != '"') return false;
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            unsigned char ch = static_cast<unsigned char>(s_[pos_++]);
            if (ch == '"') return true;
            if (ch < 0x20) return false;
            if (ch != '\\') {
                out.push_back(static_cast<char>(ch));
                continue;
            }
            if (pos_ >= s_.size()) return false;
            char esc = s_[pos_++];
            switch (esc) {
                case '"': out.push_back('"'); break;
                case '\\': out.push_back('\\'); break;
                case '/': out.push_back('/'); break;
                case 'b': out.push_back('\b'); break;
                case 'f': out.push_back('\f'); break;
                case 'n': out.push_back('\n'); break;
                case 'r': out.push_back('\r'); break;
                case 't': out.push_back('\t'); break;
                case 'u': {
                    uint32_t hi = 0;
                    if (!ParseHex4(hi)) return false;
                    uint32_t cp = hi;
                    if (hi >= 0xD800 && hi <= 0xDBFF) {
                        if (pos_ + 6 > s_.size() || s_[pos_] != '\\' || s_[pos_ + 1] != 'u') {
                            return false;
                        }
                        pos_ += 2;
                        uint32_t lo = 0;
                        if (!ParseHex4(lo) || lo < 0xDC00 || lo > 0xDFFF) return false;
                        cp = 0x10000U + (((hi - 0xD800U) << 10) | (lo - 0xDC00U));
                    } else if (hi >= 0xDC00 && hi <= 0xDFFF) {
                        return false;
                    }
                    AppendUtf8(out, cp);
                    break;
                }
                default:
                    return false;
            }
        }
        return false;
    }

    // Parses a JSON string or JSON number as its raw string form.
    // Returns false on syntax error. Sets `hasScalar` to false for null/bool/object/array (after skipping them).
    bool ParseScalarOrSkip(std::string& out, bool& hasScalar, int depth) {
        if (depth > kMaxDepth) return false;
        SkipWs();
        hasScalar = false;
        out.clear();
        char c = Peek();
        if (c == '"') {
            if (!ParseString(out)) return false;
            hasScalar = true;
            return true;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            if (!ParseNumberToken(out)) return false;
            hasScalar = true;
            return true;
        }
        return SkipValue(depth);
    }

    bool SkipValue(int depth) {
        if (depth > kMaxDepth) return false;
        SkipWs();
        char c = Peek();
        if (c == '"') {
            std::string dummy;
            return ParseString(dummy);
        }
        if (c == '{') {
            ++pos_;
            SkipWs();
            if (Consume('}')) return true;
            while (true) {
                std::string key;
                if (!ParseString(key)) return false;
                if (!Consume(':')) return false;
                if (!SkipValue(depth + 1)) return false;
                SkipWs();
                if (Consume(',')) continue;
                return Consume('}');
            }
        }
        if (c == '[') {
            ++pos_;
            SkipWs();
            if (Consume(']')) return true;
            while (true) {
                if (!SkipValue(depth + 1)) return false;
                SkipWs();
                if (Consume(',')) continue;
                return Consume(']');
            }
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            std::string dummy;
            return ParseNumberToken(dummy);
        }
        if (MatchLiteral("true") || MatchLiteral("false") || MatchLiteral("null")) {
            return true;
        }
        return false;
    }

private:
    bool ParseHex4(uint32_t& out) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t val = 0;
        for (int i = 0; i < 4; ++i) {
            unsigned char ch = static_cast<unsigned char>(s_[pos_++]);
            uint32_t nib = 0;
            if (ch >= '0' && ch <= '9') nib = static_cast<uint32_t>(ch - '0');
            else if (ch >= 'a' && ch <= 'f') nib = static_cast<uint32_t>(ch - 'a' + 10);
            else if (ch >= 'A' && ch <= 'F') nib = static_cast<uint32_t>(ch - 'A' + 10);
            else return false;
            val = (val << 4) | nib;
        }
        out = val;
        return true;
    }

    static void AppendUtf8(std::string& out, uint32_t cp) {
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        }
    }

    bool MatchLiteral(const char* lit) {
        size_t len = std::strlen(lit);
        if (pos_ + len <= s_.size() && s_.compare(pos_, len, lit) == 0) {
            pos_ += len;
            return true;
        }
        return false;
    }

    bool ParseNumberToken(std::string& out) {
        size_t start = pos_;
        if (pos_ < s_.size() && s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size()) return false;
        if (s_[pos_] == '0') {
            ++pos_;
        } else if (s_[pos_] >= '1' && s_[pos_] <= '9') {
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        } else {
            return false;
        }
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return false;
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || s_[pos_] < '0' || s_[pos_] > '9') return false;
            while (pos_ < s_.size() && s_[pos_] >= '0' && s_[pos_] <= '9') ++pos_;
        }
        out.assign(s_, start, pos_ - start);
        return true;
    }

    const std::string& s_;
    size_t pos_ = 0;
};

inline bool ParseDeviceProps(JsonCursor& cur, SpBtDevice& dev, int depth) {
    if (depth > JsonCursor::kMaxDepth) return false;
    if (!cur.Consume('{')) return false;
    if (cur.Consume('}')) return true;

    int fallbackSingle = -1;
    while (true) {
        std::string key;
        if (!cur.ParseString(key)) return false;
        if (!cur.Consume(':')) return false;

        std::string val;
        bool hasScalar = false;
        if (!cur.ParseScalarOrSkip(val, hasScalar, depth + 1)) return false;

        if (hasScalar) {
            if (key == "device_address") {
                uint64_t addr = ParseMacAddress(val);
                if (addr) {
                    dev.addr = addr;
                    dev.addrHexLower = FormatMacLower(addr);
                }
            } else if (key == "device_vendorID") {
                dev.vid = ParseHexOrDecU16(val);
            } else if (key == "device_productID") {
                dev.pid = ParseHexOrDecU16(val);
            } else if (key == "device_minorType") {
                dev.minorType = Utf8ToWide(val);
            } else if (key == "device_batteryLevelMain") {
                int pct = ParsePercentValue(val);
                if (pct >= 0) dev.single = pct;
            } else if (key == "device_batteryLevel" || key == "device_batteryLevelCombined") {
                int pct = ParsePercentValue(val);
                if (pct >= 0 && fallbackSingle < 0) fallbackSingle = pct;
            } else if (key == "device_batteryLevelLeft") {
                int pct = ParsePercentValue(val);
                if (pct >= 0) dev.left = pct;
            } else if (key == "device_batteryLevelRight") {
                int pct = ParsePercentValue(val);
                if (pct >= 0) dev.right = pct;
            } else if (key == "device_batteryLevelCase") {
                int pct = ParsePercentValue(val);
                if (pct >= 0) dev.casePct = pct;
            }
        }

        if (cur.Consume(',')) continue;
        if (!cur.Consume('}')) return false;
        break;
    }

    if (dev.single < 0 && fallbackSingle >= 0) {
        dev.single = fallbackSingle;
    }
    return true;
}

inline bool ParseDeviceMapObject(JsonCursor& cur, std::vector<SpBtDevice>& out, int depth) {
    if (depth > JsonCursor::kMaxDepth) return false;
    if (!cur.Consume('{')) return false;
    if (cur.Consume('}')) return true;

    while (true) {
        std::string devName;
        if (!cur.ParseString(devName)) return false;
        if (!cur.Consume(':')) return false;

        cur.SkipWs();
        if (cur.Peek() == '{') {
            SpBtDevice dev;
            dev.name = Utf8ToWide(devName);
            if (!ParseDeviceProps(cur, dev, depth + 1)) return false;
            out.push_back(std::move(dev));
        } else {
            if (!cur.SkipValue(depth + 1)) return false;
        }

        if (cur.Consume(',')) continue;
        return cur.Consume('}');
    }
}

inline bool ParseConnectedField(JsonCursor& cur, std::vector<SpBtDevice>& out, int depth) {
    if (depth > JsonCursor::kMaxDepth) return false;
    cur.SkipWs();
    char c = cur.Peek();
    if (c == '[') {
        if (!cur.Consume('[')) return false;
        if (cur.Consume(']')) return true;
        while (true) {
            cur.SkipWs();
            if (cur.Peek() == '{') {
                if (!ParseDeviceMapObject(cur, out, depth + 1)) return false;
            } else {
                if (!cur.SkipValue(depth + 1)) return false;
            }
            if (cur.Consume(',')) continue;
            return cur.Consume(']');
        }
    }
    if (c == '{') {
        return ParseDeviceMapObject(cur, out, depth + 1);
    }
    return cur.SkipValue(depth + 1);
}

}  // namespace detail

inline std::vector<SpBtDevice> ParseSpBluetoothJson(const std::string& json) {
    std::vector<SpBtDevice> out;
    detail::JsonCursor cur(json);
    if (!cur.Consume('{')) return {};
    if (cur.Consume('}')) return {};

    while (true) {
        std::string topKey;
        if (!cur.ParseString(topKey)) return {};
        if (!cur.Consume(':')) return {};

        if (topKey == "SPBluetoothDataType") {
            cur.SkipWs();
            if (cur.Peek() == '[') {
                if (!cur.Consume('[')) return {};
                if (!cur.Consume(']')) {
                    while (true) {
                        cur.SkipWs();
                        if (cur.Peek() == '{') {
                            if (!cur.Consume('{')) return {};
                            if (!cur.Consume('}')) {
                                while (true) {
                                    std::string entryKey;
                                    if (!cur.ParseString(entryKey)) return {};
                                    if (!cur.Consume(':')) return {};
                                    if (entryKey == "device_connected") {
                                        if (!detail::ParseConnectedField(cur, out, 3)) return {};
                                    } else {
                                        if (!cur.SkipValue(3)) return {};
                                    }
                                    if (cur.Consume(',')) continue;
                                    if (!cur.Consume('}')) return {};
                                    break;
                                }
                            }
                        } else {
                            if (!cur.SkipValue(2)) return {};
                        }
                        if (cur.Consume(',')) continue;
                        if (!cur.Consume(']')) return {};
                        break;
                    }
                }
            } else {
                if (!cur.SkipValue(1)) return {};
            }
        } else {
            if (!cur.SkipValue(1)) return {};
        }

        if (cur.Consume(',')) continue;
        if (!cur.Consume('}')) return {};
        break;
    }

    if (!cur.AtEnd()) return {};
    return out;
}

}  // namespace bt_profiler

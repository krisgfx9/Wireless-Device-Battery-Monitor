#include "status_json.h"
#include "power_json.h"

#ifdef _WIN32
#include <windows.h>
#else
#include "platform_compat.h"
#include <atomic>
#include <cerrno>
#include <cstdint>
#include <ctime>
#include <fcntl.h>
#include <fstream>
#include <sys/stat.h>
#include <unistd.h>
#endif

#include <cstdio>

namespace {

std::string Utf8(const std::wstring& text) {
#ifdef _WIN32
    if (text.empty()) return {};
    int n = WideCharToMultiByte(CP_UTF8, 0, text.c_str(), (int)text.size(), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return {};
    std::string out((size_t)n, '\0');
    WideCharToMultiByte(CP_UTF8, 0, text.c_str(), (int)text.size(), out.data(), n, nullptr, nullptr);
    return out;
#else
    return WideToUtf8(text);
#endif
}

#ifndef _WIN32
void EnsureDirRecursive(const std::string& dir) {
    if (dir.empty()) return;
    std::string cur;
    size_t pos = 0;
    if (dir[0] == '/') {
        cur = "/";
        pos = 1;
    }
    while (pos < dir.size()) {
        size_t slash = dir.find('/', pos);
        std::string part = slash == std::string::npos ? dir.substr(pos) : dir.substr(pos, slash - pos);
        if (!part.empty()) {
            if (!cur.empty() && cur.back() != '/') cur += '/';
            cur += part;
            ::mkdir(cur.c_str(), 0755);
        }
        if (slash == std::string::npos) break;
        pos = slash + 1;
    }
}

std::string TrimTrailingSlash(std::string s) {
    while (s.size() > 1 && s.back() == '/') s.pop_back();
    return s;
}
#endif

std::string Quoted(const std::string& utf8) {
    std::string out;
    out.reserve(utf8.size() + 2);
    out.push_back('"');
    for (unsigned char c : utf8) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[7];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", c);
                    out += buf;
                } else {
                    out.push_back((char)c);  // UTF-8 bytes pass through as they are
                }
        }
    }
    out.push_back('"');
    return out;
}

const char* Bool(bool v) { return v ? "true" : "false"; }

}  // namespace

const char* KindId(DeviceKind kind) {
    switch (kind) {
        case DeviceKind::Headset:  return "headset";
        case DeviceKind::Mouse:    return "mouse";
        case DeviceKind::Touchpad: return "touchpad";
        case DeviceKind::Keyboard: return "keyboard";
        case DeviceKind::Gamepad:  return "gamepad";
        case DeviceKind::Phone:    return "phone";
        default:                   return "other";
    }
}

std::string JsonQuote(const std::wstring& text) { return Quoted(Utf8(text)); }

std::string BuildStatusJson(const std::vector<StatusDevice>& devices, const std::string& source,
                            int lowThreshold, const std::string& updated) {
    std::string out;
    out += "{\n";
    out += "  \"version\": 1,\n";
    out += "  \"updated\": " + Quoted(updated) + ",\n";
    out += "  \"source\": " + Quoted(source) + ",\n";
    out += "  \"devices\": [";
    for (size_t i = 0; i < devices.size(); i++) {
        const StatusDevice& d = devices[i];
        StatusDevice resolved = d;
        if (d.view) {
            resolved.percent = d.view->percent;
            resolved.asleep = d.view->reason == battery_state::Reason::SleepReported;
            resolved.charging = d.view->state == battery_state::State::Current &&
                                d.view->live && d.view->charging;
            resolved.full = d.view->state == battery_state::State::Current &&
                            d.view->live && d.view->full;
            if (!d.receiverBound) resolved.charging = d.view->charging;
        }
        const bool current = !d.view ||
            (d.view->state == battery_state::State::Current && d.view->live);
        const bool usable = current || (!d.receiverBound && d.connected);
        int shown = d.view ? d.view->percent : (d.percent >= 0 ? d.percent : d.lastPct);
        out += i ? ",\n    {" : "\n    {";
        out += "\"key\": " + JsonQuote(d.key);
        out += ", \"name\": " + JsonQuote(d.name);
        out += ", \"kind\": \"" + std::string(KindId(d.kind)) + "\"";
        out += ", \"via\": " + JsonQuote(d.via);
        out += ", \"percent\": " + std::to_string(shown);
        out += std::string(", \"live\": ") + Bool(d.view ? current : d.percent >= 0);
        out += std::string(", \"charging\": ") + Bool(usable && power_json::Charging(resolved));
        out += std::string(", \"asleep\": ") + Bool(resolved.asleep);
        out += std::string(", \"connected\": ") + Bool(d.connected);
        bool low = usable && !resolved.charging && shown >= 0 && shown <= lowThreshold;
        if (d.batteryBand != BatteryBand::Unreported)
            low = low && power_json::Fresh(resolved) && resolved.chargeKnown && !resolved.full;
        out += std::string(", \"low\": ") + Bool(low);
        if (current) out += power_json::Fields(resolved, " ");
        out += ", \"levelText\": " + JsonQuote(d.levelText);
        out += ", \"detail\": " + JsonQuote(d.detail);
        out += ", \"millivolts\": " + std::to_string(d.millivolts);
        if (d.view) {
            out += ", \"state\": " + Quoted(battery_state::StateId(d.view->state));
            out += ", \"reason\": " + Quoted(battery_state::ReasonId(d.view->reason));
            out += ", \"last_reading_at\": " +
                   (d.view->readingUtc.empty() ? std::string("null") : Quoted(d.view->readingUtc));
            out += ", \"reading_age_seconds\": " +
                   (d.view->readingTick == 0 ? std::string("null") : std::to_string(d.readingAgeSeconds));
        }
        out += "}";
    }
    if (!devices.empty()) out += "\n  ";
    out += "]\n}\n";
    return out;
}

std::string IsoTimestampNow() {
#ifdef _WIN32
    SYSTEMTIME t;
    GetSystemTime(&t);  // UTC
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04u-%02u-%02uT%02u:%02u:%02uZ", t.wYear, t.wMonth, t.wDay, t.wHour, t.wMinute,
                  t.wSecond);
    return buf;
#else
    std::time_t now = std::time(nullptr);
    std::tm tmUtc{};
    gmtime_r(&now, &tmUtc);
    char buf[32];
    std::snprintf(buf, sizeof(buf), "%04d-%02d-%02dT%02d:%02d:%02dZ", tmUtc.tm_year + 1900, tmUtc.tm_mon + 1,
                  tmUtc.tm_mday, tmUtc.tm_hour, tmUtc.tm_min, tmUtc.tm_sec);
    return buf;
#endif
}

std::wstring StatusSnapshotPath() {
#ifdef _WIN32
    wchar_t dir[MAX_PATH] = {};
    DWORD n = GetEnvironmentVariableW(L"LOCALAPPDATA", dir, MAX_PATH);
    if (!n || n >= MAX_PATH) {
        wchar_t tmp[MAX_PATH] = {};
        DWORD m = GetTempPathW(MAX_PATH, tmp);
        if (!m || m >= MAX_PATH) return L"WirelessBattery-status.json";  // no usable folder: current directory
        return std::wstring(tmp) + L"WirelessBattery\\status.json";
    }
    return std::wstring(dir) + L"\\WirelessBattery\\status.json";
#else
    const char* localAppData = std::getenv("LOCALAPPDATA");
    if (localAppData && *localAppData) {
        std::string base = TrimTrailingSlash(localAppData);
        if (base == "/") return Utf8ToWide("/WirelessBattery/status.json");
        return Utf8ToWide(base + "/WirelessBattery/status.json");
    }
#ifdef __APPLE__
    const char* home = std::getenv("HOME");
    if (home && *home) {
        std::string base = TrimTrailingSlash(home);
        if (base == "/") return Utf8ToWide("/Library/Application Support/WirelessBattery/status.json");
        return Utf8ToWide(base + "/Library/Application Support/WirelessBattery/status.json");
    }
#else
    const char* xdg = std::getenv("XDG_DATA_HOME");
    if (xdg && *xdg) {
        std::string base = TrimTrailingSlash(xdg);
        return Utf8ToWide(base + "/WirelessBattery/status.json");
    }
    const char* home = std::getenv("HOME");
    if (home && *home) {
        std::string base = TrimTrailingSlash(home);
        return Utf8ToWide(base + "/.local/share/WirelessBattery/status.json");
    }
#endif
    return Utf8ToWide("/tmp/WirelessBattery/status.json");
#endif
}

bool WriteStatusSnapshot(const std::vector<StatusDevice>& devices, const std::string& source, int lowThreshold) {
#ifdef _WIN32
    std::wstring path = StatusSnapshotPath();
    size_t slash = path.find_last_of(L'\\');
    if (slash == std::wstring::npos || slash == 0) return false;
    CreateDirectoryW(path.substr(0, slash).c_str(), nullptr);  // ERROR_ALREADY_EXISTS is fine

    std::string json = BuildStatusJson(devices, source, lowThreshold, IsoTimestampNow());
    std::wstring tmp = path + L".tmp";
    HANDLE f = CreateFileW(tmp.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
    if (f == INVALID_HANDLE_VALUE) return false;
    DWORD written = 0;
    bool ok = WriteFile(f, json.data(), (DWORD)json.size(), &written, nullptr) != 0 && written == json.size();
    CloseHandle(f);
    if (!ok) {
        DeleteFileW(tmp.c_str());
        return false;
    }
    if (!MoveFileExW(tmp.c_str(), path.c_str(), MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH)) {
        DeleteFileW(tmp.c_str());
        return false;
    }
    return true;
#else
    std::string path = WideToUtf8(StatusSnapshotPath());
    size_t slash = path.find_last_of('/');
    if (slash == std::string::npos || slash == 0) return false;
    EnsureDirRecursive(path.substr(0, slash));

    std::string json = BuildStatusJson(devices, source, lowThreshold, IsoTimestampNow());
    static std::atomic<uint64_t> tmpSeq{ 0 };
    const uint64_t seq = tmpSeq.fetch_add(1, std::memory_order_relaxed);
    std::string tmp = path + ".tmp." + std::to_string(::getpid()) + "." + std::to_string(seq);
    int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0644);
    if (fd < 0) return false;
    size_t offset = 0;
    bool ok = true;
    while (offset < json.size()) {
        ssize_t n = ::write(fd, json.data() + offset, json.size() - offset);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = false;
            break;
        }
        if (n == 0) {
            ok = false;
            break;
        }
        offset += static_cast<size_t>(n);
    }
    if (::close(fd) != 0) ok = false;
    if (!ok || ::rename(tmp.c_str(), path.c_str()) != 0) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
#endif
}

bool DeleteStatusSnapshot() {
#ifdef _WIN32
    return DeleteFileW(StatusSnapshotPath().c_str()) != 0 || GetLastError() == ERROR_FILE_NOT_FOUND;
#else
    std::string path = WideToUtf8(StatusSnapshotPath());
    return ::unlink(path.c_str()) == 0 || errno == ENOENT;
#endif
}

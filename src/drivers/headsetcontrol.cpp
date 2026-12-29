// Optional bridge to HeadsetControl (github.com/Sapd/HeadsetControl), which supports many more
// headsets than the built-in drivers. If headsetcontrol.exe sits next to BatteryHub.exe or is
// on PATH, it is asked for the battery of each connected headset it supports that no built-in driver reads
// (headsetcontrol_query.h explains why only those). Devices in IgnoreDevices are never asked about.
// The battery poll only reads (-b). Settings (headsetcontrol.h) are only sent on the user's menu click.
#include "drivers.h"
#include "headsetcontrol.h"
#include "headsetcontrol_query.h"
#include "../headset_settings.h"

#include <cstdlib>
#include <map>
#include <memory>
#include <set>
#include <string>

namespace {

// ---- minimal JSON reader (objects, arrays, strings, numbers, literals) -----------------------

struct Json {
    enum Type { Null, Bool, Num, Str, Arr, Obj } type = Null;
    double num = 0;
    std::string str;
    std::vector<Json> arr;
    std::map<std::string, Json> obj;
    std::vector<std::string> keys;  // object keys in document order
    const Json* get(const char* k) const {
        auto it = obj.find(k);
        return it == obj.end() ? nullptr : &it->second;
    }
};

struct Parser {
    const char* p;
    const char* e;
    void ws() { while (p < e && (*p == ' ' || *p == '\n' || *p == '\r' || *p == '\t')) p++; }
    bool parse(Json& v, int depth = 0) {
        if (depth > 32) return false;
        ws();
        if (p >= e) return false;
        if (*p == '{') {
            v.type = Json::Obj;
            p++;
            ws();
            if (p < e && *p == '}') { p++; return true; }
            for (;;) {
                Json key;
                ws();
                if (p >= e || *p != '"' || !parseString(key.str)) return false;
                ws();
                if (p >= e || *p++ != ':') return false;
                if (!v.obj.count(key.str)) v.keys.push_back(key.str);
                if (!parse(v.obj[key.str], depth + 1)) return false;
                ws();
                if (p < e && *p == ',') { p++; continue; }
                if (p < e && *p == '}') { p++; return true; }
                return false;
            }
        }
        if (*p == '[') {
            v.type = Json::Arr;
            p++;
            ws();
            if (p < e && *p == ']') { p++; return true; }
            for (;;) {
                v.arr.emplace_back();
                if (!parse(v.arr.back(), depth + 1)) return false;
                ws();
                if (p < e && *p == ',') { p++; continue; }
                if (p < e && *p == ']') { p++; return true; }
                return false;
            }
        }
        if (*p == '"') { v.type = Json::Str; return parseString(v.str); }
        if (*p == 't' || *p == 'f' || *p == 'n') {
            v.type = *p == 'n' ? Json::Null : Json::Bool;
            v.num = *p == 't';
            while (p < e && isalpha((unsigned char)*p)) p++;
            return true;
        }
        char* end = nullptr;
        v.num = strtod(p, &end);
        if (end == p) return false;
        v.type = Json::Num;
        p = end;
        return true;
    }
    bool parseString(std::string& out) {
        p++;  // opening quote
        while (p < e && *p != '"') {
            if (*p == '\\' && p + 1 < e) {
                p++;
                char c = *p++;
                switch (c) {
                    case 'n': out += '\n'; break;
                    case 't': out += '\t'; break;
                    case 'u': p = p + 4 <= e ? p + 4 : e; out += '?'; break;
                    default: out += c;
                }
            } else {
                out += *p++;
            }
        }
        if (p >= e) return false;
        p++;
        return true;
    }
};

std::wstring Widen(const std::string& s) {
    int n = MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), nullptr, 0);
    std::wstring w(n, 0);
    MultiByteToWideChar(CP_UTF8, 0, s.c_str(), (int)s.size(), w.data(), n);
    return w;
}

std::wstring FindExe() {
    wchar_t self[MAX_PATH];
    GetModuleFileNameW(nullptr, self, MAX_PATH);
    std::wstring dir = self;
    dir = dir.substr(0, dir.find_last_of(L"\\/") + 1);
    std::wstring local = dir + L"headsetcontrol.exe";
    if (GetFileAttributesW(local.c_str()) != INVALID_FILE_ATTRIBUTES) return local;
    wchar_t found[MAX_PATH];
    if (SearchPathW(nullptr, L"headsetcontrol.exe", nullptr, MAX_PATH, found, nullptr)) return found;
    return L"";
}

// Runs the command line (no window) and returns its stdout (empty on failure or after `timeoutMs`).
// `exitCode` gets the process's exit code, or -1 when it could not start or timed out.
std::string Run(std::wstring cmd, int timeoutMs, int* exitCode = nullptr) {
    if (exitCode) *exitCode = -1;
    SECURITY_ATTRIBUTES sa{ sizeof(sa), nullptr, TRUE };
    HANDLE rd, wr;
    if (!CreatePipe(&rd, &wr, &sa, 0)) return "";
    SetHandleInformation(rd, HANDLE_FLAG_INHERIT, 0);
    STARTUPINFOW si{ sizeof(si) };
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdOutput = wr;
    si.hStdError = wr;
    si.hStdInput = nullptr;
    PROCESS_INFORMATION pi{};
    BOOL ok = CreateProcessW(nullptr, cmd.data(), nullptr, nullptr, TRUE, CREATE_NO_WINDOW, nullptr, nullptr, &si, &pi);
    CloseHandle(wr);
    std::string out;
    if (ok) {
        ULONGLONG end = GetTickCount64() + timeoutMs;
        char buf[4096];
        for (;;) {
            DWORD avail = 0;
            if (!PeekNamedPipe(rd, nullptr, 0, nullptr, &avail, nullptr)) break;  // pipe closed: process done
            if (avail) {
                DWORD n = 0;
                if (!ReadFile(rd, buf, sizeof(buf), &n, nullptr) || !n) break;
                out.append(buf, n);
                if (out.size() > (1 << 20)) break;
                continue;
            }
            if ((LONGLONG)end - (LONGLONG)GetTickCount64() <= 0) { TerminateProcess(pi.hProcess, 1); out.clear(); ok = FALSE; break; }
            Sleep(20);
        }
#ifdef _WIN32  // only settings (Windows) need the exit code; the battery poll reads the output
        DWORD code = 0;
        if (ok && WaitForSingleObject(pi.hProcess, 2000) == WAIT_OBJECT_0 && GetExitCodeProcess(pi.hProcess, &code) && exitCode)
            *exitCode = (int)code;
#else
        (void)ok;
#endif
        CloseHandle(pi.hThread);
        CloseHandle(pi.hProcess);
    }
    CloseHandle(rd);
    return out;
}

// One headset as last reported by HeadsetControl.
struct HscDevice { USHORT vid, pid; DeviceStatus status; bool hasBattery = false; unsigned caps = 0; std::vector<std::wstring> eqPresets; };

HscDevice MakeDevice(USHORT vid, USHORT pid, const std::string& name, const std::string& batteryStatus, int level) {
    HscDevice h{ vid, pid };
    h.hasBattery = !batteryStatus.empty();
    DeviceStatus& s = h.status;
    s.key = L"hsc:" + Hex4(vid) + L":" + Hex4(pid);
    s.name = name.empty() ? L"Headset" : Widen(name);
    s.kind = DeviceKind::Headset;
    s.via = L"HeadsetControl";
    s.charging = batteryStatus == "BATTERY_CHARGING";
    s.connected = batteryStatus == "BATTERY_AVAILABLE" || batteryStatus == "BATTERY_CHARGING";
    if (s.connected && level >= 0) s.percent = Clamp100(level);
    return h;
}

std::vector<HscDevice> Parse(const std::string& text) {
    std::vector<HscDevice> out;
    size_t start = text.find('{');
    if (start == std::string::npos) return out;
    Json root;
    Parser ps{ text.c_str() + start, text.c_str() + text.size() };
    if (!ps.parse(root) || root.type != Json::Obj) return out;
    const Json* devices = root.get("devices");
    if (!devices || devices->type != Json::Arr) return out;
    for (const Json& d : devices->arr) {
        const Json* vidJ = d.get("id_vendor");
        const Json* pidJ = d.get("id_product");
        const Json* bat = d.get("battery");
        if (!vidJ || !pidJ) continue;
        const bool hasBattery = bat && bat->type == Json::Obj;
        const Json* status = hasBattery ? bat->get("status") : nullptr;
        const Json* level = hasBattery ? bat->get("level") : nullptr;
        const Json* name = d.get("device");
        HscDevice h = MakeDevice((USHORT)strtoul(vidJ->str.c_str(), nullptr, 16), (USHORT)strtoul(pidJ->str.c_str(), nullptr, 16),
                                 name ? name->str : "", status ? status->str : "",
                                 level && level->type == Json::Num ? (int)level->num : -1);
        if (const Json* caps = d.get("capabilities"); caps && caps->type == Json::Arr)
            for (const Json& c : caps->arr) h.caps |= headset_settings::CapFromName(c.str);
        if (const Json* presets = d.get("equalizer_presets"); presets && presets->type == Json::Obj)
            for (const std::string& n : presets->keys) h.eqPresets.push_back(Widen(n));
        if (const Json* count = d.get("equalizer_presets_count"); count && count->type == Json::Num)
            while ((int)h.eqPresets.size() < (int)count->num && h.eqPresets.size() < (size_t)headset_settings::kMaxEqPresets)
                h.eqPresets.push_back(L"");  // nameless preset: the menu shows its number
        out.push_back(h);
    }
    return out;
}

using hsc_query::Id;

// HeadsetControl can take several seconds per headset, so it runs on its own thread and the regular
// poll uses its latest result instead of waiting for it. A short HID timeout keeps a sleeping headset
// from stalling it.
SRWLOCK g_lock = SRWLOCK_INIT;
SRWLOCK g_runLock = SRWLOCK_INIT;  // one headsetcontrol.exe at a time: a setting never races the battery poll
std::map<Id, HscDevice> g_devices;  // latest battery results
std::map<Id, HscDevice> g_details;  // settings each headset offers, read once (only with "Headset controls" on)
std::set<Id> g_present;             // supported headsets connected at the last poll
std::set<Id> g_asked;               // headsets the last run asked
ULONGLONG g_updated = 0;
LONG g_running = 0;

struct Job { std::set<Id> battery, details; std::map<Id, std::string> names; };

bool TestDevice() {
    wchar_t test[8];
    return GetEnvironmentVariableW(L"WB_HSC_TEST_DEVICE", test, 8) != 0;
}

// Same setting as the "Headset controls (HeadsetControl)" menu option (Windows only).
bool ControlsEnabled() {
#ifdef _WIN32
    DWORD on = 0, size = sizeof(on);
    RegGetValueW(HKEY_CURRENT_USER, L"Software\\WirelessBattery", L"HeadsetControls", RRF_RT_REG_DWORD, nullptr, &on, &size);
    return on != 0;
#else
    return false;
#endif
}

std::string RunHsc(const std::string& args) {
    static const std::wstring exe = FindExe();
    if (exe.empty()) return "";
    std::wstring cmd = L"\"" + exe + L"\" " + Widen(args);
    if (TestDevice()) cmd += L" --test-device";  // for development
    AcquireSRWLockExclusive(&g_runLock);
    std::string out = Run(cmd, 30000);
    ReleaseSRWLockExclusive(&g_runLock);
    return out;
}

// The headsets this headsetcontrol.exe supports (asked once, no device is opened).
const std::map<Id, std::string>& Supported() {
    static std::map<Id, std::string> supported;
    if (supported.empty()) supported = hsc_query::ParseSupported(RunHsc("-u"));
    return supported;
}

void Refresh(const Job& job) {
    std::set<Id> ids = job.battery;
    ids.insert(job.details.begin(), job.details.end());
    std::map<Id, HscDevice> found, details;
    for (const Id& id : ids) {
        const bool full = job.details.count(id) != 0;
        const std::string text = RunHsc(hsc_query::Arguments(id, full));
        if (full) {
            for (const HscDevice& h : Parse(text))
                if (Id(h.vid, h.pid) == id) { found[id] = h; details[id] = h; }
        } else {
            const hsc_query::Battery b = hsc_query::ParseBattery(text);
            found[id] = MakeDevice(id.first, id.second, job.names.at(id), b.status, b.level);
        }
    }
    AcquireSRWLockExclusive(&g_lock);
    g_devices = std::move(found);
    for (auto& d : details) g_details[d.first] = std::move(d.second);
    g_asked = std::move(ids);
    g_updated = GetTickCount64();
    ReleaseSRWLockExclusive(&g_lock);
}

#ifdef _WIN32
struct ApplyJob { HWND hwnd; UINT msg; hsc::ApplyResult* result; };

DWORD WINAPI ApplyThread(LPVOID p) {
    std::unique_ptr<ApplyJob> job((ApplyJob*)p);
    hsc::ApplyResult* r = job->result;
    AcquireSRWLockExclusive(&g_runLock);
    int code = -1;
    std::string out = Run(r->command, 15000, &code);
    ReleaseSRWLockExclusive(&g_runLock);
    r->ok = code == 0;
    // Keep HeadsetControl's last non-empty line ("Successfully set lights!" or its error).
    size_t end = out.find_last_not_of(" \r\n\t");
    if (end != std::string::npos) {
        size_t start = out.find_last_of('\n', end);
        start = start == std::string::npos ? 0 : start + 1;
        r->output = Widen(out.substr(start, end - start + 1));
    } else if (code == -1) {
        r->output = L"no answer within 15 s";
    }
    if (!PostMessageW(job->hwnd, job->msg, 0, (LPARAM)r)) delete r;
    return 0;
}
#endif

DWORD WINAPI RefreshThread(LPVOID p) {
    std::unique_ptr<Job> job((Job*)p);
    Refresh(*job);
    InterlockedExchange(&g_running, 0);
    return 0;
}

}  // namespace

void PollHeadsetControl(PollContext& ctx) {
    static bool first = true;
    static std::set<Id> builtIn;  // products a built-in driver has read since the app started
    const std::map<Id, std::string>& supported = Supported();
    if (supported.empty()) return;

    std::set<Id> connected, present;
    for (const HidColl& c : ctx.colls) connected.insert({ c.vid, c.pid });
    if (TestDevice()) connected.insert({ 0xF00B, 0xA00C });
    for (const Id& id : connected) {
        if (supported.count(id)) present.insert(id);
        if (ctx.IsClaimed(id.first, id.second)) builtIn.insert(id);
    }
    const std::set<Id> targets = hsc_query::Targets(present, supported, builtIn);

    auto job = std::make_unique<Job>();
    job->battery = targets;
    job->names = supported;
    const bool controls = ControlsEnabled();
    AcquireSRWLockExclusive(&g_lock);
    g_present = present;
    if (controls)
        for (const Id& id : present)
            if (!g_details.count(id)) job->details.insert(id);
    std::set<Id> wanted = job->battery;
    wanted.insert(job->details.begin(), job->details.end());
    const bool due = hsc_query::Due(wanted, g_asked, GetTickCount64() - g_updated);
    ReleaseSRWLockExclusive(&g_lock);

    if (due && first) {
        Refresh(*job);  // first poll: wait for it, so the first display (and --list) is complete
    } else if (due && InterlockedCompareExchange(&g_running, 1, 0) == 0) {
        HANDLE t = CreateThread(nullptr, 0, RefreshThread, job.get(), 0, nullptr);
        if (t) { job.release(); CloseHandle(t); }
        else InterlockedExchange(&g_running, 0);
    }
    first = false;

    AcquireSRWLockShared(&g_lock);
    const std::map<Id, HscDevice> devices = g_devices;
    ReleaseSRWLockShared(&g_lock);
    for (const Id& id : targets) {
        auto it = devices.find(id);
        if (it != devices.end() && it->second.hasBattery) ctx.Add(it->second.status, id.first, id.second);
    }
}

namespace hsc {

std::vector<Info> Devices() {
    std::vector<Info> out;
    AcquireSRWLockShared(&g_lock);
    for (const auto& d : g_details)
        if (d.second.hasBattery && g_present.count(d.first))
            out.push_back({ d.second.vid, d.second.pid, d.second.caps, d.second.eqPresets });
    ReleaseSRWLockShared(&g_lock);
    return out;
}

#ifdef _WIN32
bool ApplyAsync(HWND hwnd, UINT msg, const std::wstring& key, const std::wstring& pref, int value,
                const std::vector<std::wstring>& argv) {
    static const std::wstring exe = FindExe();
    if (exe.empty() || argv.empty()) return false;
    std::vector<std::wstring> args = argv;
    if (TestDevice()) args.push_back(L"--test-device");
    auto* r = new ApplyResult{ key, pref, value, false, headset_settings::CommandLine(exe, args), L"" };
    auto* job = new ApplyJob{ hwnd, msg, r };
    HANDLE t = CreateThread(nullptr, 0, ApplyThread, job, 0, nullptr);
    if (!t) { delete r; delete job; return false; }
    CloseHandle(t);
    return true;
}
#endif

}  // namespace hsc

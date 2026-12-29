#pragma once
// Which headsets to ask headsetcontrol.exe about, and how to read its text output. Plain C++ without Windows
// calls or hardware, tested in tests/headsetcontrol_query_test.cpp.
//
// Every query can be heard on some headsets: an Arctis Nova 5 crackles while its receiver answers, and far worse
// with `-o json`, which also reads the chat mix and the audio settings (HeadsetControl 4.3,
// enableExtendedInfoRequests). So only headsets that need it are asked, one by one, for the battery alone.
#include <cstdio>
#include <cstdlib>
#include <map>
#include <set>
#include <string>
#include <utility>

namespace hsc_query {

using Id = std::pair<unsigned short, unsigned short>;  // vendor id, product id

// Calls fn(line) for each line, without its line ending.
template <class Fn>
void ForEachLine(const std::string& text, Fn fn) {
    for (size_t at = 0; at < text.size();) {
        size_t end = text.find('\n', at);
        if (end == std::string::npos) end = text.size();
        std::string line = text.substr(at, end - at);
        while (!line.empty() && line.back() == '\r') line.pop_back();
        fn(line);
        at = end + 1;
    }
}

// Supported headsets and their names from `headsetcontrol -u` (udev rules): "# <name>", then a line with
// ATTRS{idVendor}=="1038", ATTRS{idProduct}=="2232" per product. That command prints a built-in list and opens
// no device.
inline std::map<Id, std::string> ParseSupported(const std::string& text) {
    std::map<Id, std::string> out;
    std::string name;
    auto hex = [](const std::string& line, const char* key) -> unsigned short {
        size_t at = line.find(key);
        return at == std::string::npos ? 0 : (unsigned short)strtoul(line.c_str() + at + std::string(key).size(), nullptr, 16);
    };
    ForEachLine(text, [&](const std::string& line) {
        if (line.rfind("# ", 0) == 0) { name = line.substr(2); return; }
        Id id{ hex(line, "{idVendor}==\""), hex(line, "{idProduct}==\"") };
        if (id.first && id.second) out.insert({ id, name });
    });
    return out;
}

// Arguments that read one headset. `details` asks for JSON, which adds its settings list but also the extra reads.
inline std::string Arguments(Id id, bool details) {
    char args[64];
    snprintf(args, sizeof(args), "-b%s -d %04x:%04x --timeout 1500", details ? " -o json" : "", id.first, id.second);
    return args;
}

struct Battery {
    std::string status;  // "BATTERY_AVAILABLE", "BATTERY_CHARGING", ...; empty when no battery was reported
    int level = -1;
};

// The "Battery:" block of the standard output: "\tStatus: BATTERY_AVAILABLE" and "\tLevel: 42%".
inline Battery ParseBattery(const std::string& text) {
    Battery b;
    bool inBlock = false;
    ForEachLine(text, [&](const std::string& line) {
        if (line.empty() || line[0] != '\t') { inBlock = line == "Battery:"; return; }
        if (!inBlock) return;
        if (line.rfind("\tStatus: ", 0) == 0) b.status = line.substr(9);
        else if (line.rfind("\tLevel: ", 0) == 0) b.level = atoi(line.c_str() + 8);
    });
    return b;
}

// Connected headsets that only HeadsetControl can read. `present` leaves out the ignored devices; `builtIn` holds
// every product a built-in driver has read since the app started, so one missed reply does not hand it over.
inline std::set<Id> Targets(const std::set<Id>& present, const std::map<Id, std::string>& supported, const std::set<Id>& builtIn) {
    std::set<Id> out;
    for (const Id& id : present)
        if (supported.count(id) && !builtIn.count(id)) out.insert(id);
    return out;
}

// Whether to run now: at once for a headset the last run did not ask, otherwise about once a minute.
inline bool Due(const std::set<Id>& wanted, const std::set<Id>& lastAsked, unsigned long long sinceLastMs) {
    if (wanted.empty()) return false;
    if (sinceLastMs > 50000) return true;
    for (const Id& id : wanted)
        if (!lastAsked.count(id)) return true;
    return false;
}

}  // namespace hsc_query

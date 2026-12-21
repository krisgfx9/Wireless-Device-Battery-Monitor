#pragma once
// Native macOS storage, preferences, i18n, battery history, and device icon image services.
// Header hygiene: includes only portable shared headers and standard C++ headers (no Win32 headers).

#include "../device_prefs.h"
#include "../history_model.h"
#include "../i18n.h"
#include "../runtime_estimate.h"

#include <cstdint>
#include <set>
#include <string>
#include <vector>

#ifdef __OBJC__
@class NSImage;
#endif

// Declared in src/status_json.cpp
bool DeleteStatusSnapshot();

namespace macos_prefs {

// Resolves $LOCALAPPDATA/WirelessBattery -> $HOME/Library/Application Support/WirelessBattery -> /tmp/WirelessBattery.
std::wstring AppSupportDir();
std::wstring PrefsPath();

bool GetBool(const char* key, bool defaultVal);
void SetBool(const char* key, bool val);

int GetInt(const char* key, int defaultVal);
void SetInt(const char* key, int val);

int64_t GetInt64(const char* key, int64_t defaultVal);
void SetInt64(const char* key, int64_t val);

std::wstring GetString(const char* key, const std::wstring& defaultVal = {});
void SetString(const char* key, const std::wstring& val);

std::vector<std::wstring> GetStringList(const char* key);
void SetStringList(const char* key, const std::vector<std::wstring>& list);

bool HasKey(const char* key);
void RemoveKey(const char* key);

struct ChargeRecord {
    uint64_t since = 0;
    uint64_t awakeSec = 0;
    int64_t lastPct = -1;
};

ChargeRecord GetChargeRecord(const std::wstring& deviceKey);
void SetChargeRecord(const std::wstring& deviceKey, const ChargeRecord& rec);
void RemoveChargeRecord(const std::wstring& deviceKey);

void Flush();
void ResetForTests();

}  // namespace macos_prefs

namespace battery_history {

void Initialize(bool demo);
const std::set<std::wstring>& KeysAtStartup();
void Observe(const std::wstring& key, int percent, bool charging);
bool Record(const Sample& sample);
std::vector<Sample> Query(const std::wstring& key, int64_t since, int64_t now);
Stats RuntimeStats(const std::wstring& key, int64_t since, int64_t now);
RuntimeEstimate EstimateRuntimeFor(const std::wstring& key, int64_t now);

double HoursRemaining(const std::wstring& key);
std::wstring RemainingText(const std::wstring& key);
double RoughHoursRemaining(const std::wstring& key);
std::wstring FormatHours(double hours);

struct Point {
    long long secondsAgo;
    int percent;
    bool charging;
};
std::vector<Point> Recent(const std::wstring& key, int hours);
std::wstring EstimatedRuntimeText(const std::wstring& key);

const Store& GetStore();
bool Clear(const std::wstring& key);
bool ClearDevice(const std::wstring& key);
std::set<std::wstring> Keys();
long long LastReadingTime(const std::wstring& key);
std::wstring TimeToEmpty(const std::wstring& key);
bool ClearAll();
std::wstring HistoryFilePath();

}  // namespace battery_history

namespace icon_image {

// Straight (non-premultiplied) 0xAARRGGBB pixels, row by row, aspect-fitted and centered inside size x size.
bool Load(const std::wstring& path, int size, std::vector<uint32_t>& argb);
bool Readable(const std::wstring& path);
void ClearCache();

#ifdef __OBJC__
NSImage* LoadNSImage(const std::wstring& path, int size);
#endif

}  // namespace icon_image

#include "metrics_cputemp.h"

#include <windows.h>
#include <wbemidl.h>

#include <cmath>
#include <cstring>
#include <string>

namespace {

#pragma pack(push, 1)
struct HwinfoHeader {
    DWORD signature;
    DWORD version;
    DWORD revision;
    __time64_t pollTime;
    DWORD offsetSensors;
    DWORD sizeSensor;
    DWORD numSensors;
    DWORD offsetReadings;
    DWORD sizeReading;
    DWORD numReadings;
};
#pragma pack(pop)

constexpr DWORD kHwinfoSigSiWH = 0x48576953;  // 'SiWH'
constexpr DWORD kHwinfoSigHWiS = 0x53695748;  // 'HWiS'
constexpr DWORD kReadingTemp = 1;

bool g_comOk = false;

bool EnsureCom() {
    if (g_comOk) return true;
    HRESULT hr = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    if (FAILED(hr) && hr != RPC_E_CHANGED_MODE) return false;
    g_comOk = true;
    return true;
}

int SampleHwinfo() {
    HANDLE map = OpenFileMappingW(FILE_MAP_READ, FALSE, L"Global\\HWiNFO_SENS_SM2");
    if (!map) return -1;
    void* view = MapViewOfFile(map, FILE_MAP_READ, 0, 0, 0);
    if (!view) {
        CloseHandle(map);
        return -1;
    }
    int best = -1;
    auto* hdr = reinterpret_cast<const HwinfoHeader*>(view);
    if ((hdr->signature == kHwinfoSigSiWH || hdr->signature == kHwinfoSigHWiS) && hdr->sizeReading >= 0x124 &&
        hdr->numReadings > 0 && hdr->numReadings < 100000) {
        auto* base = reinterpret_cast<const BYTE*>(view);
        for (DWORD i = 0; i < hdr->numReadings; i++) {
            const BYTE* row = base + hdr->offsetReadings + (SIZE_T)i * hdr->sizeReading;
            DWORD type = *reinterpret_cast<const DWORD*>(row + 0x00);
            if (type != kReadingTemp) continue;
            char buf[128] = {};
            memcpy(buf, row + 0x0C, 127);
            if (!strstr(buf, "CPU Package") && !strstr(buf, "CPU (Tctl") && !strstr(buf, "Tctl/Tdie") &&
                !strstr(buf, "CPU Die") && !strstr(buf, "CPU PTAT"))
                continue;
            double val = *reinterpret_cast<const double*>(row + 0x11C);
            int c = (int)llround(val);
            if (c >= 0 && c <= 125 && c > best) best = c;
        }
    }
    UnmapViewOfFile(view);
    CloseHandle(map);
    return best;
}

double VariantToDouble(VARIANT& v) {
    if (v.vt == VT_R8) return v.dblVal;
    if (v.vt == VT_R4) return v.fltVal;
    if (v.vt == VT_I4) return (double)v.lVal;
    if (v.vt == VT_UI4) return (double)v.ulVal;
    if (v.vt == VT_I2) return (double)v.iVal;
    VARIANT tmp;
    VariantInit(&tmp);
    if (SUCCEEDED(VariantChangeType(&tmp, &v, 0, VT_R8))) {
        double d = tmp.dblVal;
        VariantClear(&tmp);
        return d;
    }
    return -1;
}

int SampleLhmWmi() {
    if (!EnsureCom()) return -1;
    IWbemLocator* loc = nullptr;
    if (FAILED(CoCreateInstance(CLSID_WbemLocator, nullptr, CLSCTX_INPROC_SERVER, IID_IWbemLocator, (void**)&loc)) ||
        !loc)
        return -1;

    IWbemServices* svc = nullptr;
    BSTR ns = SysAllocString(L"ROOT\\LibreHardwareMonitor");
    HRESULT hr = loc->ConnectServer(ns, nullptr, nullptr, nullptr, 0, nullptr, nullptr, &svc);
    SysFreeString(ns);
    loc->Release();
    if (FAILED(hr) || !svc) return -1;

    CoSetProxyBlanket(svc, RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE, nullptr, RPC_C_AUTHN_LEVEL_CALL,
                      RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, EOAC_NONE);

    IEnumWbemClassObject* en = nullptr;
    BSTR lang = SysAllocString(L"WQL");
    BSTR query = SysAllocString(L"SELECT Name,Value FROM Sensor WHERE SensorType='Temperature'");
    hr = svc->ExecQuery(lang, query, WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY, nullptr, &en);
    SysFreeString(lang);
    SysFreeString(query);

    int best = -1;
    if (SUCCEEDED(hr) && en) {
        IWbemClassObject* obj = nullptr;
        ULONG ret = 0;
        while (en->Next(WBEM_INFINITE, 1, &obj, &ret) == S_OK) {
            VARIANT name{}, value{};
            if (SUCCEEDED(obj->Get(L"Name", 0, &name, nullptr, nullptr)) && name.vt == VT_BSTR && name.bstrVal) {
                std::wstring n(name.bstrVal, SysStringLen(name.bstrVal));
                bool hit = n.find(L"CPU Package") != std::wstring::npos || n.find(L"Tctl") != std::wstring::npos ||
                           n.find(L"CPU Die") != std::wstring::npos || n.find(L"Core Max") != std::wstring::npos;
                if (hit && SUCCEEDED(obj->Get(L"Value", 0, &value, nullptr, nullptr))) {
                    double v = VariantToDouble(value);
                    int c = (int)llround(v);
                    if (c >= 0 && c <= 125 && c > best) best = c;
                }
            }
            VariantClear(&name);
            VariantClear(&value);
            obj->Release();
        }
        en->Release();
    }
    svc->Release();
    return best;
}

int SampleAcpiThermal() {
    if (!EnsureCom()) return -1;
    IWbemLocator* loc = nullptr;
    if (FAILED(CoCreateInstance(CLSID_WbemLocator, nullptr, CLSCTX_INPROC_SERVER, IID_IWbemLocator, (void**)&loc)) ||
        !loc)
        return -1;
    IWbemServices* svc = nullptr;
    BSTR ns = SysAllocString(L"ROOT\\CIMV2");
    HRESULT hr = loc->ConnectServer(ns, nullptr, nullptr, nullptr, 0, nullptr, nullptr, &svc);
    SysFreeString(ns);
    loc->Release();
    if (FAILED(hr) || !svc) return -1;
    CoSetProxyBlanket(svc, RPC_C_AUTHN_WINNT, RPC_C_AUTHZ_NONE, nullptr, RPC_C_AUTHN_LEVEL_CALL,
                      RPC_C_IMP_LEVEL_IMPERSONATE, nullptr, EOAC_NONE);

    IEnumWbemClassObject* en = nullptr;
    BSTR lang = SysAllocString(L"WQL");
    BSTR query = SysAllocString(
        L"SELECT HighPrecisionTemperature,Temperature FROM "
        L"Win32_PerfFormattedData_Counters_ThermalZoneInformation");
    hr = svc->ExecQuery(lang, query, WBEM_FLAG_FORWARD_ONLY | WBEM_FLAG_RETURN_IMMEDIATELY, nullptr, &en);
    SysFreeString(lang);
    SysFreeString(query);

    int best = -1;
    if (SUCCEEDED(hr) && en) {
        IWbemClassObject* obj = nullptr;
        ULONG ret = 0;
        while (en->Next(WBEM_INFINITE, 1, &obj, &ret) == S_OK) {
            VARIANT hi{}, lo{};
            double tenths = -1;
            if (SUCCEEDED(obj->Get(L"HighPrecisionTemperature", 0, &hi, nullptr, nullptr)))
                tenths = VariantToDouble(hi);
            if (tenths < 0 && SUCCEEDED(obj->Get(L"Temperature", 0, &lo, nullptr, nullptr)))
                tenths = VariantToDouble(lo) * 10.0;
            VariantClear(&hi);
            VariantClear(&lo);
            obj->Release();
            if (tenths < 0) continue;
            int c = (int)llround(tenths / 10.0 - 273.15);
            if (c >= 0 && c <= 125 && c > best) best = c;
        }
        en->Release();
    }
    svc->Release();
    // Desktop ACPI TZ is often ambient, not package — drop implausibly cool readings.
    if (best >= 0 && best < 40) return -1;
    return best;
}

ULONGLONG g_lastMs = 0;
int g_cached = -1;

}  // namespace

namespace cputemp {

int Sample() {
    ULONGLONG now = GetTickCount64();
    if (g_lastMs && now - g_lastMs < 1000) return g_cached;
    int t = SampleHwinfo();
    if (t < 0) t = SampleLhmWmi();
    if (t < 0) t = SampleAcpiThermal();
    g_cached = t;
    g_lastMs = now;
    return t;
}

void Shutdown() {}

}

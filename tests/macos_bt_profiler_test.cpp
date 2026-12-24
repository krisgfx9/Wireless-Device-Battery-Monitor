// Unit tests for the pure macOS SPBluetoothDataType JSON parser and Bluetooth battery helpers.
#include "../src/macos/bt_profiler_parse.h"
#include "../src/drivers/bluetooth_identity.h"

#include <cassert>
#include <cstdio>
#include <string>
#include <vector>

namespace {

void TestBaseusSingleBatteryJson() {
    const std::string json = R"JSON({
        "SPBluetoothDataType": [
            {
                "controller_properties": {
                    "controller_address": "11:22:33:44:55:66",
                    "controller_state": "attrib_on"
                },
                "device_connected": [
                    {
                        "Baseus Bowie E19": {
                            "device_address": "AA:BB:CC:DD:EE:FF",
                            "device_vendorID": "0x005D",
                            "device_productID": "0x1234",
                            "device_minorType": "Headphones",
                            "device_batteryLevelMain": "100%"
                        }
                    }
                ],
                "device_not_connected": [
                    {
                        "Old Headset": {
                            "device_address": "DE:AD:BE:EF:00:01",
                            "device_minorType": "Headset",
                            "device_batteryLevelMain": "42%"
                        }
                    }
                ]
            }
        ]
    })JSON";

    auto devs = bt_profiler::ParseSpBluetoothJson(json);
    assert(devs.size() == 1);
    const auto& d = devs[0];
    assert(d.name == L"Baseus Bowie E19");
    assert(d.addr == 0xAABBCCDDEEFFULL);
    assert(d.addrHexLower == L"aabbccddeeff");
    assert(d.vid == 0x005D);
    assert(d.pid == 0x1234);
    assert(d.minorType == L"Headphones");
    assert(d.single == 100);
    assert(d.left == -1 && d.right == -1 && d.casePct == -1);
    assert(d.HasAnyBattery());
    assert(bt_profiler::MapMinorType(d.minorType) == DeviceKind::Headset);
}

void TestDualBudNumericAndFallbacks() {
    const std::string json = R"JSON({
        "SPBluetoothDataType": [
            {
                "device_connected": [
                    {
                        "Dual Buds": {
                            "device_address": "01-23-45-67-89-AB",
                            "device_vendorID": 1234,
                            "device_productID": "5678",
                            "device_batteryLevelLeft": " 85 % ",
                            "device_batteryLevelRight": 90,
                            "device_batteryLevelCase": "60%"
                        }
                    },
                    {
                        "Fallback Level": {
                            "device_address": "001122334455",
                            "device_batteryLevel": "73%"
                        }
                    },
                    {
                        "Fallback Combined": {
                            "device_address": "66:77:88:99:AA:BB",
                            "device_batteryLevelCombined": "48%"
                        }
                    },
                    {
                        "Main Beats Fallback": {
                            "device_address": "CC:DD:EE:FF:00:11",
                            "device_batteryLevel": "10%",
                            "device_batteryLevelMain": "77%"
                        }
                    }
                ]
            }
        ]
    })JSON";

    auto devs = bt_profiler::ParseSpBluetoothJson(json);
    assert(devs.size() == 4);

    assert(devs[0].name == L"Dual Buds");
    assert(devs[0].addrHexLower == L"0123456789ab");
    assert(devs[0].vid == 1234);
    assert(devs[0].pid == 5678);
    assert(devs[0].left == 85 && devs[0].right == 90 && devs[0].casePct == 60);
    assert(devs[0].single == -1);

    assert(devs[1].name == L"Fallback Level");
    assert(devs[1].addrHexLower == L"001122334455");
    assert(devs[1].single == 73);

    assert(devs[2].name == L"Fallback Combined");
    assert(devs[2].single == 48);

    assert(devs[3].name == L"Main Beats Fallback");
    assert(devs[3].single == 77);
}

void TestObjectFormAndEscapes() {
    const std::string json = R"JSON({
        "SPBluetoothDataType": [
            {
                "device_connected": {
                    "Luiz \"Pro\" \\ \u00E9": {
                        "device_address": "AA:11:BB:22:CC:33",
                        "device_minorType": "Alto-falante Bluetooth",
                        "device_batteryLevelMain": "55%",
                        "nested_ignored": {
                            "device_batteryLevelMain": "99%",
                            "arr": [1, true, false, null, "x"]
                        },
                        "flag": true,
                        "empty": null
                    }
                }
            }
        ]
    })JSON";

    auto devs = bt_profiler::ParseSpBluetoothJson(json);
    assert(devs.size() == 1);
    assert(devs[0].name == L"Luiz \"Pro\" \\ \u00E9");
    assert(devs[0].addrHexLower == L"aa11bb22cc33");
    assert(devs[0].single == 55);
    assert(bt_profiler::MapMinorType(devs[0].minorType) == DeviceKind::Speaker);
}

void TestScalarHelpers() {
    // MAC normalization
    assert(bt_profiler::ParseMacAddress("AA:BB:CC:DD:EE:FF") == 0xAABBCCDDEEFFULL);
    assert(bt_profiler::ParseMacAddress("aa-bb-cc-dd-ee-ff") == 0xAABBCCDDEEFFULL);
    assert(bt_profiler::ParseMacAddress("001122334455") == 0x001122334455ULL);
    assert(bt_profiler::ParseMacAddress("AA BB CC DD EE FF") == 0xAABBCCDDEEFFULL);
    assert(bt_profiler::ParseMacAddress("AA:BB:CC:DD:EE") == 0);
    assert(bt_profiler::ParseMacAddress("AA:BB:CC:DD:EE:FF:00") == 0);
    assert(bt_profiler::ParseMacAddress("ZZ:BB:CC:DD:EE:FF") == 0);
    assert(bt_profiler::ParseMacAddress("") == 0);
    assert(bt_profiler::FormatMacLower(0) == L"");
    assert(bt_profiler::FormatMacLower(0x0001020304ABULL) == L"0001020304ab");

    // Percent parsing
    assert(bt_profiler::ParsePercentValue("0%") == 0);
    assert(bt_profiler::ParsePercentValue("100%") == 100);
    assert(bt_profiler::ParsePercentValue(" 85 % ") == 85);
    assert(bt_profiler::ParsePercentValue("42") == 42);
    assert(bt_profiler::ParsePercentValue("-1%") == -1);
    assert(bt_profiler::ParsePercentValue("101%") == -1);
    assert(bt_profiler::ParsePercentValue("50%%") == -1);
    assert(bt_profiler::ParsePercentValue("abc") == -1);
    assert(bt_profiler::ParsePercentValue("") == -1);
    assert(bt_profiler::ParsePercentValue("50.5%") == -1);

    // VID/PID parsing
    assert(bt_profiler::ParseHexOrDecU16("0x005D") == 0x005D);
    assert(bt_profiler::ParseHexOrDecU16("0XFFFF") == 0xFFFF);
    assert(bt_profiler::ParseHexOrDecU16("1234") == 1234);
    assert(bt_profiler::ParseHexOrDecU16(" 0x1A ") == 0x1A);
    assert(bt_profiler::ParseHexOrDecU16("0x10000") == 0);
    assert(bt_profiler::ParseHexOrDecU16("65536") == 0);
    assert(bt_profiler::ParseHexOrDecU16("-1") == 0);
    assert(bt_profiler::ParseHexOrDecU16("0x") == 0);
    assert(bt_profiler::ParseHexOrDecU16("") == 0);

    // Minor type mapping (EN + PT + priority)
    assert(bt_profiler::MapMinorType(L"Microphone") == DeviceKind::Microphone);
    assert(bt_profiler::MapMinorType(L"Microfone Audio") == DeviceKind::Microphone);
    assert(bt_profiler::MapMinorType(L"Bluetooth Speaker Audio") == DeviceKind::Speaker);
    assert(bt_profiler::MapMinorType(L"Alto-falante") == DeviceKind::Speaker);
    assert(bt_profiler::MapMinorType(L"Headphones") == DeviceKind::Headset);
    assert(bt_profiler::MapMinorType(L"Headset") == DeviceKind::Headset);
    assert(bt_profiler::MapMinorType(L"Fone de ouvido") == DeviceKind::Headset);
    assert(bt_profiler::MapMinorType(L"Auscultadores") == DeviceKind::Headset);
    assert(bt_profiler::MapMinorType(L"Hands-Free") == DeviceKind::Headset);
    assert(bt_profiler::MapMinorType(L"Mouse") == DeviceKind::Mouse);
    assert(bt_profiler::MapMinorType(L"Trackpad") == DeviceKind::Mouse);
    assert(bt_profiler::MapMinorType(L"Rato") == DeviceKind::Mouse);
    assert(bt_profiler::MapMinorType(L"Keyboard") == DeviceKind::Keyboard);
    assert(bt_profiler::MapMinorType(L"Teclado") == DeviceKind::Keyboard);
    assert(bt_profiler::MapMinorType(L"Gamepad") == DeviceKind::Gamepad);
    assert(bt_profiler::MapMinorType(L"Controle") == DeviceKind::Gamepad);
    assert(bt_profiler::MapMinorType(L"Phone") == DeviceKind::Phone);
    assert(bt_profiler::MapMinorType(L"Telefone") == DeviceKind::Phone);
    assert(bt_profiler::MapMinorType(L"Something Else") == DeviceKind::Other);
}

void TestSanitizeAndDedupe() {
    auto nonChg = bt_profiler::SanitizeGenericLevels(0, 0, 50, 101, false);
    assert(nonChg.single == -1);
    assert(nonChg.left == -1);
    assert(nonChg.right == 50);
    assert(nonChg.casePct == -1);
    assert(nonChg.HasDual() && nonChg.HasAny());

    auto chg = bt_profiler::SanitizeGenericLevels(0, -1, -1, -1, true);
    assert(chg.single == 0);
    assert(!chg.HasDual() && chg.HasAny());

    auto empty = bt_profiler::SanitizeGenericLevels(0, -5, 105, 0, false);
    assert(!empty.HasAny());

    // Deduplication contract matching PollBluetooth
    std::vector<DeviceStatus> existing;
    DeviceStatus baseus;
    baseus.key = L"bt:aabbccddeeff";
    baseus.name = L"Baseus Bowie E19";
    baseus.via = L"Bluetooth";
    baseus.kind = DeviceKind::Headset;
    baseus.percent = 100;
    baseus.btContainer = L"bt:aabbccddeeff";
    assert(!IsDuplicateBluetoothDevice(baseus, existing));
    existing.push_back(baseus);

    DeviceStatus dupByKey = baseus;
    dupByKey.name = L"Baseus Bowie E19 (renamed)";
    dupByKey.btContainer = L"";
    assert(IsDuplicateBluetoothDevice(dupByKey, existing));

    DeviceStatus dupByContainer = baseus;
    dupByContainer.key = L"bt-sp:0000:0000:Baseus Bowie E19";
    assert(IsDuplicateBluetoothDevice(dupByContainer, existing));

    DeviceStatus secondSameName = baseus;
    secondSameName.key = L"bt:112233445566";
    secondSameName.btContainer = L"bt:112233445566";
    assert(!IsDuplicateBluetoothDevice(secondSameName, existing));

    std::vector<DeviceStatus> vendorList;
    DeviceStatus airpods;
    airpods.key = L"airpods:2014:My Pods";
    airpods.name = L"My Pods";
    airpods.via = L"Bluetooth";
    vendorList.push_back(airpods);
    DeviceStatus spAirpods;
    spAirpods.key = L"bt:998877665544";
    spAirpods.name = L"My Pods";
    spAirpods.btContainer = spAirpods.key;
    assert(IsDuplicateBluetoothDevice(spAirpods, vendorList));
}

void TestMalformedJson() {
    assert(bt_profiler::ParseSpBluetoothJson("").empty());
    assert(bt_profiler::ParseSpBluetoothJson("[]").empty());
    assert(bt_profiler::ParseSpBluetoothJson("{\"SPBluetoothDataType\":").empty());
    assert(bt_profiler::ParseSpBluetoothJson("{\"SPBluetoothDataType\": [{\"device_connected\": [{\"Bad\": {\"device_batteryLevelMain\": \"50%\"").empty());
    assert(bt_profiler::ParseSpBluetoothJson("{\"SPBluetoothDataType\": [{\"device_connected\": [{\"Bad\": {\"device_address\": \"AA:BB:CC:DD:EE:FF\"}}]}]} trailing").empty());
    assert(bt_profiler::ParseSpBluetoothJson("{\"SPBluetoothDataType\": [{\"device_connected\": [{\"\\uD800\": {}}]}]}").empty());
    assert(bt_profiler::ParseSpBluetoothJson("{\"other\": 123}").empty());
}

}  // namespace

int main() {
    TestBaseusSingleBatteryJson();
    TestDualBudNumericAndFallbacks();
    TestObjectFormAndEscapes();
    TestScalarHelpers();
    TestSanitizeAndDedupe();
    TestMalformedJson();
    std::puts("macos_bt_profiler_test: ok");
    return 0;
}

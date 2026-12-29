// Which headsets HeadsetControl is asked about, and its text output (src/drivers/headsetcontrol_query.h).
#include "../src/drivers/headsetcontrol_query.h"

using namespace hsc_query;

static int failures = 0;
#define CHECK(c)                                                       \
    do {                                                               \
        if (!(c)) { std::printf("FAIL line %d: %s\n", __LINE__, #c); failures++; } \
    } while (0)

int main() {
    const Id nova5{ 0x1038, 0x2232 }, nova5x{ 0x1038, 0x2253 }, a50{ 0x046D, 0x0B1C }, mouse{ 0x3434, 0xD028 };

    // `headsetcontrol -u` from HeadsetControl 4.3 on Windows.
    const std::map<Id, std::string> supported = ParseSupported(
        "Generating udev rules..\r\n\r\nACTION!=\"add|change\", GOTO=\"headset_end\"\r\n\r\n"
        "# Logitech ASTRO A50 Gen 5\r\n"
        "KERNEL==\"hidraw*\", SUBSYSTEM==\"hidraw\", ATTRS{idVendor}==\"046d\", ATTRS{idProduct}==\"0b1c\", TAG+=\"uaccess\"\r\n\r\n"
        "# SteelSeries Arctis Nova (5/5X)\r\n"
        "KERNEL==\"hidraw*\", SUBSYSTEM==\"hidraw\", ATTRS{idVendor}==\"1038\", ATTRS{idProduct}==\"2232\", TAG+=\"uaccess\"\r\n"
        "KERNEL==\"hidraw*\", SUBSYSTEM==\"hidraw\", ATTRS{idVendor}==\"1038\", ATTRS{idProduct}==\"2253\", TAG+=\"uaccess\"\r\n\r\n"
        "LABEL=\"headset_end\"\r\n");
    CHECK(supported.size() == 3);
    CHECK(supported.count(nova5) && supported.at(nova5) == "SteelSeries Arctis Nova (5/5X)");
    CHECK(supported.count(nova5x) && supported.at(nova5x) == "SteelSeries Arctis Nova (5/5X)");
    CHECK(supported.count(a50) && supported.at(a50) == "Logitech ASTRO A50 Gen 5");
    CHECK(ParseSupported("").empty());
    CHECK(ParseSupported("Error: unknown option\n").empty());

    // The battery poll names one headset and never uses JSON, which adds reads.
    CHECK(Arguments(nova5, false) == "-b -d 1038:2232 --timeout 1500");
    CHECK(Arguments(a50, true) == "-b -o json -d 046d:0b1c --timeout 1500");

    // Standard output.
    Battery b = ParseBattery("Found 1 supported device(s):\r\n HeadsetControl Test device (Test Device) [0xf00b:0xa00c]\r\n"
                             "Battery:\r\n\tStatus: BATTERY_AVAILABLE\r\n\tLevel: 42%\r\n\tVoltage: 3650 mV\r\n");
    CHECK(b.status == "BATTERY_AVAILABLE" && b.level == 42);
    b = ParseBattery("Battery:\n\tStatus: BATTERY_CHARGING\n");  // no level yet
    CHECK(b.status == "BATTERY_CHARGING" && b.level == -1);
    b = ParseBattery("Battery:\n\tStatus: BATTERY_UNAVAILABLE\nError: [battery] Headset not connected\n");
    CHECK(b.status == "BATTERY_UNAVAILABLE" && b.level == -1);
    CHECK(ParseBattery("Capabilities:\n\tStatus: x\n\tLevel: 9%\n").status.empty());
    CHECK(ParseBattery("No supported device found\n").status.empty());
    CHECK(ParseBattery("").status.empty());

    // Only connected, supported headsets without a built-in reading. An ignored one is never in `present`.
    CHECK(Targets({ nova5, mouse }, supported, { nova5 }).empty());
    CHECK(Targets({ mouse }, supported, {}).empty());
    CHECK(Targets({}, supported, {}).empty());
    CHECK((Targets({ nova5, a50, mouse }, supported, { nova5 }) == std::set<Id>{ a50 }));

    // Nothing to ask: never due. A headset that was just plugged in: at once. Otherwise about once a minute.
    CHECK(!Due({}, {}, 1000000));
    CHECK(Due({ a50 }, {}, 0));
    CHECK(!Due({ a50 }, { a50 }, 30000));
    CHECK(Due({ a50 }, { a50 }, 60000));
    CHECK(Due({ a50, nova5x }, { a50 }, 30000));

    if (!failures) std::printf("headsetcontrol_query_test: OK\n");
    return failures != 0;
}

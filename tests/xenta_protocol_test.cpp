#include "../src/drivers/xenta_protocol.h"

#include <cassert>
#include <cstdio>

int main() {
    xenta_protocol::BatteryReport report;
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x50, 0x41, 0x01, 0x45}, report));
    assert(report.model == 0x50 && report.event == 0x41 && report.state == 0x01 && report.level == 69);

    assert(xenta_protocol::ParseBatteryReport({0x03, 0x30, 0x40, 0x01, 0x64}, report));
    assert(report.model == 0x30 && report.event == 0x40 && report.level == 100);
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x3D, 0x40, 0x01, 0x32}, report));

    assert(!xenta_protocol::ParseBatteryReport({0x02, 0x50, 0x41, 0x01, 0x45}, report));
    assert(!xenta_protocol::ParseBatteryReport({0x03, 0x50, 0x01, 0x01, 0x45}, report));
    assert(!xenta_protocol::ParseBatteryReport({0x03, 0x50, 0x41, 0x01}, report));

    // "2.4G 8K HS Receiver" (1D57:FA65), captured from hardware: status frames on FF00:0001.
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x08, 0x40, 0x01, 0x41}, report));
    assert(report.model == 0x08 && report.state == 0x01 && report.level == 65);
    assert(xenta_protocol::IsStatusCollection(0xFA65, 0xFF00, 0x0001, 5, 0));
    assert(!xenta_protocol::IsStatusCollection(0xFA65, 0xFF01, 0x0002, 64, 64));  // its command channel
    assert(!xenta_protocol::IsStatusCollection(0xFA60, 0xFF00, 0x0001, 5, 0));
    assert(xenta_protocol::IsStatusCollection(0xFA60, 0x000A, 0x0000, 5, 0));

    // IO Nova SE on 1D57:FA60 (issue #3350): model 47, on battery at 100%.
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x47, 0x40, 0x01, 0x64}, report));
    assert(report.model == 0x47 && report.state == 0x01 && report.level == 100);

    // Attack Shark G3 Pro on 1D57:FA60 (79% on battery) and USB cable 1D57:212C (charging).
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x0E, 0x40, 0x01, 0x4F}, report));
    assert(report.model == 0x0E && report.event == 0x40 && report.state == 0x01 && report.level == 79);
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x0E, 0x40, 0x03, 0x51}, report));
    assert(report.model == 0x0E && report.state == 0x03 && report.level == 81);
    assert(xenta_protocol::IsStatusCollection(0x212C, 0x000A, 0x0000, 5, 0));
    assert(!xenta_protocol::IsStatusCollection(0x212C, 0xFF00, 0x0001, 5, 0));

    // Attack Shark X3: labeled units may report 0x4D, or the shared 0x10 tenths frame.
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x10, 0x40, 0x01, 0x09}, report));
    assert(xenta_protocol::DecodePercent(report.model, report.state, report.level, true) == 90);
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x4D, 0x40, 0x01, 0x08}, report));
    assert(xenta_protocol::IsX3Model(report.model));
    assert(xenta_protocol::DecodePercent(report.model, report.state, report.level, false) == 80);
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x4D, 0x40, 0x01, 0x4B}, report));
    assert(xenta_protocol::DecodePercent(report.model, report.state, report.level, false) == 75);
    xenta_protocol::BatteryReport awake, asleep;
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x10, 0x40, 0x01, 0x09}, awake));
    assert(xenta_protocol::ParseBatteryReport({0x03, 0x4D, 0x40, 0x01, 0x09}, asleep));
    assert(xenta_protocol::SameDecodedReading(awake, asleep, true, false));
    assert(xenta_protocol::SleepState(0x4D, 0x00));
    assert(!xenta_protocol::SleepState(0x55, 0x00));
    assert(xenta_protocol::ChargingState(0x03));
    assert(xenta_protocol::DecodePercent(0x4D, 0x02, 0x09, false) == 100);

    std::puts("xenta_protocol_test: ok");
    return 0;
}
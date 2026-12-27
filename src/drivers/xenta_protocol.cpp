#include "xenta_protocol.h"

namespace xenta_protocol {

bool ParseBatteryReport(const Bytes& bytes, BatteryReport& out) {
    if (bytes.size() < 5 || bytes[0] != 0x03 || (bytes[2] != 0x40 && bytes[2] != 0x41)) return false;
    out.model = bytes[1];
    out.event = bytes[2];
    out.state = bytes[3];
    out.level = bytes[4];
    return true;
}

bool IsX3Model(std::uint8_t model) {
    return model == 0x4D;
}

int DecodePercent(std::uint8_t model, std::uint8_t state, std::uint8_t level, bool tens) {
    if (state == 0x02) return 100;
    if (IsX3Model(model)) {
        if (level >= 1 && level <= 10) return level * 10;
        if (level >= 1 && level <= 100) return level;
        return -1;
    }
    if (tens) return (level >= 1 && level <= 10) ? level * 10 : -1;
    if (state == 0x01 && level >= 1 && level <= 100) return level;
    return -1;
}

bool ChargingState(std::uint8_t state) {
    return state == 0x02 || state == 0x03;
}

bool SleepState(std::uint8_t model, std::uint8_t state) {
    // attacksharkx3-linux: X3 firmware uses state 0x00 for sleep and 0x01 while awake.
    return state == 0x00 && (model == 0x10 || IsX3Model(model));
}

bool SameDecodedReading(const BatteryReport& a, const BatteryReport& b, bool tensA, bool tensB) {
    const int pa = DecodePercent(a.model, a.state, a.level, tensA);
    const int pb = DecodePercent(b.model, b.state, b.level, tensB);
    return pa >= 0 && pa == pb && ChargingState(a.state) == ChargingState(b.state);
}

bool IsStatusCollection(std::uint16_t pid, std::uint16_t page, std::uint16_t usage, int inLen, int outLen) {
    if (page == 0x000A) return inLen >= 5;
    return pid == 0xFA65 && page == 0xFF00 && usage == 0x0001 && inLen == 5 && outLen == 0;
}

}  // namespace xenta_protocol

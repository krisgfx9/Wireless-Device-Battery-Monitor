#pragma once

#include <cstdint>
#include <vector>

namespace xenta_protocol {

using Bytes = std::vector<std::uint8_t>;

struct BatteryReport {
    std::uint8_t model = 0;
    std::uint8_t event = 0;
    std::uint8_t state = 0;
    std::uint8_t level = 0;
};

bool ParseBatteryReport(const Bytes& bytes, BatteryReport& out);

// 0x4D is the X3 id from the shared Attack Shark table. Some labeled X3 units,
// including the hardware used for this change, only emit 0x10 battery frames.
bool IsX3Model(std::uint8_t model);

// Percent 0-100, or -1 when the level byte is not a usable reading.
// `tens` is the kXentaModels flag for 0x10 / Atlas. X3 accepts tenths, and a
// 0x4D frame may also carry a direct 0-100 value when the byte is above 10.
int DecodePercent(std::uint8_t model, std::uint8_t state, std::uint8_t level, bool tens);

bool ChargingState(std::uint8_t state);
bool SleepState(std::uint8_t model, std::uint8_t state);

// Two frames agree when they decode to the same percent, charging and sleep
// flags. Raw bytes can differ on X3 units that mix 0x4D and 0x10, or that
// flip the awake bit while the level stays put.
bool SameDecodedReading(const BatteryReport& a, const BatteryReport& b, bool tensA, bool tensB);

// True for the collection that broadcasts the status frames: usage page 000A on most receivers, FF00:0001
// (5-byte input, no output report) on the "2.4G 8K HS Receiver" variant of FA65.
bool IsStatusCollection(std::uint16_t pid, std::uint16_t page, std::uint16_t usage, int inLen, int outLen);

}  // namespace xenta_protocol

#pragma once
// A display-only estimate for the Arctis 7P+ receiver. Each poll supplies fresh
// DeviceStatus objects. Keep percent intact for history, alerts and diagnostics.
#include "../devices.h"

#include <algorithm>
#include <cstdint>
#include <string>
#include <vector>

namespace arctis_7p {

class DischargeEstimate {
    // SteelSeries rates the 7P+ for 30 hours. Start with four equal steps.
    // https://steelseries.com/gaming-headsets/arctis-7?color=white&model=Plus&primaryPlatform=ps5
    static constexpr int64_t kNominalStep = 30 * 3600 / 4;
    int64_t stepSeconds = kNominalStep;
    int64_t since = 0;
    int64_t lastPoll = 0;
    int level = -1;
    bool sawDrop = false;

public:
    void Apply(std::vector<DeviceStatus>& devices, int64_t now, int pollSeconds) {
        auto it = std::find_if(devices.begin(), devices.end(), [](const DeviceStatus& s) {
            return s.vid == 0x1038 && s.pid == 0x2212 && s.key == L"steelseries:2212";
        });
        if (it == devices.end() || !it->connected || it->asleep || !it->chargeKnown ||
            it->OnExternalPower() || it->percent <= 0 || it->percent > 100 || it->percent % 25 != 0) {
            *this = {};
            return;
        }

        // Don't count sleep, missed polls or clock changes as time on battery.
        if (now < lastPoll || now - lastPoll > pollSeconds + 60) *this = {};
        lastPoll = now;
        if (it->percent != level) {
            // The first observation may be halfway through a step. Learn only
            // between two adjacent drops, excluding very short or stalled steps.
            const bool drop = level - it->percent == 25;
            const int64_t duration = now - since;
            if (drop && sawDrop && duration >= 2 * 3600 && duration <= 12 * 3600)
                stepSeconds = duration;
            if (!drop) stepSeconds = kNominalStep;
            sawDrop = drop;
            level = it->percent;
            since = now;
        }

        // Never anticipate a new receiver level or report empty on our own.
        const int used = static_cast<int>(std::min<int64_t>(24, (now - since) * 25 / stepSeconds));
        it->levelText = L"~" + std::to_wstring(level - used) + L"%";
    }
};

}  // namespace arctis_7p

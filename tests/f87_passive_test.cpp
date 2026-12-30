// Offline replay only. No keyboard, HID API calls or device paths.
#include "../src/f87_passive.h"
#include "../src/battery_state.h"
#include <array>
#include <cassert>
#include <cstdio>

using Frame = std::array<BYTE, 20>;
Frame seal(Frame f) {
    f[19] = 0;
    for (int j = 0; j < 19; ++j) f[19] += f[j];
    return f;
}

int main() {
    HidColl c;
    c.vid = 0x3554; c.pid = 0xFA09; c.iface = 1;
    c.caps.UsagePage = 0xff02; c.caps.Usage = 2; c.caps.InputReportByteLength = 20;
    assert(f87::Channel(c));
    auto other = c; other.iface = 0;
    assert(f87::Receiver(other) && !f87::Channel(other));
    other = c; other.caps.UsagePage = 1;
    assert(!f87::Channel(other));
    other = c; other.caps.Usage = 6;
    assert(!f87::Channel(other));
    other = c; other.pid = 0xFA08;
    assert(!f87::Receiver(other) && !f87::Channel(other));
    other = c; other.caps.InputReportByteLength = 64;
    assert(!f87::Channel(other));
    auto battery = seal({0x13, 0x0A, 1, 0, 4, 5, 77, 1});
    int p = -1; bool charge = false;
    // Local F87 Pro listener's documented push from 2026-12-30. A regression
    // fixture only; the running app must never use it to populate the UI.
    Frame replay{0x13,0x0A,1,0,4,5,0x63,0x10,0,0,0,0,0,0,0,0,0,0,0,0x9A};
    assert(f87::Decode(replay.data(), 20, p, charge) && p == 99 && charge);
    assert(f87::Decode(battery.data(), 20, p, charge) && p == 77 && !charge);
    for (int pct = 0; pct <= 100; ++pct) {
        auto valid = seal({0x13, 0x0A, 1, 0xFA, 4, 5, (BYTE)pct, 0x10});
        assert(f87::Decode(valid.data(), 20, p, charge) && p == pct && charge);
    }
    assert(!f87::Decode(nullptr, 20, p, charge));
    for (int len = 0; len < 20; ++len) assert(!f87::Decode(battery.data(), len, p, charge));
    for (const auto& [index, value] : std::map<int, BYTE>{{0,0},{1,0x4A},{2,0},{4,2},{5,2},{6,101},{7,0xff}}) {
        auto bad = battery; bad[index] = value; bad = seal(bad);
        assert(!f87::Decode(bad.data(), bad.size(), p, charge));
    }
    auto corrupt = battery;
    corrupt[19] ^= 1;
    assert(!f87::Decode(corrupt.data(), 20, p, charge));

    // Manual 0x4A query reply (online, payload length 2, level at [5], state at [6]).
    auto qreply = seal({0x13, 0x4A, 1, 0x07, 2, 66, 0x10});
    assert(f87::DecodeQueryReply(qreply.data(), 20, p, charge) && p == 66 && charge);
    auto qreply2 = seal({0x13, 0x4A, 1, 0, 2, 0, 1});
    assert(f87::DecodeQueryReply(qreply2.data(), 20, p, charge) && p == 0 && !charge);
    for (int pct = 0; pct <= 100; ++pct) {
        auto q = seal({0x13, 0x4A, 1, 0, 2, (BYTE)pct, 1});
        assert(f87::DecodeQueryReply(q.data(), 20, p, charge) && p == pct && !charge);
    }
    for (const auto& [index, value] : std::map<int, BYTE>{{0,0},{1,0x0A},{2,0},{4,4},{5,101},{6,0x11}}) {
        auto bad = qreply; bad[index] = value; bad = seal(bad);
        assert(!f87::DecodeQueryReply(bad.data(), 20, p, charge));
    }
    auto qcorrupt = qreply;
    qcorrupt[19] ^= 1;
    assert(!f87::DecodeQueryReply(qcorrupt.data(), 20, p, charge));
    assert(!f87::DecodeQueryReply(qreply.data(), 19, p, charge));

    f87::Cache cache;
    battery_state::Reading reading;
    cache.SetListening({L"A", L"B"});
    auto first = cache.Take({L"A"}).at(0);
    assert(first.name == L"AULA F87PRO" && first.key == L"aula:f87-passive:A");
    assert(first.percent == -1 && !first.chargeKnown && !first.reportTick);
    assert(first.outcome == BatteryOutcome::NotYetRead && battery_state::CanApply(first, reading));
    assert(!battery_state::Observe(reading, first, 1).sample);
    assert(!cache.Receive(L"C", battery.data(), 20));
    assert(cache.Receive(L"A", battery.data(), 20));
    assert(cache.Take({L"B"}).at(0).percent < 0);
    auto sample = cache.Take({L"A"}).at(0);
    assert(sample.name == first.name && sample.key == first.key);
    auto tick = sample.reportTick;
    assert(tick && !sample.reportUtc.empty() && battery_state::Confirmed(sample));
    assert(battery_state::Observe(reading, sample, tick).sample);
    assert(battery_state::Resolve(sample, reading, tick, 60000, true).live);
    assert(!cache.Receive(L"A", corrupt.data(), 20));
    auto cached = cache.Take({L"A"}).at(0);
    assert(!battery_state::Observe(reading, cached, tick + 60'000).sample);
    auto view = battery_state::Resolve(cached, reading, tick + 60'000, 60000, true);
    assert(view.percent == 77 && view.readingTick == tick && !view.live);
    assert(view.state == battery_state::State::LastKnown);
    cache.SetListening({});
    assert(cache.Take({L"A", L"B"}).empty());
    cache.SetListening({L"A"});
    assert(cache.Take({L"A"}).at(0).outcome == BatteryOutcome::NotYetRead);
    assert(!cache.ReceiveQuery(L"C", 50, false));
    assert(cache.ReceiveQuery(L"A", 55, false));
    auto manual = cache.Take({L"A"}).at(0);
    assert(manual.outcome == BatteryOutcome::Reported && manual.percent == 55 && !manual.charging && manual.reportTick);
    puts("PASS - receiver channel, 0..100, flags, checksum, non-battery rejection, waiting, last-known and unplug");
}

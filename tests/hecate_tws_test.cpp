#include "../src/drivers/hecate_tws.h"

#include <cassert>
#include <cstdio>

int main() {
    // Live GX03 Ultra capture: both buds linked, 100%, not charging, payload length 9.
    const unsigned char full[] = { 0xD0, 0x35, 0xBB, 0x09, 0x00, 0x03, 0x64, 0x64, 0x00, 0x01 };
    auto r = hecate_tws::Parse(full, sizeof(full));
    assert(r.ok && r.connected && r.left == 100 && r.right == 100 && !r.leftCharging && !r.rightCharging);

    // Left 80% charging (0x80 | 80), right 65% discharging; battery-only command byte 0x01.
    const unsigned char diff[] = { 0xD0, 0x35, 0xBB, 0x03, 0x01, 0x03, 0xD0, 0x41 };
    r = hecate_tws::Parse(diff, sizeof(diff));
    assert(r.ok && r.connected && r.left == 80 && r.right == 65 && r.leftCharging && !r.rightCharging);

    // Only right bud linked.
    const unsigned char rightOnly[] = { 0xD0, 0x35, 0xBB, 0x03, 0x00, 0x02, 0x64, 0x2A };
    r = hecate_tws::Parse(rightOnly, sizeof(rightOnly));
    assert(r.ok && r.connected && r.left == -1 && r.right == 42 && !r.rightCharging);

    // Neither bud linked: valid frame, offline.
    const unsigned char offline[] = { 0xD0, 0x35, 0xBB, 0x09, 0x00, 0x00, 0x64, 0x64 };
    r = hecate_tws::Parse(offline, sizeof(offline));
    assert(r.ok && !r.connected);

    // Malformed frames and out-of-range levels are rejected.
    const unsigned char badMagic[] = { 0xD1, 0x35, 0xBB, 0x09, 0x00, 0x03, 0x50, 0x50 };
    assert(!hecate_tws::Parse(badMagic, sizeof(badMagic)).ok);
    const unsigned char badCmd[] = { 0xD0, 0x35, 0xBB, 0x09, 0x02, 0x03, 0x50, 0x50 };
    assert(!hecate_tws::Parse(badCmd, sizeof(badCmd)).ok);
    const unsigned char shortFrame[] = { 0xD0, 0x35, 0xBB, 0x03, 0x00, 0x03, 0x50 };
    assert(!hecate_tws::Parse(shortFrame, sizeof(shortFrame)).ok);
    const unsigned char badLevels[] = { 0xD0, 0x35, 0xBB, 0x03, 0x00, 0x03, 0x7F, 0x65 };
    assert(!hecate_tws::Parse(badLevels, sizeof(badLevels)).ok);

    std::printf("hecate_tws_test OK\n");
    return 0;
}

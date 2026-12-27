#pragma once
// HECATE TWS earbud battery status (GX03 Ultra 35BB:A217, verified on hardware).
// Protocol layout cross-checked with s0ng1v/Octans (GPL-3.0, https://github.com/s0ng1v/Octans,
// octans_proto_parse_hecate_tws in engine/family_request.c) and a live read on a GX03 Ultra 2.4 GHz
// receiver (35BB:A217) on Windows.
//
// Query on FF02:0002 (report D0, 64-byte reports): D0 35 BB 01 <cmd> (cmd = 00 status, 01 battery-only).
// Reply: D0 35 BB <len>=3..> <cmd:00|01> <link mask> <budA> <budB> ...
//   link mask bit 0 = bud A linked, bit 1 = bud B linked (0 = neither earbud linked)
//   bud byte: bit 7 = charging, bits 6..0 = percent 0..100
//   observed on GX03 Ultra (both in, 100%): D0 35 BB 09 00 03 64 64 00 01 27 01 1D ...

#include <cstddef>

namespace hecate_tws {

struct Reading {
    bool ok = false;
    bool connected = false;
    int left = -1;
    int right = -1;
    bool leftCharging = false;
    bool rightCharging = false;
};

inline Reading Parse(const unsigned char* r, size_t n) {
    Reading out;
    if (!r || n < 8 || r[0] != 0xD0 || r[1] != 0x35 || r[2] != 0xBB || r[3] < 3 || (r[4] != 0x00 && r[4] != 0x01))
        return out;
    const bool budA = (r[5] & 0x01) != 0;
    const bool budB = (r[5] & 0x02) != 0;
    out.ok = true;
    out.connected = budA || budB;
    if (!out.connected) return out;
    if (budA && (r[6] & 0x7F) <= 100) {
        out.left = r[6] & 0x7F;
        out.leftCharging = (r[6] & 0x80) != 0;
    }
    if (budB && (r[7] & 0x7F) <= 100) {
        out.right = r[7] & 0x7F;
        out.rightCharging = (r[7] & 0x80) != 0;
    }
    if (out.left < 0 && out.right < 0) out.ok = false;
    return out;
}

}  // namespace hecate_tws

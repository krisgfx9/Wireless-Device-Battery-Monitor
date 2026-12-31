# Ticktype EVO75s on its 2.4 GHz receiver

Hardware-tested on Windows against an EVO75s (`19F5:8F17`, release `0116`, manufacturer
`Ticktype`, USB product `EVO75s 2.4G`), with the keyboard awake and connected through its
2.4 GHz receiver.

## Device gate

Open only interface 1, top-level collection usage page `0001`, usage `0000`, unnumbered
64-byte input and output payloads (65 bytes including report ID in Windows HID caps), no
feature report, and the **exact** USB product string `EVO75s 2.4G`.

The vendor and product IDs are also used by other connection modes. Do not widen the gate to
19F5:8F01 (NuPhy WH80 receiver), another model, or a similar interface layout. This driver
does not change or replace the existing NuPhy driver or auto-detection. It does not cover USB
cable or Bluetooth operation of the EVO75s.

## Protocol source and read-only query

The protocol was obtained by inspecting the public Ticktype Web Configurator at
https://driver.qkcfg.com/ on 2026-12-28:

- `js/devices-CGqVFiTj.js`, type `Gcome` transport (`HidWebApi` sends report ID 0 and pads
  to a 64-byte send buffer; its response matcher strips the report ID byte with `slice:[8]`).
  The same module contains `Wi.getDeviceFuncInfo`: GET command `05`, address 0, length 56.
  Its cold `getDeviceFuncInfo(e)` returns the complete 56-byte function area. On the
  EVO75s's current web bundle, `js/KeyboardView-DxfHXdBp.js` loads this during connection
  initialization and also consumes the response's function buffer. The only hardware
  request BatteryHub sends is that single GET; no vendor web page or initialization,
  feature write, lighting command, or configuration write is needed.
- `js/CheckBattery-I7MFI_MS.js`, `CheckBattery`: the displayed battery is
  `(funcBuffer[32] & 0x7F)%`; bit 7 of `funcBuffer[32]` is the charging flag.

`HidDev` uses hidapi-style buffers: the first byte is report ID 0. Unnumbered payload bytes
start at index 1 in the outgoing buffer; incoming zero report IDs are removed by `Read`.
The complete 65-byte outgoing buffer is:

```text
00 55 05 00 38 38 00 00 00 00 00 00 ... 00
^  ^  ^  ^  ^  ^  ^  ^
ID flag cmd key sum len addr addr padding of the outgoing HID report; zeros fill the rest
```

The `0x38` checksum is `len + address_low + address_high + sum(payload)` modulo 256. The
function area is returned as follows (captured from the attached EVO75s):

```text
aa 05 00 47 38 00 00 00   50 00 aa bb 01 01 00 01 13 64 01 00 00 00 39 c5 bb 00 00
aa ff 01 01 00 00 64 02   01 01 ff 00 00 39 00 02 0a 00 01 01 00 ff ff ff 10 10 10 10
10 10 10 10 10 10 10 10   10 10 10 10
```

- Reply bytes 0..7 are `AA 05 00 checksum 38 00 00 00`. The checksum covers reply bytes
  4..63 modulo 256; the captured value is `0x47`.
- Function offsets 0..55 occupy reply bytes 8..63. Offset 32 is reply byte 40:
  `39` = `0b00111001`, giving **57%, not charging**. More queries with nothing changed
  returned the same value on the live device.

The driver checks the complete reply length, header, command, key, requested length and
address, reply checksum, and 7-bit percentage range (anything above 100 is rejected, not
clamped or wrapped). Bit 7 is independent of the level, including when the level is 100.
The driver marks the charge state as known; it does not flag battery health, millivolts,
or a second battery, or report a charge-complete event.

### Charging at 100% is a placeholder

The original capture above was on battery. Further read-only hardware checks on 2026-12-31
found that a charging reply carries a placeholder, not a trustworthy state of charge. On
the attached receiver, 84 valid `GetFunc(0)` replies over about 38.8 seconds all contained
`E4` at byte 40: `(0xE4 & 0x7F)` is 100%, and bit 7 is set. The retained BatteryHub history
for this device had reported 14% on battery at 17:42, then 100% with charging set at
18:08 and 18:39, 37% on battery at 18:54, and 100% with charging set again at 19:02
(UTC+8). Those sparse records do not give an independent state-of-charge measurement or
show when the battery was actually full. They do show that the charging percentage
cannot be used as a normal level or a completion signal.

When bit 7 is set and the 7-bit level is 100, the driver leaves `percent` at `-1` (unknown)
and reports `charging = true`. This follows the same policy as other drivers in this
repository for devices that report a charging placeholder. Other charging percentages
are still reported, without claiming the battery is full. The application keeps the last confirmed
on-battery percentage, if any, dimmed as last-known while displaying charging; it does
not feed the placeholder to history, low-battery alerts, charge estimates, or a
fully-charged notification. With no earlier on-battery percentage (for example, starting
the app while already charging), it shows charging without a number. Only `E4` was sampled
during charging; the driver does not assume that a different charging level means the
battery is full.

When bit 7 clears, the 7-bit level is reported normally, including a real 100% on battery.
The driver does not remember its own percentage across application restarts, estimate
the real level from the placeholder, or try to detect charge completion from it. A
last-known number is not a live reading or a claim that the battery is full.

One GET is sent per poll, with a 400 ms write timeout and an absolute 500 ms reply deadline.
Unrelated input reports are ignored while that deadline is running. If the write or reply
fails, the driver produces no reading for that poll (the app's usual last-known policy
applies); it does not retry foreign protocols. The query may keep the keyboard awake while
BatteryHub polls; use its normal pause/idle-preview options if desired.

## Regression tests

The unit test uses the captured reply (with battery values varied and checksums recalculated)
and a mock HID layer. It checks bounds, both power states, the charging placeholder policy,
missing-baseline charging, carried last-known values, unplugging to a real level (including
100%), full-charge alerts and the shared battery-state policy. It also checks all frame
fields, exact device/transport gating, writes and timeout bounds. It needs no keyboard.

```text
g++ -std=c++17 -O2 -Wall -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00 tests/ticktype_evo75s_driver_test.cpp src/drivers/ticktype_evo75s.cpp -o build/ticktype_evo75s_driver_test.exe
build/ticktype_evo75s_driver_test.exe
```

For a hardware check build `BatteryHub.exe`, keep the 2.4 GHz receiver connected and wake the
keyboard, then run `BatteryHub.exe --list` or `BatteryHub.exe --json` and look for
`EVO75s 2.4G [2.4 GHz receiver]` and the reported level. On the first capture the native
CLI returned 57% for this device. While charging, expect the charging state without a
fresh percentage; a retained lower number is last-known, not a live measurement.

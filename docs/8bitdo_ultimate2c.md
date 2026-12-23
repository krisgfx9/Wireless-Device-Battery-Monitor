# 8BitDo Ultimate 2C Wireless on 2.4 GHz

With stock firmware the Ultimate 2C reports its battery only over Bluetooth. On its 2.4 GHz dongle
(`2DC8:310A`) the level is available if both the controller and the dongle run the firmware patch from
[8bitdo-ultimate-2c-battery](https://github.com/GalaxyXYZ888/8bitdo-ultimate-2c-battery). BatteryHub does not
patch or flash anything. **Flashing can brick the controller or the dongle; read that project's warnings first.**

Tested on Windows 11 with one Ultimate 2C Wireless, Wukong Edition (controller firmware 1.09, dongle firmware
1.03, both patched). The level fell from 100% to 86% over about 1.5 hours of play, and Bluetooth also read 86%
after the controller was turned off and on.

## Protocol

The dongle's vendor collection `FF7A:0001` has 64-byte reports: requests use output report `81`, answers come
back as input report `02`.

| Request | Answer | Meaning |
|---|---|---|
| `81 05 05 00 00 00 08 00`, bytes 14-17 `68 83 00 00` | `02 05 00 00 05 00 08 00`, the address again at 14-17, data at 18-25 | The updater's flash read: 8 bytes at `0x8368`. The patch starts there with `30 65 04 EC 23 48 81 AB`; stock 1.03 firmware has zeros. |
| `81 05 B0 00` | `02 05 00 00 B0 00`, level at byte 18 | Battery percent, 1-100. 0 means the controller has not reported yet. Added by the patch. |

The first request only reads and is sent to every `2DC8:310A` device. The second is sent only when the first one
finds the patch. Without the patch the driver behaves as before. The charging state is not available on 2.4 GHz.

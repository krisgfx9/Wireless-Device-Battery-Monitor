# Windows AULA F87PRO passive build

Local changes dated 2026-12-30 on BatteryHub v1.1.5, commit c745b8f81357fd368a506d3080117f50b14d82f7. See LICENSE.

The Windows inventory excludes 3554:FA09 before opening a device. A separate source inspects cached HID collection capabilities at startup and on device changes. It can arm an overlapped ReadFile only on MI_01 FF02:0002, input length 20. The target stays excluded even when the channel is absent or busy. The polling worker can consume a validated notification from memory. HID diagnostics and generic drivers cannot query the target. Poll intervals never trigger battery requests to it. Other products and Linux keep their original protocols.

The owner identified the keyboard as AULA F87PRO. The receiver ID alone cannot distinguish models. The existing device key and F87-status.txt filename are preserved for compatibility. See the public protocol reference at https://github.com/akapzg/2.4Gbattery/blob/main/tray_app.py. Only online 13 0A notifications of subtype 05 with a valid additive checksum, percentage and power flag are used. A cached measurement retains its original receipt time. No wake or sleep inference is made from silence. The nonresident --list, --json and diagnostic commands do not start a listener or get its cache.

## Manual F87 read (2026-12-30)

Battery power: the keyboard usually pushes one `0x0A` status when the cable is unplugged, then stops
reporting and the reading becomes last-known. The device submenu for AULA F87PRO has
**立即读取 F87 电量（手动查询）**: that click (or the shortcut below) sends one read-only `13 4A ...` query
(`f87::QueryBatteryNow`, short retry deadline, accepting only an online
`0x13 0x4A 01 .. 02 <level> <state>` reply with a valid checksum) and stores the reply in the cache.
A successful read refreshes the widget, `F87-status.txt` and the snapshot immediately.
The manual action never runs automatically; the startup poll sends nothing.
The same action has a global shortcut, `Ctrl+Alt+Shift+B` by default
(hotkeys::Action::ReadF87; configurable in Settings > Sound and shortcuts > Keyboard shortcuts...).

Automatic read while awake (2026-12-30): raw keyboard input (usage page 0x01, usage 0x06,
`RIDEV_INPUTSINK`) is registered on the hidden window only to notice that the F87 receiver
(`VID_3554&PID_FA09`) was used; key codes are never read, stored or logged. A key press marks
the keyboard awake for two minutes. While awake, each battery poll (default 60 s, the same
cadence as the mice) calls `f87::QueryBatteryNow` once and refreshes the widget, `F87-status.txt`
and the snapshot, so the reading stays current like the mouse. With no key activity for two
minutes, automatic queries stop completely and the device returns to listen-only mode.
A failed automatic query (no reply, so the keyboard is asleep) clears the awake marker at once,
so it is not poked again until the next key press.

## Rebuild on x64 Windows

Use PowerShell 7, Python 3.10+ and llvm-mingw UCRT x64. The original build used llvm-mingw-20261215-ucrt-x86_64.zip from https://github.com/mstorsjo/llvm-mingw/releases/tag/20261215 with SHA-256 3a8a99a53ba23f48e8f9c41214e3170a97aeb1b0b7d9dd2eb4e2c514669a2797. Extract under build/tools or put its bin directory on PATH. Run from this source tree.

    python scripts/build_f87.py

This builds build/BatteryHub.exe with embedded translations and the dev channel. Settings use the upstream app's user profile. No startup repair is performed. Run a single copy of the tray app at a time.

## Offline validation

With the compiler on PATH, use these PowerShell commands. The regression case from an earlier documented local report is a test fixture only.

    foreach ($case in 'hid_inventory_test','battery_state_test','reading_freshness_test','f87_passive_test') {
        clang++.exe -std=c++17 -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00 -static "tests/$case.cpp" -o "build/$case.exe"
        if ($LASTEXITCODE) { throw "Compilation failed" }
        & ".\build\$case.exe"
        if ($LASTEXITCODE) { throw "Test failed" }
    }

## Optional receiver test

This runs just the read-only event source for up to 90 seconds. An open channel does not guarantee a notification. An idle keyboard need not be disturbed for the test.

    clang++.exe -std=c++17 -D_WIN32_WINNT=0x0A00 -DWINVER=0x0A00 -static '-Wl,--gc-sections' tests/f87_listen_check.cpp build/obj/src_hid.o build/obj/src_hid_listener.o -lhid -lsetupapi -lole32 -o build/f87_listen_check.exe
    & .\build\f87_listen_check.exe

#pragma once
// Monitor-bound Present FPS via an elevated ETW broker (no game injection).
#include <windows.h>

namespace fps {
void Start();
void Stop();
void SetMonitor(HMONITOR mon);
int Current();
// Elevated worker: WirelessBattery.exe --fps-broker
int RunBroker();
}

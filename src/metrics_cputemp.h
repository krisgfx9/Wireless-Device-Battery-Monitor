#pragma once
// CPU package / die temperature (°C). HWiNFO SM → LibreHardwareMonitor WMI → ACPI thermal zone.
namespace cputemp {
int Sample();   // -1 if unknown
void Shutdown();
}

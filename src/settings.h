#pragma once

#include <string>

namespace settings {

void LoadHidden();
bool IsHidden(const std::wstring &key);
// Toggles visibility and immediately saves the hidden-device list.
void ToggleHidden(const std::wstring &key);

bool LoadWidgetMode();
void SaveWidgetMode(bool enabled);
bool LoadHideLastKnown();
void SaveHideLastKnown(bool enabled);

bool AutostartEnabled();
void SetAutostart(bool enabled);

} // namespace settings

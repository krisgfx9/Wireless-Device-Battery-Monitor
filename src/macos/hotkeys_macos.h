#pragma once
// Native macOS global hotkeys (Carbon RegisterEventHotKey), macOS shortcut conflict catalog,
// and native Cocoa ShortcutsWindowController.
// Header hygiene: includes only portable shared headers and standard C++ headers (no Win32 headers).

#include "../hotkey_model.h"

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace hotkeys_macos {

struct AudioDeviceInfo {
    std::wstring id;
    std::wstring name;
    bool capture = false;
};

// Maps a Windows virtual-key code (hotkeys::Combo::vk) to a macOS Carbon virtual keycode.
// Returns false for unmapped keys (explicitly avoiding defaulting to 0 == kVK_ANSI_A).
bool VkToMacKeyCode(unsigned vk, uint32_t& outKeyCode);

// Maps a macOS virtual keycode back to a Windows virtual-key code (0 if unmapped).
unsigned MacKeyCodeToVk(uint16_t macKeyCode);

// Maps hotkeys::kWin / kCtrl / kAlt / kShift to Carbon cmdKey / controlKey / optionKey / shiftKey.
uint32_t ModsToCarbonMods(unsigned mods);

// Formats a combo for native macOS UI using Command (⌘), Control (⌃), Option (⌥), Shift (⇧).
std::wstring MacComboText(const hotkeys::Combo& c);

struct MacShortcutEntry {
    hotkeys::Combo combo;
    std::wstring keys;
    std::wstring what;
    std::wstring where;
    bool global = false;
};

const std::vector<MacShortcutEntry>& MacCatalog();
std::vector<const MacShortcutEntry*> LookupMacCatalog(const hotkeys::Combo& c);
std::vector<const MacShortcutEntry*> SearchMacCatalog(const std::wstring& query);

// Probes whether a combo can be registered with Carbon RegisterEventHotKey right now.
// Returns false for unmapped VKs or combos reserved by macOS / another app.
bool IsComboAvailable(const hotkeys::Combo& c);

// Registers all enabled bindings globally via Carbon RegisterEventHotKey.
// Returns indices into `bindings` that are enabled but failed to register.
std::vector<size_t> RegisterBindings(const std::vector<hotkeys::Binding>& bindings,
                                     std::function<void(size_t bindingIndex)> onTriggered);

// Unregisters all currently registered global hotkeys.
void UnregisterAll();

// Shows the native Cocoa Keyboard Shortcuts window.
void ShowShortcutsWindow(const std::vector<hotkeys::Binding>& bindings,
                         const std::vector<AudioDeviceInfo>& audioDevices,
                         std::function<void(const std::vector<hotkeys::Binding>&)> onSave,
                         std::function<void()> onClosed = nullptr);

bool IsShortcutsWindowOpen();
void CloseShortcutsWindow();

}  // namespace hotkeys_macos

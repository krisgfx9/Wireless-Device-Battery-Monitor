#import "hotkeys_macos.h"
#include "../i18n.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <Foundation/Foundation.h>

#include <algorithm>
#include <cwctype>
#include <mutex>

namespace {

std::wstring Utf8ToWide(const std::string& s) {
    std::wstring out;
    out.reserve(s.size());
    size_t i = 0;
    while (i < s.size()) {
        unsigned char c = static_cast<unsigned char>(s[i]);
        unsigned int cp = 0;
        int len = 0;
        if (c < 0x80) { cp = c; len = 1; }
        else if ((c & 0xE0) == 0xC0) { cp = c & 0x1F; len = 2; }
        else if ((c & 0xF0) == 0xE0) { cp = c & 0x0F; len = 3; }
        else if ((c & 0xF8) == 0xF0) { cp = c & 0x07; len = 4; }
        else { cp = 0xFFFD; len = 1; }
        if (i + static_cast<size_t>(len) > s.size()) { cp = 0xFFFD; len = 1; }
        for (int k = 1; k < len; k++) {
            unsigned char d = static_cast<unsigned char>(s[i + k]);
            if ((d & 0xC0) != 0x80) { cp = 0xFFFD; break; }
            cp = (cp << 6) | (d & 0x3F);
        }
        out.push_back(static_cast<wchar_t>(cp));
        i += static_cast<size_t>(len);
    }
    return out;
}

std::string WideToUtf8(const std::wstring& s) {
    std::string out;
    out.reserve(s.size() * 2);
    for (wchar_t wc : s) {
        unsigned int cp = static_cast<unsigned int>(wc);
        if (cp < 0x80) {
            out.push_back(static_cast<char>(cp));
        } else if (cp < 0x800) {
            out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x10000) {
            out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else if (cp < 0x110000) {
            out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
            out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
        } else {
            out.push_back(static_cast<char>(0xEF));
            out.push_back(static_cast<char>(0xBF));
            out.push_back(static_cast<char>(0xBD));
        }
    }
    return out;
}

using hotkeys::Action;
using hotkeys::Binding;
using hotkeys::Combo;

struct VkMacPair {
    unsigned vk;
    uint16_t mac;
};

constexpr VkMacPair kVkMacTable[] = {
    // Letters (note: Carbon kVK_ANSI_* codes are NOT alphabetical)
    { 'A', kVK_ANSI_A }, { 'B', kVK_ANSI_B }, { 'C', kVK_ANSI_C }, { 'D', kVK_ANSI_D },
    { 'E', kVK_ANSI_E }, { 'F', kVK_ANSI_F }, { 'G', kVK_ANSI_G }, { 'H', kVK_ANSI_H },
    { 'I', kVK_ANSI_I }, { 'J', kVK_ANSI_J }, { 'K', kVK_ANSI_K }, { 'L', kVK_ANSI_L },
    { 'M', kVK_ANSI_M }, { 'N', kVK_ANSI_N }, { 'O', kVK_ANSI_O }, { 'P', kVK_ANSI_P },
    { 'Q', kVK_ANSI_Q }, { 'R', kVK_ANSI_R }, { 'S', kVK_ANSI_S }, { 'T', kVK_ANSI_T },
    { 'U', kVK_ANSI_U }, { 'V', kVK_ANSI_V }, { 'W', kVK_ANSI_W }, { 'X', kVK_ANSI_X },
    { 'Y', kVK_ANSI_Y }, { 'Z', kVK_ANSI_Z },
    // Digits
    { '0', kVK_ANSI_0 }, { '1', kVK_ANSI_1 }, { '2', kVK_ANSI_2 }, { '3', kVK_ANSI_3 },
    { '4', kVK_ANSI_4 }, { '5', kVK_ANSI_5 }, { '6', kVK_ANSI_6 }, { '7', kVK_ANSI_7 },
    { '8', kVK_ANSI_8 }, { '9', kVK_ANSI_9 },
    // Function keys F1..F20
    { 0x70, kVK_F1 },  { 0x71, kVK_F2 },  { 0x72, kVK_F3 },  { 0x73, kVK_F4 },
    { 0x74, kVK_F5 },  { 0x75, kVK_F6 },  { 0x76, kVK_F7 },  { 0x77, kVK_F8 },
    { 0x78, kVK_F9 },  { 0x79, kVK_F10 }, { 0x7A, kVK_F11 }, { 0x7B, kVK_F12 },
    { 0x7C, kVK_F13 }, { 0x7D, kVK_F14 }, { 0x7E, kVK_F15 }, { 0x7F, kVK_F16 },
    { 0x80, kVK_F17 }, { 0x81, kVK_F18 }, { 0x82, kVK_F19 }, { 0x83, kVK_F20 },
    // Navigation & editing
    { 0x08, kVK_Delete },        // Backspace
    { 0x09, kVK_Tab },
    { 0x0D, kVK_Return },
    { 0x1B, kVK_Escape },
    { 0x20, kVK_Space },
    { 0x21, kVK_PageUp },
    { 0x22, kVK_PageDown },
    { 0x23, kVK_End },
    { 0x24, kVK_Home },
    { 0x25, kVK_LeftArrow },
    { 0x26, kVK_UpArrow },
    { 0x27, kVK_RightArrow },
    { 0x28, kVK_DownArrow },
    { 0x2D, kVK_Help },          // Insert / Help
    { 0x2E, kVK_ForwardDelete }, // Delete
    // Numpad
    { 0x60, kVK_ANSI_Keypad0 }, { 0x61, kVK_ANSI_Keypad1 }, { 0x62, kVK_ANSI_Keypad2 },
    { 0x63, kVK_ANSI_Keypad3 }, { 0x64, kVK_ANSI_Keypad4 }, { 0x65, kVK_ANSI_Keypad5 },
    { 0x66, kVK_ANSI_Keypad6 }, { 0x67, kVK_ANSI_Keypad7 }, { 0x68, kVK_ANSI_Keypad8 },
    { 0x69, kVK_ANSI_Keypad9 },
    { 0x6A, kVK_ANSI_KeypadMultiply },
    { 0x6B, kVK_ANSI_KeypadPlus },
    { 0x6D, kVK_ANSI_KeypadMinus },
    { 0x6E, kVK_ANSI_KeypadDecimal },
    { 0x6F, kVK_ANSI_KeypadDivide },
    // Punctuation
    { 0xBB, kVK_ANSI_Equal },
    { 0xBD, kVK_ANSI_Minus },
    { 0xBC, kVK_ANSI_Comma },
    { 0xBE, kVK_ANSI_Period },
    { 0xBA, kVK_ANSI_Semicolon },
    { 0xBF, kVK_ANSI_Slash },
    { 0xC0, kVK_ANSI_Grave },
    { 0xDB, kVK_ANSI_LeftBracket },
    { 0xDC, kVK_ANSI_Backslash },
    { 0xDD, kVK_ANSI_RightBracket },
    { 0xDE, kVK_ANSI_Quote },
    // Audio keys
    { 0xAD, kVK_Mute },
    { 0xAE, kVK_VolumeDown },
    { 0xAF, kVK_VolumeUp },
};

constexpr OSType kHotKeySig = 'BHUB';
constexpr OSType kProbeSig = 'BHPR';

std::mutex g_hkMu;
std::vector<EventHotKeyRef> g_registeredRefs;
std::function<void(size_t)> g_onTriggered;
EventHandlerRef g_handlerRef = nullptr;

OSStatus HotKeyEventHandler(EventHandlerCallRef, EventRef event, void*) {
    EventHotKeyID hkId{};
    OSStatus err = GetEventParameter(event, kEventParamDirectObject, typeEventHotKeyID,
                                     nullptr, sizeof(hkId), nullptr, &hkId);
    if (err != noErr || hkId.signature != kHotKeySig || hkId.id == 0) return noErr;

    std::function<void(size_t)> cb;
    {
        std::lock_guard<std::mutex> lock(g_hkMu);
        cb = g_onTriggered;
    }
    if (cb) cb(static_cast<size_t>(hkId.id - 1));
    return noErr;
}

void EnsureEventHandlerInstalledLocked() {
    if (g_handlerRef) return;
    EventTypeSpec spec{ kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&HotKeyEventHandler, 1, &spec, nullptr, &g_handlerRef);
}

NSString* ToNS(const std::wstring& s) {
    std::string u = WideToUtf8(s);
    if (u.empty()) return @"";
    NSString* ns = [[NSString alloc] initWithBytes:u.data() length:u.size() encoding:NSUTF8StringEncoding];
    return ns ? ns : @"";
}

std::wstring FromNS(NSString* ns) {
    if (!ns) return {};
    const char* u = [ns UTF8String];
    return u ? Utf8ToWide(u) : std::wstring{};
}

const wchar_t* ActionText(Action a) {
    switch (a) {
        case Action::MicMute: return T(L"Mute the default microphone");
        case Action::Deafen: return T(L"Mute the default speakers or headset (deafen)");
        case Action::MuteDevice: return T(L"Mute a device");
        case Action::SwitchOutput: return T(L"Switch output device");
        case Action::SwitchInput: return T(L"Switch input device");
        case Action::AppVolumes: return T(L"Open app volumes");
        default: return T(L"Make a device the default");
    }
}

enum class StatusLevel { Neutral, Good, Warn, Bad };

}  // namespace

// ---- hotkeys_macos core API ----------------------------------------------------------------------

namespace hotkeys_macos {

bool VkToMacKeyCode(unsigned vk, uint32_t& outKeyCode) {
    if (vk == 0) return false;
    for (const auto& entry : kVkMacTable) {
        if (entry.vk == vk) {
            outKeyCode = static_cast<uint32_t>(entry.mac);
            return true;
        }
    }
    return false;
}

unsigned MacKeyCodeToVk(uint16_t macKeyCode) {
    if (macKeyCode == kVK_ANSI_KeypadEnter) return 0x0D;
    for (const auto& entry : kVkMacTable) {
        if (entry.mac == macKeyCode) return entry.vk;
    }
    return 0;
}

uint32_t ModsToCarbonMods(unsigned mods) {
    uint32_t out = 0;
    if (mods & hotkeys::kWin) out |= cmdKey;
    if (mods & hotkeys::kCtrl) out |= controlKey;
    if (mods & hotkeys::kAlt) out |= optionKey;
    if (mods & hotkeys::kShift) out |= shiftKey;
    return out;
}

std::wstring MacComboText(const Combo& c) {
    std::wstring s;
    if (c.mods & hotkeys::kCtrl) s += L"⌃";
    if (c.mods & hotkeys::kAlt) s += L"⌥";
    if (c.mods & hotkeys::kShift) s += L"⇧";
    if (c.mods & hotkeys::kWin) s += L"⌘";
    if (c.vk) s += hotkeys::KeyName(c.vk);
    return s;
}

const std::vector<MacShortcutEntry>& MacCatalog() {
    static const std::vector<MacShortcutEntry> catalog = [] {
        std::vector<MacShortcutEntry> v;
        auto add = [&](unsigned mods, unsigned vk, const wchar_t* what, const wchar_t* where, bool global) {
            Combo c{ mods, vk };
            v.push_back({ c, MacComboText(c), what, where, global });
        };
        using hotkeys::kWin;
        using hotkeys::kCtrl;
        using hotkeys::kAlt;
        using hotkeys::kShift;

        // Global macOS system shortcuts
        add(kWin, ' ', L"Open Spotlight search", L"macOS", true);
        add(kWin | kAlt, ' ', L"Open Finder search window", L"macOS", true);
        add(kWin, 0x09, L"Switch between open apps", L"macOS", true);
        add(kWin | kShift, 0x09, L"Switch apps backwards", L"macOS", true);
        add(kWin | kAlt, 0x1B, L"Force Quit Applications", L"macOS", true);
        add(kWin | kCtrl, 'Q', L"Lock screen immediately", L"macOS", true);
        add(kWin | kShift, 'Q', L"Log out of macOS user account", L"macOS", true);
        add(kWin | kShift, '3', L"Save full-screen screenshot", L"macOS", true);
        add(kWin | kShift, '4', L"Capture selected screen area", L"macOS", true);
        add(kWin | kShift, '5', L"Open Screenshot & Screen Recording", L"macOS", true);
        add(kWin | kCtrl, ' ', L"Open Character Viewer (Emoji & Symbols)", L"macOS", true);
        add(kWin | kAlt, 'D', L"Show or hide the Dock", L"macOS", true);
        add(kCtrl, 0x26, L"Mission Control", L"macOS", true);
        add(kCtrl, 0x28, L"Application windows (App Exposé)", L"macOS", true);
        add(kCtrl, 0x25, L"Move left a Space", L"macOS", true);
        add(kCtrl, 0x27, L"Move right a Space", L"macOS", true);
        add(kWin | kCtrl, 'F', L"Toggle full screen", L"macOS", true);
        add(kCtrl, ' ', L"Select previous input source", L"macOS", true);
        add(kCtrl | kAlt, ' ', L"Select next input source", L"macOS", true);

        // Standard macOS application shortcuts
        add(kWin, 'Q', L"Quit the active app", L"Most macOS apps", false);
        add(kWin, 'W', L"Close the front window / tab", L"Most macOS apps", false);
        add(kWin, 'H', L"Hide the windows of the front app", L"Most macOS apps", false);
        add(kWin | kAlt, 'H', L"Hide all other apps", L"Most macOS apps", false);
        add(kWin, 'M', L"Minimize the front window", L"Most macOS apps", false);
        add(kWin | kAlt, 'M', L"Minimize all windows of the front app", L"Most macOS apps", false);
        add(kWin, 'A', L"Select all", L"Most macOS apps", false);
        add(kWin, 'C', L"Copy", L"Most macOS apps", false);
        add(kWin, 'V', L"Paste", L"Most macOS apps", false);
        add(kWin, 'X', L"Cut", L"Most macOS apps", false);
        add(kWin, 'Z', L"Undo", L"Most macOS apps", false);
        add(kWin | kShift, 'Z', L"Redo", L"Most macOS apps", false);
        add(kWin, 'S', L"Save", L"Most macOS apps", false);
        add(kWin, 'O', L"Open", L"Most macOS apps", false);
        add(kWin, 'N', L"New window / document", L"Most macOS apps", false);
        add(kWin, 'T', L"New tab", L"Most macOS apps", false);
        add(kWin, 'F', L"Find", L"Most macOS apps", false);
        add(kWin, 'P', L"Print", L"Most macOS apps", false);
        add(kWin, 'R', L"Reload / Refresh", L"Browsers", false);
        add(kWin | kShift, 'T', L"Reopen closed tab", L"Browsers", false);
        add(kWin, 0xBC, L"Open Settings", L"Most macOS apps", false);

        // Voice / Conferencing apps on macOS
        add(kWin | kShift, 'M', L"Mute the microphone", L"Discord, Teams", false);
        add(kWin | kShift, 'D', L"Deafen", L"Discord", false);
        add(kWin | kShift, 'A', L"Mute or unmute audio", L"Zoom", false);
        add(kWin | kShift, 'V', L"Start or stop video", L"Zoom", false);
        add(kWin | kShift, 'O', L"Toggle camera", L"Teams", false);
        add(kWin | kShift, 'K', L"Raise hand", L"Teams", false);
        return v;
    }();
    return catalog;
}

std::vector<const MacShortcutEntry*> LookupMacCatalog(const Combo& c) {
    std::vector<const MacShortcutEntry*> hits;
    for (const auto& entry : MacCatalog()) {
        if (entry.combo == c) hits.push_back(&entry);
    }
    return hits;
}

std::vector<const MacShortcutEntry*> SearchMacCatalog(const std::wstring& query) {
    std::vector<const MacShortcutEntry*> hits;
    std::wstring q = hotkeys::Lower(hotkeys::Trim(query));
    Combo parsed;
    bool isCombo = !q.empty() && hotkeys::ParseCombo(q, parsed, true);
    for (const auto& entry : MacCatalog()) {
        bool match = false;
        if (q.empty()) match = true;
        else if (isCombo && parsed.vk) match = (entry.combo == parsed);
        else if (isCombo) match = ((entry.combo.mods & parsed.mods) == parsed.mods);
        else {
            match = hotkeys::Lower(entry.keys).find(q) != std::wstring::npos ||
                    hotkeys::Lower(hotkeys::ComboText(entry.combo)).find(q) != std::wstring::npos ||
                    hotkeys::Lower(entry.what).find(q) != std::wstring::npos ||
                    hotkeys::Lower(entry.where).find(q) != std::wstring::npos;
        }
        if (match) hits.push_back(&entry);
    }
    return hits;
}

bool IsComboAvailable(const Combo& c) {
    uint32_t macVk = 0;
    if (!VkToMacKeyCode(c.vk, macVk)) return false;
    EventHotKeyID probeId{ kProbeSig, 0xBFFE };
    EventHotKeyRef ref = nullptr;
    OSStatus st = RegisterEventHotKey(macVk, ModsToCarbonMods(c.mods), probeId,
                                      GetEventDispatcherTarget(), 0, &ref);
    if (st != noErr || !ref) return false;
    UnregisterEventHotKey(ref);
    return true;
}

std::vector<size_t> RegisterBindings(const std::vector<Binding>& bindings,
                                     std::function<void(size_t bindingIndex)> onTriggered) {
    UnregisterAll();
    std::vector<size_t> failed;
    std::lock_guard<std::mutex> lock(g_hkMu);
    EnsureEventHandlerInstalledLocked();
    g_onTriggered = std::move(onTriggered);

    for (size_t i = 0; i < bindings.size() && i < 64; i++) {
        const auto& b = bindings[i];
        if (!b.enabled) continue;
        uint32_t macVk = 0;
        if (!VkToMacKeyCode(b.combo.vk, macVk)) {
            failed.push_back(i);
            continue;
        }
        EventHotKeyID hkId{ kHotKeySig, static_cast<UInt32>(i + 1) };
        EventHotKeyRef ref = nullptr;
        OSStatus st = RegisterEventHotKey(macVk, ModsToCarbonMods(b.combo.mods), hkId,
                                          GetEventDispatcherTarget(), 0, &ref);
        if (st != noErr || !ref) {
            failed.push_back(i);
        } else {
            g_registeredRefs.push_back(ref);
        }
    }
    return failed;
}

void UnregisterAll() {
    std::lock_guard<std::mutex> lock(g_hkMu);
    for (EventHotKeyRef ref : g_registeredRefs) {
        if (ref) UnregisterEventHotKey(ref);
    }
    g_registeredRefs.clear();
    g_onTriggered = nullptr;
}

}  // namespace hotkeys_macos

// ---- Cocoa ShortcutsWindowController -------------------------------------------------------------

@interface BHHotkeyCaptureView : NSView
@property (nonatomic, assign) Combo combo;
@property (nonatomic, copy) void (^onComboChanged)(Combo combo);
@end

@implementation BHHotkeyCaptureView {
    BOOL _focused;
}

- (BOOL)acceptsFirstResponder { return YES; }

- (BOOL)becomeFirstResponder {
    _focused = YES;
    [self setNeedsDisplay:YES];
    return YES;
}

- (BOOL)resignFirstResponder {
    _focused = NO;
    [self setNeedsDisplay:YES];
    return YES;
}

- (void)mouseDown:(NSEvent*)event {
    (void)event;
    [[self window] makeFirstResponder:self];
}

- (void)keyDown:(NSEvent*)event {
    unsigned short kc = [event keyCode];
    NSEventModifierFlags flags = [event modifierFlags] & NSEventModifierFlagDeviceIndependentFlagsMask;

    // Plain Esc clears the captured shortcut; Tab without modifiers moves focus.
    if (kc == kVK_Escape && (flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagShift)) == 0) {
        self.combo = Combo{};
        [self setNeedsDisplay:YES];
        if (self.onComboChanged) self.onComboChanged(self.combo);
        return;
    }
    if (kc == kVK_Tab && (flags & (NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption)) == 0) {
        [[self window] selectNextKeyView:self];
        return;
    }

    unsigned vk = hotkeys_macos::MacKeyCodeToVk(kc);
    if (vk == 0) {
        NSBeep();
        return;
    }

    unsigned mods = 0;
    if (flags & NSEventModifierFlagCommand) mods |= hotkeys::kWin;
    if (flags & NSEventModifierFlagControl) mods |= hotkeys::kCtrl;
    if (flags & NSEventModifierFlagOption) mods |= hotkeys::kAlt;
    if (flags & NSEventModifierFlagShift) mods |= hotkeys::kShift;

    // Avoid capturing plain typing keys without Cmd/Ctrl/Option.
    if ((mods & (hotkeys::kWin | hotkeys::kCtrl | hotkeys::kAlt)) == 0) {
        mods |= hotkeys::kCtrl | hotkeys::kAlt;
    }

    self.combo = Combo{ mods, vk };
    [self setNeedsDisplay:YES];
    if (self.onComboChanged) self.onComboChanged(self.combo);
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = [self bounds];
    NSBezierPath* bg = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 1, 1) xRadius:5 yRadius:5];
    [[NSColor textBackgroundColor] setFill];
    [bg fill];

    [(_focused ? [NSColor controlAccentColor] : [NSColor separatorColor]) setStroke];
    [bg setLineWidth:(_focused ? 2.0 : 1.0)];
    [bg stroke];

    NSString* text = nil;
    NSColor* textColor = nil;
    if (self.combo.vk != 0) {
        text = ToNS(hotkeys_macos::MacComboText(self.combo));
        textColor = [NSColor labelColor];
    } else {
        text = _focused ? ToNS(T(L"Press shortcut keys...")) : ToNS(T(L"Click and press keys"));
        textColor = [NSColor placeholderTextColor];
    }

    NSDictionary* attrs = @{
        NSFontAttributeName: [NSFont systemFontOfSize:13 weight:(self.combo.vk ? NSFontWeightMedium : NSFontWeightRegular)],
        NSForegroundColorAttributeName: textColor,
    };
    NSSize ts = [text sizeWithAttributes:attrs];
    NSRect tr = NSMakeRect(10, (bounds.size.height - ts.height) / 2.0, bounds.size.width - 20, ts.height);
    [text drawInRect:tr withAttributes:attrs];
}

@end

@interface BHShortcutsWindowController : NSWindowController <NSWindowDelegate, NSTableViewDataSource, NSTableViewDelegate>
- (instancetype)initWithBindings:(const std::vector<Binding>&)bindings
                    audioDevices:(const std::vector<hotkeys_macos::AudioDeviceInfo>&)devices
                          onSave:(std::function<void(const std::vector<Binding>&)>)onSave
                        onClosed:(std::function<void()>)onClosed;
@end

@implementation BHShortcutsWindowController {
    std::vector<Binding> _list;
    std::vector<hotkeys_macos::AudioDeviceInfo> _devices;
    std::vector<std::wstring> _deviceChoiceIds;
    std::vector<std::wstring> _deviceChoiceNames;
    std::vector<hotkeys::DeviceRef> _cycleChoices;
    std::vector<bool> _cycleChecked;
    std::vector<const hotkeys_macos::MacShortcutEntry*> _catalogHits;
    std::function<void(const std::vector<Binding>&)> _onSave;
    std::function<void()> _onClosed;

    NSTableView* _bindingsTable;
    NSPopUpButton* _actionPopup;
    NSPopUpButton* _devicePopup;
    NSScrollView* _cycleScroll;
    NSTableView* _cycleTable;
    NSTextField* _cycleHintLabel;
    BHHotkeyCaptureView* _keyCapture;
    NSTextField* _statusLabel;
    NSButton* _addButton;
    NSButton* _updateButton;
    NSButton* _removeButton;
    NSSearchField* _searchField;
    NSTextField* _countLabel;
    NSTableView* _catalogTable;
    BOOL _notifiedClose;
}

- (instancetype)initWithBindings:(const std::vector<Binding>&)bindings
                    audioDevices:(const std::vector<hotkeys_macos::AudioDeviceInfo>&)devices
                          onSave:(std::function<void(const std::vector<Binding>&)>)onSave
                        onClosed:(std::function<void()>)onClosed {
    NSRect frame = NSMakeRect(0, 0, 820, 720);
    NSWindow* win = [[NSWindow alloc]
        initWithContentRect:frame
                  styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable)
                    backing:NSBackingStoreBuffered
                      defer:NO];
    [win setTitle:ToNS(T(L"Keyboard shortcuts"))];
    [win setMinSize:NSMakeSize(760, 640)];
    [win center];

    self = [super initWithWindow:win];
    if (self) {
        _list = bindings;
        _devices = devices;
        _onSave = std::move(onSave);
        _onClosed = std::move(onClosed);
        [win setDelegate:self];
        [self buildUI];
        [self reloadBindingsSelecting:(_list.empty() ? -1 : 0)];
        if (!_list.empty()) [self loadEditorForIndex:0];
        else {
            [self fillDevicesKeepingId:L"" name:L"" cycle:{}];
            [self updateStatusLabel];
        }
        [self refillCatalog];
    }
    return self;
}

- (void)buildUI {
    NSView* root = [[self window] contentView];

    auto makeLabel = ^(NSString* text, BOOL bold) {
        NSTextField* lbl = [NSTextField labelWithString:text];
        [lbl setFont:(bold ? [NSFont boldSystemFontOfSize:13] : [NSFont systemFontOfSize:12])];
        [lbl setTranslatesAutoresizingMaskIntoConstraints:NO];
        return lbl;
    };

    NSTextField* topTitle = makeLabel(ToNS(T(L"Your shortcuts (tick to turn on)")), YES);
    [root addSubview:topTitle];

    // Bindings table
    _bindingsTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [_bindingsTable setDataSource:self];
    [_bindingsTable setDelegate:self];
    [_bindingsTable setUsesAlternatingRowBackgroundColors:YES];
    [_bindingsTable setRowHeight:24];

    auto addCol = ^(NSTableView* tv, NSString* ident, NSString* title, CGFloat width) {
        NSTableColumn* col = [[NSTableColumn alloc] initWithIdentifier:ident];
        [col setTitle:title];
        [col setWidth:width];
        [tv addTableColumn:col];
    };
    addCol(_bindingsTable, @"enabled", @"", 28);
    addCol(_bindingsTable, @"action", ToNS(T(L"Action")), 260);
    addCol(_bindingsTable, @"device", ToNS(T(L"Device")), 220);
    addCol(_bindingsTable, @"shortcut", ToNS(T(L"Shortcut")), 130);
    addCol(_bindingsTable, @"status", ToNS(T(L"Status")), 120);

    NSScrollView* bindingsScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    [bindingsScroll setDocumentView:_bindingsTable];
    [bindingsScroll setHasVerticalScroller:YES];
    [bindingsScroll setBorderType:NSBezelBorder];
    [bindingsScroll setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:bindingsScroll];

    // Editor controls
    NSTextField* actionLbl = makeLabel(ToNS(T(L"Action:")), NO);
    [root addSubview:actionLbl];

    _actionPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_actionPopup setTranslatesAutoresizingMaskIntoConstraints:NO];
    for (Action a : { Action::MicMute, Action::Deafen, Action::MuteDevice, Action::DefaultDevice,
                      Action::SwitchOutput, Action::SwitchInput, Action::AppVolumes }) {
        [_actionPopup addItemWithTitle:ToNS(ActionText(a))];
    }
    [_actionPopup setTarget:self];
    [_actionPopup setAction:@selector(actionChanged:)];
    [root addSubview:_actionPopup];

    NSTextField* deviceLbl = makeLabel(ToNS(T(L"Device:")), NO);
    [root addSubview:deviceLbl];

    _devicePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [_devicePopup setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:_devicePopup];

    _cycleTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [_cycleTable setDataSource:self];
    [_cycleTable setDelegate:self];
    [_cycleTable setHeaderView:nil];
    [_cycleTable setRowHeight:22];
    addCol(_cycleTable, @"cycle", @"", 350);

    _cycleScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    [_cycleScroll setDocumentView:_cycleTable];
    [_cycleScroll setHasVerticalScroller:YES];
    [_cycleScroll setBorderType:NSBezelBorder];
    [_cycleScroll setTranslatesAutoresizingMaskIntoConstraints:NO];
    [_cycleScroll setHidden:YES];
    [root addSubview:_cycleScroll];

    _cycleHintLabel = makeLabel(ToNS(T(L"Each press makes the next ticked device the default, in this order. Disconnected ones are skipped.")), NO);
    [_cycleHintLabel setTextColor:[NSColor secondaryLabelColor]];
    [_cycleHintLabel setMaximumNumberOfLines:3];
    [_cycleHintLabel setLineBreakMode:NSLineBreakByWordWrapping];
    [_cycleHintLabel setHidden:YES];
    [root addSubview:_cycleHintLabel];

    NSTextField* keysLbl = makeLabel(ToNS(T(L"Keys:")), NO);
    [root addSubview:keysLbl];

    _keyCapture = [[BHHotkeyCaptureView alloc] initWithFrame:NSZeroRect];
    [_keyCapture setTranslatesAutoresizingMaskIntoConstraints:NO];
    __weak BHShortcutsWindowController* weakSelf = self;
    _keyCapture.onComboChanged = ^(Combo c) {
        BHShortcutsWindowController* strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf updateStatusLabel];
        if (c.vk != 0) {
            [strongSelf->_searchField setStringValue:ToNS(hotkeys::ComboText(c))];
            [strongSelf refillCatalog];
        }
    };
    [root addSubview:_keyCapture];

    _statusLabel = makeLabel(@"", NO);
    [_statusLabel setMaximumNumberOfLines:2];
    [_statusLabel setLineBreakMode:NSLineBreakByWordWrapping];
    [root addSubview:_statusLabel];

    _addButton = [NSButton buttonWithTitle:ToNS(T(L"Add as a new shortcut")) target:self action:@selector(addClicked:)];
    _updateButton = [NSButton buttonWithTitle:ToNS(T(L"Save to the selected one")) target:self action:@selector(updateClicked:)];
    _removeButton = [NSButton buttonWithTitle:ToNS(T(L"Remove the selected one")) target:self action:@selector(removeClicked:)];
    for (NSButton* b in @[ _addButton, _updateButton, _removeButton ]) {
        [b setTranslatesAutoresizingMaskIntoConstraints:NO];
        [root addSubview:b];
    }

    NSBox* sep = [[NSBox alloc] initWithFrame:NSZeroRect];
    [sep setBoxType:NSBoxSeparator];
    [sep setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:sep];

    NSTextField* catTitle = makeLabel(ToNS(T(L"Is a shortcut already used? Search macOS and common app shortcuts:")), YES);
    [root addSubview:catTitle];

    _searchField = [[NSSearchField alloc] initWithFrame:NSZeroRect];
    [_searchField setPlaceholderString:ToNS(T(L"Keys or words, e.g. Ctrl+Alt+M, screenshot, Discord"))];
    [_searchField setTarget:self];
    [_searchField setAction:@selector(searchChanged:)];
    [_searchField setSendsSearchStringImmediately:YES];
    [_searchField setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:_searchField];

    _countLabel = makeLabel(@"", NO);
    [_countLabel setTextColor:[NSColor secondaryLabelColor]];
    [root addSubview:_countLabel];

    _catalogTable = [[NSTableView alloc] initWithFrame:NSZeroRect];
    [_catalogTable setDataSource:self];
    [_catalogTable setDelegate:self];
    [_catalogTable setUsesAlternatingRowBackgroundColors:YES];
    [_catalogTable setRowHeight:22];
    addCol(_catalogTable, @"keys", ToNS(T(L"Shortcut")), 160);
    addCol(_catalogTable, @"what", ToNS(T(L"What it does")), 380);
    addCol(_catalogTable, @"where", ToNS(T(L"Where")), 200);

    NSScrollView* catScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
    [catScroll setDocumentView:_catalogTable];
    [catScroll setHasVerticalScroller:YES];
    [catScroll setBorderType:NSBezelBorder];
    [catScroll setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:catScroll];

    NSButton* saveBtn = [NSButton buttonWithTitle:ToNS(T(L"Save")) target:self action:@selector(saveClicked:)];
    [saveBtn setKeyEquivalent:@"\r"];
    [saveBtn setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:saveBtn];

    NSButton* cancelBtn = [NSButton buttonWithTitle:ToNS(T(L"Cancel")) target:self action:@selector(cancelClicked:)];
    [cancelBtn setKeyEquivalent:@"\033"];
    [cancelBtn setTranslatesAutoresizingMaskIntoConstraints:NO];
    [root addSubview:cancelBtn];

    [NSLayoutConstraint activateConstraints:@[
        [topTitle.topAnchor constraintEqualToAnchor:root.topAnchor constant:16],
        [topTitle.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],

        [bindingsScroll.topAnchor constraintEqualToAnchor:topTitle.bottomAnchor constant:6],
        [bindingsScroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [bindingsScroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [bindingsScroll.heightAnchor constraintEqualToConstant:145],

        [actionLbl.topAnchor constraintEqualToAnchor:bindingsScroll.bottomAnchor constant:14],
        [actionLbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [actionLbl.widthAnchor constraintEqualToConstant:70],

        [_actionPopup.centerYAnchor constraintEqualToAnchor:actionLbl.centerYAnchor],
        [_actionPopup.leadingAnchor constraintEqualToAnchor:actionLbl.trailingAnchor constant:8],
        [_actionPopup.widthAnchor constraintEqualToConstant:380],

        [deviceLbl.topAnchor constraintEqualToAnchor:actionLbl.bottomAnchor constant:12],
        [deviceLbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [deviceLbl.widthAnchor constraintEqualToConstant:70],

        [_devicePopup.centerYAnchor constraintEqualToAnchor:deviceLbl.centerYAnchor],
        [_devicePopup.leadingAnchor constraintEqualToAnchor:deviceLbl.trailingAnchor constant:8],
        [_devicePopup.widthAnchor constraintEqualToConstant:380],

        [_cycleScroll.topAnchor constraintEqualToAnchor:deviceLbl.topAnchor],
        [_cycleScroll.leadingAnchor constraintEqualToAnchor:_devicePopup.leadingAnchor],
        [_cycleScroll.widthAnchor constraintEqualToConstant:380],
        [_cycleScroll.heightAnchor constraintEqualToConstant:76],

        [_cycleHintLabel.topAnchor constraintEqualToAnchor:_cycleScroll.topAnchor],
        [_cycleHintLabel.leadingAnchor constraintEqualToAnchor:_cycleScroll.trailingAnchor constant:12],
        [_cycleHintLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [keysLbl.topAnchor constraintEqualToAnchor:_cycleScroll.bottomAnchor constant:10],
        [keysLbl.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [keysLbl.widthAnchor constraintEqualToConstant:70],

        [_keyCapture.centerYAnchor constraintEqualToAnchor:keysLbl.centerYAnchor],
        [_keyCapture.leadingAnchor constraintEqualToAnchor:keysLbl.trailingAnchor constant:8],
        [_keyCapture.widthAnchor constraintEqualToConstant:210],
        [_keyCapture.heightAnchor constraintEqualToConstant:28],

        [_statusLabel.centerYAnchor constraintEqualToAnchor:_keyCapture.centerYAnchor],
        [_statusLabel.leadingAnchor constraintEqualToAnchor:_keyCapture.trailingAnchor constant:12],
        [_statusLabel.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [_addButton.topAnchor constraintEqualToAnchor:_keyCapture.bottomAnchor constant:12],
        [_addButton.leadingAnchor constraintEqualToAnchor:_keyCapture.leadingAnchor],

        [_updateButton.centerYAnchor constraintEqualToAnchor:_addButton.centerYAnchor],
        [_updateButton.leadingAnchor constraintEqualToAnchor:_addButton.trailingAnchor constant:10],

        [_removeButton.centerYAnchor constraintEqualToAnchor:_addButton.centerYAnchor],
        [_removeButton.leadingAnchor constraintEqualToAnchor:_updateButton.trailingAnchor constant:10],

        [sep.topAnchor constraintEqualToAnchor:_addButton.bottomAnchor constant:14],
        [sep.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [sep.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],

        [catTitle.topAnchor constraintEqualToAnchor:sep.bottomAnchor constant:10],
        [catTitle.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],

        [_searchField.topAnchor constraintEqualToAnchor:catTitle.bottomAnchor constant:8],
        [_searchField.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [_searchField.widthAnchor constraintEqualToConstant:380],

        [_countLabel.centerYAnchor constraintEqualToAnchor:_searchField.centerYAnchor],
        [_countLabel.leadingAnchor constraintEqualToAnchor:_searchField.trailingAnchor constant:12],

        [catScroll.topAnchor constraintEqualToAnchor:_searchField.bottomAnchor constant:8],
        [catScroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:20],
        [catScroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [catScroll.bottomAnchor constraintEqualToAnchor:saveBtn.topAnchor constant:-14],

        [cancelBtn.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-16],
        [cancelBtn.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-20],
        [cancelBtn.widthAnchor constraintEqualToConstant:88],

        [saveBtn.centerYAnchor constraintEqualToAnchor:cancelBtn.centerYAnchor],
        [saveBtn.trailingAnchor constraintEqualToAnchor:cancelBtn.leadingAnchor constant:-10],
        [saveBtn.widthAnchor constraintEqualToConstant:88],
    ]];
}

- (std::wstring)deviceLabelFor:(const hotkeys_macos::AudioDeviceInfo&)d {
    return d.name + L" (" + (d.capture ? T(L"microphone") : T(L"speakers or headset")) + L")";
}

- (std::wstring)bindingDeviceSummary:(const Binding&)b {
    if (hotkeys::NeedsDeviceList(b.action)) {
        std::wstring names;
        for (const auto& ref : b.cycle) {
            std::wstring name = ref.name;
            for (const auto& d : _devices) {
                if (d.id == ref.id) name = d.name;
            }
            names += (names.empty() ? L"" : L", ") + name;
        }
        return names;
    }
    if (b.action == Action::AppVolumes) return L"";
    if (!hotkeys::NeedsDevice(b.action)) return T(L"macOS default");
    for (const auto& d : _devices) {
        if (d.id == b.deviceId) return [self deviceLabelFor:d];
    }
    return b.deviceName + L" (" + T(L"not connected") + L")";
}

- (void)reloadBindingsSelecting:(NSInteger)row {
    [_bindingsTable reloadData];
    if (row >= 0 && row < static_cast<NSInteger>(_list.size())) {
        [_bindingsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(row)] byExtendingSelection:NO];
        [_bindingsTable scrollRowToVisible:row];
    } else {
        [_bindingsTable deselectAll:nil];
    }
    BOOL hasSel = [_bindingsTable selectedRow] >= 0;
    [_updateButton setEnabled:hasSel];
    [_removeButton setEnabled:hasSel];
}

- (void)fillCycleForAction:(Action)a keep:(const std::vector<hotkeys::DeviceRef>&)keep {
    bool capture = (a == Action::SwitchInput);
    _cycleChoices.clear();
    _cycleChecked.clear();
    for (const auto& ref : keep) {
        hotkeys::DeviceRef row = ref;
        for (const auto& d : _devices) {
            if (d.id == ref.id && d.capture == capture) row.name = d.name;
        }
        _cycleChoices.push_back(row);
        _cycleChecked.push_back(true);
    }
    for (const auto& d : _devices) {
        if (d.capture != capture) continue;
        bool listed = false;
        for (const auto& c : _cycleChoices) listed |= (c.id == d.id);
        if (listed) continue;
        _cycleChoices.push_back({ d.id, d.name });
        _cycleChecked.push_back(false);
    }
    [_cycleTable reloadData];
}

- (void)fillDevicesKeepingId:(const std::wstring&)keepId
                        name:(const std::wstring&)keepName
                       cycle:(const std::vector<hotkeys::DeviceRef>&)keepCycle {
    Action a = static_cast<Action>([_actionPopup indexOfSelectedItem]);
    bool listMode = hotkeys::NeedsDeviceList(a);
    [_cycleScroll setHidden:!listMode];
    [_cycleHintLabel setHidden:!listMode];
    [_devicePopup setHidden:listMode];
    if (listMode) [self fillCycleForAction:a keep:keepCycle];

    bool needs = hotkeys::NeedsDevice(a);
    [_devicePopup removeAllItems];
    _deviceChoiceIds.clear();
    _deviceChoiceNames.clear();
    [_devicePopup setEnabled:needs];
    if (!needs) {
        [_devicePopup addItemWithTitle:(a == Action::AppVolumes ? @"" : ToNS(T(L"macOS default")))];
        return;
    }

    NSInteger sel = -1;
    for (const auto& d : _devices) {
        [_devicePopup addItemWithTitle:ToNS([self deviceLabelFor:d])];
        if (d.id == keepId) sel = static_cast<NSInteger>(_deviceChoiceIds.size());
        _deviceChoiceIds.push_back(d.id);
        _deviceChoiceNames.push_back(d.name);
    }
    if (sel < 0 && !keepId.empty()) {
        std::wstring lbl = keepName + L" (" + T(L"not connected") + L")";
        [_devicePopup addItemWithTitle:ToNS(lbl)];
        sel = static_cast<NSInteger>(_deviceChoiceIds.size());
        _deviceChoiceIds.push_back(keepId);
        _deviceChoiceNames.push_back(keepName);
    }
    if (_deviceChoiceIds.empty()) {
        [_devicePopup addItemWithTitle:ToNS(T(L"No audio devices found"))];
    } else {
        [_devicePopup selectItemAtIndex:(sel >= 0 ? sel : 0)];
    }
}

- (void)loadEditorForIndex:(NSInteger)index {
    if (index < 0 || index >= static_cast<NSInteger>(_list.size())) return;
    const Binding& b = _list[static_cast<size_t>(index)];
    [_actionPopup selectItemAtIndex:static_cast<NSInteger>(b.action)];
    [self fillDevicesKeepingId:b.deviceId name:b.deviceName cycle:b.cycle];
    [_keyCapture setCombo:b.combo];
    [_keyCapture setNeedsDisplay:YES];
    [self updateStatusLabel];
}

- (std::wstring)judgeCombo:(const Combo&)c skipIndex:(NSInteger)skip outLevel:(StatusLevel&)level {
    if (!c.vk) {
        level = StatusLevel::Neutral;
        return T(L"Click the box and press the keys for the shortcut.");
    }
    for (size_t i = 0; i < _list.size(); i++) {
        if (static_cast<NSInteger>(i) != skip && _list[i].combo == c) {
            level = StatusLevel::Bad;
            return T(L"Another BatteryHub shortcut already uses these keys.");
        }
    }
    auto hits = hotkeys_macos::LookupMacCatalog(c);
    if (!hotkeys_macos::IsComboAvailable(c)) {
        level = StatusLevel::Bad;
        if (!hits.empty()) {
            return TF(L"Already in use, probably by {app}: {what}",
                      { { L"app", hits.front()->where }, { L"what", hits.front()->what } });
        }
        return T(L"macOS or another running app already uses these keys.");
    }
    if (hits.empty()) {
        level = StatusLevel::Good;
        return T(L"Free: nothing known uses these keys.");
    }
    level = StatusLevel::Warn;
    const auto* k = hits.front();
    if (k->global) {
        return TF(L"{app} uses this when it runs: {what}", { { L"app", k->where }, { L"what", k->what } });
    }
    return TF(L"Inside {app}: {what}. BatteryHub would take these keys from it.",
              { { L"app", k->where }, { L"what", k->what } });
}

- (void)updateStatusLabel {
    StatusLevel level = StatusLevel::Neutral;
    std::wstring msg = [self judgeCombo:[_keyCapture combo] skipIndex:[_bindingsTable selectedRow] outLevel:level];
    [_statusLabel setStringValue:ToNS(msg)];
    NSColor* col = [NSColor labelColor];
    if (level == StatusLevel::Good) col = [NSColor systemGreenColor];
    else if (level == StatusLevel::Warn) col = [NSColor systemOrangeColor];
    else if (level == StatusLevel::Bad) col = [NSColor systemRedColor];
    [_statusLabel setTextColor:col];
}

- (BOOL)readEditorSkipping:(NSInteger)skip outBinding:(Binding&)out {
    Binding b;
    b.action = static_cast<Action>([_actionPopup indexOfSelectedItem]);
    b.combo = [_keyCapture combo];
    if (skip >= 0 && skip < static_cast<NSInteger>(_list.size())) {
        b.enabled = _list[static_cast<size_t>(skip)].enabled;
    }

    if (hotkeys::NeedsDevice(b.action)) {
        NSInteger d = [_devicePopup indexOfSelectedItem];
        if (d < 0 || d >= static_cast<NSInteger>(_deviceChoiceIds.size())) {
            NSAlert* alert = [[NSAlert alloc] init];
            [alert setMessageText:ToNS(T(L"Keyboard shortcuts"))];
            [alert setInformativeText:ToNS(T(L"Choose a device for this shortcut."))];
            [alert beginSheetModalForWindow:[self window] completionHandler:nil];
            return NO;
        }
        b.deviceId = _deviceChoiceIds[static_cast<size_t>(d)];
        b.deviceName = _deviceChoiceNames[static_cast<size_t>(d)];
    }

    if (hotkeys::NeedsDeviceList(b.action)) {
        for (size_t i = 0; i < _cycleChoices.size(); i++) {
            if (_cycleChecked[i]) b.cycle.push_back(_cycleChoices[i]);
        }
        if (b.cycle.size() < 2) {
            NSAlert* alert = [[NSAlert alloc] init];
            [alert setMessageText:ToNS(T(L"Keyboard shortcuts"))];
            [alert setInformativeText:ToNS(T(L"Tick two or more devices to switch between."))];
            [alert beginSheetModalForWindow:[self window] completionHandler:nil];
            return NO;
        }
    }

    StatusLevel level = StatusLevel::Neutral;
    std::wstring why = [self judgeCombo:b.combo skipIndex:skip outLevel:level];
    if (level == StatusLevel::Neutral || level == StatusLevel::Bad) {
        NSAlert* alert = [[NSAlert alloc] init];
        [alert setMessageText:ToNS(T(L"Keyboard shortcuts"))];
        [alert setInformativeText:ToNS(why)];
        [alert beginSheetModalForWindow:[self window] completionHandler:nil];
        return NO;
    }

    out = std::move(b);
    return YES;
}

- (void)refillCatalog {
    std::wstring q = FromNS([_searchField stringValue]);
    _catalogHits = hotkeys_macos::SearchMacCatalog(q);
    [_catalogTable reloadData];
    std::wstring n = _catalogHits.empty()
        ? T(L"Nothing known uses that.")
        : TF(L"{count} found", { { L"count", std::to_wstring(_catalogHits.size()) } });
    [_countLabel setStringValue:ToNS(n)];
}

// ---- Actions ----

- (void)actionChanged:(id)sender {
    (void)sender;
    [self fillDevicesKeepingId:L"" name:L"" cycle:{}];
    Combo cur = [_keyCapture combo];
    bool used = (cur.vk == 0);
    NSInteger sel = [_bindingsTable selectedRow];
    for (size_t i = 0; i < _list.size(); i++) {
        if (static_cast<NSInteger>(i) != sel && _list[i].combo == cur) used = true;
    }
    if (used) {
        Action a = static_cast<Action>([_actionPopup indexOfSelectedItem]);
        [_keyCapture setCombo:hotkeys::DefaultCombo(a)];
        [_keyCapture setNeedsDisplay:YES];
        [self updateStatusLabel];
    }
}

- (void)searchChanged:(id)sender {
    (void)sender;
    [self refillCatalog];
}

- (void)addClicked:(id)sender {
    (void)sender;
    Binding b;
    if (![self readEditorSkipping:-1 outBinding:b]) return;
    _list.push_back(std::move(b));
    [self reloadBindingsSelecting:static_cast<NSInteger>(_list.size()) - 1];
    [self updateStatusLabel];
}

- (void)updateClicked:(id)sender {
    (void)sender;
    NSInteger sel = [_bindingsTable selectedRow];
    if (sel < 0 || sel >= static_cast<NSInteger>(_list.size())) return;
    Binding b;
    if (![self readEditorSkipping:sel outBinding:b]) return;
    _list[static_cast<size_t>(sel)] = std::move(b);
    [self reloadBindingsSelecting:sel];
    [self updateStatusLabel];
}

- (void)removeClicked:(id)sender {
    (void)sender;
    NSInteger sel = [_bindingsTable selectedRow];
    if (sel < 0 || sel >= static_cast<NSInteger>(_list.size())) return;
    _list.erase(_list.begin() + sel);
    NSInteger nextSel = _list.empty() ? -1 : std::min(sel, static_cast<NSInteger>(_list.size()) - 1);
    [self reloadBindingsSelecting:nextSel];
    if (nextSel >= 0) [self loadEditorForIndex:nextSel];
    else [self updateStatusLabel];
}

- (void)bindingCheckboxToggled:(NSButton*)sender {
    NSInteger row = [sender tag];
    if (row < 0 || row >= static_cast<NSInteger>(_list.size())) return;
    _list[static_cast<size_t>(row)].enabled = ([sender state] == NSControlStateValueOn);
    [_bindingsTable reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:static_cast<NSUInteger>(row)]
                              columnIndexes:[NSIndexSet indexSetWithIndex:4]];
}

- (void)cycleCheckboxToggled:(NSButton*)sender {
    NSInteger row = [sender tag];
    if (row < 0 || row >= static_cast<NSInteger>(_cycleChecked.size())) return;
    _cycleChecked[static_cast<size_t>(row)] = ([sender state] == NSControlStateValueOn);
}

- (void)saveClicked:(id)sender {
    (void)sender;
    if (_onSave) _onSave(_list);
    [[self window] close];
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    [[self window] close];
}

// ---- NSTableViewDataSource / NSTableViewDelegate ----

- (NSInteger)numberOfRowsInTableView:(NSTableView*)tableView {
    if (tableView == _bindingsTable) return static_cast<NSInteger>(_list.size());
    if (tableView == _cycleTable) return static_cast<NSInteger>(_cycleChoices.size());
    if (tableView == _catalogTable) return static_cast<NSInteger>(_catalogHits.size());
    return 0;
}

- (NSView*)tableView:(NSTableView*)tableView viewForTableColumn:(NSTableColumn*)tableColumn row:(NSInteger)row {
    NSString* ident = [tableColumn identifier];
    if (tableView == _bindingsTable) {
        if (row < 0 || row >= static_cast<NSInteger>(_list.size())) return nil;
        const Binding& b = _list[static_cast<size_t>(row)];
        if ([ident isEqualToString:@"enabled"]) {
            NSButton* cb = [NSButton checkboxWithTitle:@"" target:self action:@selector(bindingCheckboxToggled:)];
            [cb setTag:row];
            [cb setState:(b.enabled ? NSControlStateValueOn : NSControlStateValueOff)];
            return cb;
        }
        std::wstring text;
        if ([ident isEqualToString:@"action"]) text = ActionText(b.action);
        else if ([ident isEqualToString:@"device"]) text = [self bindingDeviceSummary:b];
        else if ([ident isEqualToString:@"shortcut"]) text = hotkeys_macos::MacComboText(b.combo);
        else if ([ident isEqualToString:@"status"]) {
            if (!b.enabled) text = T(L"Off");
            else if (!hotkeys_macos::IsComboAvailable(b.combo)) text = T(L"Keys used elsewhere");
            else text = T(L"On");
        }
        NSTextField* tf = [NSTextField labelWithString:ToNS(text)];
        [tf setLineBreakMode:NSLineBreakByTruncatingTail];
        return tf;
    }

    if (tableView == _cycleTable) {
        if (row < 0 || row >= static_cast<NSInteger>(_cycleChoices.size())) return nil;
        bool connected = false;
        for (const auto& d : _devices) {
            if (d.id == _cycleChoices[static_cast<size_t>(row)].id) connected = true;
        }
        std::wstring label = _cycleChoices[static_cast<size_t>(row)].name;
        if (!connected) label += std::wstring(L" (") + T(L"not connected") + L")";
        NSButton* cb = [NSButton checkboxWithTitle:ToNS(label) target:self action:@selector(cycleCheckboxToggled:)];
        [cb setTag:row];
        [cb setState:(_cycleChecked[static_cast<size_t>(row)] ? NSControlStateValueOn : NSControlStateValueOff)];
        return cb;
    }

    if (tableView == _catalogTable) {
        if (row < 0 || row >= static_cast<NSInteger>(_catalogHits.size())) return nil;
        const auto* k = _catalogHits[static_cast<size_t>(row)];
        std::wstring text;
        if ([ident isEqualToString:@"keys"]) text = k->keys;
        else if ([ident isEqualToString:@"what"]) text = k->what;
        else if ([ident isEqualToString:@"where"]) {
            text = k->where + (k->global ? L"" : (std::wstring(L" (") + T(L"in the app") + L")"));
        }
        NSTextField* tf = [NSTextField labelWithString:ToNS(text)];
        [tf setLineBreakMode:NSLineBreakByTruncatingTail];
        return tf;
    }
    return nil;
}

- (void)tableViewSelectionDidChange:(NSNotification*)notification {
    if ([notification object] != _bindingsTable) return;
    NSInteger sel = [_bindingsTable selectedRow];
    BOOL hasSel = (sel >= 0 && sel < static_cast<NSInteger>(_list.size()));
    [_updateButton setEnabled:hasSel];
    [_removeButton setEnabled:hasSel];
    if (hasSel) [self loadEditorForIndex:sel];
}

// ---- NSWindowDelegate ----

- (void)windowWillClose:(NSNotification*)notification {
    (void)notification;
    if (!_notifiedClose) {
        _notifiedClose = YES;
        if (_onClosed) _onClosed();
    }
}

@end

namespace hotkeys_macos {
namespace {

BHShortcutsWindowController* g_shortcutsController = nil;

}  // namespace

void ShowShortcutsWindow(const std::vector<Binding>& bindings,
                         const std::vector<AudioDeviceInfo>& audioDevices,
                         std::function<void(const std::vector<Binding>&)> onSave,
                         std::function<void()> onClosed) {
    @autoreleasepool {
        if (g_shortcutsController) {
            [[g_shortcutsController window] makeKeyAndOrderFront:nil];
            [NSApp activateIgnoringOtherApps:YES];
            return;
        }
        auto wrappedClosed = [onClosed]() {
            g_shortcutsController = nil;
            if (onClosed) onClosed();
        };
        g_shortcutsController = [[BHShortcutsWindowController alloc] initWithBindings:bindings
                                                                         audioDevices:audioDevices
                                                                               onSave:std::move(onSave)
                                                                             onClosed:std::move(wrappedClosed)];
        [g_shortcutsController showWindow:nil];
        [[g_shortcutsController window] makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }
}

bool IsShortcutsWindowOpen() {
    return g_shortcutsController != nil;
}

void CloseShortcutsWindow() {
    if (g_shortcutsController) {
        [[g_shortcutsController window] close];
        g_shortcutsController = nil;
    }
}

}  // namespace hotkeys_macos

#pragma once
// Native AppKit / CoreGraphics UI components and Retina status bar rendering for BatteryHub.app.
// Header hygiene: includes only portable shared headers, macOS headers, and standard C++ headers.

#include "../brands.h"
#include "../device_aliases.h"
#include "../devices.h"

#include <functional>
#include <string>
#include <utility>
#include <vector>

#ifdef __OBJC__
@class NSImage;
@class NSStatusItem;
#endif

namespace ui_macos {

enum class StripStyle { Icon = 0, CompactPercent = 1, Ring = 2, CompactBar = 3 };

struct StripItem {
    std::wstring key;
    DeviceKind kind = DeviceKind::Other;
    int percent = -1;
    std::wstring text;
    int budLeft = -1;
    int budRight = -1;
    int budCase = -1;
    bool charging = false;
    bool full = false;
    bool dim = false;
    bool low = false;
    bool bluetooth = false;
    bool wirelessLink = false;
    int link = 0;  // 0: none, 1: 2.4 GHz, 2: Bluetooth, 3: USB
    int color = -1;
    bool glow = false;
    std::wstring iconFile;
    std::wstring label;
    Accent accent = Accent::None;
    std::wstring name;
    std::wstring status;
    std::vector<std::wstring> info;
    std::vector<std::pair<long long, int>> trend;
    double hoursLeft = -1;
    std::wstring hoursLeftText;
    wchar_t glyph = 0;
    bool alert = false;
    int clickId = 0;
};

#ifdef __OBJC__
bool IsDarkMenuBar();

// Renders the Retina @2x Menu Bar Strip image with crisp vector/glyph icons and optional brand colors.
NSImage* RenderStripImage(const std::vector<StripItem>& items,
                          StripStyle style,
                          bool showPercentSign,
                          bool connectionIcons,
                          bool animateCharging,
                          int animPhase,
                          bool brandColors,
                          bool isDarkBar,
                          int warnOverride = -1);

// Renders a single device NSStatusItem image (either numeric % + bar or device glyph + bar).
NSImage* RenderDeviceStatusImage(const StripItem& item,
                                 bool deviceGlyphMode,
                                 bool brandColors,
                                 bool isDarkBar,
                                 int warnLevel);

// Renders the placeholder, microphone, mixer, and now-playing NSStatusItem images.
NSImage* RenderPlaceholderStatusImage(bool isDarkBar);
NSImage* RenderMicStatusImage(int micState, bool isDarkBar);
NSImage* RenderMixerStatusImage(bool present, int percent, bool muted, bool isDarkBar);
NSImage* RenderNowPlayingStatusImage(const std::wstring& appName, bool playing, bool isDarkBar);

// Renders a small 16x16 menu icon for a device kind.
NSImage* RenderMenuDeviceIcon(DeviceKind kind, bool bluetooth, bool isDarkMenu);
#endif

// ---- Battery History & Insights Window ----------------------------------------------------------
void ShowHistoryWindow(const std::wstring& key,
                       const std::wstring& displayName,
                       bool demo,
                       std::function<void(const std::wstring& key)> onOpenDashboard = nullptr,
                       std::function<void()> onHistoryCleared = nullptr);
void RefreshHistoryWindowIfOpen();
void CloseHistoryWindow();

// ---- Device Dashboard Window --------------------------------------------------------------------
void ShowDashboardWindow(bool demo,
                         std::function<void(const std::wstring& key)> onShowHistory = nullptr);
void UpdateDashboardDevices(const std::vector<DeviceStatus>& devices,
                            const aliases::AliasMap& aliases);
void SelectDashboardDevice(const std::wstring& key);
bool IsDashboardOpen();
void CloseDashboardWindow();

// ---- Floating Desktop Widget (NSPanel) ----------------------------------------------------------
void SetFloatingWidgetCallbacks(std::function<void(int clickId, const std::wstring& key)> onClickItem,
                                std::function<void()> onOpenMenu,
                                std::function<void(int mediaAction)> onMediaAction);
void ShowFloatingWidget(bool show);
bool IsFloatingWidgetVisible();
void UpdateFloatingWidget(const std::vector<StripItem>& items,
                          StripStyle style,
                          bool showPercentSign,
                          bool connectionIcons,
                          bool animateCharging,
                          int animPhase,
                          bool brandColors,
                          bool hoverChart,
                          bool showNowPlaying,
                          const std::wstring& nowPlayingApp,
                          bool nowPlayingPlaying);

// ---- Audio Volume Mixer Popover / Window --------------------------------------------------------
#ifdef __OBJC__
void ToggleVolumeMixer(NSStatusItem* anchorItem);
void ShowVolumeMixer(NSStatusItem* anchorItem);
#endif
void ToggleVolumeMixerStandalone();
void CloseVolumeMixer();
void RefreshVolumeMixerIfOpen();

// ---- Modal Dialogs ------------------------------------------------------------------------------
bool PromptRenameDevice(const std::wstring& currentName,
                        const std::wstring& originalName,
                        std::wstring& outName);
bool PromptCustomOffset(int currentValue,
                        int minValue,
                        int maxValue,
                        const std::wstring& title,
                        const std::wstring& prompt,
                        int& outValue);

// ---- Request Device Support & Report a Bug Windows ----------------------------------------------
void ShowRequestSupportWindow();
void ShowReportBugWindow(const std::vector<DeviceStatus>& devices,
                         const std::vector<std::wstring>& unsupportedNames);

// ---- Cleanup ------------------------------------------------------------------------------------
void CloseAllWindows();

}  // namespace ui_macos

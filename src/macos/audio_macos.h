#pragma once
// Native macOS CoreAudio mute/mixer/default-device switching, Now Playing media-key & playback
// tracking, and idle Bluetooth controller disconnection interfaces.
// Header hygiene: includes only portable shared headers and standard C++ headers (no Win32 headers).

#include "../app_volume_model.h"
#include "../event_source.h"

#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace audio_mute {

enum class Flow { Capture, Render };

// Flips the mute state of the default endpoint for the flow; returns 1 = now muted, 0 = now unmuted,
// -1 = no default device or CoreAudio failed.
int Toggle(Flow flow);

// The default endpoint's mute state: 1 = muted, 0 = not muted, -1 = no default device.
int GetMute(Flow flow);

struct Device {
    std::wstring id;    // CoreAudio persistent DeviceUID
    std::wstring name;  // Device display name
    bool capture;       // true = microphone / input device
};

std::vector<Device> ListDevices();
std::wstring DeviceName(const std::wstring& id);

// Flips the mute state of one device; returns 1 = now muted, 0 = now unmuted, -1 = device not found/settable.
int ToggleDevice(const std::wstring& id);

// Makes the device the macOS default for its direction.
bool SetDefault(const std::wstring& id);

// The DeviceUID of the current default device for the flow; "" when there is none.
std::wstring DefaultId(Flow flow);

// Registers a listener for default microphone mute or device changes.
// `deviceChanged` is true when the default input device or device list changed (caller may call Rebind()).
using WatchCallback = std::function<void(bool deviceChanged)>;
bool Watch(WatchCallback cb);
void Rebind();
void Unwatch();

// Mixer volume & mute controls (CoreAudio + AudioToolbox).
struct AudioEndpointState {
    std::wstring id;
    std::wstring name;
    bool capture = false;
    bool isDefault = false;
    float volume = 1.0f;
    bool muted = false;
    bool canSetVolume = false;
    bool canSetMute = false;
};

float MasterVolume();
bool MasterMuted();
bool SetMasterVolume(float scalar);
bool SetMasterMute(bool muted);
float GetDeviceVolume(const std::wstring& id);
bool SetDeviceVolume(const std::wstring& id, float scalar);
int GetDeviceMute(const std::wstring& id);
bool SetDeviceMute(const std::wstring& id, bool muted);
std::vector<AudioEndpointState> ActiveAudioDevices();

// True while a non-Bluetooth USB/wireless G435 audio device has an active audio stream running.
bool IsG435AudioInUse();

}  // namespace audio_mute

namespace now_playing {

struct TrackInfo {
    bool active = false;
    bool playing = false;
    std::wstring app;
    std::wstring bundleId;
};

TrackInfo GetNowPlaying();
bool SendPlayPause();
bool SendNext();
bool SendPrev();
bool IsAudioOutputActive();

}  // namespace now_playing

namespace controller_idle {

struct Target {
    std::wstring key;        // device key (settings, notification)
    std::wstring name;       // shown in the notification
    std::wstring container;  // macOS Bluetooth container id ("bt:<addr12>")
    bool optedOut = false;   // "Never disconnect this one"
};

class Disconnector final : public IEventSource {
public:
    using Notify = std::function<void(const std::wstring& key, const std::wstring& name, int minutes)>;
    using Log = std::function<void(const std::wstring&)>;
    Disconnector(Notify notify, Log log);
    ~Disconnector() override;
    Disconnector(const Disconnector&) = delete;
    Disconnector& operator=(const Disconnector&) = delete;

    bool Start(IRefreshSink& sink) override;
    void Stop() override;
    void DevicesChanged() override;

    // Thread-safe. intervalMin 0 turns the feature off.
    void Configure(int intervalMin, std::vector<Target> targets);

private:
    struct Impl;
    std::unique_ptr<Impl> impl_;
};

}  // namespace controller_idle

// Implemented in bt_macos.mm using IOBluetoothDevice closeConnection (preserves pairing).
bool DisconnectBluetoothAddress(std::uint64_t addr);

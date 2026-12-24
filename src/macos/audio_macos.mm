#ifdef __APPLE__

#import "audio_macos.h"
#include "../platform_compat.h"

#import <AppKit/AppKit.h>
#import <AudioToolbox/AudioHardwareService.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <IOKit/hidsystem/ev_keymap.h>

#include <algorithm>
#include <cmath>
#include <cwctype>
#include <mutex>
#include <string>
#include <vector>

namespace {

std::wstring CfStringToWide(CFStringRef s) {
    if (!s) return {};
    CFIndex len = CFStringGetLength(s);
    CFIndex maxBytes = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    std::string utf8((size_t)maxBytes, '\0');
    if (CFStringGetCString(s, utf8.data(), maxBytes, kCFStringEncodingUTF8)) {
        utf8.resize(std::strlen(utf8.c_str()));
        return Utf8ToWide(utf8);
    }
    return {};
}

std::vector<AudioDeviceID> AllAudioDevices() {
    AudioObjectPropertyAddress addr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &addr, 0, nullptr, &size) != noErr || size == 0)
        return {};
    std::vector<AudioDeviceID> devs(size / sizeof(AudioDeviceID), kAudioObjectUnknown);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &size, devs.data()) != noErr)
        return {};
    devs.resize(size / sizeof(AudioDeviceID));
    return devs;
}

bool HasStreams(AudioDeviceID dev, AudioObjectPropertyScope scope) {
    if (dev == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyStreams,
        scope,
        kAudioObjectPropertyElementMain
    };
    UInt32 size = 0;
    return AudioObjectGetPropertyDataSize(dev, &addr, 0, nullptr, &size) == noErr && size > 0;
}

std::wstring GetDeviceUID(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return {};
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceUID,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef uid = nullptr;
    UInt32 size = sizeof(uid);
    if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &uid) != noErr || !uid)
        return {};
    std::wstring res = CfStringToWide(uid);
    CFRelease(uid);
    return res;
}

std::wstring GetDeviceName(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return {};
    AudioObjectPropertyAddress addr = {
        kAudioObjectPropertyName,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    CFStringRef name = nullptr;
    UInt32 size = sizeof(name);
    if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &name) == noErr && name) {
        std::wstring res = CfStringToWide(name);
        CFRelease(name);
        if (!res.empty()) return res;
    }
    return {};
}

UInt32 GetTransportType(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return 0;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    UInt32 transport = 0;
    UInt32 size = sizeof(transport);
    if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &transport) != noErr) return 0;
    return transport;
}

bool IsDeviceAlive(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsAlive,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(dev, &addr)) return true;
    UInt32 alive = 0;
    UInt32 size = sizeof(alive);
    if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &alive) != noErr) return true;
    return alive != 0;
}

bool IsDeviceRunningSomewhere(AudioDeviceID dev) {
    if (dev == kAudioObjectUnknown) return false;
    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyDeviceIsRunningSomewhere,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(dev, &addr)) return false;
    UInt32 running = 0;
    UInt32 size = sizeof(running);
    if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &running) != noErr) return false;
    return running != 0;
}

AudioDeviceID GetDefaultDevice(audio_mute::Flow flow) {
    AudioObjectPropertySelector sel = (flow == audio_mute::Flow::Capture)
                                          ? kAudioHardwarePropertyDefaultInputDevice
                                          : kAudioHardwarePropertyDefaultOutputDevice;
    AudioObjectPropertyAddress addr = {
        sel,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &addr, 0, nullptr, &size, &dev) != noErr)
        return kAudioObjectUnknown;
    return dev;
}

AudioDeviceID FindDeviceByUID(const std::wstring& uid) {
    if (uid.empty()) return kAudioObjectUnknown;
    for (AudioDeviceID dev : AllAudioDevices()) {
        if (GetDeviceUID(dev) == uid) return dev;
    }
    return kAudioObjectUnknown;
}

AudioObjectPropertyScope PrimaryScopeForDevice(AudioDeviceID dev) {
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput)) return kAudioObjectPropertyScopeOutput;
    if (HasStreams(dev, kAudioObjectPropertyScopeInput)) return kAudioObjectPropertyScopeInput;
    return kAudioObjectPropertyScopeOutput;
}

bool GetScopeMute(AudioDeviceID dev, AudioObjectPropertyScope scope, int& outMuted, bool* outSettable = nullptr) {
    if (dev == kAudioObjectUnknown) return false;
    for (UInt32 elem : { (UInt32)kAudioObjectPropertyElementMain, (UInt32)1, (UInt32)2 }) {
        AudioObjectPropertyAddress addr = { kAudioDevicePropertyMute, scope, elem };
        if (!AudioObjectHasProperty(dev, &addr)) continue;
        UInt32 muted = 0;
        UInt32 size = sizeof(muted);
        if (AudioObjectGetPropertyData(dev, &addr, 0, nullptr, &size, &muted) == noErr) {
            outMuted = muted ? 1 : 0;
            if (outSettable) {
                Boolean settable = false;
                *outSettable = (AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr && settable);
            }
            return true;
        }
    }
    return false;
}

bool SetScopeMute(AudioDeviceID dev, AudioObjectPropertyScope scope, bool muted) {
    if (dev == kAudioObjectUnknown) return false;
    UInt32 val = muted ? 1 : 0;
    AudioObjectPropertyAddress mainAddr = { kAudioDevicePropertyMute, scope, kAudioObjectPropertyElementMain };
    if (AudioObjectHasProperty(dev, &mainAddr)) {
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(dev, &mainAddr, &settable) == noErr && settable) {
            return AudioObjectSetPropertyData(dev, &mainAddr, 0, nullptr, sizeof(val), &val) == noErr;
        }
    }
    bool anySet = false;
    for (UInt32 ch : { (UInt32)1, (UInt32)2 }) {
        AudioObjectPropertyAddress chAddr = { kAudioDevicePropertyMute, scope, ch };
        if (!AudioObjectHasProperty(dev, &chAddr)) continue;
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(dev, &chAddr, &settable) == noErr && settable) {
            if (AudioObjectSetPropertyData(dev, &chAddr, 0, nullptr, sizeof(val), &val) == noErr)
                anySet = true;
        }
    }
    return anySet;
}

bool GetScopeVolume(AudioDeviceID dev, AudioObjectPropertyScope scope, float& outVol, bool* outSettable = nullptr) {
    if (dev == kAudioObjectUnknown) return false;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AudioObjectPropertyAddress vmvAddr = {
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        scope,
        kAudioObjectPropertyElementMain
    };
    if (AudioHardwareServiceHasProperty(dev, &vmvAddr)) {
        Float32 vol = 0.0f;
        UInt32 size = sizeof(vol);
        if (AudioHardwareServiceGetPropertyData(dev, &vmvAddr, 0, nullptr, &size, &vol) == noErr) {
            outVol = std::clamp((float)vol, 0.0f, 1.0f);
            if (outSettable) {
                Boolean settable = false;
                *outSettable = (AudioHardwareServiceIsPropertySettable(dev, &vmvAddr, &settable) == noErr && settable);
            }
            return true;
        }
    }
#pragma clang diagnostic pop

    AudioObjectPropertyAddress mainAddr = {
        kAudioDevicePropertyVolumeScalar,
        scope,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectHasProperty(dev, &mainAddr)) {
        Float32 vol = 0.0f;
        UInt32 size = sizeof(vol);
        if (AudioObjectGetPropertyData(dev, &mainAddr, 0, nullptr, &size, &vol) == noErr) {
            outVol = std::clamp((float)vol, 0.0f, 1.0f);
            if (outSettable) {
                Boolean settable = false;
                *outSettable = (AudioObjectIsPropertySettable(dev, &mainAddr, &settable) == noErr && settable);
            }
            return true;
        }
    }

    float sum = 0.0f;
    int count = 0;
    bool settableAny = false;
    for (UInt32 ch : { (UInt32)1, (UInt32)2 }) {
        AudioObjectPropertyAddress chAddr = { kAudioDevicePropertyVolumeScalar, scope, ch };
        if (!AudioObjectHasProperty(dev, &chAddr)) continue;
        Float32 vol = 0.0f;
        UInt32 size = sizeof(vol);
        if (AudioObjectGetPropertyData(dev, &chAddr, 0, nullptr, &size, &vol) == noErr) {
            sum += std::clamp((float)vol, 0.0f, 1.0f);
            ++count;
            if (outSettable) {
                Boolean settable = false;
                if (AudioObjectIsPropertySettable(dev, &chAddr, &settable) == noErr && settable)
                    settableAny = true;
            }
        }
    }
    if (count > 0) {
        outVol = sum / (float)count;
        if (outSettable) *outSettable = settableAny;
        return true;
    }
    return false;
}

bool SetScopeVolume(AudioDeviceID dev, AudioObjectPropertyScope scope, float scalar) {
    if (dev == kAudioObjectUnknown) return false;
    Float32 vol = std::clamp(scalar, 0.0f, 1.0f);

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AudioObjectPropertyAddress vmvAddr = {
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        scope,
        kAudioObjectPropertyElementMain
    };
    if (AudioHardwareServiceHasProperty(dev, &vmvAddr)) {
        Boolean settable = false;
        if (AudioHardwareServiceIsPropertySettable(dev, &vmvAddr, &settable) == noErr && settable) {
            if (AudioHardwareServiceSetPropertyData(dev, &vmvAddr, 0, nullptr, sizeof(vol), &vol) == noErr)
                return true;
        }
    }
#pragma clang diagnostic pop

    AudioObjectPropertyAddress mainAddr = {
        kAudioDevicePropertyVolumeScalar,
        scope,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectHasProperty(dev, &mainAddr)) {
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(dev, &mainAddr, &settable) == noErr && settable) {
            if (AudioObjectSetPropertyData(dev, &mainAddr, 0, nullptr, sizeof(vol), &vol) == noErr)
                return true;
        }
    }

    bool anySet = false;
    for (UInt32 ch : { (UInt32)1, (UInt32)2 }) {
        AudioObjectPropertyAddress chAddr = { kAudioDevicePropertyVolumeScalar, scope, ch };
        if (!AudioObjectHasProperty(dev, &chAddr)) continue;
        Boolean settable = false;
        if (AudioObjectIsPropertySettable(dev, &chAddr, &settable) == noErr && settable) {
            if (AudioObjectSetPropertyData(dev, &chAddr, 0, nullptr, sizeof(vol), &vol) == noErr)
                anySet = true;
        }
    }
    return anySet;
}

bool IsG435UsbName(const std::wstring& name, UInt32 transport) {
    if (transport == kAudioDeviceTransportTypeBluetooth ||
        transport == kAudioDeviceTransportTypeBluetoothLE)
        return false;
    std::wstring low = name;
    for (auto& ch : low) ch = (wchar_t)std::towlower(ch);
    if (low.find(L"bluetooth") != std::wstring::npos || low.find(L"hands-free") != std::wstring::npos)
        return false;
    for (size_t pos = 0; (pos = low.find(L"g435", pos)) != std::wstring::npos; pos += 4) {
        bool left = pos == 0 || !std::iswalnum(low[pos - 1]);
        bool right = pos + 4 >= low.size() || !std::iswalnum(low[pos + 4]);
        if (left && right) return true;
    }
    return false;
}

// ---- CoreAudio Watcher state for audio_mute::Watch / Rebind / Unwatch -------------------------

struct WatcherState {
    std::mutex mu;
    bool watching = false;
    audio_mute::WatchCallback cb;
    dispatch_queue_t queue = nullptr;
    AudioDeviceID watchedCaptureDev = kAudioObjectUnknown;
    AudioObjectPropertyListenerBlock sysDefaultBlock = nullptr;
    AudioObjectPropertyListenerBlock sysDevicesBlock = nullptr;
    AudioObjectPropertyListenerBlock devMuteBlock = nullptr;
} g_watch;

void UnregisterDeviceMuteListenerLocked() {
    if (g_watch.watchedCaptureDev != kAudioObjectUnknown && g_watch.devMuteBlock) {
        AudioObjectPropertyAddress addr = {
            kAudioDevicePropertyMute,
            kAudioObjectPropertyScopeInput,
            kAudioObjectPropertyElementMain
        };
        AudioObjectRemovePropertyListenerBlock(g_watch.watchedCaptureDev, &addr, g_watch.queue, g_watch.devMuteBlock);
    }
    g_watch.watchedCaptureDev = kAudioObjectUnknown;
    g_watch.devMuteBlock = nil;
}

void RegisterDeviceMuteListenerLocked() {
    UnregisterDeviceMuteListenerLocked();
    if (!g_watch.watching || !g_watch.queue) return;
    AudioDeviceID dev = GetDefaultDevice(audio_mute::Flow::Capture);
    if (dev == kAudioObjectUnknown) return;

    AudioObjectPropertyAddress addr = {
        kAudioDevicePropertyMute,
        kAudioObjectPropertyScopeInput,
        kAudioObjectPropertyElementMain
    };
    if (!AudioObjectHasProperty(dev, &addr)) return;

    g_watch.watchedCaptureDev = dev;
    g_watch.devMuteBlock = ^(UInt32, const AudioObjectPropertyAddress*) {
        audio_mute::WatchCallback cb;
        {
            std::lock_guard<std::mutex> lk(g_watch.mu);
            if (!g_watch.watching) return;
            cb = g_watch.cb;
        }
        if (cb) cb(false);
    };
    if (AudioObjectAddPropertyListenerBlock(dev, &addr, g_watch.queue, g_watch.devMuteBlock) != noErr) {
        g_watch.watchedCaptureDev = kAudioObjectUnknown;
        g_watch.devMuteBlock = nil;
    }
}

void PostMediaKey(int keyType) {
    @autoreleasepool {
        for (bool down : { true, false }) {
            NSInteger data1 = (static_cast<NSInteger>(keyType) << 16) | ((down ? 0xA : 0xB) << 8);
            NSEvent* ev = [NSEvent otherEventWithType:NSEventTypeSystemDefined
                                             location:NSZeroPoint
                                        modifierFlags:(down ? 0xa00 : 0xb00)
                                            timestamp:0
                                         windowNumber:0
                                              context:nil
                                              subtype:8
                                                data1:data1
                                                data2:-1];
            if (ev) {
                CGEventRef cg = [ev CGEvent];
                if (cg) CGEventPost(kCGHIDEventTap, cg);
            }
        }
    }
}

}  // namespace

namespace audio_mute {

int Toggle(Flow flow) {
    AudioDeviceID dev = GetDefaultDevice(flow);
    if (dev == kAudioObjectUnknown) return -1;
    AudioObjectPropertyScope scope = (flow == Flow::Capture) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    int muted = 0;
    if (!GetScopeMute(dev, scope, muted)) return -1;
    bool target = (muted == 0);
    if (!SetScopeMute(dev, scope, target)) return -1;
    return target ? 1 : 0;
}

int GetMute(Flow flow) {
    AudioDeviceID dev = GetDefaultDevice(flow);
    if (dev == kAudioObjectUnknown) return -1;
    AudioObjectPropertyScope scope = (flow == Flow::Capture) ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput;
    int muted = -1;
    if (!GetScopeMute(dev, scope, muted)) return -1;
    return muted;
}

std::vector<Device> ListDevices() {
    std::vector<Device> list;
    for (AudioDeviceID dev : AllAudioDevices()) {
        if (!IsDeviceAlive(dev)) continue;
        std::wstring uid = GetDeviceUID(dev);
        std::wstring name = GetDeviceName(dev);
        if (uid.empty() || name.empty()) continue;
        if (HasStreams(dev, kAudioObjectPropertyScopeOutput))
            list.push_back({ uid, name, false });
        if (HasStreams(dev, kAudioObjectPropertyScopeInput))
            list.push_back({ uid, name, true });
    }
    return list;
}

std::wstring DeviceName(const std::wstring& id) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown || !IsDeviceAlive(dev)) return {};
    return GetDeviceName(dev);
}

int ToggleDevice(const std::wstring& id) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown) return -1;
    AudioObjectPropertyScope scope = PrimaryScopeForDevice(dev);
    int muted = 0;
    if (!GetScopeMute(dev, scope, muted)) {
        AudioObjectPropertyScope alt = (scope == kAudioObjectPropertyScopeOutput)
                                           ? kAudioObjectPropertyScopeInput
                                           : kAudioObjectPropertyScopeOutput;
        if (!HasStreams(dev, alt) || !GetScopeMute(dev, alt, muted)) return -1;
        scope = alt;
    }
    bool target = (muted == 0);
    if (!SetScopeMute(dev, scope, target)) return -1;
    return target ? 1 : 0;
}

bool SetDefault(const std::wstring& id) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown || !IsDeviceAlive(dev)) return false;
    bool ok = false;
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput)) {
        AudioObjectPropertyAddress outAddr = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectSetPropertyData(kAudioObjectSystemObject, &outAddr, 0, nullptr, sizeof(dev), &dev) == noErr)
            ok = true;
        AudioObjectPropertyAddress sysAddr = {
            kAudioHardwarePropertyDefaultSystemOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectSetPropertyData(kAudioObjectSystemObject, &sysAddr, 0, nullptr, sizeof(dev), &dev);
    }
    if (HasStreams(dev, kAudioObjectPropertyScopeInput)) {
        AudioObjectPropertyAddress inAddr = {
            kAudioHardwarePropertyDefaultInputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        if (AudioObjectSetPropertyData(kAudioObjectSystemObject, &inAddr, 0, nullptr, sizeof(dev), &dev) == noErr)
            ok = true;
    }
    return ok;
}

std::wstring DefaultId(Flow flow) {
    return GetDeviceUID(GetDefaultDevice(flow));
}

bool Watch(WatchCallback cb) {
    std::lock_guard<std::mutex> lk(g_watch.mu);
    if (g_watch.watching) {
        g_watch.cb = std::move(cb);
        return true;
    }
    g_watch.cb = std::move(cb);
    g_watch.queue = dispatch_queue_create("com.github.krisgfx9.WirelessBattery.audioWatch", DISPATCH_QUEUE_SERIAL);
    if (!g_watch.queue) return false;
    g_watch.watching = true;

    g_watch.sysDefaultBlock = ^(UInt32, const AudioObjectPropertyAddress*) {
        audio_mute::WatchCallback copyCb;
        {
            std::lock_guard<std::mutex> lock(g_watch.mu);
            if (!g_watch.watching) return;
            copyCb = g_watch.cb;
        }
        if (copyCb) copyCb(true);
    };
    g_watch.sysDevicesBlock = ^(UInt32, const AudioObjectPropertyAddress*) {
        audio_mute::WatchCallback copyCb;
        {
            std::lock_guard<std::mutex> lock(g_watch.mu);
            if (!g_watch.watching) return;
            copyCb = g_watch.cb;
        }
        if (copyCb) copyCb(true);
    };

    AudioObjectPropertyAddress defAddr = {
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectPropertyAddress devsAddr = {
        kAudioHardwarePropertyDevices,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &defAddr, g_watch.queue, g_watch.sysDefaultBlock);
    AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &devsAddr, g_watch.queue, g_watch.sysDevicesBlock);
    RegisterDeviceMuteListenerLocked();
    return true;
}

void Rebind() {
    std::lock_guard<std::mutex> lk(g_watch.mu);
    if (!g_watch.watching) return;
    RegisterDeviceMuteListenerLocked();
}

void Unwatch() {
    dispatch_queue_t q = nullptr;
    {
        std::lock_guard<std::mutex> lk(g_watch.mu);
        if (!g_watch.watching) return;
        g_watch.watching = false;
        g_watch.cb = nullptr;
        UnregisterDeviceMuteListenerLocked();
        if (g_watch.sysDefaultBlock) {
            AudioObjectPropertyAddress defAddr = {
                kAudioHardwarePropertyDefaultInputDevice,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &defAddr, g_watch.queue, g_watch.sysDefaultBlock);
            g_watch.sysDefaultBlock = nil;
        }
        if (g_watch.sysDevicesBlock) {
            AudioObjectPropertyAddress devsAddr = {
                kAudioHardwarePropertyDevices,
                kAudioObjectPropertyScopeGlobal,
                kAudioObjectPropertyElementMain
            };
            AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &devsAddr, g_watch.queue, g_watch.sysDevicesBlock);
            g_watch.sysDevicesBlock = nil;
        }
        q = g_watch.queue;
        g_watch.queue = nullptr;
    }
    if (q) dispatch_sync(q, ^{});
}

float MasterVolume() {
    AudioDeviceID dev = GetDefaultDevice(Flow::Render);
    float vol = 0.0f;
    if (dev != kAudioObjectUnknown && GetScopeVolume(dev, kAudioObjectPropertyScopeOutput, vol))
        return vol;
    return 0.0f;
}

bool MasterMuted() {
    return GetMute(Flow::Render) == 1;
}

bool SetMasterVolume(float scalar) {
    AudioDeviceID dev = GetDefaultDevice(Flow::Render);
    return dev != kAudioObjectUnknown && SetScopeVolume(dev, kAudioObjectPropertyScopeOutput, scalar);
}

bool SetMasterMute(bool muted) {
    AudioDeviceID dev = GetDefaultDevice(Flow::Render);
    return dev != kAudioObjectUnknown && SetScopeMute(dev, kAudioObjectPropertyScopeOutput, muted);
}

float GetDeviceVolume(const std::wstring& id) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown) return -1.0f;
    float vol = -1.0f;
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput) &&
        GetScopeVolume(dev, kAudioObjectPropertyScopeOutput, vol))
        return vol;
    if (HasStreams(dev, kAudioObjectPropertyScopeInput) &&
        GetScopeVolume(dev, kAudioObjectPropertyScopeInput, vol))
        return vol;
    return -1.0f;
}

bool SetDeviceVolume(const std::wstring& id, float scalar) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown) return false;
    bool ok = false;
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput))
        ok |= SetScopeVolume(dev, kAudioObjectPropertyScopeOutput, scalar);
    if (!ok && HasStreams(dev, kAudioObjectPropertyScopeInput))
        ok |= SetScopeVolume(dev, kAudioObjectPropertyScopeInput, scalar);
    return ok;
}

int GetDeviceMute(const std::wstring& id) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown) return -1;
    int muted = -1;
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput) &&
        GetScopeMute(dev, kAudioObjectPropertyScopeOutput, muted))
        return muted;
    if (HasStreams(dev, kAudioObjectPropertyScopeInput) &&
        GetScopeMute(dev, kAudioObjectPropertyScopeInput, muted))
        return muted;
    return -1;
}

bool SetDeviceMute(const std::wstring& id, bool muted) {
    AudioDeviceID dev = FindDeviceByUID(id);
    if (dev == kAudioObjectUnknown) return false;
    bool ok = false;
    if (HasStreams(dev, kAudioObjectPropertyScopeOutput))
        ok |= SetScopeMute(dev, kAudioObjectPropertyScopeOutput, muted);
    if (!ok && HasStreams(dev, kAudioObjectPropertyScopeInput))
        ok |= SetScopeMute(dev, kAudioObjectPropertyScopeInput, muted);
    return ok;
}

std::vector<AudioEndpointState> ActiveAudioDevices() {
    std::vector<AudioEndpointState> out;
    AudioDeviceID defOut = GetDefaultDevice(Flow::Render);
    AudioDeviceID defIn = GetDefaultDevice(Flow::Capture);

    for (AudioDeviceID dev : AllAudioDevices()) {
        if (!IsDeviceAlive(dev)) continue;
        std::wstring uid = GetDeviceUID(dev);
        std::wstring name = GetDeviceName(dev);
        if (uid.empty() || name.empty()) continue;

        if (HasStreams(dev, kAudioObjectPropertyScopeOutput)) {
            AudioEndpointState st;
            st.id = uid;
            st.name = name;
            st.capture = false;
            st.isDefault = (dev == defOut);
            GetScopeVolume(dev, kAudioObjectPropertyScopeOutput, st.volume, &st.canSetVolume);
            int m = 0;
            if (GetScopeMute(dev, kAudioObjectPropertyScopeOutput, m, &st.canSetMute))
                st.muted = (m != 0);
            out.push_back(std::move(st));
        }
        if (HasStreams(dev, kAudioObjectPropertyScopeInput)) {
            AudioEndpointState st;
            st.id = uid;
            st.name = name;
            st.capture = true;
            st.isDefault = (dev == defIn);
            GetScopeVolume(dev, kAudioObjectPropertyScopeInput, st.volume, &st.canSetVolume);
            int m = 0;
            if (GetScopeMute(dev, kAudioObjectPropertyScopeInput, m, &st.canSetMute))
                st.muted = (m != 0);
            out.push_back(std::move(st));
        }
    }
    return out;
}

bool IsG435AudioInUse() {
    for (AudioDeviceID dev : AllAudioDevices()) {
        if (!IsDeviceAlive(dev)) continue;
        UInt32 transport = GetTransportType(dev);
        std::wstring name = GetDeviceName(dev);
        if (IsG435UsbName(name, transport) && IsDeviceRunningSomewhere(dev))
            return true;
    }
    return false;
}

}  // namespace audio_mute

namespace now_playing {

bool IsAudioOutputActive() {
    for (AudioDeviceID dev : AllAudioDevices()) {
        if (!IsDeviceAlive(dev)) continue;
        if (HasStreams(dev, kAudioObjectPropertyScopeOutput) && IsDeviceRunningSomewhere(dev))
            return true;
    }
    return false;
}

TrackInfo GetNowPlaying() {
    TrackInfo info;
    const bool audioActive = IsAudioOutputActive();

    struct KnownApp {
        const char* bundleId;
        const wchar_t* displayName;
        bool dedicatedPlayer;
    };
    static constexpr KnownApp kKnownApps[] = {
        { "com.spotify.client", L"Spotify", true },
        { "com.apple.Music", L"Apple Music", true },
        { "com.apple.TV", L"Apple TV", true },
        { "com.apple.podcasts", L"Podcasts", true },
        { "org.videolan.vlc", L"VLC", true },
        { "com.colliderli.iina", L"IINA", true },
        { "com.tidal.desktop", L"TIDAL", true },
        { "com.qobuz.QobuzDesktop", L"Qobuz", true },
        { "com.google.Chrome", L"Google Chrome", false },
        { "com.apple.Safari", L"Safari", false },
        { "org.mozilla.firefox", L"Firefox", false },
        { "com.brave.Browser", L"Brave Browser", false },
        { "com.microsoft.edgemac", L"Microsoft Edge", false },
        { "company.thebrowser.Browser", L"Arc", false },
        { "com.operasoftware.Opera", L"Opera", false },
        { "com.vivaldi.Vivaldi", L"Vivaldi", false },
    };

    @autoreleasepool {
        NSArray<NSRunningApplication*>* running = [[NSWorkspace sharedWorkspace] runningApplications];
        std::wstring fallbackApp, fallbackBundle;
        bool hasDedicated = false;
        for (const auto& k : kKnownApps) {
            NSString* targetId = [NSString stringWithUTF8String:k.bundleId];
            for (NSRunningApplication* app in running) {
                if (!app.bundleIdentifier ||
                    [app.bundleIdentifier caseInsensitiveCompare:targetId] != NSOrderedSame)
                    continue;
                std::wstring localized = app.localizedName ? Utf8ToWide([app.localizedName UTF8String]) : k.displayName;
                std::wstring bid = Utf8ToWide([app.bundleIdentifier UTF8String]);
                if (k.dedicatedPlayer) {
                    info.active = true;
                    info.playing = audioActive;
                    info.app = localized;
                    info.bundleId = bid;
                    hasDedicated = true;
                    break;
                } else if (fallbackApp.empty()) {
                    fallbackApp = localized;
                    fallbackBundle = bid;
                }
            }
            if (hasDedicated) break;
        }
        if (!hasDedicated && audioActive && !fallbackApp.empty()) {
            info.active = true;
            info.playing = true;
            info.app = fallbackApp;
            info.bundleId = fallbackBundle;
        } else if (!hasDedicated && audioActive) {
            info.active = true;
            info.playing = true;
            info.app = L"macOS Audio";
        }
    }
    return info;
}

bool SendPlayPause() {
    PostMediaKey(NX_KEYTYPE_PLAY);
    return true;
}

bool SendNext() {
    PostMediaKey(NX_KEYTYPE_NEXT);
    return true;
}

bool SendPrev() {
    PostMediaKey(NX_KEYTYPE_PREVIOUS);
    return true;
}

}  // namespace now_playing

#endif  // __APPLE__

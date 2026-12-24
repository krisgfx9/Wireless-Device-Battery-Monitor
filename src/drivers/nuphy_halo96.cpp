// NuPhy Halo96 V2 with custom battery firmware. Protocol and hardware evidence
// are in docs/nuphy-halo96-v2.md. The stock receiver forwards the reports.
#include "drivers.h"
#include "nuphy_protocol.h"

#include <map>
#include <memory>
#ifndef _WIN32
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <mutex>
#include <thread>
#endif

namespace {

constexpr USHORT kVendor = 0x19f5, kProduct = 0x3247;
constexpr DWORD kReadTimeoutMs = 250;
constexpr ULONGLONG kSampleLifetimeMs = 35000;  // Firmware sends a frame about every 15 seconds.

class Receiver {
public:
    explicit Receiver(const HidColl& collection) : collection_(collection) {
#ifdef _WIN32
        if (stop_) thread_ = CreateThread(nullptr, 0, Listen, this, 0, nullptr);
#else
        try {
            thread_ = std::thread([this] { ReadReports(); });
            running_ = thread_.joinable();
        } catch (...) {
            running_ = false;
        }
#endif
    }

    ~Receiver() {
#ifdef _WIN32
        if (thread_) {
            SetEvent(stop_);
            WaitForSingleObject(thread_, INFINITE);
            CloseHandle(thread_);
        }
        if (stop_) CloseHandle(stop_);
#else
        {
            std::lock_guard<std::mutex> lk(stopMu_);
            stop_ = true;
        }
        stopCv_.notify_all();
        if (thread_.joinable()) thread_.join();
#endif
    }

    bool Running() const {
#ifdef _WIN32
        return thread_ != nullptr;
#else
        return running_.load();
#endif
    }

    nuphy::BatterySample Sample() {
        AcquireSRWLockShared(&lock_);
        const auto sample = GetTickCount64() - receivedMs_ <= kSampleLifetimeMs ? sample_ : nuphy::BatterySample{};
        ReleaseSRWLockShared(&lock_);
        return sample;
    }

private:
#ifdef _WIN32
    static DWORD WINAPI Listen(LPVOID arg) {
        static_cast<Receiver*>(arg)->ReadReports();
        return 0;
    }
    bool WaitStop(DWORD ms) { return WaitForSingleObject(stop_, ms) != WAIT_TIMEOUT; }
#else
    bool WaitStop(DWORD ms) {
        if (ms == 0) return stop_.load();
        std::unique_lock<std::mutex> lk(stopMu_);
        return stopCv_.wait_for(lk, std::chrono::milliseconds(ms), [this] { return stop_.load(); });
    }
#endif

    void UpdateSample(nuphy::BatterySample sample, ULONGLONG now) {
        AcquireSRWLockExclusive(&lock_);
        sample_ = sample;
        receivedMs_ = now;
        ReleaseSRWLockExclusive(&lock_);
    }

    void ReadReports() {
        HidDev device;
        nuphy::BatteryFrame frame;
        std::vector<BYTE> report;
        while (!WaitStop(0)) {
            if (!device.ok() && !device.OpenReadOnly(collection_)) {
                if (WaitStop(kReadTimeoutMs)) break;
                continue;
            }

            const ULONGLONG started = GetTickCount64();
            const int count = device.Read(report, kReadTimeoutMs);
            const ULONGLONG now = GetTickCount64();
            if (count < 0) {
                // A rapid failure means the handle may have been invalidated by a USB reconnect.
                // An ordinary read timeout leaves the stream open.
                if (now - started < kReadTimeoutMs / 2) {
                    device.Close();
                    frame = {};
                    UpdateSample({}, now);
                    if (WaitStop(kReadTimeoutMs)) break;
                }
                continue;
            }
            const auto sample = frame.Consume(report.data(), report.size(), now);
            if (sample.percent >= 0) UpdateSample(sample, now);
        }
    }

    HidColl collection_;
#ifdef _WIN32
    HANDLE stop_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    HANDLE thread_ = nullptr;
#else
    std::atomic<bool> stop_{ false };
    std::atomic<bool> running_{ false };
    std::mutex stopMu_;
    std::condition_variable stopCv_;
    std::thread thread_;
#endif
    SRWLOCK lock_ = SRWLOCK_INIT;
    nuphy::BatterySample sample_;
    ULONGLONG receivedMs_ = 0;
};

}  // namespace

void PollNuphyHalo96(PollContext& ctx) {
    // The receiving thread preserves the timing of the burst without making the
    // normal poll wait for the next 15-second broadcast, including on stock firmware.
    static std::map<std::wstring, std::unique_ptr<Receiver>> receivers;
    std::set<std::wstring> present;
    for (const auto* c : ctx.Find(kVendor, kProduct, [](const HidColl& c) {
             return c.iface == 1 && c.page() == 0x000c && c.usage() == 0x0001 && c.inLen() == 3;
         })) {
        auto it = receivers.find(c->path);
        if (it == receivers.end()) {
            // Other NuPhy models share this receiver VID/PID.
            if (HidProduct(*c) != L"NuPhy Halo96 V2 Dongle") continue;
            auto receiver = std::make_unique<Receiver>(*c);
            if (!receiver->Running()) continue;
            it = receivers.emplace(c->path, std::move(receiver)).first;
        }
        present.insert(c->path);

        const auto sample = it->second->Sample();
        if (sample.percent < 0) continue;
        DeviceStatus status;
        status.key = L"nuphy:" + c->path;
        status.name = L"NuPhy Halo96 V2";
        status.via = L"2.4 GHz receiver";
        status.kind = DeviceKind::Keyboard;
        status.percent = sample.percent;
        status.charging = sample.charging;
        ctx.Add(status, kVendor, kProduct);
    }
    for (auto it = receivers.begin(); it != receivers.end();) {
        if (present.count(it->first)) ++it;
        else it = receivers.erase(it);
    }
}

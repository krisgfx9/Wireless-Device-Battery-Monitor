// Hardware smoke test. Only the dedicated read-only source runs, with no
// polling, window, settings or tray instance. Print battery status only.
#include "../src/hid_listener.h"
#include "../src/f87_passive.h"
#include <cstdio>

struct Sink : IRefreshSink {
    HANDLE ready = CreateEventW(nullptr, FALSE, FALSE, nullptr);
    void RequestRefresh(uint32_t) override { SetEvent(ready); }
    ~Sink() { CloseHandle(ready); }
};
int main() {
    Sink sink;
    HidEventListener reader(HidEventListener::Mode::PassiveF87);
    if (!sink.ready || !reader.Start(sink) || WaitForSingleObject(sink.ready, 10000) != WAIT_OBJECT_0)
        return 1;
    if (f87::cache.Last().empty()) {
        puts("No readable 3554:FA09 MI_01 FF02:0002 20-byte channel.");
        return 2;
    }
    puts("Listener armed on 3554:FA09 MI_01 FF02:0002 20-byte input.");
    fflush(stdout);
    const auto until = GetTickCount64() + 90000;
    for (;;) {
        const auto items = f87::cache.Last();
        if (items.empty()) return 3;
        for (const auto& s : items) if (s.reportTick) {
            printf("Received valid battery report: %d%% %s %s\n", s.percent,
                   s.charging ? "charging" : "discharging", s.reportUtc.c_str());
            return 0;
        }
        const auto now = GetTickCount64();
        if (now >= until) break;
        WaitForSingleObject(sink.ready, (DWORD)(until - now));
    }
    puts("No battery notification during 90 seconds. Level unknown.");
    return 0;
}

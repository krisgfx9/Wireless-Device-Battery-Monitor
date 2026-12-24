// Regression test for concurrent WriteStatusSnapshot calls in the same process.
// Prior to fixing temp-file uniqueness in src/status_json.cpp, POSIX writes used
// "<path>.tmp.<pid>" without a per-write sequence/thread ID, causing concurrent writers
// to collide on the same temp file (returning false and publishing 0-byte files).

#include "../src/status_json.h"

#ifdef _WIN32
#include <windows.h>
#else
#include "../src/platform_compat.h"
#include <dirent.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <sstream>
#include <string>
#include <thread>
#include <vector>

namespace {

#ifndef _WIN32
void RemoveDirRecursive(const std::string& path) {
    DIR* dir = ::opendir(path.c_str());
    if (!dir) {
        ::unlink(path.c_str());
        return;
    }
    struct dirent* ent = nullptr;
    while ((ent = ::readdir(dir)) != nullptr) {
        std::string name = ent->d_name;
        if (name == "." || name == "..") continue;
        std::string full = path + "/" + name;
        struct stat st{};
        if (::lstat(full.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) RemoveDirRecursive(full);
        else ::unlink(full.c_str());
    }
    ::closedir(dir);
    ::rmdir(path.c_str());
}
#endif

std::string ReadFileUtf8(const std::string& path) {
    std::ifstream in(path, std::ios::binary);
    if (!in.is_open()) return {};
    std::ostringstream ss;
    ss << in.rdbuf();
    return ss.str();
}

}  // namespace

int main() {
#ifndef _WIN32
    const char* tmpEnv = std::getenv("TMPDIR");
    std::string tmpDir = (tmpEnv && *tmpEnv) ? tmpEnv : "/tmp";
    while (tmpDir.size() > 1 && tmpDir.back() == '/') tmpDir.pop_back();
    const std::string sandbox = tmpDir + "/status_json_concurrency_test_" + std::to_string(::getpid());
    ::mkdir(sandbox.c_str(), 0755);

    const char* origLocal = std::getenv("LOCALAPPDATA");
    std::string savedLocal = origLocal ? origLocal : "";
    bool hadLocal = (origLocal != nullptr);
    ::setenv("LOCALAPPDATA", sandbox.c_str(), 1);

    StatusDevice dev;
    dev.key = L"test:concurrent";
    dev.name = L"Concurrent Test Mouse";
    dev.via = L"2.4 GHz receiver";
    dev.kind = DeviceKind::Mouse;
    dev.percent = 80;
    dev.connected = true;

    const std::string statusPath = WideToUtf8(StatusSnapshotPath());
    assert(WriteStatusSnapshot({ dev }, "snapshot", 15));

    std::atomic<int> writeFailures{ 0 };
    std::atomic<int> corruptReads{ 0 };
    std::atomic<bool> stopReader{ false };

    std::thread reader([&] {
        while (!stopReader.load(std::memory_order_acquire)) {
            std::string body = ReadFileUtf8(statusPath);
            if (body.empty() || body.front() != '{' || body.back() != '\n' ||
                body.find("\"version\": 1") == std::string::npos ||
                body.find("\"devices\": [") == std::string::npos) {
                corruptReads.fetch_add(1, std::memory_order_relaxed);
            }
        }
    });

    std::vector<std::thread> writers;
    for (int t = 0; t < 4; ++t) {
        writers.emplace_back([&, t] {
            for (int i = 0; i < 40; ++i) {
                StatusDevice d = dev;
                d.percent = (t * 20 + i) % 101;
                if (!WriteStatusSnapshot({ d }, "snapshot", 15)) {
                    writeFailures.fetch_add(1, std::memory_order_relaxed);
                }
            }
        });
    }
    for (auto& w : writers) w.join();
    stopReader.store(true, std::memory_order_release);
    reader.join();

    const int wf = writeFailures.load();
    const int cr = corruptReads.load();

    if (hadLocal) ::setenv("LOCALAPPDATA", savedLocal.c_str(), 1);
    else ::unsetenv("LOCALAPPDATA");
    RemoveDirRecursive(sandbox);

    if (wf != 0 || cr != 0) {
        std::fprintf(stderr, "FAIL: concurrent WriteStatusSnapshot had writeFailures=%d corruptReads=%d\n", wf, cr);
        return 1;
    }
#endif
    std::puts("Status JSON concurrency tests passed");
    return 0;
}

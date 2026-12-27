// clang++ -std=c++17 -DPRISM_USE_ZLIB -Iinclude tests/test_playback_cache.cpp disk_cache.cpp -lz
#include "disk_cache.h"
#include <cassert>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <cstdlib>
#include <unistd.h>
#include <algorithm>

int main() {
    using prism::DiskBlockCache;
    constexpr int64_t MiB = 1024LL * 1024;
    const int64_t cap = 2048 * MiB;
    assert(DiskBlockCache::BudgetBytes(cap, 512 * MiB) == 0);
    assert(DiskBlockCache::BudgetBytes(cap, 2LL * 1024 * MiB) == 512 * MiB);
    assert(DiskBlockCache::BudgetBytes(cap, 12LL * 1024 * MiB) == cap);
    assert(DiskBlockCache::BudgetBytes(cap, -1) == 128 * MiB);
    char dir[] = "/tmp/prism-video-cache-XXXXXX";
    if (!mkdtemp(dir)) return 2;
    namespace fs = std::filesystem;
    const auto file = fs::path(dir) / "media_cache.dat";
    DiskBlockCache cache;
    assert(cache.Open(dir, 64 * MiB, 48 * MiB));
    std::vector<uint8_t> packet(8192, 0x51), out;
    assert(cache.Put(7, 600, packet.data(), packet.size(), 600));
    assert(fs::file_size(file) == packet.size());
    cache.ClearAll();
    assert(fs::file_size(file) == 0);
    // Fill all slots, reuse one globally, then verify all surviving keys.
    for (size_t i = 0; i < 65; ++i) {
        packet[0] = static_cast<uint8_t>(i);
        assert(cache.Put(i + 100, 0, packet.data(), packet.size(), 0));
        if (i == 0) assert(fs::file_size(file) == packet.size());
    }
    assert(!cache.Contains(100, 0));
    assert(cache.Contains(164, 0));
    cache.Close();
    assert(cache.Open(dir, 64 * MiB, 48 * MiB));
    for (size_t i = 1; i < 65; ++i) {
        assert(cache.Get(i + 100, 0, out));
        assert(out.size() == packet.size() && out[0] == i);
    }
    // Test CRC mismatch handling against a deliberately damaged cache block.
    std::fstream data(file, std::ios::binary | std::ios::in | std::ios::out);
    data.put(static_cast<char>(0x00));
    data.close();
    assert(!cache.Get(164, 0, out));
    assert(!cache.Contains(164, 0));
    cache.Close();
    fs::remove_all(dir);
    std::cout << "PASS capacity, compact allocation, LRU eviction, reopen, clear and corruption\n";
}

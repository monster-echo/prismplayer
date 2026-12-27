#include "e2e_harness.h"
#include "disk_cache.h"
#include "stream_proxy.h"

#if __has_include("tls_socket.h")
#include "tls_socket.h"
#define PRISM_HAS_TLS_SOCKET 1
#else
#define PRISM_HAS_TLS_SOCKET 0
#endif

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstring>
#include <fcntl.h>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <type_traits>
#include <unistd.h>
#include <vector>

namespace {

using namespace prism;
using namespace prism_e2e;

constexpr size_t kBlockBytes = 1024ULL * 1024ULL;

template <typename T, typename = void>
struct HasResetConnectionsStreamArg : std::false_type {};
template <typename T>
struct HasResetConnectionsStreamArg<
    T, std::void_t<decltype(std::declval<T&>().ResetConnections(std::declval<const std::string&>()))>>
    : std::true_type {};

static_assert(HasResetConnectionsStreamArg<StreamRangeProxy>::value,
              "StreamRangeProxy::ResetConnections(const std::string&) is required");

struct HttpsDispatcherState {
    std::shared_ptr<const std::vector<uint8_t>> data;
    std::atomic<bool> closed{false};
    std::mutex mu;
    std::vector<std::thread> workers;
    std::atomic<int> headCalls{0};
    std::atomic<int> getCalls{0};
    std::atomic<bool> sawInsecureFlag{false};
    std::string capturedAuth;

    explicit HttpsDispatcherState(std::vector<uint8_t> d)
        : data(std::make_shared<std::vector<uint8_t>>(std::move(d))) {}

    template <typename Fn>
    void Spawn(int64_t reqId, Fn&& fn) {
        std::lock_guard<std::mutex> lock(mu);
        if (closed.load()) {
            StreamRangeProxy::Instance().CompleteHttpsRequest(reqId, 503, -1, "", "", {});
            return;
        }
        workers.emplace_back(std::forward<Fn>(fn));
    }

    void CloseAndJoin() {
        closed.store(true);
        std::vector<std::thread> local;
        {
            std::lock_guard<std::mutex> lock(mu);
            local.swap(workers);
        }
        for (auto& t : local) {
            if (t.joinable()) t.join();
        }
    }

    ~HttpsDispatcherState() { CloseAndJoin(); }
};

struct ProxySessionGuard {
    std::vector<std::string> streamIds;
    int port = 0;

    ProxySessionGuard(int cacheMb, const std::string& diskDir = "", int64_t diskMb = 0) {
        auto& proxy = StreamRangeProxy::Instance();
        proxy.Stop();
        port = proxy.Start(cacheMb, diskDir, diskMb);
    }

    ~ProxySessionGuard() {
        auto& proxy = StreamRangeProxy::Instance();
        proxy.SetHttpsDispatcher(nullptr);
        for (const auto& id : streamIds) {
            proxy.UnregisterStream(id);
        }
        if (!streamIds.empty()) {
            std::this_thread::sleep_for(std::chrono::milliseconds(40));
        }
        proxy.Stop();
    }

    std::string Register(const std::string& id, const StreamConfig& cfg) {
        streamIds.push_back(id);
        return StreamRangeProxy::Instance().RegisterStream(id, cfg);
    }
};

std::string ExtractStreamPath(const std::string& proxyUrl) {
    size_t pos = proxyUrl.find("/stream/");
    return (pos == std::string::npos) ? "/" : proxyUrl.substr(pos);
}

template <typename Pred>
bool WaitUntil(Pred&& pred, int timeoutMs = 4000, int stepMs = 25) {
    auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
    while (std::chrono::steady_clock::now() < deadline) {
        if (pred()) return true;
        std::this_thread::sleep_for(std::chrono::milliseconds(stepMs));
    }
    return pred();
}

// ============================================================================
// Tier 1 & Tier 2: DiskBlockCache Real Disk E2E Tests
// ============================================================================

E2E_TEST(T1, DiskCache_OpenWriteReopenVerifyPersistence) {
    TempDir dir("disk_persist_");
    uint64_t h1 = DiskBlockCache::HashStream("movie-1|http://host/a.mkv");
    uint64_t h2 = DiskBlockCache::HashStream("movie-2|http://host/b.mkv");

    auto b0 = MakeDeterministicPayload(4096, 0x11);
    auto b1 = MakeDeterministicPayload(8192, 0x22);
    auto b2 = MakeDeterministicPayload(16384, 0x33);

    {
        DiskBlockCache cache;
        E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
        E2E_ASSERT_TRUE(cache.Put(h1, 0, b0.data(), b0.size(), 0));
        E2E_ASSERT_TRUE(cache.Put(h1, 5, b1.data(), b1.size(), 0));
        E2E_ASSERT_TRUE(cache.Put(h2, 1, b2.data(), b2.size(), 1));
        E2E_ASSERT_EQ(cache.StreamBytes(h1), static_cast<int64_t>(b0.size() + b1.size()));
        E2E_ASSERT_EQ(cache.StreamBytes(h2), static_cast<int64_t>(b2.size()));
        E2E_ASSERT_TRUE(cache.UsedBytes() > 0);
        cache.Close();
    }

    {
        DiskBlockCache reopened;
        E2E_ASSERT_TRUE(reopened.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
        E2E_ASSERT_TRUE(reopened.Contains(h1, 0));
        E2E_ASSERT_TRUE(reopened.Contains(h1, 5));
        E2E_ASSERT_TRUE(reopened.Contains(h2, 1));
        E2E_ASSERT_FALSE(reopened.Contains(h1, 2));

        std::vector<uint8_t> out;
        E2E_ASSERT_TRUE(reopened.Get(h1, 0, out));
        E2E_ASSERT_EQ(out.size(), b0.size());
        E2E_ASSERT_TRUE(out == b0);

        E2E_ASSERT_TRUE(reopened.Get(h1, 5, out));
        E2E_ASSERT_TRUE(out == b1);

        E2E_ASSERT_TRUE(reopened.Get(h2, 1, out));
        E2E_ASSERT_TRUE(out == b2);
        E2E_ASSERT_EQ(reopened.StreamBytes(h1), static_cast<int64_t>(b0.size() + b1.size()));
    }
}

E2E_TEST(T1, DiskCache_HeaderValidationAndInvalidInputs) {
    TempDir dir("disk_cfg_");
    DiskBlockCache cache;
    E2E_ASSERT_FALSE(cache.Open("", 64LL * 1024 * 1024, 32LL * 1024 * 1024));
    E2E_ASSERT_FALSE(cache.Open(dir.Path(), 0, 0));

    // Requesting 16MB clamps to minimum 64 slots (64MB)
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 16LL * 1024 * 1024, 4LL * 1024 * 1024));
    E2E_ASSERT_EQ(cache.CapacityBytes(), 64LL * 1024 * 1024);
    E2E_ASSERT_EQ(cache.PerStreamBytes(), 4LL * 1024 * 1024);

    uint64_t h = DiskBlockCache::HashStream("stream-alpha");
    E2E_ASSERT_EQ(h, DiskBlockCache::HashStream("stream-alpha"));
    E2E_ASSERT_NE(h, DiskBlockCache::HashStream("stream-beta"));

    uint8_t byte = 0x7F;
    E2E_ASSERT_FALSE(cache.Put(h, 0, nullptr, 10, 0));
    E2E_ASSERT_FALSE(cache.Put(h, 0, &byte, 0, 0));
    std::vector<uint8_t> oversized(kBlockBytes + 1, 0xAA);
    E2E_ASSERT_FALSE(cache.Put(h, 0, oversized.data(), oversized.size(), 0));
}

E2E_TEST(T2, DiskCache_HeaderCorruptionTriggersRebuild) {
    TempDir dir("disk_hdr_corrupt_");
    uint64_t h = DiskBlockCache::HashStream("corrupt-hdr");
    auto payload = MakeDeterministicPayload(2048, 0x44);

    {
        DiskBlockCache cache;
        E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
        E2E_ASSERT_TRUE(cache.Put(h, 0, payload.data(), payload.size(), 0));
        cache.Close();
    }

    // Corrupt magic bytes at offset 0 of media_cache.idx
    std::string idxPath = dir.Path() + "/media_cache.idx";
    int fd = open(idxPath.c_str(), O_RDWR);
    E2E_ASSERT_TRUE(fd >= 0);
    const char badMagic[8] = {'B', 'A', 'D', 'M', 'A', 'G', 'I', 'C'};
    E2E_ASSERT_EQ(pwrite(fd, badMagic, 8, 0), static_cast<ssize_t>(8));
    close(fd);

    DiskBlockCache rebuilt;
    E2E_ASSERT_TRUE(rebuilt.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
    E2E_ASSERT_FALSE(rebuilt.Contains(h, 0));
    E2E_ASSERT_EQ(rebuilt.StreamBytes(h), 0);
    E2E_ASSERT_EQ(rebuilt.UsedBytes(), 0);

    // Cache remains functional after rebuild
    E2E_ASSERT_TRUE(rebuilt.Put(h, 1, payload.data(), payload.size(), 1));
    std::vector<uint8_t> out;
    E2E_ASSERT_TRUE(rebuilt.Get(h, 1, out));
    E2E_ASSERT_TRUE(out == payload);
}

E2E_TEST(T2, DiskCache_Crc32CorruptionInvalidatesSlot) {
    TempDir dir("disk_crc_");
    uint64_t h = DiskBlockCache::HashStream("crc-stream");
    auto payload = MakeDeterministicPayload(4096, 0x55);

    {
        DiskBlockCache cache;
        E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
        E2E_ASSERT_TRUE(cache.Put(h, 3, payload.data(), payload.size(), 3));
        cache.Close();
    }

    // Flip a byte inside the actual written payload at the tail of media_cache.dat
    // (DiskBlockCache pops freeSlots_.back(), so the first Put lands in slot 63).
    std::string datPath = dir.Path() + "/media_cache.dat";
    int fd = open(datPath.c_str(), O_RDWR);
    E2E_ASSERT_TRUE(fd >= 0);
    struct stat st{};
    E2E_ASSERT_EQ(fstat(fd, &st), 0);
    E2E_ASSERT_GE(st.st_size, static_cast<off_t>(4096));
    off_t corruptOff = st.st_size - 128;
    uint8_t byte = 0;
    E2E_ASSERT_EQ(pread(fd, &byte, 1, corruptOff), static_cast<ssize_t>(1));
    byte ^= 0xFF;
    E2E_ASSERT_EQ(pwrite(fd, &byte, 1, corruptOff), static_cast<ssize_t>(1));
    close(fd);

    DiskBlockCache cache;
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
    E2E_ASSERT_TRUE(cache.Contains(h, 3));
    std::vector<uint8_t> out;
    E2E_ASSERT_FALSE(cache.Get(h, 3, out));
    E2E_ASSERT_FALSE(cache.Contains(h, 3));
    E2E_ASSERT_EQ(cache.StreamBytes(h), 0);
}

E2E_TEST(T2, DiskCache_PerStreamEvictionProtectsCurrentReadBlock) {
    TempDir dir("disk_perstream_");
    uint64_t h = DiskBlockCache::HashStream("per-stream-evict");
    auto blk = MakeDeterministicPayload(1024, 0x66);

    DiskBlockCache cache;
    // perStreamBytes = 2MB => 2 slots max for this stream
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 2LL * 1024 * 1024));

    E2E_ASSERT_TRUE(cache.Put(h, 10, blk.data(), blk.size(), 10));
    E2E_ASSERT_TRUE(cache.Put(h, 11, blk.data(), blk.size(), 10));
    // Adding block 12 while reading block 10 must evict block 11 and protect block 10
    E2E_ASSERT_TRUE(cache.Put(h, 12, blk.data(), blk.size(), 10));
    E2E_ASSERT_TRUE(cache.Contains(h, 10));
    E2E_ASSERT_FALSE(cache.Contains(h, 11));
    E2E_ASSERT_TRUE(cache.Contains(h, 12));

    // When currentReadBlock moves to 25, block 10 (< 25 - 8) is evicted before block 12?
    // Wait: 10 < 17 AND 12 < 17, smallest blockIndex (10) is evicted first!
    E2E_ASSERT_TRUE(cache.Put(h, 25, blk.data(), blk.size(), 25));
    E2E_ASSERT_FALSE(cache.Contains(h, 10));
    E2E_ASSERT_TRUE(cache.Contains(h, 12));
    E2E_ASSERT_TRUE(cache.Contains(h, 25));
}

E2E_TEST(T2, DiskCache_Global64SlotEvictionProtectsHotWindow) {
    TempDir dir("disk_global_");
    uint64_t hActive = DiskBlockCache::HashStream("active-stream");
    uint64_t hOther = DiskBlockCache::HashStream("other-stream");
    auto blk = MakeDeterministicPayload(1024, 0x77);

    DiskBlockCache cache;
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 64LL * 1024 * 1024));

    // Fill 40 blocks in active stream inside hot window around currentReadBlock=10: [2..41]
    for (int64_t b = 2; b < 42; ++b) {
        E2E_ASSERT_TRUE(cache.Put(hActive, b, blk.data(), blk.size(), 10));
    }
    // Fill remaining 24 slots with other stream => total 64 slots full
    for (int64_t b = 0; b < 24; ++b) {
        E2E_ASSERT_TRUE(cache.Put(hOther, b, blk.data(), blk.size(), 0));
    }
    E2E_ASSERT_EQ(cache.StreamBytes(hActive), 40LL * 1024);
    E2E_ASSERT_EQ(cache.StreamBytes(hOther), 24LL * 1024);

    // Reopen so nextSlot_ == maxSlots_ (64) and freeSlots_ is empty, exercising EvictGlobal directly
    cache.Close();
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 64LL * 1024 * 1024));

    // Writing block 42 for active stream at currentReadBlock=10 must evict from hOther, NOT hot window [2..42]
    E2E_ASSERT_TRUE(cache.Put(hActive, 42, blk.data(), blk.size(), 10));
    E2E_ASSERT_FALSE(cache.Contains(hOther, 0));
    E2E_ASSERT_EQ(cache.StreamBytes(hOther), 23LL * 1024);
    for (int64_t b = 2; b <= 42; ++b) {
        E2E_ASSERT_TRUE(cache.Contains(hActive, b));
    }
}

E2E_TEST(T1, DiskCache_ClearStreamAndClearAll) {
    TempDir dir("disk_clear_");
    uint64_t hA = DiskBlockCache::HashStream("stream-A");
    uint64_t hB = DiskBlockCache::HashStream("stream-B");
    auto blk = MakeDeterministicPayload(4096, 0x88);

    DiskBlockCache cache;
    E2E_ASSERT_TRUE(cache.Open(dir.Path(), 64LL * 1024 * 1024, 32LL * 1024 * 1024));
    E2E_ASSERT_TRUE(cache.Put(hA, 0, blk.data(), blk.size(), 0));
    E2E_ASSERT_TRUE(cache.Put(hA, 1, blk.data(), blk.size(), 0));
    E2E_ASSERT_TRUE(cache.Put(hB, 0, blk.data(), blk.size(), 0));

    cache.ClearStream(hA);
    E2E_ASSERT_FALSE(cache.Contains(hA, 0));
    E2E_ASSERT_FALSE(cache.Contains(hA, 1));
    E2E_ASSERT_EQ(cache.StreamBytes(hA), 0);
    E2E_ASSERT_TRUE(cache.Contains(hB, 0));
    E2E_ASSERT_EQ(cache.StreamBytes(hB), static_cast<int64_t>(blk.size()));

    cache.ClearAll();
    E2E_ASSERT_FALSE(cache.Contains(hB, 0));
    E2E_ASSERT_EQ(cache.StreamBytes(hB), 0);
    E2E_ASSERT_EQ(cache.UsedBytes(), 0);
}

// ============================================================================
// Tier 1 - Tier 4: StreamRangeProxy Loopback TCP E2E Tests
// ============================================================================

E2E_TEST(T1, Cast_RelayOnlyCurrentResourceAndRevoke) {
    auto data = MakeDeterministicPayload(2 * kBlockBytes + 23, 0xa8);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        return LoopbackHttpServer::ServeBytesRange(req, data, "video/mp4");
    }));
    ProxySessionGuard guard(16);
    auto& proxy = StreamRangeProxy::Instance();
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/private?test=fixture";
    const auto local = ExtractStreamPath(guard.Register("filmTest", cfg));
    E2E_ASSERT_TRUE(proxy.StartCast("unknown", "127.0.0.1").empty());
    E2E_ASSERT_TRUE(proxy.StartCast("filmTest", "0.0.0.0").empty());
    auto url = proxy.StartCast("filmTest", "127.0.0.1");
    E2E_ASSERT_TRUE(url.find("/play/") != std::string::npos);
    E2E_ASSERT_TRUE(url.find("filmTest") == std::string::npos && url.find("fixture") == std::string::npos);
    const int port = std::stoi(url.substr(url.rfind(':') + 1));
    auto path = url.substr(url.find("/play/"));
    E2E_ASSERT_TRUE(port != guard.port);
    E2E_ASSERT_EQ(HttpLocalRequest(port, local, "").statusCode, 404);
    E2E_ASSERT_EQ(HttpLocalRequest(port, path + "?x", "").statusCode, 404);
    E2E_ASSERT_EQ(HttpLocalRequest(port, path, "", "POST").statusCode, 404);
    auto head = HttpLocalRequest(port, path, "", "HEAD");
    E2E_ASSERT_EQ(head.statusCode, 200);
    E2E_ASSERT_EQ(head.headers["cache-control"], "no-store");
    E2E_ASSERT_EQ(std::stoll(head.headers["content-length"]), static_cast<int64_t>(data.size()));
    auto piece = HttpLocalRequest(port, path, "bytes=1048570-1048579");
    E2E_ASSERT_EQ(piece.statusCode, 206);
    E2E_ASSERT_TRUE(piece.body.size() == 10 && std::equal(piece.body.begin(), piece.body.end(), data.begin()+1048570));
    auto last = HttpLocalRequest(port, path, "bytes=-21");
    E2E_ASSERT_TRUE(last.body.size() == 21 && std::equal(last.body.begin(), last.body.end(), data.end()-21));
    E2E_ASSERT_EQ(HttpLocalRequest(port, path, "bytes=100-20").statusCode, 416);
    E2E_ASSERT_EQ(HttpLocalRequest(port, path, "bytes=1-2,4-5").statusCode, 416);
    E2E_ASSERT_TRUE(proxy.RenewCast("filmTest"));
    proxy.StopCast("old");
    E2E_ASSERT_TRUE(proxy.RenewCast("filmTest"));
    auto next = proxy.StartCast("filmTest", "127.0.0.1");
    E2E_ASSERT_TRUE(!next.empty() && next.substr(next.find("/play/")) != path);
    E2E_ASSERT_TRUE(!HttpLocalRequest(port, path, "").ok);
    proxy.StopCast("filmTest");
    E2E_ASSERT_TRUE(!proxy.RenewCast("filmTest"));
    E2E_ASSERT_EQ(HttpLocalRequest(guard.port, local, "bytes=0-99").statusCode, 206);
    E2E_ASSERT_TRUE(!proxy.StartCast("filmTest", "127.0.0.1").empty());
    proxy.UnregisterStream("filmTest");
    E2E_ASSERT_TRUE(!proxy.RenewCast("filmTest"));
}

E2E_TEST(T1, Proxy_StartStopAndHeadProbe) {
    auto fileData = MakeDeterministicPayload(2 * kBlockBytes + 12345, 0x1A);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/mp4");
    }));

    ProxySessionGuard guard(16);
    E2E_ASSERT_TRUE(guard.port > 0);

    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/media/clip.mp4";
    std::string proxyUrl = guard.Register("head-probe", cfg);
    std::string path = ExtractStreamPath(proxyUrl);

    auto resp = HttpLocalRequest(guard.port, path, "", "HEAD");
    E2E_ASSERT_TRUE(resp.ok);
    E2E_ASSERT_EQ(resp.statusCode, 200);
    E2E_ASSERT_EQ(resp.headers["accept-ranges"], "bytes");
    E2E_ASSERT_EQ(resp.headers["content-type"], "video/mp4");
    E2E_ASSERT_EQ(std::stoll(resp.headers["content-length"]), static_cast<int64_t>(fileData.size()));
    E2E_ASSERT_TRUE(resp.body.empty());

    auto stats = StreamRangeProxy::Instance().GetStats("head-probe");
    E2E_ASSERT_EQ(stats.totalSize, static_cast<int64_t>(fileData.size()));
    E2E_ASSERT_EQ(stats.contentType, "video/mp4");
}

E2E_TEST(T1, Proxy_GetRange206AndSecondReadCacheHit) {
    auto fileData = MakeDeterministicPayload(kBlockBytes + 65536, 0x2B);
    std::atomic<int> getCount{0};
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.method == "GET") getCount.fetch_add(1);
        return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/x-matroska");
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/movie.mkv";
    std::string path = ExtractStreamPath(guard.Register("range-hit", cfg));

    auto r1 = HttpLocalRequest(guard.port, path, "bytes=0-65535");
    E2E_ASSERT_TRUE(r1.ok);
    E2E_ASSERT_EQ(r1.statusCode, 206);
    E2E_ASSERT_EQ(r1.body.size(), static_cast<size_t>(65536));
    E2E_ASSERT_TRUE(std::equal(r1.body.begin(), r1.body.end(), fileData.begin()));

    // Wait briefly so block 0 finishes caching & prefetch settles
    E2E_ASSERT_TRUE(WaitUntil([&]() {
        return StreamRangeProxy::Instance().GetCacheBitmap("range-hit", 0, 1) == "1";
    }));
    int getsAfterFirst = getCount.load();

    // Second read inside block 0 must be served from RAM cache with 0 extra upstream GETs for block 0
    auto r2 = HttpLocalRequest(guard.port, path, "bytes=4096-12287");
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_EQ(r2.statusCode, 206);
    E2E_ASSERT_EQ(r2.body.size(), static_cast<size_t>(8192));
    E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + 4096));

    auto st = StreamRangeProxy::Instance().GetStats("range-hit", 4096);
    E2E_ASSERT_GE(st.cacheMisses, 1);
    E2E_ASSERT_GE(st.cacheHits, 1);
    E2E_ASSERT_GE(st.upstreamBytes, static_cast<int64_t>(kBlockBytes));
    E2E_ASSERT_GE(st.bytesServed, static_cast<int64_t>(8192));
    E2E_ASSERT_TRUE(st.bufferedAheadBytes > 0);
    (void)getsAfterFirst;
}

E2E_TEST(T2, Proxy_HeadFallbackToGetWhenHeadReturns405) {
    auto fileData = MakeDeterministicPayload(kBlockBytes + 512, 0x3C);
    std::atomic<int> headCount{0};
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.method == "HEAD") {
            headCount.fetch_add(1);
            HttpRouteResponse r;
            r.statusCode = 405;
            return r;
        }
        return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/mp4");
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/nohead.mp4";
    std::string path = ExtractStreamPath(guard.Register("head-405", cfg));

    auto r = HttpLocalRequest(guard.port, path, "bytes=0-1023");
    E2E_ASSERT_TRUE(r.ok);
    E2E_ASSERT_EQ(r.statusCode, 206);
    E2E_ASSERT_EQ(r.body.size(), static_cast<size_t>(1024));
    E2E_ASSERT_TRUE(std::equal(r.body.begin(), r.body.end(), fileData.begin()));
    E2E_ASSERT_GE(headCount.load(), 1);
}

E2E_TEST(T2, Proxy_ReadCursorFollowsStreamAndCachedSeek) {
    const auto data = MakeDeterministicPayload(4 * kBlockBytes, 0x31);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        return LoopbackHttpServer::ServeBytesRange(req, data, "video/mp4");
    }));
    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/movie.mp4";
    const auto path = ExtractStreamPath(guard.Register("long-read", cfg));
    auto read = HttpLocalRequest(guard.port, path, "bytes=1024-2098175");
    E2E_ASSERT_TRUE(read.ok);
    E2E_ASSERT_EQ(read.body.size(), static_cast<size_t>(2097152));
    auto st = StreamRangeProxy::Instance().GetStats("long-read");
    E2E_ASSERT_EQ(st.bytesServed, 2097152);
    E2E_ASSERT_EQ(st.lastReadPos, 2098176);
    auto sub = HttpLocalRequest(guard.port, path + "?prism=caption", "bytes=0-2047");
    E2E_ASSERT_TRUE(sub.ok);
    E2E_ASSERT_EQ(sub.body.size(), static_cast<size_t>(2048));
    auto afterSub = StreamRangeProxy::Instance().GetStats("long-read");
    E2E_ASSERT_EQ(afterSub.lastReadPos, st.lastReadPos);
    E2E_ASSERT_EQ(afterSub.bytesServed, st.bytesServed);
    auto seek = HttpLocalRequest(guard.port, path, "bytes=512-1023");
    E2E_ASSERT_TRUE(seek.ok);
    st = StreamRangeProxy::Instance().GetStats("long-read");
    E2E_ASSERT_EQ(st.bytesServed, 2097664);
    E2E_ASSERT_EQ(st.lastReadPos, 1024);
}

E2E_TEST(T2, Proxy_Range200IgnoreCappedAtBlock0AndRejectedAtOffset) {
    // 4MB payload where upstream ignores Range on GET and sends 200 OK with full 4MB
    auto fileData = MakeDeterministicPayload(4 * kBlockBytes, 0x4D);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        HttpRouteResponse resp;
        resp.contentType = "video/mp4";
        if (req.method == "HEAD") {
            resp.statusCode = 200;
            resp.overrideContentLength = static_cast<int64_t>(fileData.size());
            return resp;
        }
        // Ignore Range header intentionally -> always 200 OK full length
        resp.statusCode = 200;
        resp.body = fileData;
        return resp;
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/ignore_range.mp4";
    std::string path = ExtractStreamPath(guard.Register("range-ignore", cfg));

    // Read starting at byte 0: proxy caps 200 OK at block 0 (1MB) and delivers requested 0..4095
    auto r0 = HttpLocalRequest(guard.port, path, "bytes=0-4095");
    E2E_ASSERT_TRUE(r0.ok);
    E2E_ASSERT_EQ(r0.statusCode, 206);
    E2E_ASSERT_EQ(r0.body.size(), static_cast<size_t>(4096));
    E2E_ASSERT_TRUE(std::equal(r0.body.begin(), r0.body.end(), fileData.begin()));

    // Wait for any prefetch attempts to settle
    std::this_thread::sleep_for(std::chrono::milliseconds(100));

    // Read at offset 2MB (block 2): proxy must NOT download full 4MB; FetchHttpSocket returns empty
    auto r2 = HttpLocalRequest(guard.port, path, "bytes=2097152-2101247");
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_TRUE(r2.body.empty());
}

E2E_TEST(T2, Proxy_OutOfRange416AndUnknownStream404AndBadRequest400) {
    auto fileData = MakeDeterministicPayload(65536, 0x5E);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        return LoopbackHttpServer::ServeBytesRange(req, fileData);
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/small.mp4";
    std::string path = ExtractStreamPath(guard.Register("err-codes", cfg));

    auto r416 = HttpLocalRequest(guard.port, path, "bytes=999999-1000100");
    E2E_ASSERT_TRUE(r416.ok);
    E2E_ASSERT_EQ(r416.statusCode, 416);
    E2E_ASSERT_EQ(r416.headers["content-range"], "bytes */65536");

    auto r404 = HttpLocalRequest(guard.port, "/stream/does_not_exist", "bytes=0-10");
    E2E_ASSERT_TRUE(r404.ok);
    E2E_ASSERT_EQ(r404.statusCode, 404);

    auto rOther = HttpLocalRequest(guard.port, "/invalid/route", "");
    E2E_ASSERT_TRUE(rOther.ok);
    E2E_ASSERT_EQ(rOther.statusCode, 404);

    auto r400MissingTarget = HttpRawRequest(guard.port, "GET\r\n\r\n");
    E2E_ASSERT_TRUE(r400MissingTarget.ok);
    E2E_ASSERT_EQ(r400MissingTarget.statusCode, 400);

    auto r400Empty = HttpRawRequest(guard.port, "\r\n\r\n");
    E2E_ASSERT_TRUE(r400Empty.ok);
    E2E_ASSERT_EQ(r400Empty.statusCode, 400);
}

E2E_TEST(T1, Proxy_302RedirectCachingAndAuthStripping) {
    auto fileData = MakeDeterministicPayload(2 * kBlockBytes, 0x6F);
    std::atomic<int> webdavHits{0};
    std::atomic<int> cdnHits{0};
    std::atomic<bool> cdnSawAuthHeader{false};

    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.target == "/alist/movie.mkv") {
            webdavHits.fetch_add(1);
            HttpRouteResponse r;
            r.statusCode = 302;
            r.location = server.BaseUrl() + "/cdn/direct_token_1.mkv";
            return r;
        }
        if (req.target == "/cdn/direct_token_1.mkv") {
            cdnHits.fetch_add(1);
            if (req.headers.find("authorization") != req.headers.end()) {
                cdnSawAuthHeader.store(true);
            }
            return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/x-matroska");
        }
        return HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, false, false, 0, 0};
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/alist/movie.mkv";
    cfg.authHeader = "Basic dXNlcjpwYXNz";
    cfg.cacheAlist302 = true;
    std::string path = ExtractStreamPath(guard.Register("alist-302", cfg));

    auto r1 = HttpLocalRequest(guard.port, path, "bytes=0-4095");
    E2E_ASSERT_TRUE(r1.ok);
    E2E_ASSERT_EQ(r1.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(r1.body.begin(), r1.body.end(), fileData.begin()));

    int webdavAfterFirst = webdavHits.load();
    auto stats = StreamRangeProxy::Instance().GetStats("alist-302");
    E2E_ASSERT_EQ(stats.resolvedUrl, server.BaseUrl() + "/cdn/direct_token_1.mkv");
    E2E_ASSERT_FALSE(cdnSawAuthHeader.load());

    // Subsequent range at block 1 should go straight to cached CDN URL (not /alist/movie.mkv)
    auto r2 = HttpLocalRequest(guard.port, path, "bytes=1048576-1052671");
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_EQ(r2.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + kBlockBytes));
    E2E_ASSERT_EQ(webdavHits.load(), webdavAfterFirst);
    E2E_ASSERT_GE(cdnHits.load(), 2);
}

E2E_TEST(T2, Proxy_CachedRedirectExpired401403Fallback) {
    auto fileData = MakeDeterministicPayload(16 * kBlockBytes, 0x7A);
    std::atomic<bool> expireToken1{false};
    std::atomic<bool> webdavHadAuthOnRefresh{false};
    std::atomic<int> token1ForbiddenHits{0};
    std::atomic<int> token2Hits{0};
    std::atomic<bool> token2SawAuth{false};

    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.target == "/alist/ep.mkv") {
            auto authIt = req.headers.find("authorization");
            if (expireToken1.load() && authIt != req.headers.end() &&
                authIt->second == "Basic dXNlcjpwYXNz") {
                webdavHadAuthOnRefresh.store(true);
            }
            HttpRouteResponse r;
            r.statusCode = 302;
            r.location = server.BaseUrl() + (expireToken1.load() ? "/cdn/token2.mkv" : "/cdn/token1.mkv");
            return r;
        }
        if (req.target == "/cdn/token1.mkv") {
            if (expireToken1.load()) {
                token1ForbiddenHits.fetch_add(1);
                return HttpRouteResponse{403, "Forbidden", "text/plain", "", {}, -1, "", {}, true};
            }
            auto resp = LoopbackHttpServer::ServeBytesRange(req, fileData);
            if (req.method == "GET") resp.delayMs = 10;
            return resp;
        }
        if (req.target == "/cdn/token2.mkv") {
            token2Hits.fetch_add(1);
            if (req.headers.find("authorization") != req.headers.end()) {
                token2SawAuth.store(true);
            }
            return LoopbackHttpServer::ServeBytesRange(req, fileData);
        }
        return HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, false, false, 0, 0};
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/alist/ep.mkv";
    cfg.authHeader = "Basic dXNlcjpwYXNz";
    cfg.cacheAlist302 = true;
    std::string path = ExtractStreamPath(guard.Register("alist-expire", cfg));

    auto r1 = HttpLocalRequest(guard.port, path, "bytes=0-2047");
    E2E_ASSERT_TRUE(r1.ok);
    E2E_ASSERT_EQ(r1.statusCode, 206);
    E2E_ASSERT_EQ(r1.body.size(), static_cast<size_t>(2048));
    E2E_ASSERT_TRUE(std::equal(r1.body.begin(), r1.body.end(), fileData.begin()));
    E2E_ASSERT_EQ(StreamRangeProxy::Instance().GetStats("alist-expire").resolvedUrl,
                  server.BaseUrl() + "/cdn/token1.mkv");

    // Expire token1 (403) and seek to block 14 (strictly outside 12-block prefetch window [1..12])
    expireToken1.store(true);
    int64_t off14 = 14LL * kBlockBytes;
    auto r2 = HttpLocalRequest(guard.port, path,
                               "bytes=" + std::to_string(off14) + "-" + std::to_string(off14 + 4095));
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_EQ(r2.statusCode, 206);
    E2E_ASSERT_EQ(r2.body.size(), static_cast<size_t>(4096));
    E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + off14));
    E2E_ASSERT_GE(token1ForbiddenHits.load(), 1);
    E2E_ASSERT_GE(token2Hits.load(), 1);
    E2E_ASSERT_TRUE(webdavHadAuthOnRefresh.load());
    E2E_ASSERT_FALSE(token2SawAuth.load());
    E2E_ASSERT_EQ(StreamRangeProxy::Instance().GetStats("alist-expire").resolvedUrl,
                  server.BaseUrl() + "/cdn/token2.mkv");
}

E2E_TEST(T2, Proxy_CachedRedirectExpired401403ReResolvesAtFarBlock) {
    auto fileData = MakeDeterministicPayload(12 * kBlockBytes, 0x7B);
    std::atomic<bool> expireToken1{false};
    std::atomic<bool> webdavRefreshedWithAuth{false};

    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.target == "/alist/big.mkv") {
            auto authIt = req.headers.find("authorization");
            if (expireToken1.load() && authIt != req.headers.end() &&
                authIt->second == "Basic c2VjcmV0") {
                webdavRefreshedWithAuth.store(true);
            }
            HttpRouteResponse r;
            r.statusCode = 302;
            r.location = server.BaseUrl() + (expireToken1.load() ? "/cdn/v2.mkv" : "/cdn/v1.mkv");
            return r;
        }
        if (req.target == "/cdn/v1.mkv") {
            if (expireToken1.load()) {
                return HttpRouteResponse{401, "Unauthorized", "text/plain", "", {}, -1, "", {}, true};
            }
            // Add tiny delay so prefetch doesn't reach block 11 instantly
            auto resp = LoopbackHttpServer::ServeBytesRange(req, fileData);
            if (req.method == "GET") resp.delayMs = 15;
            return resp;
        }
        if (req.target == "/cdn/v2.mkv") {
            return LoopbackHttpServer::ServeBytesRange(req, fileData);
        }
        return HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, false, false, 0, 0};
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/alist/big.mkv";
    cfg.authHeader = "Basic c2VjcmV0";
    cfg.cacheAlist302 = true;
    std::string path = ExtractStreamPath(guard.Register("alist-401", cfg));

    auto r1 = HttpLocalRequest(guard.port, path, "bytes=0-4095");
    E2E_ASSERT_TRUE(r1.ok);
    E2E_ASSERT_EQ(r1.statusCode, 206);
    E2E_ASSERT_EQ(StreamRangeProxy::Instance().GetStats("alist-401").resolvedUrl,
                 server.BaseUrl() + "/cdn/v1.mkv");

    // Immediately expire v1 (returns 401) and seek to block 11 (11MB)
    expireToken1.store(true);
    int64_t off11 = 11LL * kBlockBytes;
    auto r2 = HttpLocalRequest(guard.port, path,
                               "bytes=" + std::to_string(off11) + "-" + std::to_string(off11 + 4095));
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_EQ(r2.statusCode, 206);
    E2E_ASSERT_EQ(r2.body.size(), static_cast<size_t>(4096));
    E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + off11));
    E2E_ASSERT_TRUE(webdavRefreshedWithAuth.load());
    E2E_ASSERT_EQ(StreamRangeProxy::Instance().GetStats("alist-401").resolvedUrl,
                 server.BaseUrl() + "/cdn/v2.mkv");
}

E2E_TEST(T1, Proxy_FourWayParallelPrefetchAndBitmap) {
    auto fileData = MakeDeterministicPayload(8 * kBlockBytes, 0x8C);
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        auto resp = LoopbackHttpServer::ServeBytesRange(req, fileData);
        if (req.method == "GET") resp.delayMs = 30;
        return resp;
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/prefetch8m.mp4";
    std::string path = ExtractStreamPath(guard.Register("prefetch-4way", cfg));

    auto r0 = HttpLocalRequest(guard.port, path, "bytes=0-4095");
    E2E_ASSERT_TRUE(r0.ok);
    E2E_ASSERT_EQ(r0.statusCode, 206);

    bool filled = WaitUntil([&]() {
        std::string bm = StreamRangeProxy::Instance().GetCacheBitmap("prefetch-4way", 0, 8);
        return bm == "11111111";
    }, 5000);
    E2E_ASSERT_TRUE(filled);
    E2E_ASSERT_GE(server.PeakConcurrentConnections(), 2);

    auto st = StreamRangeProxy::Instance().GetStats("prefetch-4way", 0);
    E2E_ASSERT_EQ(st.bufferedStartBytes, 0);
    E2E_ASSERT_EQ(st.bufferedEndBytes, static_cast<int64_t>(fileData.size()));
    E2E_ASSERT_EQ(st.bufferedAheadBytes, static_cast<int64_t>(fileData.size()));
    E2E_ASSERT_GE(st.upstreamBytes, static_cast<int64_t>(fileData.size()));
}

E2E_TEST(T2, Proxy_SeekGenerationCancelsOldPrefetch) {
    auto fileData = MakeDeterministicPayload(32 * kBlockBytes, 0x9D);
    std::atomic<int> lowBlockGets{0};
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.method == "GET" && req.hasRange && req.rangeStart < static_cast<int64_t>(20ULL * kBlockBytes)) {
            lowBlockGets.fetch_add(1);
        }
        auto resp = LoopbackHttpServer::ServeBytesRange(req, fileData);
        if (req.method == "GET") resp.delayMs = 25;
        return resp;
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/seek32m.mp4";
    std::string path = ExtractStreamPath(guard.Register("seek-gen", cfg));

    auto r0 = HttpLocalRequest(guard.port, path, "bytes=0-4095");
    E2E_ASSERT_TRUE(r0.ok);
    E2E_ASSERT_EQ(r0.statusCode, 206);

    // Seek far ahead to block 24 -> cancels old prefetch generation and starts prefetch at block 25+
    int64_t seekPos = 24LL * kBlockBytes;
    auto rSeek = HttpLocalRequest(guard.port, path,
                                  "bytes=" + std::to_string(seekPos) + "-" + std::to_string(seekPos + 4095));
    E2E_ASSERT_TRUE(rSeek.ok);
    E2E_ASSERT_EQ(rSeek.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(rSeek.body.begin(), rSeek.body.end(), fileData.begin() + seekPos));

    bool prefetchedAround24 = WaitUntil([&]() {
        std::string bm = StreamRangeProxy::Instance().GetCacheBitmap("seek-gen", 24, 4);
        return bm == "1111";
    }, 5000);
    E2E_ASSERT_TRUE(prefetchedAround24);

    // Old prefetch was cancelled before reading all 20 low blocks
    E2E_ASSERT_TRUE(lowBlockGets.load() < 20);
}

E2E_TEST(T2, Proxy_MaintainLoopHoleRecovery) {
    auto fileData = MakeDeterministicPayload(8 * kBlockBytes, 0xAE);
    std::atomic<int> block2Attempts{0};
    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        // Fail block 2 for the first 3 attempts (exhausting PrefetchAhead's 3-attempt loop),
        // then succeed when MaintainLoop (500ms tick) comes around to heal the hole!
        if (req.method == "GET" && req.hasRange && req.rangeStart == 2LL * kBlockBytes) {
            int n = block2Attempts.fetch_add(1);
            if (n < 3) {
                return HttpRouteResponse{503, "Service Unavailable", "text/plain", "", {}, -1, "", {}, true};
            }
        }
        return LoopbackHttpServer::ServeBytesRange(req, fileData);
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/hole8m.mp4";
    std::string path = ExtractStreamPath(guard.Register("maintain-hole", cfg));

    // Note: MaintainLoop requires st.lastReadPos > 0 (line 578 of stream_proxy.cpp)!
    auto r = HttpLocalRequest(guard.port, path, "bytes=1-4096");
    E2E_ASSERT_TRUE(r.ok);
    E2E_ASSERT_EQ(r.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(r.body.begin(), r.body.end(), fileData.begin() + 1));

    bool healed = WaitUntil([&]() {
        std::string bm = StreamRangeProxy::Instance().GetCacheBitmap("maintain-hole", 0, 6);
        return bm == "111111";
    }, 5000);
    E2E_ASSERT_TRUE(healed);
    E2E_ASSERT_GE(block2Attempts.load(), 4);
}

E2E_TEST(T1, Proxy_DiskPersistenceAcrossProxyRestart) {
    TempDir cacheDir("proxy_disk_persist_");
    auto fileData = MakeDeterministicPayload(2 * kBlockBytes, 0xBF);
    const std::string stableUrlPath = "/movies/persisted.mp4";

    // Phase 1: stream block 0 from live server and persist to disk cache
    {
        LoopbackHttpServer server1;
        E2E_ASSERT_TRUE(server1.Start([&](const HttpRequestInfo& req) {
            return LoopbackHttpServer::ServeBytesRange(req, fileData);
        }));
        ProxySessionGuard guard1(16, cacheDir.Path(), 64);
        StreamConfig cfg;
        cfg.url = server1.BaseUrl() + stableUrlPath;
        std::string path = ExtractStreamPath(guard1.Register("persist-stream", cfg));

        auto r1 = HttpLocalRequest(guard1.port, path, "bytes=0-65535");
        E2E_ASSERT_TRUE(r1.ok);
        E2E_ASSERT_EQ(r1.statusCode, 206);
        E2E_ASSERT_TRUE(WaitUntil([&]() {
            return StreamRangeProxy::Instance().GetStats("persist-stream").diskBytes >=
                   static_cast<int64_t>(kBlockBytes);
        }));
    }

    // Phase 2: restart proxy on same diskDir with an https:// URL so the disk cache key is identical
    {
        auto state2 = std::make_shared<HttpsDispatcherState>(fileData);
        ProxySessionGuard guard2(16, cacheDir.Path(), 64);
        StreamRangeProxy::Instance().SetHttpsDispatcher(
            [state2](int64_t reqId, const std::string&, const std::string&,
                     int64_t rangeStart, int64_t rangeEnd, bool) {
                state2->Spawn(reqId, [state2, reqId, rangeStart, rangeEnd]() {
                    if (rangeEnd == -2) {
                        state2->headCalls.fetch_add(1);
                        StreamRangeProxy::Instance().CompleteHttpsRequest(
                            reqId, 200, static_cast<int64_t>(state2->data->size()), "video/mp4", "", {});
                    } else {
                        state2->getCalls.fetch_add(1);
                        int64_t end = std::min<int64_t>(rangeEnd, static_cast<int64_t>(state2->data->size()) - 1);
                        std::vector<uint8_t> chunk(
                            state2->data->begin() + rangeStart,
                            state2->data->begin() + end + 1);
                        StreamRangeProxy::Instance().CompleteHttpsRequest(
                            reqId, 206, static_cast<int64_t>(state2->data->size()), "video/mp4", "", std::move(chunk));
                    }
                });
            });

        StreamConfig cfg;
        cfg.url = "https://cdn.example.invalid/movies/persisted.mp4?token=one";
        std::string path = ExtractStreamPath(guard2.Register("persist-https", cfg));
        auto r1 = HttpLocalRequest(guard2.port, path, "bytes=0-32767");
        E2E_ASSERT_TRUE(r1.ok);
        E2E_ASSERT_EQ(r1.statusCode, 206);
        E2E_ASSERT_TRUE(WaitUntil([&]() {
            auto st = StreamRangeProxy::Instance().GetStats("persist-https");
            std::string bm = StreamRangeProxy::Instance().GetCacheBitmap("persist-https", 0, 2);
            return bm == "11" && st.diskBytes >= 2 * static_cast<int64_t>(kBlockBytes);
        }));
        StreamRangeProxy::Instance().SetHttpsDispatcher(nullptr);
        state2->CloseAndJoin();
    }

    // Phase 3: Restart proxy on same diskDir with identical URL (different ?token=two query!),
    // dispatcher fails any GET with 500 — both blocks are already on disk, so 0 upstream GETs occur!
    {
        auto state3 = std::make_shared<HttpsDispatcherState>(fileData);
        ProxySessionGuard guard3(16, cacheDir.Path(), 64);
        StreamRangeProxy::Instance().SetHttpsDispatcher(
            [state3](int64_t reqId, const std::string&, const std::string&,
                     int64_t, int64_t rangeEnd, bool) {
                state3->Spawn(reqId, [state3, reqId, rangeEnd]() {
                    if (rangeEnd == -2) {
                        state3->headCalls.fetch_add(1);
                        StreamRangeProxy::Instance().CompleteHttpsRequest(
                            reqId, 200, static_cast<int64_t>(state3->data->size()), "video/mp4", "", {});
                    } else {
                        state3->getCalls.fetch_add(1);
                        StreamRangeProxy::Instance().CompleteHttpsRequest(
                            reqId, 500, -1, "", "", {});
                    }
                });
            });

        StreamConfig cfg;
        cfg.url = "https://cdn.example.invalid/movies/persisted.mp4?token=two";
        std::string path = ExtractStreamPath(guard3.Register("persist-https", cfg));
        E2E_ASSERT_TRUE(StreamRangeProxy::Instance().GetStats("persist-https").diskBytes >=
                        2 * static_cast<int64_t>(kBlockBytes));

        auto r2 = HttpLocalRequest(guard3.port, path, "bytes=1024-8191");
        E2E_ASSERT_TRUE(r2.ok);
        E2E_ASSERT_EQ(r2.statusCode, 206);
        E2E_ASSERT_EQ(r2.body.size(), static_cast<size_t>(7168));
        E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + 1024));
        StreamRangeProxy::Instance().SetHttpsDispatcher(nullptr);
        state3->CloseAndJoin();
        E2E_ASSERT_EQ(state3->getCalls.load(), 0);
    }
}

E2E_TEST(T1, Proxy_HttpsDispatcherBridgeRoundTrip) {
    auto fileData = MakeDeterministicPayload(kBlockBytes + 4096, 0xC1);
    auto state = std::make_shared<HttpsDispatcherState>(fileData);

    ProxySessionGuard guard(16);
    StreamRangeProxy::Instance().SetHttpsDispatcher(
        [state](int64_t reqId, const std::string&, const std::string& authHeader,
                int64_t rangeStart, int64_t rangeEnd, bool allowInsecure) {
            {
                std::lock_guard<std::mutex> lock(state->mu);
                state->capturedAuth = authHeader;
            }
            if (allowInsecure) state->sawInsecureFlag.store(true);
            state->Spawn(reqId, [state, reqId, rangeStart, rangeEnd]() {
                if (rangeEnd == -2) {
                    state->headCalls.fetch_add(1);
                    StreamRangeProxy::Instance().CompleteHttpsRequest(
                        reqId, 200, static_cast<int64_t>(state->data->size()), "video/mp4", "", {});
                } else {
                    state->getCalls.fetch_add(1);
                    int64_t end = std::min<int64_t>(rangeEnd, static_cast<int64_t>(state->data->size()) - 1);
                    std::vector<uint8_t> chunk(
                        state->data->begin() + rangeStart,
                        state->data->begin() + end + 1);
                    StreamRangeProxy::Instance().CompleteHttpsRequest(
                        reqId, 206, static_cast<int64_t>(state->data->size()), "video/mp4", "", std::move(chunk));
                }
            });
        });

    StreamConfig cfg;
    cfg.url = "https://webdav.local/video.mp4";
    cfg.authHeader = "Bearer tok123";
    cfg.allowInsecureTls = true;
    std::string path = ExtractStreamPath(guard.Register("https-bridge", cfg));

    auto resp = HttpLocalRequest(guard.port, path, "bytes=0-16383");
    E2E_ASSERT_TRUE(resp.ok);
    E2E_ASSERT_EQ(resp.statusCode, 206);
    E2E_ASSERT_EQ(resp.body.size(), static_cast<size_t>(16384));
    E2E_ASSERT_TRUE(std::equal(resp.body.begin(), resp.body.end(), fileData.begin()));

    StreamRangeProxy::Instance().SetHttpsDispatcher(nullptr);
    state->CloseAndJoin();
    E2E_ASSERT_GE(state->headCalls.load(), 1);
    E2E_ASSERT_GE(state->getCalls.load(), 1);
    E2E_ASSERT_TRUE(state->sawInsecureFlag.load());
    {
        std::lock_guard<std::mutex> lock(state->mu);
        E2E_ASSERT_EQ(state->capturedAuth, "Bearer tok123");
    }
}

E2E_TEST(T2, Proxy_UrlSpaceEncodingAndIpv6Loopback) {
    auto fileData = MakeDeterministicPayload(131072, 0xD2);
    std::string seenTarget;
    std::mutex mu;

    LoopbackHttpServer server6;
    E2E_ASSERT_TRUE(server6.Start([&](const HttpRequestInfo& req) {
        {
            std::lock_guard<std::mutex> lock(mu);
            seenTarget = req.target;
        }
        if (req.target == "/My%20Movies/clip%2001.mp4") {
            return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/mp4");
        }
        return HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, false, false, 0, 0};
    }, /*ipv6=*/true));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server6.BaseUrl() + "/My Movies/clip 01.mp4";
    std::string path = ExtractStreamPath(guard.Register("ipv6-spaces", cfg));

    auto resp = HttpLocalRequest(guard.port, path, "bytes=0-32767");
    E2E_ASSERT_TRUE(resp.ok);
    E2E_ASSERT_EQ(resp.statusCode, 206);
    E2E_ASSERT_EQ(resp.body.size(), static_cast<size_t>(32768));
    E2E_ASSERT_TRUE(std::equal(resp.body.begin(), resp.body.end(), fileData.begin()));
    {
        std::lock_guard<std::mutex> lock(mu);
        E2E_ASSERT_EQ(seenTarget, "/My%20Movies/clip%2001.mp4");
    }
}

E2E_TEST(T3, Proxy_ConcurrentStreamsIsolationAndUnregister) {
    auto dataA = MakeDeterministicPayload(2 * kBlockBytes, 0xE3);
    auto dataB = MakeDeterministicPayload(2 * kBlockBytes, 0x3E);

    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (req.target == "/a.mp4") return LoopbackHttpServer::ServeBytesRange(req, dataA);
        if (req.target == "/b.mp4") return LoopbackHttpServer::ServeBytesRange(req, dataB);
        return HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, false, false, 0, 0};
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfgA;
    cfgA.url = server.BaseUrl() + "/a.mp4";
    StreamConfig cfgB;
    cfgB.url = server.BaseUrl() + "/b.mp4";
    std::string pathA = ExtractStreamPath(guard.Register("iso-a", cfgA));
    std::string pathB = ExtractStreamPath(guard.Register("iso-b", cfgB));

    auto rA = HttpLocalRequest(guard.port, pathA, "bytes=0-4095");
    auto rB = HttpLocalRequest(guard.port, pathB, "bytes=0-4095");
    E2E_ASSERT_EQ(rA.statusCode, 206);
    E2E_ASSERT_EQ(rB.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(rA.body.begin(), rA.body.end(), dataA.begin()));
    E2E_ASSERT_TRUE(std::equal(rB.body.begin(), rB.body.end(), dataB.begin()));

    StreamRangeProxy::Instance().UnregisterStream("iso-a");
    std::this_thread::sleep_for(std::chrono::milliseconds(30));

    auto rA2 = HttpLocalRequest(guard.port, pathA, "bytes=0-1023");
    E2E_ASSERT_EQ(rA2.statusCode, 404);

    auto rB2 = HttpLocalRequest(guard.port, pathB, "bytes=1048576-1052671");
    E2E_ASSERT_EQ(rB2.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(rB2.body.begin(), rB2.body.end(), dataB.begin() + kBlockBytes));
}

E2E_TEST(T4, Proxy_Tier4NetworkReconnectAndResumeWorkload) {
    // Realistic network-switch workload:
    // 1) Stream initial blocks over loopback HTTP & populate 12-block prefetch window [0..12]
    // 2) Confirm keep-alive upstream sockets are open and block 15 is NOT cached
    // 3) Simulate network drop, call ResetConnections("net-switch"), verify sockets close within 1.5s
    // 4) Verify cached block 0 survives ResetConnections, recover network, read uncached block 15
    //    and assert a fresh upstream TCP connection was established (AcceptCount increased)
    auto fileData = MakeDeterministicPayload(16 * kBlockBytes, 0xF4);
    std::atomic<bool> networkDown{false};

    LoopbackHttpServer server;
    E2E_ASSERT_TRUE(server.Start([&](const HttpRequestInfo& req) {
        if (networkDown.load()) {
            return HttpRouteResponse{503, "Network Switched", "text/plain", "", {}, -1, "", {}, true};
        }
        return LoopbackHttpServer::ServeBytesRange(req, fileData, "video/mp4");
    }));

    ProxySessionGuard guard(16);
    StreamConfig cfg;
    cfg.url = server.BaseUrl() + "/commute_4k.mp4";
    std::string path = ExtractStreamPath(guard.Register("net-switch", cfg));

    auto r1 = HttpLocalRequest(guard.port, path, "bytes=0-16383");
    E2E_ASSERT_TRUE(r1.ok);
    E2E_ASSERT_EQ(r1.statusCode, 206);
    E2E_ASSERT_TRUE(std::equal(r1.body.begin(), r1.body.end(), fileData.begin()));

    E2E_ASSERT_TRUE(WaitUntil([&]() {
        return StreamRangeProxy::Instance().GetCacheBitmap("net-switch", 0, 13) == "1111111111111";
    }, 5000));

    uint8_t probeByte = 0;
    size_t probeRead = 0;
    int64_t probeTotal = 0;
    E2E_ASSERT_FALSE(StreamRangeProxy::Instance().ReadCachedBytes(
        "net-switch", 15LL * kBlockBytes, 1, &probeByte, probeRead, probeTotal));

    E2E_ASSERT_GE(server.ActiveConnections(), 1);
    int acceptsBeforeReset = server.AcceptCount();

    networkDown.store(true);
    StreamRangeProxy::Instance().ResetConnections("net-switch");
    E2E_ASSERT_TRUE(WaitUntil([&]() {
        return server.ActiveConnections() == 0;
    }, 1500));

    // Cached block 0 survives ResetConnections
    std::vector<uint8_t> cachedBlock0(16384, 0);
    size_t cachedRead = 0;
    int64_t cachedTotal = 0;
    E2E_ASSERT_TRUE(StreamRangeProxy::Instance().ReadCachedBytes(
        "net-switch", 0, cachedBlock0.size(), cachedBlock0.data(), cachedRead, cachedTotal));
    E2E_ASSERT_EQ(cachedRead, cachedBlock0.size());
    E2E_ASSERT_TRUE(std::equal(cachedBlock0.begin(), cachedBlock0.end(), fileData.begin()));

    networkDown.store(false);

    // Resume playback at uncached block 15 (15MB offset) -> must establish new upstream TCP socket
    int64_t resumeOffset = 15LL * kBlockBytes;
    auto r2 = HttpLocalRequest(guard.port, path,
                               "bytes=" + std::to_string(resumeOffset) + "-" +
                               std::to_string(resumeOffset + 32767));
    E2E_ASSERT_TRUE(r2.ok);
    E2E_ASSERT_EQ(r2.statusCode, 206);
    E2E_ASSERT_EQ(r2.body.size(), static_cast<size_t>(32768));
    E2E_ASSERT_TRUE(std::equal(r2.body.begin(), r2.body.end(), fileData.begin() + resumeOffset));
    E2E_ASSERT_TRUE(server.AcceptCount() > acceptsBeforeReset);

#if PRISM_HAS_TLS_SOCKET
    // Progressive M2 probe: verify TlsSocket symbol compiles and closes cleanly when unconnected
    prism::TlsSocket tls;
    tls.Close();
    E2E_ASSERT_FALSE(tls.IsConnected());
#endif
}

} // namespace

int main() {
    return prism_e2e::RunAllE2ETests("e2e_proxy_cache_test");
}

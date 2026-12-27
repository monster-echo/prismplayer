#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <future>
#include <list>
#include <unordered_set>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

#include "disk_cache.h"
#include "smb2_client.h"
#include "tls_socket.h"

namespace prism {

struct ParsedHttpUrl {
    std::string scheme;
    std::string host;
    std::string port;
    std::string path;
    bool valid = false;
};

ParsedHttpUrl ParseHttpUrl(const std::string& url);
std::string FormatHttpHostHeader(const std::string& scheme, const std::string& host, const std::string& port);
std::string ResolveHttpRedirectUrl(const std::string& baseUrl, const std::string& location);
bool ShouldInjectDouyinReferer(const std::string& url);
bool DecodeChunkedBody(const std::vector<uint8_t>& raw, std::vector<uint8_t>& out);

struct StreamConfig {
    std::string url;
    std::string authHeader;
    std::string userAgent = "PrismPlayer/1.0";
    std::string referer;
    bool allowInsecureTls = false;
    bool cacheAlist302 = true;
    // Optional explicit SMB parameters
    std::string smbHost;
    int smbPort = 445;
    std::string smbShare;
    std::string smbPath;
    std::string smbUser;
    std::string smbPass;
};

struct StreamStats {
    int64_t bytesServed = 0;
    int64_t cacheHits = 0;
    int64_t cacheMisses = 0;
    int64_t cachedBytes = 0;
    int64_t totalSize = -1;
    /** 下一待交付字节。长连接每交付一个块就推进，文件结束时等于 totalSize。 */
    int64_t lastReadPos = 0;
    int64_t bufferedAheadBytes = 0;
    int64_t bufferedStartBytes = 0;
    int64_t bufferedEndBytes = 0;
    /** 上游实际拉取字节（含预取），用于把“预取速度”和“播放消费速度”分开看 */
    int64_t upstreamBytes = 0;
    int64_t diskBytes = 0;
    int64_t diskCacheBytes = 0;
    std::string resolvedUrl;
    int64_t resolvedAtMs = 0;
    std::string contentType = "application/octet-stream";
};

struct UpstreamChunkResult {
    int statusCode = 0;
    int64_t totalSize = -1;
    std::string contentType;
    std::string redirectUrl;
    std::vector<uint8_t> data;
};

using HttpsFetchDispatcher = std::function<void(
    int64_t reqId,
    const std::string& url,
    const std::string& authHeader,
    int64_t rangeStart,
    int64_t rangeEnd,
    bool allowInsecure)>;

class StreamRangeProxy {
public:
    static StreamRangeProxy& Instance();

    int Start(int cacheBudgetMb, const std::string& diskDir = "", int64_t diskBudgetMb = 0);
    void Stop();
    void ClearDiskCache();

    std::string RegisterStream(const std::string& streamId, const StreamConfig& config);
    std::string StartCast(const std::string& streamId, const std::string& address);
    bool RenewCast(const std::string& streamId);
    void StopCast(const std::string& streamId = "");
    void UnregisterStream(const std::string& streamId);
    void ResetConnections(const std::string& streamId = "");
    size_t ActiveHttpConnCount();
    StreamStats GetStats(const std::string& streamId, int64_t fromByte = -1);
    std::string GetCacheBitmap(const std::string& streamId, int64_t startBlock, int32_t count);

    /**
     * Strictly cache-only read (RAM + DiskBlockCache). Never initiates network I/O.
     * Used by keyframe scrub thumbnail extraction so scrubbing never blocks on network.
     */
    bool ReadCachedBytes(const std::string& streamId, int64_t offset, size_t len,
                         uint8_t* out, size_t& bytesRead, int64_t& totalSizeOut);

    void SetHttpsDispatcher(HttpsFetchDispatcher dispatcher);
    void CompleteHttpsRequest(
        int64_t reqId,
        int statusCode,
        int64_t totalSize,
        const std::string& contentType,
        const std::string& redirectUrl,
        std::vector<uint8_t> data);

private:
    StreamRangeProxy() = default;
    ~StreamRangeProxy();

    void AcceptLoop();
    void MaintainLoop();
    struct CastTicket {
        std::string streamId;
        std::string path;
        std::atomic<int64_t> deadline{0};
        std::mutex mutex;
        std::unordered_set<int> clients;
        int listener = -1;
    };
    std::mutex castMutex_;
    std::shared_ptr<CastTicket> cast_;
    std::thread castThread_;
    void CloseCastLocked();
    void AcceptCast(const std::shared_ptr<CastTicket>& ticket);
    void HandleClient(int clientFd, const std::shared_ptr<CastTicket>& ticket = nullptr);
    UpstreamChunkResult FetchUpstreamRange(
        const std::string& streamId,
        const StreamConfig& config,
        int64_t rangeStart,
        int64_t rangeEnd,
        bool headOnly,
        int prefetchSlot = -1);
    UpstreamChunkResult FetchHttpSocket(
        const std::string& streamId,
        const std::string& url,
        const std::string& authHeader,
        const std::string& userAgent,
        const std::string& referer,
        int64_t rangeStart,
        int64_t rangeEnd,
        bool headOnly,
        bool allowInsecureTls,
        int redirectDepth,
        int prefetchSlot);
    using StreamDataCallback = std::function<bool(const uint8_t*, size_t)>;
    UpstreamChunkResult FetchHttpStream(
        const std::string& streamId,
        const std::string& url,
        const std::string& authHeader,
        const std::string& userAgent,
        const std::string& referer,
        bool allowInsecureTls,
        int64_t rangeStart,
        int64_t rangeEnd,
        const StreamDataCallback& onData);
    /** 0=未处理/未发字节（可回退整块拉取），1=完成，2=已发部分后失败 */
    int StreamHttpBlockToClient(
        const std::string& streamId,
        const StreamConfig& config,
        int64_t blockIdx,
        int64_t blockStart,
        int64_t blockEnd,
        int clientFd,
        int64_t reqEnd,
        int64_t& cursor,
        int64_t totalSize);
    UpstreamChunkResult FetchViaHttpsBridge(
        const std::string& url,
        const std::string& authHeader,
        int64_t rangeStart,
        int64_t rangeEnd,
        bool allowInsecure);
    UpstreamChunkResult FetchViaSmb(
        const std::string& streamId,
        const StreamConfig& config,
        int64_t rangeStart,
        int64_t rangeEnd,
        bool headOnly,
        int prefetchSlot = -1);

    struct SmbOpenHandle {
        std::mutex opMutex;
        std::unique_ptr<Smb2Session> session;
        uint8_t fileId[16]{0};
        int64_t fileSize = -1;
        std::string openPath;
    };

    struct CacheKey {
        std::string streamId;
        int64_t blockIndex;
        bool operator==(const CacheKey& other) const {
            return blockIndex == other.blockIndex && streamId == other.streamId;
        }
    };
    struct CacheKeyHash {
        size_t operator()(const CacheKey& k) const {
            return std::hash<std::string>{}(k.streamId) ^ (std::hash<int64_t>{}(k.blockIndex) << 1);
        }
    };
    struct CacheEntry {
        CacheKey key;
        std::vector<uint8_t> data;
    };

    bool GetCachedBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t>& out);
    bool HasCachedBlock(const std::string& streamId, int64_t blockIndex);
    void PutRamBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t> data);
    void PutCachedBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t> data);
    void EvictStreamCache(const std::string& streamId);

    // VLC 式读前缓冲：一条 keep-alive 上游连接 + 后台预取，避免每 1MB 重新建 TCP。
    struct HttpConn {
        int fd = -1;
        std::atomic<int> rawFd{-1};
        std::unique_ptr<TlsSocket> tls;
        std::mutex opMutex;
        int64_t lastUsedMs = 0;
        ~HttpConn();
    };
    std::shared_ptr<HttpConn> GetHttpConn(const std::string& key);
    bool IsHttpStreamActive(const std::string& streamId);
    void CloseHttpConn(const std::shared_ptr<HttpConn>& conn);
    void CloseHttpConns(const std::string& streamId);
    bool IsStreamActive(const std::string& streamId);
    void PrefetchAhead(const std::string& streamId, const StreamConfig& config,
                       int64_t startBlock, int count, int64_t totalSize);

    // 与单次 SMB READ 上限对齐，块越大往返越少；实测 Plex 对 8MB range 反而更慢（~12s），
    // 读前缓冲必须靠后台预取，不能靠加大单次请求。
    static constexpr int64_t kBlockSize = 1024 * 1024;
    // HEAD 探测只需拿到大小，不必拉整块
    static constexpr int64_t kProbeSize = 512 * 1024;

    std::atomic<bool> running_{false};
    int listenFd_ = -1;
    int port_ = 0;
    std::thread acceptThread_;
    std::thread maintainThread_;

    std::mutex streamMutex_;
    std::unordered_map<std::string, StreamConfig> streams_;
    std::unordered_map<std::string, StreamStats> stats_;
    std::mutex smbMapMutex_;
    std::unordered_map<std::string, std::shared_ptr<SmbOpenHandle>> smbHandles_;

    std::mutex cacheMutex_;
    size_t maxCacheBytes_ = 64ULL * 1024ULL * 1024ULL;
    size_t currentCacheBytes_ = 0;
    std::list<CacheEntry> lruList_;
    std::unordered_map<CacheKey, std::list<CacheEntry>::iterator, CacheKeyHash> cacheMap_;

    struct PrefetchPlan {
        uint64_t generation = 0;
        int64_t anchorBlock = 0;
        std::atomic<int64_t> endBlock{0};
        std::atomic<int64_t> nextBlock{0};
        std::atomic<int> activeWorkers{0};
        std::atomic<bool> cancelled{false};
    };

    std::mutex httpConnMutex_;
    std::unordered_set<std::string> activeHttpStreams_;
    std::unordered_map<std::string, std::shared_ptr<HttpConn>> httpConns_;
    std::mutex prefetchMutex_;
    uint64_t prefetchGenSeq_ = 0;
    std::unordered_map<std::string, std::shared_ptr<PrefetchPlan>> prefetchPlans_;

    std::unique_ptr<DiskBlockCache> diskCache_;
    std::mutex diskKeyMutex_;
    std::unordered_map<std::string, uint64_t> diskKeys_;
    uint64_t DiskKeyFor(const std::string& streamId);

    std::mutex httpsMutex_;
    HttpsFetchDispatcher httpsDispatcher_;
    std::atomic<int64_t> nextReqId_{1};
    std::unordered_map<int64_t, std::promise<UpstreamChunkResult>> pendingHttps_;
};

} // namespace prism

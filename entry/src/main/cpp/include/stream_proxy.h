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

namespace prism {

struct StreamConfig {
    std::string url;
    std::string authHeader;
    std::string userAgent = "PrismPlayer/1.0";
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
    /** 播放器最近一次请求的起始字节；用于计算“当前读点前方连续缓存” */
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
    void UnregisterStream(const std::string& streamId);
    StreamStats GetStats(const std::string& streamId, int64_t fromByte = -1);
    std::string GetCacheBitmap(const std::string& streamId, int64_t startBlock, int32_t count);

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
    void HandleClient(int clientFd);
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
        std::mutex opMutex;
        int64_t lastUsedMs = 0;
        ~HttpConn();
    };
    std::shared_ptr<HttpConn> GetHttpConn(const std::string& key);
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

    std::mutex httpConnMutex_;
    std::unordered_map<std::string, std::shared_ptr<HttpConn>> httpConns_;
    std::mutex prefetchMutex_;
    std::unordered_map<std::string, int> prefetchActive_;
    std::unordered_map<std::string, int64_t> prefetchAnchor_;
    std::unordered_map<std::string, int64_t> prefetchEnd_;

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

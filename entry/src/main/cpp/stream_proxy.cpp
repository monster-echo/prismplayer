#include "stream_proxy.h"
#include <arpa/inet.h>
#include <chrono>
#include <cstring>
#ifdef __OHOS__
#include <hilog/log.h>
#undef LOG_TAG
#define LOG_TAG "PrismStreamProxy"
#else
#define LOG_APP 0
#define OH_LOG_INFO(...) ((void)0)
#define OH_LOG_WARN(...) ((void)0)
#define OH_LOG_ERROR(...) ((void)0)
#define OH_LOG_DEBUG(...) ((void)0)
#endif
#include <netdb.h>
#include <fstream>
#include <poll.h>
#include <netinet/in.h>
#include <sstream>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>
#include <algorithm>
#include <cctype>

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

namespace prism {

namespace {

int64_t NowMs() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

std::string ToLower(std::string s) {
    for (char& c : s) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

std::string Trim(const std::string& s) {
    size_t start = 0;
    while (start < s.size() && (s[start] == ' ' || s[start] == '\t' || s[start] == '\r' || s[start] == '\n')) {
        ++start;
    }
    size_t end = s.size();
    while (end > start && (s[end - 1] == ' ' || s[end - 1] == '\t' || s[end - 1] == '\r' || s[end - 1] == '\n')) {
        --end;
    }
    return s.substr(start, end - start);
}

bool SendAll(int fd, const uint8_t* data, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, data + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) {
            return false;
        }
        sent += static_cast<size_t>(n);
    }
    return true;
}

bool SendStr(int fd, const std::string& s) {
    return SendAll(fd, reinterpret_cast<const uint8_t*>(s.data()), s.size());
}

bool ConnSendAll(int fd, TlsSocket* tls, const uint8_t* data, size_t len) {
    if (tls) return tls->SendAll(data, len);
    return SendAll(fd, data, len);
}

bool ConnSendStr(int fd, TlsSocket* tls, const std::string& s) {
    return ConnSendAll(fd, tls, reinterpret_cast<const uint8_t*>(s.data()), s.size());
}

ssize_t ConnRecv(int fd, TlsSocket* tls, uint8_t* buf, size_t len) {
    if (tls) return tls->Recv(buf, len);
    return recv(fd, buf, len, 0);
}

int ConnectTcpSocket(const std::string& host, const std::string& port, int timeoutSec = 8) {
    addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    addrinfo* res = nullptr;
    if (getaddrinfo(host.c_str(), port.c_str(), &hints, &res) != 0 || !res) {
        return -1;
    }
    int sock = -1;
    for (addrinfo* rp = res; rp != nullptr; rp = rp->ai_next) {
        sock = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (sock < 0) continue;
        struct timeval tv{timeoutSec, 0};
        setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(sock, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
#ifdef SO_NOSIGPIPE
        int nosig = 1;
        setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
#endif
        if (connect(sock, rp->ai_addr, rp->ai_addrlen) == 0) {
            break;
        }
        close(sock);
        sock = -1;
    }
    freeaddrinfo(res);
    return sock;
}

enum class ChunkedState {
    Incomplete,
    Complete,
    Invalid,
};

bool ParseChunkSizeHex(const std::string& token, size_t& outLen) {
    if (token.empty()) return false;
    uint64_t val = 0;
    for (char ch : token) {
        uint64_t digit = 0;
        if (ch >= '0' && ch <= '9') {
            digit = static_cast<uint64_t>(ch - '0');
        } else if (ch >= 'a' && ch <= 'f') {
            digit = static_cast<uint64_t>(ch - 'a' + 10);
        } else if (ch >= 'A' && ch <= 'F') {
            digit = static_cast<uint64_t>(ch - 'A' + 10);
        } else {
            return false;
        }
        if (val > (static_cast<uint64_t>(SIZE_MAX) - digit) / 16ULL) {
            return false;
        }
        val = val * 16ULL + digit;
    }
    outLen = static_cast<size_t>(val);
    return true;
}

ChunkedState CheckChunkedBody(const std::vector<uint8_t>& raw, size_t startOffset, std::vector<uint8_t>* outDecoded) {
    if (outDecoded) outDecoded->clear();
    if (startOffset > raw.size()) return ChunkedState::Incomplete;

    size_t pos = startOffset;
    while (pos < raw.size()) {
        size_t lineEnd = std::string::npos;
        if (raw.size() - pos >= 2) {
            for (size_t i = pos; i <= raw.size() - 2; ++i) {
                if (raw[i] == '\r' && raw[i + 1] == '\n') {
                    lineEnd = i;
                    break;
                }
            }
        }
        if (lineEnd == std::string::npos) return ChunkedState::Incomplete;

        std::string sizeStr(reinterpret_cast<const char*>(raw.data() + pos), lineEnd - pos);
        size_t semi = sizeStr.find(';');
        if (semi != std::string::npos) sizeStr = sizeStr.substr(0, semi);
        sizeStr = Trim(sizeStr);
        size_t chunkLen = 0;
        if (!ParseChunkSizeHex(sizeStr, chunkLen)) {
            return ChunkedState::Invalid;
        }
        pos = lineEnd + 2;

        if (chunkLen == 0) {
            // Require terminating CRLF (or trailers ending in CRLFCRLF)
            if (raw.size() - pos < 2) return ChunkedState::Incomplete;
            if (raw[pos] == '\r' && raw[pos + 1] == '\n') {
                return ChunkedState::Complete;
            }
            if (raw.size() - pos < 4) return ChunkedState::Incomplete;
            for (size_t i = pos; i <= raw.size() - 4; ++i) {
                if (raw[i] == '\r' && raw[i + 1] == '\n' &&
                    raw[i + 2] == '\r' && raw[i + 3] == '\n') {
                    return ChunkedState::Complete;
                }
            }
            return ChunkedState::Incomplete;
        }

        if (chunkLen > raw.size() - pos) return ChunkedState::Incomplete;
        if (raw.size() - pos - chunkLen < 2) return ChunkedState::Incomplete;
        if (raw[pos + chunkLen] != '\r' || raw[pos + chunkLen + 1] != '\n') {
            return ChunkedState::Invalid;
        }
        if (outDecoded) {
            outDecoded->insert(outDecoded->end(), raw.data() + pos, raw.data() + pos + chunkLen);
        }
        pos += chunkLen + 2;
    }
    return ChunkedState::Incomplete;
}

} // namespace

ParsedHttpUrl ParseHttpUrl(const std::string& url) {
    ParsedHttpUrl out;
    size_t schemeEnd = url.find("://");
    if (schemeEnd == std::string::npos) return out;
    out.scheme = ToLower(url.substr(0, schemeEnd));
    size_t hostStart = schemeEnd + 3;
    size_t pathStart = url.find('/', hostStart);
    std::string hostPort = (pathStart == std::string::npos)
        ? url.substr(hostStart)
        : url.substr(hostStart, pathStart - hostStart);
    out.path = (pathStart == std::string::npos) ? "/" : url.substr(pathStart);
    if (out.path.find(' ') != std::string::npos) {
        std::string encoded;
        encoded.reserve(out.path.size() + 16);
        for (char c : out.path) {
            if (c == ' ') encoded += "%20";
            else encoded.push_back(c);
        }
        out.path = std::move(encoded);
    }

    // Handle IPv6 [::1]:port or host:port
    if (!hostPort.empty() && hostPort[0] == '[') {
        size_t closeBracket = hostPort.find(']');
        if (closeBracket == std::string::npos) return out;
        out.host = hostPort.substr(1, closeBracket - 1);
        if (closeBracket + 1 < hostPort.size() && hostPort[closeBracket + 1] == ':') {
            out.port = hostPort.substr(closeBracket + 2);
        }
    } else {
        size_t colon = hostPort.rfind(':');
        if (colon != std::string::npos) {
            out.host = hostPort.substr(0, colon);
            out.port = hostPort.substr(colon + 1);
        } else {
            out.host = hostPort;
        }
    }
    if (out.port.empty()) {
        out.port = (out.scheme == "https") ? "443" : "80";
    }
    out.valid = !out.host.empty();
    return out;
}

std::string FormatHttpHostHeader(const std::string& scheme, const std::string& host, const std::string& port) {
    const std::string lowerScheme = ToLower(scheme);
    const bool isIpv6 = host.find(':') != std::string::npos;
    std::string hostPart = isIpv6 ? ("[" + host + "]") : host;
    const std::string defaultPort = (lowerScheme == "https") ? "443" : "80";
    if (!port.empty() && port != defaultPort) {
        hostPart += ":" + port;
    }
    return hostPart;
}

std::string ResolveHttpRedirectUrl(const std::string& baseUrl, const std::string& location) {
    if (location.empty()) return "";
    if (location.rfind("http://", 0) == 0 || location.rfind("https://", 0) == 0 ||
        location.rfind("HTTP://", 0) == 0 || location.rfind("HTTPS://", 0) == 0) {
        return location;
    }
    ParsedHttpUrl base = ParseHttpUrl(baseUrl);
    if (!base.valid) return location;
    std::string authority = FormatHttpHostHeader(base.scheme, base.host, base.port);
    if (location.rfind("//", 0) == 0) {
        return base.scheme + ":" + location;
    }
    if (location.front() == '/') {
        return base.scheme + "://" + authority + location;
    }
    std::string basePath = base.path;
    size_t fragPos = basePath.find('#');
    if (fragPos != std::string::npos) basePath = basePath.substr(0, fragPos);
    if (location.front() == '#') {
        return base.scheme + "://" + authority + basePath + location;
    }
    size_t qPos = basePath.find('?');
    if (qPos != std::string::npos) basePath = basePath.substr(0, qPos);
    if (location.front() == '?') {
        return base.scheme + "://" + authority + basePath + location;
    }
    size_t lastSlash = basePath.rfind('/');
    std::string dir = (lastSlash == std::string::npos) ? "/" : basePath.substr(0, lastSlash + 1);
    return base.scheme + "://" + authority + dir + location;
}

bool ShouldInjectDouyinReferer(const std::string& url) {
    std::string lower = ToLower(url);
    return lower.find("snssdk.com") != std::string::npos ||
           lower.find("douyin") != std::string::npos ||
           lower.find("zjcdn.com") != std::string::npos ||
           lower.find("amemv.com") != std::string::npos;
}

bool DecodeChunkedBody(const std::vector<uint8_t>& raw, std::vector<uint8_t>& out) {
    if (CheckChunkedBody(raw, 0, &out) != ChunkedState::Complete) {
        out.clear();
        return false;
    }
    return true;
}

StreamRangeProxy& StreamRangeProxy::Instance() {
    static StreamRangeProxy instance;
    return instance;
}

StreamRangeProxy::~StreamRangeProxy() {
    Stop();
}

int StreamRangeProxy::Start(int cacheBudgetMb, const std::string& diskDir, int64_t diskBudgetMb) {
    OH_LOG_INFO(LOG_APP, "proxy start ram=%{public}d diskDir=%{public}s diskMb=%{public}lld running=%{public}d",
                cacheBudgetMb, diskDir.c_str(), static_cast<long long>(diskBudgetMb), running_.load() ? 1 : 0);
    if (cacheBudgetMb < 16) cacheBudgetMb = 16;
    if (cacheBudgetMb > 256) cacheBudgetMb = 256;
    {
        std::lock_guard<std::mutex> lock(cacheMutex_);
        maxCacheBytes_ = static_cast<size_t>(cacheBudgetMb) * 1024ULL * 1024ULL;
    }

    if (running_.load()) {
        return port_;
    }

    if (!diskDir.empty() && diskBudgetMb > 0 && !diskCache_) {
        diskCache_ = std::make_unique<DiskBlockCache>();
        const int64_t diskBytes = diskBudgetMb * 1024LL * 1024LL;
        // 空间换时间：单流上限给到磁盘的 3/4（2GB 盘 -> 1.5GB，约 128s @65.7Mbps）
        const int64_t perStreamBytes = diskBytes * 3 / 4;
        if (!diskCache_->Open(diskDir, diskBytes, perStreamBytes)) {
            OH_LOG_WARN(LOG_APP, "disk cache open failed dir=%{public}s", diskDir.c_str());
            diskCache_.reset();
        }
    }

    listenFd_ = socket(AF_INET, SOCK_STREAM, 0);
    if (listenFd_ < 0) {
        OH_LOG_ERROR(LOG_APP, "Failed to create loopback proxy socket");
        return 0;
    }

    int opt = 1;
    setsockopt(listenFd_, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0; // Ephemeral port

    if (bind(listenFd_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        OH_LOG_ERROR(LOG_APP, "Failed to bind loopback proxy socket");
        close(listenFd_);
        listenFd_ = -1;
        return 0;
    }

    if (listen(listenFd_, 16) < 0) {
        OH_LOG_ERROR(LOG_APP, "Failed to listen loopback proxy socket");
        close(listenFd_);
        listenFd_ = -1;
        return 0;
    }

    socklen_t len = sizeof(addr);
    getsockname(listenFd_, reinterpret_cast<sockaddr*>(&addr), &len);
    port_ = ntohs(addr.sin_port);
    running_.store(true);

    acceptThread_ = std::thread(&StreamRangeProxy::AcceptLoop, this);
    maintainThread_ = std::thread(&StreamRangeProxy::MaintainLoop, this);
    OH_LOG_INFO(LOG_APP, "StreamRangeProxy started on 127.0.0.1:%{public}d (cache=%{public}dMB)", port_, cacheBudgetMb);
    return port_;
}

void StreamRangeProxy::ClearDiskCache() {
    if (diskCache_) diskCache_->ClearAll();
}

void StreamRangeProxy::Stop() {
    StopCast();
    if (!running_.exchange(false)) {
        return;
    }
    if (listenFd_ >= 0) {
        shutdown(listenFd_, SHUT_RDWR);
        close(listenFd_);
        listenFd_ = -1;
    }
    if (acceptThread_.joinable()) {
        acceptThread_.join();
    }
    if (maintainThread_.joinable()) {
        maintainThread_.join();
    }
    {
        std::vector<std::shared_ptr<HttpConn>> all;
        {
            std::lock_guard<std::mutex> lock(httpConnMutex_);
            activeHttpStreams_.clear();
            for (auto& item : httpConns_) all.push_back(item.second);
            httpConns_.clear();
        }
        for (auto& c : all) CloseHttpConn(c);
    }
    if (diskCache_) {
        diskCache_->Close();
        diskCache_.reset();
    }
    port_ = 0;
}

std::string StreamRangeProxy::RegisterStream(const std::string& streamId, const StreamConfig& config) {
    if (!running_.load()) {
        Start(64);
    }
    {
        std::lock_guard<std::mutex> lock(streamMutex_);
        streams_[streamId] = config;
        StreamStats st;
        st.resolvedUrl = config.url;
        stats_[streamId] = st;
    }
    {
        std::lock_guard<std::mutex> lock(httpConnMutex_);
        activeHttpStreams_.insert(streamId);
    }
    // 磁盘键 = streamId + 去 query 的 URL，重启后 Key 不变，缓存可复用；
    // URL 换文件则 Key 变化，旧块自然失效而不会被误用。
    {
        std::string stableUrl = config.url;
        size_t q = stableUrl.find('?');
        if (q != std::string::npos) stableUrl = stableUrl.substr(0, q);
        std::lock_guard<std::mutex> lock(diskKeyMutex_);
        diskKeys_[streamId] = DiskBlockCache::HashStream(streamId + "|" + stableUrl);
    }
    EvictStreamCache(streamId);

    const bool isSmb = !config.smbHost.empty() || config.url.rfind("smb://", 0) == 0 ||
                       config.url.rfind("SMB://", 0) == 0;
    if (isSmb) {
        // 注册后立刻预热 main，并顺手开 p0/p1；与播放器 prepare 重叠，
        // 首帧不用再等 NTLM 连接 + OpenFile。p2/p3 由预取 worker 按需开。
        StreamConfig warmCfg = config;
        std::thread([this, streamId, warmCfg]() {
            OH_LOG_INFO(LOG_APP, "SMB warm main start stream=%{public}s", streamId.c_str());
            FetchUpstreamRange(streamId, warmCfg, 0, 0, true, -1);
            for (int slot = 0; slot < 2; ++slot) {
                FetchUpstreamRange(streamId, warmCfg, 0, 0, true, slot);
            }
            OH_LOG_INFO(LOG_APP, "SMB warm main done stream=%{public}s", streamId.c_str());
        }).detach();
    }

    return "http://127.0.0.1:" + std::to_string(port_) + "/stream/" + streamId;
}

void StreamRangeProxy::UnregisterStream(const std::string& streamId) {
    if (!streamId.empty()) StopCast(streamId);
    {
        std::lock_guard<std::mutex> lock(prefetchMutex_);
        auto pit = prefetchPlans_.find(streamId);
        if (pit != prefetchPlans_.end()) {
            if (pit->second) pit->second->cancelled.store(true);
            prefetchPlans_.erase(pit);
        }
    }
    {
        std::lock_guard<std::mutex> lock(streamMutex_);
        streams_.erase(streamId);
        stats_.erase(streamId);
    }
    std::vector<std::shared_ptr<SmbOpenHandle>> closingSmb;
    {
        std::lock_guard<std::mutex> slock(smbMapMutex_);
        auto exact = smbHandles_.find(streamId);
        if (exact != smbHandles_.end()) {
            closingSmb.push_back(std::move(exact->second));
            smbHandles_.erase(exact);
        }
        const std::string prefix = streamId + "|";
        for (auto it = smbHandles_.begin(); it != smbHandles_.end();) {
            if (it->first.rfind(prefix, 0) == 0) {
                closingSmb.push_back(std::move(it->second));
                it = smbHandles_.erase(it);
            } else {
                ++it;
            }
        }
    }
    std::vector<std::shared_ptr<HttpConn>> closingHttp;
    {
        std::lock_guard<std::mutex> lock(httpConnMutex_);
        activeHttpStreams_.erase(streamId);
        const std::string prefix = streamId + "|";
        for (auto it = httpConns_.begin(); it != httpConns_.end();) {
            if (it->first.rfind(prefix, 0) == 0) {
                closingHttp.push_back(std::move(it->second));
                it = httpConns_.erase(it);
            } else {
                ++it;
            }
        }
    }
    for (const auto& c : closingHttp) {
        int fd = c ? c->rawFd.load() : -1;
        if (fd >= 0) shutdown(fd, SHUT_RDWR);
    }
    for (const auto& s : closingSmb) {
        if (s && s->session) s->session->ShutdownSocket();
    }
    // 把阻塞的 socket/SMB 析构与内存缓存回收放到后台线程，避免退出播放页时卡住 UI 主线程。
    std::thread([this, streamId, closingHttp = std::move(closingHttp), closingSmb = std::move(closingSmb)]() mutable {
        for (auto& c : closingHttp) CloseHttpConn(c);
        closingHttp.clear();
        closingSmb.clear();
        EvictStreamCache(streamId);
    }).detach();
}

void StreamRangeProxy::ResetConnections(const std::string& streamId) {
    {
        std::lock_guard<std::mutex> lock(prefetchMutex_);
        if (streamId.empty()) {
            for (auto& item : prefetchPlans_) {
                if (item.second) item.second->cancelled.store(true);
            }
            prefetchPlans_.clear();
        } else {
            auto pit = prefetchPlans_.find(streamId);
            if (pit != prefetchPlans_.end()) {
                if (pit->second) pit->second->cancelled.store(true);
                prefetchPlans_.erase(pit);
            }
        }
    }

    std::vector<std::shared_ptr<SmbOpenHandle>> closingSmb;
    {
        std::lock_guard<std::mutex> slock(smbMapMutex_);
        if (streamId.empty()) {
            for (auto& item : smbHandles_) {
                closingSmb.push_back(std::move(item.second));
            }
            smbHandles_.clear();
        } else {
            auto exact = smbHandles_.find(streamId);
            if (exact != smbHandles_.end()) {
                closingSmb.push_back(std::move(exact->second));
                smbHandles_.erase(exact);
            }
            const std::string prefix = streamId + "|";
            for (auto it = smbHandles_.begin(); it != smbHandles_.end();) {
                if (it->first.rfind(prefix, 0) == 0) {
                    closingSmb.push_back(std::move(it->second));
                    it = smbHandles_.erase(it);
                } else {
                    ++it;
                }
            }
        }
    }

    std::vector<std::shared_ptr<HttpConn>> closingHttp;
    {
        std::lock_guard<std::mutex> lock(httpConnMutex_);
        if (streamId.empty()) {
            for (auto& item : httpConns_) {
                closingHttp.push_back(std::move(item.second));
            }
            httpConns_.clear();
        } else {
            const std::string prefix = streamId + "|";
            for (auto it = httpConns_.begin(); it != httpConns_.end();) {
                if (it->first.rfind(prefix, 0) == 0) {
                    closingHttp.push_back(std::move(it->second));
                    it = httpConns_.erase(it);
                } else {
                    ++it;
                }
            }
        }
    }

    for (const auto& c : closingHttp) {
        int fd = c ? c->rawFd.load() : -1;
        if (fd >= 0) shutdown(fd, SHUT_RDWR);
    }
    for (const auto& s : closingSmb) {
        if (s && s->session) s->session->ShutdownSocket();
    }

    if (!closingHttp.empty() || !closingSmb.empty()) {
        std::thread([this, closingHttp = std::move(closingHttp), closingSmb = std::move(closingSmb)]() mutable {
            for (auto& c : closingHttp) CloseHttpConn(c);
            closingHttp.clear();
            closingSmb.clear();
        }).detach();
    }
}

bool StreamRangeProxy::ReadCachedBytes(const std::string& streamId, int64_t offset, size_t len,
                                       uint8_t* out, size_t& bytesRead, int64_t& totalSizeOut) {
    bytesRead = 0;
    totalSizeOut = -1;
    int64_t totalSize = -1;
    {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit == stats_.end() || sit->second.totalSize <= 0) {
            return false;
        }
        totalSize = sit->second.totalSize;
    }
    totalSizeOut = totalSize;
    if (offset < 0 || offset >= totalSize) {
        return false;
    }
    if (len == 0) {
        return true;
    }

    const size_t wantTotal = static_cast<size_t>(std::min<int64_t>(
        static_cast<int64_t>(len), totalSize - offset));
    size_t copied = 0;
    while (copied < wantTotal) {
        int64_t pos = offset + static_cast<int64_t>(copied);
        int64_t blockIdx = pos / kBlockSize;
        size_t inBlockOff = static_cast<size_t>(pos % kBlockSize);
        std::vector<uint8_t> blockData;
        if (!GetCachedBlock(streamId, blockIdx, blockData) || inBlockOff >= blockData.size()) {
            bytesRead = copied;
            return false;
        }
        size_t avail = blockData.size() - inBlockOff;
        size_t take = std::min(avail, wantTotal - copied);
        if (out != nullptr && take > 0) {
            std::memcpy(out + copied, blockData.data() + inBlockOff, take);
        }
        copied += take;
    }
    bytesRead = copied;
    return true;
}

StreamStats StreamRangeProxy::GetStats(const std::string& streamId, int64_t fromByte) {
    StreamStats s;
    {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto it = stats_.find(streamId);
        if (it == stats_.end()) return s;
        s = it->second;
    }
    // Do not block upstream reads behind a scan of hundreds of cache slots.
    {
        std::lock_guard<std::mutex> clock(cacheMutex_);
        s.cachedBytes = static_cast<int64_t>(currentCacheBytes_);
    }
    if (diskCache_) {
        s.diskBytes = diskCache_->StreamBytes(DiskKeyFor(streamId));
        s.diskCacheBytes = diskCache_->UsedBytes();
    }
    const int64_t readPos = (fromByte >= 0 && fromByte < s.totalSize) ? fromByte : s.lastReadPos;
    if (s.totalSize > 0 && readPos >= 0 && readPos < s.totalSize) {
        int64_t block = readPos / kBlockSize;
        if (!HasCachedBlock(streamId, block)) {
            s.bufferedAheadBytes = 0;
            s.bufferedStartBytes = readPos;
            s.bufferedEndBytes = readPos;
        } else {
            int64_t firstBlock = block;
            while (firstBlock > 0 && HasCachedBlock(streamId, firstBlock - 1)) {
                --firstBlock;
            }
            int64_t lastBlock = block;
            const int64_t maxBlocks = (s.totalSize - block * kBlockSize + kBlockSize - 1) / kBlockSize;
            for (int64_t i = 1; i < maxBlocks; ++i) {
                if (!HasCachedBlock(streamId, block + i)) break;
                lastBlock = block + i;
            }
            s.bufferedStartBytes = firstBlock * kBlockSize;
            s.bufferedEndBytes = std::min(s.totalSize, (lastBlock + 1) * kBlockSize);
            s.bufferedAheadBytes = std::max<int64_t>(0, s.bufferedEndBytes - readPos);
        }
    }
    return s;
}

StreamRangeProxy::HttpConn::~HttpConn() {
    if (tls) {
        tls->Close();
        tls.reset();
    }
    rawFd.store(-1);
    if (fd >= 0) {
        close(fd);
        fd = -1;
    }
}

std::shared_ptr<StreamRangeProxy::HttpConn> StreamRangeProxy::GetHttpConn(const std::string& key) {
    size_t sep = key.find('|');
    std::string streamId = (sep == std::string::npos) ? key : key.substr(0, sep);
    std::lock_guard<std::mutex> lock(httpConnMutex_);
    if (activeHttpStreams_.find(streamId) == activeHttpStreams_.end()) {
        return nullptr;
    }
    std::shared_ptr<HttpConn>& slot = httpConns_[key];
    if (!slot) slot = std::make_shared<HttpConn>();
    return slot;
}

bool StreamRangeProxy::IsHttpStreamActive(const std::string& streamId) {
    std::lock_guard<std::mutex> lock(httpConnMutex_);
    return activeHttpStreams_.find(streamId) != activeHttpStreams_.end();
}

size_t StreamRangeProxy::ActiveHttpConnCount() {
    std::lock_guard<std::mutex> lock(httpConnMutex_);
    return httpConns_.size();
}

void StreamRangeProxy::CloseHttpConn(const std::shared_ptr<HttpConn>& conn) {
    if (!conn) return;
    std::lock_guard<std::mutex> lock(conn->opMutex);
    if (conn->tls) {
        conn->tls->Close();
        conn->tls.reset();
    }
    conn->rawFd.store(-1);
    if (conn->fd >= 0) {
        close(conn->fd);
        conn->fd = -1;
    }
}

void StreamRangeProxy::CloseHttpConns(const std::string& streamId) {
    std::vector<std::shared_ptr<HttpConn>> closing;
    {
        std::lock_guard<std::mutex> lock(httpConnMutex_);
        const std::string prefix = streamId + "|";
        for (auto it = httpConns_.begin(); it != httpConns_.end();) {
            if (it->first.rfind(prefix, 0) == 0) {
                closing.push_back(it->second);
                it = httpConns_.erase(it);
            } else {
                ++it;
            }
        }
    }
    for (auto& c : closing) CloseHttpConn(c);
}

bool StreamRangeProxy::IsStreamActive(const std::string& streamId) {
    std::lock_guard<std::mutex> lock(streamMutex_);
    return streams_.find(streamId) != streams_.end();
}

void StreamRangeProxy::PrefetchAhead(const std::string& streamId, const StreamConfig& config,
                                     int64_t startBlock, int count, int64_t totalSize) {
    if (!running_.load() || count <= 0 || totalSize <= 0 || !IsStreamActive(streamId)) return;
    int64_t budgetBytes = 0;
    if (diskCache_) {
        // Keep a rolling lead. Filling 1.35 GiB as fast as possible competes
        // with 4K software decoding and wastes reads on seeks and quick exits.
        budgetBytes = std::min<int64_t>(192LL * kBlockSize, diskCache_->PerStreamBytes() * 9 / 10);
    } else {
        std::lock_guard<std::mutex> clock(cacheMutex_);
        budgetBytes = static_cast<int64_t>(maxCacheBytes_) * 3 / 4;
    }
    if (budgetBytes < 8LL * 1024 * 1024) budgetBytes = 8LL * 1024 * 1024;
    int targetBlocks = static_cast<int>(budgetBytes / kBlockSize);
    if (targetBlocks < 4) targetBlocks = 4;
    if (diskCache_) {
        count = targetBlocks;
    } else if (count > targetBlocks) {
        count = targetBlocks;
    }
    constexpr int kPrefetchConns = 4;
    const int64_t maxFileBlock = (totalSize + kBlockSize - 1) / kBlockSize;
    const int64_t planStart = std::max<int64_t>(0, startBlock);
    const int64_t planEnd = std::min<int64_t>(maxFileBlock, planStart + count);
    if (planStart >= planEnd) return;

    std::shared_ptr<PrefetchPlan> plan;
    {
        std::lock_guard<std::mutex> lock(prefetchMutex_);
        auto it = prefetchPlans_.find(streamId);
        if (it != prefetchPlans_.end() && it->second && !it->second->cancelled.load() &&
            it->second->activeWorkers.load() > 0) {
            auto& cur = it->second;
            const int64_t curEnd = cur->endBlock.load();
            if (planStart >= cur->anchorBlock - 4 && planStart <= curEnd + 4) {
                // 顺序播放仍在当前窗口内：向前滑动扩展终点，不打断在途预取
                if (planEnd > curEnd) {
                    cur->endBlock.store(planEnd);
                }
                return;
            }
            // 快进/回退跳出旧窗口：立刻取消旧代次并启动新代次，不干等旧线程退出
            cur->cancelled.store(true);
        }
        plan = std::make_shared<PrefetchPlan>();
        plan->generation = ++prefetchGenSeq_;
        plan->anchorBlock = planStart;
        plan->endBlock.store(planEnd);
        plan->nextBlock.store(planStart);
        plan->activeWorkers.store(kPrefetchConns);
        prefetchPlans_[streamId] = plan;
    }

    StreamConfig cfg = config;
    const bool isSmb = !config.smbHost.empty() || config.url.rfind("smb://", 0) == 0 ||
                       config.url.rfind("SMB://", 0) == 0;
    // SMB READ 有 300~600ms 固定开销；预取一次读 2MB，命中 2 个缓存块。HTTP 仍按 1MB。
    const int group = isSmb ? 2 : 1;
    for (int slot = 0; slot < kPrefetchConns; ++slot) {
        std::thread([this, streamId, cfg, totalSize, slot, group, plan]() {
            try {
                // 4 条连接共享递增游标，从播放点紧前方顺序齐头并进拉取，
                // 避免静态分段把 75% 带宽浪费在几百 MB 之后。
                while (running_.load() && !plan->cancelled.load() && IsStreamActive(streamId)) {
                    const int64_t endLimit = plan->endBlock.load();
                    const int64_t blockIdx = plan->nextBlock.fetch_add(group);
                    if (blockIdx >= endLimit) break;
                    int64_t blockStart = blockIdx * kBlockSize;
                    if (blockStart >= totalSize) break;
                    const int groupN = static_cast<int>(std::min<int64_t>(group, endLimit - blockIdx));

                    bool allCached = true;
                    for (int g = 0; g < groupN; ++g) {
                        if (!HasCachedBlock(streamId, blockIdx + g)) {
                            allCached = false;
                            break;
                        }
                    }
                    if (allCached) continue;

                    int64_t blockEnd = std::min((blockIdx + groupN) * kBlockSize - 1, totalSize - 1);
                    UpstreamChunkResult fetched;
                    for (int attempt = 0; attempt < 3; ++attempt) {
                        if (!running_.load() || plan->cancelled.load() || !IsStreamActive(streamId)) break;
                        fetched = FetchUpstreamRange(streamId, cfg, blockStart, blockEnd, false, slot);
                        if ((fetched.statusCode == 200 || fetched.statusCode == 206) && !fetched.data.empty()) {
                            break;
                        }
                        if (plan->cancelled.load()) break;
                        std::this_thread::sleep_for(std::chrono::milliseconds(200));
                    }
                    if ((fetched.statusCode == 200 || fetched.statusCode == 206) && !fetched.data.empty()) {
                        {
                            std::lock_guard<std::mutex> lock(streamMutex_);
                            auto sit = stats_.find(streamId);
                            if (sit != stats_.end()) {
                                sit->second.upstreamBytes += static_cast<int64_t>(fetched.data.size());
                            }
                        }
                        for (int g = 0; g < groupN; ++g) {
                            size_t off = static_cast<size_t>(g) * static_cast<size_t>(kBlockSize);
                            if (off >= fetched.data.size()) break;
                            size_t len = std::min<size_t>(static_cast<size_t>(kBlockSize),
                                                         fetched.data.size() - off);
                            std::vector<uint8_t> block(fetched.data.begin() + off,
                                                       fetched.data.begin() + off + len);
                            PutCachedBlock(streamId, blockIdx + g, std::move(block));
                        }
                    }
                }
            } catch (...) {
                // Prefetch is best-effort; never affect playback.
            }
            if (plan->activeWorkers.fetch_sub(1) <= 1) {
                std::lock_guard<std::mutex> lock(prefetchMutex_);
                auto it = prefetchPlans_.find(streamId);
                if (it != prefetchPlans_.end() && it->second.get() == plan.get()) {
                    prefetchPlans_.erase(it);
                }
            }
        }).detach();
    }
}

void StreamRangeProxy::SetHttpsDispatcher(HttpsFetchDispatcher dispatcher) {
    std::lock_guard<std::mutex> lock(httpsMutex_);
    httpsDispatcher_ = std::move(dispatcher);
}

void StreamRangeProxy::CompleteHttpsRequest(
    int64_t reqId,
    int statusCode,
    int64_t totalSize,
    const std::string& contentType,
    const std::string& redirectUrl,
    std::vector<uint8_t> data) {
    std::lock_guard<std::mutex> lock(httpsMutex_);
    auto it = pendingHttps_.find(reqId);
    if (it != pendingHttps_.end()) {
        UpstreamChunkResult res;
        res.statusCode = statusCode;
        res.totalSize = totalSize;
        res.contentType = contentType;
        res.redirectUrl = redirectUrl;
        res.data = std::move(data);
        it->second.set_value(std::move(res));
        pendingHttps_.erase(it);
    }
}

void StreamRangeProxy::MaintainLoop() {
    // 预取 worker 分段填窗口时，第一个 worker 卡住会形成前置空洞；
    // 这里每 500ms 检查读点前方连续缓存，低于 6MB 就优先补第一个缺失块。
    while (running_.load()) {
        std::this_thread::sleep_for(std::chrono::milliseconds(500));
        if (!running_.load()) break;
        std::vector<std::pair<std::string, StreamConfig>> active;
        {
            std::lock_guard<std::mutex> lock(streamMutex_);
            active.reserve(streams_.size());
            for (const auto& item : streams_) active.emplace_back(item.first, item.second);
        }
        for (const auto& item : active) {
            if (!running_.load()) break;
            const std::string& streamId = item.first;
            const StreamConfig& cfg = item.second;
            StreamStats st = GetStats(streamId);
            if (st.totalSize <= 0 || st.lastReadPos <= 0 || st.lastReadPos >= st.totalSize) continue;
            int64_t block = st.lastReadPos / kBlockSize;
            int64_t ahead = 0;
            while (ahead < 8 && HasCachedBlock(streamId, block + ahead)) ++ahead;
            if (ahead >= 6) continue;
            int64_t missing = block + ahead;
            for (int i = 0; i < 6; ++i) {
                if (!running_.load() || !IsStreamActive(streamId)) break;
                int64_t idx = missing + i;
                if (HasCachedBlock(streamId, idx)) continue;
                int64_t start = idx * kBlockSize;
                if (start >= st.totalSize) break;
                int64_t end = std::min(start + kBlockSize - 1, st.totalSize - 1);
                UpstreamChunkResult res = FetchUpstreamRange(streamId, cfg, start, end, false, 4);
                if (res.statusCode == 0 || res.statusCode >= 400 || res.data.empty()) break;
                {
                    std::lock_guard<std::mutex> lock(streamMutex_);
                    auto sit = stats_.find(streamId);
                    if (sit != stats_.end()) {
                        sit->second.upstreamBytes += static_cast<int64_t>(res.data.size());
                    }
                }
                PutCachedBlock(streamId, idx, std::move(res.data));
            }
        }
    }
}

void StreamRangeProxy::AcceptLoop() {
    while (running_.load()) {
        sockaddr_in clientAddr{};
        socklen_t clientLen = sizeof(clientAddr);
        int clientFd = accept(listenFd_, reinterpret_cast<sockaddr*>(&clientAddr), &clientLen);
        if (clientFd < 0) {
            if (!running_.load()) break;
            continue;
        }
        std::thread([this, clientFd]() {
            HandleClient(clientFd);
            close(clientFd);
        }).detach();
    }
}

// Keep the ordinary /stream/ listener on loopback. A cast route gets a
// separate, short-lived listener and exactly one opaque, read-only resource.
static bool IsCastAddress(in_addr address) {
    const uint32_t ip = ntohl(address.s_addr);
#ifndef __OHOS__
    if (ip == INADDR_LOOPBACK) return true; // Host loopback integration suite.
#endif
    return (ip >> 24) == 10 || (ip >> 20) == 0xac1 || (ip >> 16) == 0xc0a8;
}

static constexpr int64_t kCastLeaseMs = 90000;

std::string StreamRangeProxy::StartCast(const std::string& streamId, const std::string& address) {
    std::lock_guard<std::mutex> guard(castMutex_);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    if (!running_.load() || streamId.empty() || !IsStreamActive(streamId) ||
        inet_pton(AF_INET, address.c_str(), &addr.sin_addr) != 1 || !IsCastAddress(addr.sin_addr)) return {};
    auto ticket = std::make_shared<CastTicket>();
    ticket->streamId = streamId;
    unsigned char bytes[24];
    std::ifstream random("/dev/urandom", std::ios::binary);
    if (!random.read(reinterpret_cast<char*>(bytes), sizeof(bytes))) return {};
    static constexpr char kHex[] = "0123456789abcdef";
    ticket->path = "/play/";
    for (const auto b : bytes) {
        ticket->path += kHex[b >> 4];
        ticket->path += kHex[b & 15];
    }
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return {};
    socklen_t size = sizeof(addr);
    if (bind(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
        getsockname(fd, reinterpret_cast<sockaddr*>(&addr), &size) != 0 || listen(fd, 6) != 0) {
        close(fd);
        return {};
    }
    CloseCastLocked();
    ticket->listener = fd;
    ticket->deadline = NowMs() + kCastLeaseMs;
    cast_ = ticket;
    castThread_ = std::thread(&StreamRangeProxy::AcceptCast, this, ticket);
    return "http://" + address + ":" + std::to_string(ntohs(addr.sin_port)) + ticket->path;
}

bool StreamRangeProxy::RenewCast(const std::string& streamId) {
    std::lock_guard<std::mutex> guard(castMutex_);
    if (!cast_ || cast_->streamId != streamId || cast_->deadline.load() <= NowMs()) return false;
    cast_->deadline = NowMs() + kCastLeaseMs;
    return true;
}

void StreamRangeProxy::StopCast(const std::string& streamId) {
    std::lock_guard<std::mutex> guard(castMutex_);
    if (cast_ && (streamId.empty() || streamId == cast_->streamId)) CloseCastLocked();
}

void StreamRangeProxy::CloseCastLocked() {
    if (!cast_) return;
    cast_->deadline = 0;
    {
        std::lock_guard<std::mutex> lock(cast_->mutex);
        if (cast_->listener >= 0) shutdown(cast_->listener, SHUT_RDWR);
    }
    if (castThread_.joinable()) castThread_.join();
    cast_.reset();
}

void StreamRangeProxy::AcceptCast(const std::shared_ptr<CastTicket>& ticket) {
    pollfd pfd{ticket->listener, POLLIN, 0};
    while (ticket->deadline.load() > NowMs()) {
        int ready = poll(&pfd, 1, 150);
        if (ready < 0 && errno == EINTR) continue;
        if (ready < 0 || (ready > 0 && !(pfd.revents & POLLIN))) break;
        if (ready == 0) continue;
        sockaddr_in peer{};
        socklen_t length = sizeof(peer);
        int client = accept(pfd.fd, reinterpret_cast<sockaddr*>(&peer), &length);
        if (client < 0) continue;
        std::lock_guard<std::mutex> lock(ticket->mutex);
        if (ticket->clients.size() >= 6 || !IsCastAddress(peer.sin_addr) || ticket->deadline.load() <= NowMs()) {
            close(client);
            continue;
        }
        ticket->clients.insert(client);
        std::thread([this, client, ticket]() {
            HandleClient(client, ticket);
            std::lock_guard<std::mutex> lock(ticket->mutex);
            ticket->clients.erase(client);
            close(client);
        }).detach();
    }
    std::lock_guard<std::mutex> lock(ticket->mutex);
    ticket->deadline = 0;
    close(ticket->listener);
    ticket->listener = -1;
    for (int client : ticket->clients) shutdown(client, SHUT_RDWR);
}

void StreamRangeProxy::HandleClient(int clientFd, const std::shared_ptr<CastTicket>& ticket) {
    struct timeval tv{10, 0};
    setsockopt(clientFd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

    if (ticket) setsockopt(clientFd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    std::string reqBuf;
    reqBuf.reserve(2048);
    char tmp[1024];
    while (reqBuf.find("\r\n\r\n") == std::string::npos && reqBuf.size() < 16384) {
        ssize_t n = recv(clientFd, tmp, sizeof(tmp), 0);
        if (n <= 0) return;
        reqBuf.append(tmp, static_cast<size_t>(n));
    }

    std::istringstream iss(reqBuf);
    std::string method, target, version;
    iss >> method >> target >> version;
    if (method.empty() || target.empty()) {
        SendStr(clientFd, "HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }

    const std::string prefix = "/stream/";
    if (ticket) {
        if (ticket->deadline.load() <= NowMs() || target != ticket->path ||
            (method != "GET" && method != "HEAD") || reqBuf.find("\r\n\r\n") == std::string::npos) {
            SendStr(clientFd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        target = prefix + ticket->streamId;
    }
    if (target.rfind(prefix, 0) != 0) {
        SendStr(clientFd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }
    std::string streamId = target.substr(prefix.size());
    size_t qpos = streamId.find('?');
    // A caption reader shares the film's block cache. Its header/index seeks
    // must never replace the video read cursor or restart the 192 MiB preload.
    const bool captionRead = qpos != std::string::npos && streamId.substr(qpos) == "?prism=caption";
    if (qpos != std::string::npos) streamId = streamId.substr(0, qpos);

    StreamConfig config;
    StreamStats existingStats;
    {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto it = streams_.find(streamId);
        if (it == streams_.end()) {
            SendStr(clientFd, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        config = it->second;
        auto sit = stats_.find(streamId);
        if (sit != stats_.end()) {
            existingStats = sit->second;
        }
    }

    int64_t reqStart = 0;
    int64_t reqEnd = -1;
    bool hasRange = false;
    std::string line;
    int64_t suffixLength = -1;
    std::getline(iss, line);
    while (std::getline(iss, line)) {
        if (line.empty() || line == "\r") break;
        std::string lower = ToLower(line);
        if (lower.rfind("range:", 0) == 0) {
            std::string val = Trim(line.substr(6));
            if (val.rfind("bytes=", 0) == 0) {
                if (ticket && hasRange) {
                    SendStr(clientFd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n");
                    return;
                }
                hasRange = true;
                std::string spec = val.substr(6);
                size_t dash = spec.find('-');
                if (ticket && (dash == std::string::npos || spec == "-" ||
                    spec.find_first_not_of("0123456789-") != std::string::npos ||
                    spec.find('-', dash + 1) != std::string::npos)) {
                    SendStr(clientFd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n");
                    return;
                }
                if (dash != std::string::npos) {
                    std::string s1 = Trim(spec.substr(0, dash));
                    std::string s2 = Trim(spec.substr(dash + 1));
                    try {
                        if (!s1.empty()) reqStart = std::stoll(s1);
                        if (s1.empty() && !s2.empty()) suffixLength = std::stoll(s2);
                        else if (!s2.empty()) reqEnd = std::stoll(s2);
                    } catch (...) {
                        SendStr(clientFd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n");
                        return;
                    }
                }
            }
        }
    }

    bool headOnly = (method == "HEAD");
    int64_t totalSize = existingStats.totalSize;
    std::string contentType = existingStats.contentType;

    // 起播探测：先用 HEAD 拿总大小，避免为了 1MB block 0 等 3~4 秒；
    // HEAD 不支持时再回退整块 GET（并缓存 block 0）。
    if (headOnly) {
        UpstreamChunkResult probe = FetchUpstreamRange(streamId, config, 0, 0, true);
        if (probe.statusCode == 0 || probe.statusCode >= 400) {
            SendStr(clientFd, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            return;
        }
        if (probe.totalSize > 0) totalSize = probe.totalSize;
        if (!probe.contentType.empty()) contentType = probe.contentType;
        {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end()) {
                if (totalSize > 0) sit->second.totalSize = totalSize;
                if (!contentType.empty()) sit->second.contentType = contentType;
            }
        }
        std::ostringstream hdr;
        if (ticket) hdr << "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\ntransferMode.dlna.org: Streaming\r\n";
        else hdr << "HTTP/1.1 200 OK\r\n";
        hdr << "Accept-Ranges: bytes\r\n"
            << "Content-Type: " << contentType << "\r\n";
        if (totalSize > 0) hdr << "Content-Length: " << totalSize << "\r\n";
        hdr << "Connection: close\r\n\r\n";
        SendStr(clientFd, hdr.str());
        return;
    }

    if (totalSize <= 0) {
        UpstreamChunkResult probe = FetchUpstreamRange(streamId, config, 0, 0, true);
        bool headOk = (probe.statusCode == 200 || probe.statusCode == 206) && probe.totalSize > 0;
        if (!headOk) {
            probe = FetchUpstreamRange(streamId, config, 0, kBlockSize - 1, false);
            if (probe.statusCode == 0 || probe.statusCode >= 400) {
                SendStr(clientFd, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                return;
            }
            if (!probe.data.empty()) {
                PutCachedBlock(streamId, 0, std::move(probe.data));
            }
        }
        if (probe.totalSize > 0) totalSize = probe.totalSize;
        if (!probe.contentType.empty()) contentType = probe.contentType;
        {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end()) {
                if (totalSize > 0) sit->second.totalSize = totalSize;
                if (!contentType.empty()) sit->second.contentType = contentType;
            }
        }
    }

    if (totalSize <= 0) {
        SendStr(clientFd, "HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        return;
    }

    if (reqStart < 0) reqStart = 0;
    if (suffixLength >= 0) reqStart = std::max<int64_t>(0, totalSize - suffixLength);
    if (reqStart >= totalSize || (reqEnd >= 0 && reqEnd < reqStart)) {
        SendStr(clientFd, "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */" +
                std::to_string(totalSize) + "\r\nConnection: close\r\n\r\n");
        return;
    }
    if (reqEnd < 0 || reqEnd >= totalSize) {
        reqEnd = totalSize - 1;
    }

    int64_t contentLen = reqEnd - reqStart + 1;
    if (!captionRead) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end()) sit->second.lastReadPos = reqStart;
    }
    std::ostringstream respHdr;
    if (hasRange) {
        respHdr << "HTTP/1.1 206 Partial Content\r\n"
                << "Content-Range: bytes " << reqStart << "-" << reqEnd << "/" << totalSize << "\r\n";
    } else {
        respHdr << "HTTP/1.1 200 OK\r\n";
    }
    if (ticket) respHdr << "Cache-Control: no-store\r\ntransferMode.dlna.org: Streaming\r\n";
    respHdr << "Accept-Ranges: bytes\r\n"
            << "Content-Type: " << contentType << "\r\n"
            << "Content-Length: " << contentLen << "\r\n"
            << "Connection: close\r\n\r\n";
    if (!SendStr(clientFd, respHdr.str())) {
        return;
    }

    int64_t cursor = reqStart;
    while (cursor <= reqEnd && running_.load() && (!ticket || ticket->deadline.load() > NowMs())) {
        int64_t blockIdx = cursor / kBlockSize;
        int64_t blockOffset = cursor % kBlockSize;
        int64_t blockStart = blockIdx * kBlockSize;
        int64_t blockEnd = std::min(blockStart + kBlockSize - 1, totalSize - 1);

        std::vector<uint8_t> blockData;
        bool hit = GetCachedBlock(streamId, blockIdx, blockData);
        if (hit) {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end()) sit->second.cacheHits++;
        } else {
            if (!headOnly && !captionRead) {
                // 边下边吐：HTTP body 一收到就转发给播放器，同时攒满 1MB 落盘/入 RAM
                int streamResult = StreamHttpBlockToClient(streamId, config, blockIdx, blockStart,
                                                           blockEnd, clientFd, reqEnd, cursor, totalSize);
                if (streamResult == 1) {
                    continue; // cursor 已在回调里推进
                }
                if (streamResult == 2) {
                    break; // 已经吐过部分数据，不能重试整块
                }
            }
            UpstreamChunkResult fetched = FetchUpstreamRange(streamId, config, blockStart, blockEnd, false, captionRead ? 5 : -1);
            if (fetched.statusCode == 0 || fetched.statusCode >= 400 || fetched.data.empty()) {
                break;
            }
            {
                std::lock_guard<std::mutex> lock(streamMutex_);
                auto sit = stats_.find(streamId);
                if (sit != stats_.end()) {
                    sit->second.cacheMisses++;
                    sit->second.upstreamBytes += static_cast<int64_t>(fetched.data.size());
                }
            }
            blockData = fetched.data;
            PutCachedBlock(streamId, blockIdx, std::move(fetched.data));
            // VLC 式读前：提前取后续块，Plex/QNAP 抖动时播放器仍有缓存可吃
            if (!headOnly && !captionRead) {
                PrefetchAhead(streamId, config, blockIdx + 1, 128, totalSize);
            }
        }

        if (blockOffset >= static_cast<int64_t>(blockData.size())) {
            break;
        }
        int64_t available = static_cast<int64_t>(blockData.size()) - blockOffset;
        int64_t toSend = std::min(available, reqEnd - cursor + 1);
        if (!SendAll(clientFd, blockData.data() + blockOffset, static_cast<size_t>(toSend))) {
            break;
        }
        cursor += toSend;
        if (!captionRead) {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end()) {
                sit->second.bytesServed += toSend;
                sit->second.lastReadPos = cursor;
            }
        }
        // 关键：每送出一块都尝试补窗（不只是 miss 时）。
        // 否则一次 533MB 预取会被播放器吃到 2s，才因下一次 miss 重新启动。
        if (!headOnly && !captionRead) {
            PrefetchAhead(streamId, config, blockIdx + 1, 128, totalSize);
        }
    }
}

UpstreamChunkResult StreamRangeProxy::FetchUpstreamRange(
    const std::string& streamId,
    const StreamConfig& config,
    int64_t rangeStart,
    int64_t rangeEnd,
    bool headOnly,
    int prefetchSlot) {
    if (!config.smbHost.empty() ||
        config.url.rfind("smb://", 0) == 0 ||
        config.url.rfind("SMB://", 0) == 0) {
        return FetchViaSmb(streamId, config, rangeStart, rangeEnd, headOnly, prefetchSlot);
    }

    std::string targetUrl = config.url;
    std::string authHeader = config.authHeader;

    // Reuse Alist 302 cached direct URL if valid within 10 minutes
    if (config.cacheAlist302) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end() && !sit->second.resolvedUrl.empty() &&
            sit->second.resolvedUrl != config.url &&
            (NowMs() - sit->second.resolvedAtMs) < 600000) {
            targetUrl = sit->second.resolvedUrl;
            // Direct CDN URLs usually reject upstream WebDAV Basic Auth header
            authHeader.clear();
        }
    }

    ParsedHttpUrl parsed = ParseHttpUrl(targetUrl);
    if (!parsed.valid) {
        return UpstreamChunkResult{};
    }

    UpstreamChunkResult res;
    if (parsed.scheme == "http" || (parsed.scheme == "https" && TlsSocket::IsAvailable())) {
        res = FetchHttpSocket(streamId, targetUrl, authHeader, config.userAgent, config.referer,
                              rangeStart, rangeEnd, headOnly, config.allowInsecureTls, 0, prefetchSlot);
    } else if (parsed.scheme == "https") {
        res = FetchViaHttpsBridge(targetUrl, authHeader, headOnly ? 0 : rangeStart, headOnly ? -2 : rangeEnd, config.allowInsecureTls);
    }

    // If cached 302 URL expired (401/403/404), retry original WebDAV URL once
    if ((res.statusCode == 401 || res.statusCode == 403 || res.statusCode == 404) && targetUrl != config.url) {
        {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end()) {
                sit->second.resolvedUrl = config.url;
                sit->second.resolvedAtMs = 0;
            }
        }
        ParsedHttpUrl orig = ParseHttpUrl(config.url);
        if (orig.scheme == "http" || (orig.scheme == "https" && TlsSocket::IsAvailable())) {
            res = FetchHttpSocket(streamId, config.url, config.authHeader, config.userAgent, config.referer,
                                  rangeStart, rangeEnd, headOnly, config.allowInsecureTls, 0, prefetchSlot);
        } else if (orig.scheme == "https") {
            res = FetchViaHttpsBridge(config.url, config.authHeader, headOnly ? 0 : rangeStart, headOnly ? -2 : rangeEnd, config.allowInsecureTls);
        }
    }

    if (!res.redirectUrl.empty() && config.cacheAlist302) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end()) {
            sit->second.resolvedUrl = res.redirectUrl;
            sit->second.resolvedAtMs = NowMs();
        }
    }
    return res;
}

UpstreamChunkResult StreamRangeProxy::FetchHttpSocket(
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
    int prefetchSlot) {
    UpstreamChunkResult out;
    if (redirectDepth > 5) return out;
    const int64_t fetchStartMs = NowMs();

    ParsedHttpUrl p = ParseHttpUrl(url);
    if (!p.valid) return out;
    const bool useTls = (p.scheme == "https");
    if (useTls && !TlsSocket::IsAvailable()) {
        return FetchViaHttpsBridge(url, authHeader, headOnly ? 0 : rangeStart, headOnly ? -2 : rangeEnd, allowInsecureTls);
    }
    if (p.scheme != "http" && !useTls) {
        return out;
    }

    const bool rangeRequested = !headOnly && rangeStart >= 0 && rangeEnd >= rangeStart;
    const int64_t wantLen = rangeRequested ? (rangeEnd - rangeStart + 1) : -1;

    std::shared_ptr<HttpConn> conn;
    std::unique_lock<std::mutex> connLock;
    if (!headOnly) {
        const std::string key = streamId + (prefetchSlot >= 0
            ? "|p" + std::to_string(prefetchSlot) + "|"
            : "|m|") + p.scheme + ":" + p.host + ":" + p.port + (allowInsecureTls ? ":1" : ":0");
        conn = GetHttpConn(key);
        if (!conn) {
            return out;
        }
        connLock = std::unique_lock<std::mutex>(conn->opMutex);
    }

    auto closeConn = [&]() {
        if (conn) {
            if (conn->tls) {
                conn->tls->Close();
                conn->tls.reset();
            }
            conn->rawFd.store(-1);
            if (conn->fd >= 0) {
                close(conn->fd);
                conn->fd = -1;
            }
        }
    };

    for (int attempt = 0; attempt < 2; ++attempt) {
        if (!IsHttpStreamActive(streamId)) {
            if (conn) closeConn();
            out = UpstreamChunkResult{};
            return out;
        }
        out = UpstreamChunkResult{};
        int64_t connectStart = NowMs();
        int64_t connectedAt = 0;
        int64_t sendDoneAt = 0;
        int64_t headerDoneAt = 0;
        int sock = -1;
        std::unique_ptr<TlsSocket> localTls;
        TlsSocket* activeTls = nullptr;

        if (conn) {
            if (conn->fd >= 0 && useTls && (!conn->tls || !conn->tls->IsConnected())) {
                closeConn();
            }
            if (conn->fd < 0) {
                int newFd = ConnectTcpSocket(p.host, p.port, 8);
                if (newFd >= 0 && useTls) {
                    auto tls = std::make_unique<TlsSocket>();
                    std::string tlsErr;
                    if (!tls->Attach(newFd, p.host, allowInsecureTls, tlsErr)) {
                        OH_LOG_WARN(LOG_APP, "TLS attach failed host=%{public}s err=%{public}s",
                                    p.host.c_str(), tlsErr.c_str());
                        close(newFd);
                        newFd = -1;
                    } else {
                        conn->tls = std::move(tls);
                    }
                }
                conn->fd = newFd;
                conn->rawFd.store(conn->fd);
            }
            sock = conn->fd;
            activeTls = useTls ? conn->tls.get() : nullptr;
        } else {
            sock = ConnectTcpSocket(p.host, p.port, 8);
            if (sock >= 0 && useTls) {
                localTls = std::make_unique<TlsSocket>();
                std::string tlsErr;
                if (!localTls->Attach(sock, p.host, allowInsecureTls, tlsErr)) {
                    OH_LOG_WARN(LOG_APP, "TLS head attach failed host=%{public}s err=%{public}s",
                                p.host.c_str(), tlsErr.c_str());
                    localTls.reset();
                    close(sock);
                    sock = -1;
                } else {
                    activeTls = localTls.get();
                }
            }
        }
        connectedAt = NowMs();
        if (sock < 0) {
            if (conn) closeConn();
            continue;
        }

        auto closeOneOff = [&]() {
            if (conn) {
                closeConn();
            } else {
                if (localTls) {
                    localTls->Close();
                    localTls.reset();
                }
                close(sock);
            }
        };

        std::ostringstream req;
        req << (headOnly ? "HEAD " : "GET ") << p.path << " HTTP/1.1\r\n"
            << "Host: " << FormatHttpHostHeader(p.scheme, p.host, p.port)
            << "\r\nUser-Agent: " << userAgent << "\r\n";
        std::string effectiveReferer = !referer.empty()
            ? referer
            : (ShouldInjectDouyinReferer(url) ? std::string("https://www.douyin.com/") : std::string());
        if (!effectiveReferer.empty()) {
            req << "Referer: " << effectiveReferer << "\r\n";
        }
        if (!authHeader.empty()) {
            req << "Authorization: " << authHeader << "\r\n";
        }
        if (rangeRequested) {
            req << "Range: bytes=" << rangeStart << "-" << rangeEnd << "\r\n";
        }
        // VLC 式：同一路流复用一条 TCP；断开时在下一轮重连。
        req << (conn ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n");

        if (!ConnSendStr(sock, activeTls, req.str())) {
            closeOneOff();
            continue;
        }
        sendDoneAt = NowMs();

        std::vector<uint8_t> raw;
        raw.reserve(65536);
        uint8_t buf[16384];
        ssize_t headerEnd = -1;
        while (headerEnd < 0) {
            ssize_t n = ConnRecv(sock, activeTls, buf, sizeof(buf));
            if (n <= 0) break;
            raw.insert(raw.end(), buf, buf + n);
            std::string s(reinterpret_cast<const char*>(raw.data()), raw.size());
            size_t pos = s.find("\r\n\r\n");
            if (pos != std::string::npos) {
                headerEnd = static_cast<ssize_t>(pos + 4);
            }
        }
        headerDoneAt = NowMs();
        if (headerEnd < 0) {
            closeOneOff();
            continue;
        }

        std::string headerStr(reinterpret_cast<const char*>(raw.data()), static_cast<size_t>(headerEnd));
        std::istringstream hiss(headerStr);
        std::string statusLine;
        std::getline(hiss, statusLine);
        {
            std::istringstream sl(statusLine);
            std::string httpVer;
            sl >> httpVer >> out.statusCode;
        }

        std::string location;
        int64_t contentLen = -1;
        bool chunked = false;
        bool serverClose = false;
        std::string line;
        while (std::getline(hiss, line)) {
            std::string lower = ToLower(line);
            if (lower.rfind("location:", 0) == 0) {
                location = Trim(line.substr(9));
            } else if (lower.rfind("content-type:", 0) == 0) {
                out.contentType = Trim(line.substr(13));
            } else if (lower.rfind("content-length:", 0) == 0) {
                try { contentLen = std::stoll(Trim(line.substr(15))); } catch (...) { contentLen = -1; }
            } else if (lower.rfind("content-range:", 0) == 0) {
                size_t slash = line.rfind('/');
                if (slash != std::string::npos) {
                    std::string totalStr = Trim(line.substr(slash + 1));
                    if (totalStr != "*") {
                        try { out.totalSize = std::stoll(totalStr); } catch (...) {}
                    }
                }
            } else if (lower.rfind("transfer-encoding:", 0) == 0 &&
                       lower.find("chunked") != std::string::npos) {
                chunked = true;
            } else if (lower.rfind("connection:", 0) == 0 &&
                       lower.find("close") != std::string::npos) {
                serverClose = true;
            }
        }

        if ((out.statusCode == 301 || out.statusCode == 302 || out.statusCode == 307 || out.statusCode == 308) &&
            !location.empty()) {
            std::string resolvedLoc = ResolveHttpRedirectUrl(url, location);
            closeOneOff();
            if (connLock.owns_lock()) connLock.unlock();
            UpstreamChunkResult redir = FetchHttpSocket(streamId, resolvedLoc, "", userAgent, referer,
                                                        rangeStart, rangeEnd, headOnly, allowInsecureTls,
                                                        redirectDepth + 1, prefetchSlot);
            if (redir.redirectUrl.empty()) redir.redirectUrl = resolvedLoc;
            return redir;
        }

        if (headOnly) {
            if (out.totalSize <= 0 && out.statusCode == 200 && contentLen > 0) {
                out.totalSize = contentLen;
            }
            closeOneOff();
            return out;
        }

        if (out.totalSize <= 0 && out.statusCode == 200 && contentLen > 0) {
            out.totalSize = contentLen;
        }

        // 服务器忽略 Range 直接回 200 时不要吞整部电影；若从 0 起播则只收当前块长度。
        const bool capped200 = (rangeRequested && out.statusCode == 200 && contentLen > wantLen);
        if (capped200 && rangeStart > 0) {
            closeOneOff();
            out.totalSize = contentLen;
            OH_LOG_WARN(LOG_APP, "server ignored Range url=%{public}s len=%{public}lld",
                        p.host.c_str(), static_cast<long long>(contentLen));
            return out;
        }

        std::vector<uint8_t> body(raw.begin() + headerEnd, raw.end());
        bool reusable = (conn != nullptr) && !serverClose && !capped200;
        if (capped200) {
            while (static_cast<int64_t>(body.size()) < wantLen) {
                ssize_t n = ConnRecv(sock, activeTls, buf, sizeof(buf));
                if (n <= 0) break;
                body.insert(body.end(), buf, buf + n);
            }
        } else if (chunked) {
            while (CheckChunkedBody(body, 0, nullptr) == ChunkedState::Incomplete) {
                ssize_t n = ConnRecv(sock, activeTls, buf, sizeof(buf));
                if (n <= 0) break;
                body.insert(body.end(), buf, buf + n);
            }
            std::vector<uint8_t> decoded;
            if (DecodeChunkedBody(body, decoded)) {
                body = std::move(decoded);
            } else {
                reusable = false;
                closeOneOff();
                out.data.clear();
                out.statusCode = 0;
                continue;
            }
        } else if (contentLen >= 0) {
            while (static_cast<int64_t>(body.size()) < contentLen) {
                ssize_t n = ConnRecv(sock, activeTls, buf, sizeof(buf));
                if (n <= 0) break;
                body.insert(body.end(), buf, buf + n);
            }
            if (static_cast<int64_t>(body.size()) < contentLen) {
                closeOneOff();
                continue;
            }
            if (static_cast<int64_t>(body.size()) > contentLen) {
                body.resize(static_cast<size_t>(contentLen));
                reusable = false;
            }
        } else {
            // 无 Content-Length：只能读到 EOF，连接不可复用
            while (true) {
                ssize_t n = ConnRecv(sock, activeTls, buf, sizeof(buf));
                if (n <= 0) break;
                body.insert(body.end(), buf, buf + n);
            }
            reusable = false;
        }

        if (wantLen > 0 && static_cast<int64_t>(body.size()) > wantLen) {
            body.resize(static_cast<size_t>(wantLen));
            reusable = false;
        }
        if (out.statusCode >= 400) {
            reusable = false;
        }

        if (reusable && !IsHttpStreamActive(streamId)) {
            reusable = false;
        }
        if (reusable) {
            if (conn) conn->lastUsedMs = NowMs();
        } else {
            closeOneOff();
        }

        out.data = std::move(body);
        const int64_t bodyDoneAt = NowMs();
        const int64_t tookMs = bodyDoneAt - fetchStartMs;
        (void)connectStart;
        (void)connectedAt;
        (void)sendDoneAt;
        (void)headerDoneAt;
        if (tookMs > 1000) {
            OH_LOG_WARN(LOG_APP,
                "slow http range %{public}lld-%{public}lld status=%{public}d body=%{public}zu total=%{public}lld "
                "connect=%{public}lld send=%{public}lld header=%{public}lld bodytime=%{public}lld slot=%{public}d",
                static_cast<long long>(rangeStart), static_cast<long long>(rangeEnd), out.statusCode,
                out.data.size(), static_cast<long long>(out.totalSize),
                static_cast<long long>(connectedAt - connectStart),
                static_cast<long long>(sendDoneAt > 0 ? sendDoneAt - connectedAt : -1),
                static_cast<long long>(headerDoneAt > 0 ? headerDoneAt - sendDoneAt : -1),
                static_cast<long long>(bodyDoneAt - headerDoneAt), prefetchSlot);
        }
        return out;
    }

    if (conn) closeConn();
    return out;
}

UpstreamChunkResult StreamRangeProxy::FetchHttpStream(
    const std::string& streamId,
    const std::string& url,
    const std::string& authHeader,
    const std::string& userAgent,
    const std::string& referer,
    bool allowInsecureTls,
    int64_t rangeStart,
    int64_t rangeEnd,
    const StreamDataCallback& onData) {
    UpstreamChunkResult out;
    if (!onData) return out;
    ParsedHttpUrl p = ParseHttpUrl(url);
    const bool useTls = (p.scheme == "https");
    if (!p.valid || (p.scheme != "http" && !(useTls && TlsSocket::IsAvailable()))) {
        return out;
    }

    const bool rangeRequested = rangeStart >= 0 && rangeEnd >= rangeStart;
    const int64_t wantLen = rangeRequested ? (rangeEnd - rangeStart + 1) : -1;
    const int64_t fetchStartMs = NowMs();

    auto conn = GetHttpConn(streamId + "|s|" + p.scheme + ":" + p.host + ":" + p.port +
                            (allowInsecureTls ? ":1" : ":0"));
    if (!conn) {
        return out;
    }
    std::unique_lock<std::mutex> connLock(conn->opMutex);
    auto closeStreamConn = [&]() {
        if (conn->tls) {
            conn->tls->Close();
            conn->tls.reset();
        }
        conn->rawFd.store(-1);
        if (conn->fd >= 0) {
            close(conn->fd);
            conn->fd = -1;
        }
    };
    if (conn->fd >= 0 && useTls && (!conn->tls || !conn->tls->IsConnected())) {
        closeStreamConn();
    }
    if (conn->fd < 0) {
        int newFd = ConnectTcpSocket(p.host, p.port, 8);
        if (newFd >= 0 && useTls) {
            auto tls = std::make_unique<TlsSocket>();
            std::string tlsErr;
            if (!tls->Attach(newFd, p.host, allowInsecureTls, tlsErr)) {
                OH_LOG_WARN(LOG_APP, "TLS stream attach failed host=%{public}s err=%{public}s",
                            p.host.c_str(), tlsErr.c_str());
                close(newFd);
                newFd = -1;
            } else {
                conn->tls = std::move(tls);
            }
        }
        conn->fd = newFd;
        conn->rawFd.store(newFd);
    }
    if (conn->fd < 0) return out;
    TlsSocket* activeTls = useTls ? conn->tls.get() : nullptr;

    std::ostringstream req;
    req << "GET " << p.path << " HTTP/1.1\r\n"
        << "Host: " << FormatHttpHostHeader(p.scheme, p.host, p.port)
        << "\r\nUser-Agent: " << userAgent << "\r\n";
    std::string effectiveReferer = !referer.empty()
        ? referer
        : (ShouldInjectDouyinReferer(url) ? std::string("https://www.douyin.com/") : std::string());
    if (!effectiveReferer.empty()) req << "Referer: " << effectiveReferer << "\r\n";
    if (!authHeader.empty()) req << "Authorization: " << authHeader << "\r\n";
    if (rangeRequested) req << "Range: bytes=" << rangeStart << "-" << rangeEnd << "\r\n";
    req << "Connection: keep-alive\r\n\r\n";
    if (!ConnSendStr(conn->fd, activeTls, req.str())) {
        closeStreamConn();
        return out;
    }

    std::vector<uint8_t> raw;
    raw.reserve(65536);
    uint8_t buf[16384];
    ssize_t headerEnd = -1;
    while (headerEnd < 0) {
        ssize_t n = ConnRecv(conn->fd, activeTls, buf, sizeof(buf));
        if (n <= 0) break;
        raw.insert(raw.end(), buf, buf + n);
        std::string s(reinterpret_cast<const char*>(raw.data()), raw.size());
        size_t pos = s.find("\r\n\r\n");
        if (pos != std::string::npos) headerEnd = static_cast<ssize_t>(pos + 4);
    }
    if (headerEnd < 0) {
        closeStreamConn();
        return out;
    }

    std::string headerStr(reinterpret_cast<const char*>(raw.data()), static_cast<size_t>(headerEnd));
    std::istringstream hiss(headerStr);
    std::string statusLine;
    std::getline(hiss, statusLine);
    {
        std::istringstream sl(statusLine);
        std::string httpVer;
        sl >> httpVer >> out.statusCode;
    }
    std::string location;
    int64_t contentLen = -1;
    bool chunked = false;
    bool serverClose = false;
    std::string line;
    while (std::getline(hiss, line)) {
        std::string lower = ToLower(line);
        if (lower.rfind("location:", 0) == 0) {
            location = Trim(line.substr(9));
        } else if (lower.rfind("content-type:", 0) == 0) {
            out.contentType = Trim(line.substr(13));
        } else if (lower.rfind("content-length:", 0) == 0) {
            try { contentLen = std::stoll(Trim(line.substr(15))); } catch (...) { contentLen = -1; }
        } else if (lower.rfind("content-range:", 0) == 0) {
            size_t slash = line.rfind('/');
            if (slash != std::string::npos) {
                std::string totalStr = Trim(line.substr(slash + 1));
                if (totalStr != "*") {
                    try { out.totalSize = std::stoll(totalStr); } catch (...) {}
                }
            }
        } else if (lower.rfind("transfer-encoding:", 0) == 0 &&
                   lower.find("chunked") != std::string::npos) {
            chunked = true;
        } else if (lower.rfind("connection:", 0) == 0 &&
                   lower.find("close") != std::string::npos) {
            serverClose = true;
        }
    }

    if ((out.statusCode == 301 || out.statusCode == 302 || out.statusCode == 307 || out.statusCode == 308) &&
        !location.empty()) {
        closeStreamConn();
        out.redirectUrl = ResolveHttpRedirectUrl(url, location);
        return out;
    }
    if (chunked || contentLen < 0 || (out.statusCode != 200 && out.statusCode != 206)) {
        closeStreamConn();
        return out;
    }
    if (out.totalSize <= 0 && out.statusCode == 200 && contentLen > 0) {
        out.totalSize = contentLen;
    }
    if (out.statusCode == 200 && rangeRequested && contentLen > wantLen) {
        closeStreamConn();
        return out;
    }

    int64_t bodyGot = 0;
    bool aborted = false;
    auto feed = [&](const uint8_t* d, size_t n) -> bool {
        if (bodyGot >= contentLen) return true;
        int64_t remain = contentLen - bodyGot;
        if (static_cast<int64_t>(n) > remain) n = static_cast<size_t>(remain);
        if (n > 0) {
            if (!onData(d, n)) {
                aborted = true;
                return false;
            }
            bodyGot += static_cast<int64_t>(n);
        }
        return true;
    };

    const size_t preBody = raw.size() - static_cast<size_t>(headerEnd);
    if (preBody > 0 && !feed(raw.data() + headerEnd, preBody)) {
        closeStreamConn();
        out.statusCode = 0;
        return out;
    }
    while (bodyGot < contentLen) {
        ssize_t n = ConnRecv(conn->fd, activeTls, buf, sizeof(buf));
        if (n <= 0) break;
        if (!feed(buf, static_cast<size_t>(n))) break;
    }
    if (aborted) {
        closeStreamConn();
        out.statusCode = 0;
        return out;
    }
    if (bodyGot < contentLen) {
        closeStreamConn();
        out.statusCode = 0;
        return out;
    }
    if (serverClose || preBody > static_cast<size_t>(contentLen) || !IsHttpStreamActive(streamId)) {
        closeStreamConn();
    } else {
        conn->lastUsedMs = NowMs();
    }
    const int64_t tookMs = NowMs() - fetchStartMs;
    if (tookMs > 1000) {
        OH_LOG_WARN(LOG_APP, "slow stream %{public}lld-%{public}lld body=%{public}lld took=%{public}lldms",
                    static_cast<long long>(rangeStart), static_cast<long long>(rangeEnd),
                    static_cast<long long>(bodyGot), static_cast<long long>(tookMs));
    }
    return out;
}

int StreamRangeProxy::StreamHttpBlockToClient(
    const std::string& streamId,
    const StreamConfig& config,
    int64_t blockIdx,
    int64_t blockStart,
    int64_t blockEnd,
    int clientFd,
    int64_t reqEnd,
    int64_t& cursor,
    int64_t totalSize) {
    if (!config.smbHost.empty() ||
        config.url.rfind("smb://", 0) == 0 ||
        config.url.rfind("SMB://", 0) == 0) {
        return 0;
    }

    std::string targetUrl = config.url;
    std::string authHeader = config.authHeader;
    if (config.cacheAlist302) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end() && !sit->second.resolvedUrl.empty() &&
            sit->second.resolvedUrl != config.url &&
            (NowMs() - sit->second.resolvedAtMs) < 600000) {
            targetUrl = sit->second.resolvedUrl;
            authHeader.clear();
        }
    }

    ParsedHttpUrl p = ParseHttpUrl(targetUrl);
    if (!p.valid || (p.scheme != "http" && !(p.scheme == "https" && TlsSocket::IsAvailable()))) {
        return 0;
    }

    const int64_t expected = blockEnd - blockStart + 1;
    if (expected <= 0) return 0;
    std::vector<uint8_t> blockData;
    blockData.reserve(static_cast<size_t>(expected));
    bool sentAny = false;
    bool sendFailed = false;
    const int64_t streamStartMs = NowMs();
    const int64_t initialCursor = cursor;

    auto cb = [&](const uint8_t* data, size_t len) -> bool {
        const size_t off = blockData.size();
        blockData.insert(blockData.end(), data, data + len);
        int64_t chunkStart = blockStart + static_cast<int64_t>(off);
        int64_t sendStart = std::max(chunkStart, cursor);
        int64_t chunkEnd = chunkStart + static_cast<int64_t>(len) - 1;
        int64_t sendEnd = std::min(chunkEnd, std::min(blockEnd, reqEnd));
        if (sendStart <= sendEnd) {
            size_t offset = static_cast<size_t>(sendStart - chunkStart);
            size_t toSend = static_cast<size_t>(sendEnd - sendStart + 1);
            if (!SendAll(clientFd, data + offset, toSend)) {
                sendFailed = true;
                return false;
            }
            if (!sentAny) {
                OH_LOG_INFO(LOG_APP, "stream first byte block=%{public}lld after=%{public}lldms",
                            static_cast<long long>(blockIdx),
                            static_cast<long long>(NowMs() - streamStartMs));
            }
            (void)streamStartMs;
            sentAny = true;
            cursor = sendEnd + 1;
        }
        return true;
    };

    UpstreamChunkResult res = FetchHttpStream(streamId, targetUrl, authHeader, config.userAgent,
                                              config.referer, config.allowInsecureTls,
                                              blockStart, blockEnd, cb);
    if (!res.redirectUrl.empty() && config.cacheAlist302 && !sentAny) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end()) {
            sit->second.resolvedUrl = res.redirectUrl;
            sit->second.resolvedAtMs = NowMs();
        }
    }
    const int64_t got = static_cast<int64_t>(blockData.size());
    if (got > 0) {
        std::lock_guard<std::mutex> lock(streamMutex_);
        auto sit = stats_.find(streamId);
        if (sit != stats_.end()) {
            sit->second.cacheMisses++;
            sit->second.upstreamBytes += got;
            // One Range can carry the whole movie. Count only bytes forwarded,
            // not the aligned upstream block, even on a partial client close.
            if (cursor > initialCursor) {
                sit->second.bytesServed += cursor - initialCursor;
                sit->second.lastReadPos = cursor;
            }
        }
    }
    if ((res.statusCode == 200 || res.statusCode == 206) && got == expected && !sendFailed) {
        PutCachedBlock(streamId, blockIdx, std::move(blockData));
        PrefetchAhead(streamId, config, blockIdx + 1, 128, totalSize);
        return 1;
    }
    if (sentAny || sendFailed) return 2;
    return 0;
}

UpstreamChunkResult StreamRangeProxy::FetchViaHttpsBridge(
    const std::string& url,
    const std::string& authHeader,
    int64_t rangeStart,
    int64_t rangeEnd,
    bool allowInsecure) {
    int64_t reqId = nextReqId_.fetch_add(1);
    std::future<UpstreamChunkResult> fut;
    HttpsFetchDispatcher dispatcherCopy;
    {
        std::lock_guard<std::mutex> lock(httpsMutex_);
        dispatcherCopy = httpsDispatcher_;
        if (!dispatcherCopy) {
            return UpstreamChunkResult{};
        }
        std::promise<UpstreamChunkResult> prom;
        fut = prom.get_future();
        pendingHttps_.emplace(reqId, std::move(prom));
    }

    dispatcherCopy(reqId, url, authHeader, rangeStart, rangeEnd, allowInsecure);
    if (fut.wait_for(std::chrono::seconds(15)) == std::future_status::ready) {
        return fut.get();
    }

    std::lock_guard<std::mutex> lock(httpsMutex_);
    pendingHttps_.erase(reqId);
    return UpstreamChunkResult{};
}

static std::string GuessVideoMime(const std::string& path) {
    std::string lower = ToLower(path);
    auto endsWith = [&](const char* ext) {
        size_t el = std::strlen(ext);
        return lower.size() >= el && lower.compare(lower.size() - el, el, ext) == 0;
    };
    if (endsWith(".mp4") || endsWith(".m4v")) return "video/mp4";
    if (endsWith(".mkv")) return "video/x-matroska";
    if (endsWith(".mov")) return "video/quicktime";
    if (endsWith(".ts") || endsWith(".m2ts")) return "video/mp2t";
    if (endsWith(".webm")) return "video/webm";
    if (endsWith(".avi")) return "video/x-msvideo";
    return "application/octet-stream";
}

UpstreamChunkResult StreamRangeProxy::FetchViaSmb(
    const std::string& streamId,
    const StreamConfig& config,
    int64_t rangeStart,
    int64_t rangeEnd,
    bool headOnly,
    int prefetchSlot) {
    UpstreamChunkResult out;

    SmbConnectionConfig smbCfg;
    std::string relPath;
    std::string urlUser, urlPass;
    ParseSmbUrl(config.url, smbCfg.host, smbCfg.port, smbCfg.share, relPath, urlUser, urlPass);

    if (!config.smbHost.empty()) smbCfg.host = config.smbHost;
    if (config.smbPort > 0) smbCfg.port = config.smbPort;
    if (!config.smbShare.empty()) smbCfg.share = config.smbShare;
    if (!config.smbPath.empty()) relPath = config.smbPath;
    smbCfg.username = !config.smbUser.empty() ? config.smbUser : urlUser;
    smbCfg.password = !config.smbPass.empty() ? config.smbPass : urlPass;

    if (smbCfg.host.empty() || smbCfg.share.empty() || relPath.empty()) {
        return out;
    }

    // 每路 SMB 用独立 session/句柄：播放主连接与 4 条预取连接互不阻塞，
    // 否则单 session 的 opMutex 会把预取和播放串行化。
    const std::string handleKey = streamId + (prefetchSlot >= 0
        ? "|p" + std::to_string(prefetchSlot) : "|m|");
    std::shared_ptr<SmbOpenHandle> handle;
    {
        std::lock_guard<std::mutex> lock(smbMapMutex_);
        auto it = smbHandles_.find(handleKey);
        if (it == smbHandles_.end()) {
            handle = std::make_shared<SmbOpenHandle>();
            smbHandles_[handleKey] = handle;
        } else {
            handle = it->second;
        }
    }

    std::lock_guard<std::mutex> opLock(handle->opMutex);
    auto ensureOpen = [&]() -> bool {
        if (handle->session && handle->session->IsConnected() && handle->openPath == relPath && handle->fileSize >= 0) {
            return true;
        }
        handle->session = std::make_unique<Smb2Session>();
        std::string err;
        if (!handle->session->Connect(smbCfg, err)) {
            OH_LOG_ERROR(LOG_APP, "SMB connect failed: %{public}s", err.c_str());
            handle->session.reset();
            return false;
        }
        if (!handle->session->OpenFile(relPath, handle->fileId, handle->fileSize, err)) {
            OH_LOG_ERROR(LOG_APP, "SMB open failed (%{public}s): %{public}s", relPath.c_str(), err.c_str());
            handle->session.reset();
            return false;
        }
        handle->openPath = relPath;
        return true;
    };

    if (!ensureOpen()) {
        return out;
    }

    out.totalSize = handle->fileSize;
    out.contentType = GuessVideoMime(relPath);
    if (headOnly) {
        out.statusCode = 200;
        return out;
    }

    int64_t endByte = (rangeEnd >= rangeStart) ? rangeEnd : std::min(handle->fileSize - 1, rangeStart + kBlockSize - 1);
    if (rangeStart >= handle->fileSize) {
        out.statusCode = 416;
        return out;
    }
    if (endByte >= handle->fileSize) endByte = handle->fileSize - 1;
    uint32_t readLen = static_cast<uint32_t>(endByte - rangeStart + 1);

    const int64_t readBeginMs = NowMs();
    std::string err;
    if (!handle->session->ReadFile(handle->fileId, rangeStart, readLen, out.data, err)) {
        // Reconnect once transparently on stale socket / SMB deadtime
        handle->session.reset();
        if (!ensureOpen() || !handle->session->ReadFile(handle->fileId, rangeStart, readLen, out.data, err)) {
            OH_LOG_ERROR(LOG_APP, "SMB read failed: %{public}s", err.c_str());
            return UpstreamChunkResult{};
        }
    }

    out.statusCode = 206;
    const int64_t costMs = NowMs() - readBeginMs;
    (void)costMs;
    OH_LOG_DEBUG(LOG_APP, "smb read %{public}u B in %{public}lld ms",
                 static_cast<unsigned>(out.data.size()), static_cast<long long>(costMs));
    return out;
}

uint64_t StreamRangeProxy::DiskKeyFor(const std::string& streamId) {
    std::lock_guard<std::mutex> lock(diskKeyMutex_);
    auto it = diskKeys_.find(streamId);
    return it == diskKeys_.end() ? DiskBlockCache::HashStream(streamId) : it->second;
}

std::string StreamRangeProxy::GetCacheBitmap(const std::string& streamId, int64_t startBlock, int32_t count) {
    if (count <= 0) return std::string();
    if (count > 256) count = 256;
    std::string out;
    out.reserve(static_cast<size_t>(count));
    for (int32_t i = 0; i < count; ++i) {
        out.push_back(HasCachedBlock(streamId, startBlock + i) ? '1' : '0');
    }
    return out;
}

bool StreamRangeProxy::GetCachedBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t>& out) {
    {
        std::lock_guard<std::mutex> lock(cacheMutex_);
        CacheKey key{streamId, blockIndex};
        auto it = cacheMap_.find(key);
        if (it != cacheMap_.end()) {
            lruList_.splice(lruList_.begin(), lruList_, it->second);
            out = it->second->data;
            return true;
        }
    }
    if (diskCache_ && diskCache_->Get(DiskKeyFor(streamId), blockIndex, out)) {
        PutRamBlock(streamId, blockIndex, out);
        return true;
    }
    return false;
}

bool StreamRangeProxy::HasCachedBlock(const std::string& streamId, int64_t blockIndex) {
    {
        std::lock_guard<std::mutex> lock(cacheMutex_);
        CacheKey key{streamId, blockIndex};
        if (cacheMap_.find(key) != cacheMap_.end()) return true;
    }
    return diskCache_ && diskCache_->Contains(DiskKeyFor(streamId), blockIndex);
}

void StreamRangeProxy::PutRamBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t> data) {
    if (data.empty()) return;
    std::lock_guard<std::mutex> lock(cacheMutex_);
    CacheKey key{streamId, blockIndex};
    auto existing = cacheMap_.find(key);
    if (existing != cacheMap_.end()) {
        currentCacheBytes_ -= existing->second->data.size();
        existing->second->data = std::move(data);
        currentCacheBytes_ += existing->second->data.size();
        lruList_.splice(lruList_.begin(), lruList_, existing->second);
    } else {
        size_t sz = data.size();
        lruList_.push_front(CacheEntry{key, std::move(data)});
        cacheMap_[key] = lruList_.begin();
        currentCacheBytes_ += sz;
    }

    while (currentCacheBytes_ > maxCacheBytes_ && !lruList_.empty()) {
        CacheEntry& back = lruList_.back();
        currentCacheBytes_ -= back.data.size();
        cacheMap_.erase(back.key);
        lruList_.pop_back();
    }
}

void StreamRangeProxy::PutCachedBlock(const std::string& streamId, int64_t blockIndex, std::vector<uint8_t> data) {
    if (data.empty()) return;
    const size_t len = data.size();
    if (diskCache_) {
        // 淘汰保护中心必须是播放器当前读点，而不是“正在写的预取块”；
        // 否则预取写到 +100MB 时会把 -0 的当前播放块当成旧块淘汰，缓冲永远长不起来。
        int64_t protectBlock = blockIndex;
        {
            std::lock_guard<std::mutex> lock(streamMutex_);
            auto sit = stats_.find(streamId);
            if (sit != stats_.end() && sit->second.lastReadPos >= 0) {
                protectBlock = sit->second.lastReadPos / kBlockSize;
            }
        }
        diskCache_->Put(DiskKeyFor(streamId), blockIndex, data.data(), len, protectBlock);
    }
    PutRamBlock(streamId, blockIndex, std::move(data));
}

void StreamRangeProxy::EvictStreamCache(const std::string& streamId) {
    std::lock_guard<std::mutex> lock(cacheMutex_);
    for (auto it = lruList_.begin(); it != lruList_.end();) {
        if (it->key.streamId == streamId) {
            currentCacheBytes_ -= it->data.size();
            cacheMap_.erase(it->key);
            it = lruList_.erase(it);
        } else {
            ++it;
        }
    }
}

} // namespace prism

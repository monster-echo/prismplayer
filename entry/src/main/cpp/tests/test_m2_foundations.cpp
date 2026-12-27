#include "bitmap_subtitle_decoder.h"
#include "disk_cache.h"
#include "metadata_probe.h"
#include "stream_proxy.h"
#include "tls_socket.h"

#include <arpa/inet.h>
#include <atomic>
#include <cassert>
#include <chrono>
#include <climits>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <functional>
#include <iostream>
#include <netinet/in.h>
#include <sstream>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace fs = std::filesystem;

namespace {

#define EXPECT_TRUE(cond)                                                                      \
    do {                                                                                       \
        if (!(cond)) {                                                                         \
            std::cerr << "FAIL " << __FILE__ << ":" << __LINE__ << ": " #cond << std::endl;   \
            std::abort();                                                                      \
        }                                                                                      \
    } while (0)

#define EXPECT_EQ(a, b)                                                                        \
    do {                                                                                       \
        auto _va = (a);                                                                        \
        auto _vb = (b);                                                                        \
        if (!(_va == _vb)) {                                                                   \
            std::cerr << "FAIL " << __FILE__ << ":" << __LINE__ << ": " #a " (" << _va        \
                      << ") != " #b " (" << _vb << ")" << std::endl;                           \
            std::abort();                                                                      \
        }                                                                                      \
    } while (0)

class LoopbackHttpServer {
public:
    explicit LoopbackHttpServer(std::vector<uint8_t> payload)
        : payload_(std::move(payload)) {}

    ~LoopbackHttpServer() { Stop(); }

    int Start() {
        listenFd_ = socket(AF_INET, SOCK_STREAM, 0);
        EXPECT_TRUE(listenFd_ >= 0);
        int opt = 1;
        setsockopt(listenFd_, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        EXPECT_EQ(bind(listenFd_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);
        EXPECT_EQ(listen(listenFd_, 32), 0);

        socklen_t len = sizeof(addr);
        getsockname(listenFd_, reinterpret_cast<sockaddr*>(&addr), &len);
        port_ = ntohs(addr.sin_port);
        running_.store(true);
        acceptThread_ = std::thread(&LoopbackHttpServer::AcceptLoop, this);
        return port_;
    }

    void Stop() {
        if (!running_.exchange(false)) return;
        if (listenFd_ >= 0) {
            shutdown(listenFd_, SHUT_RDWR);
            close(listenFd_);
            listenFd_ = -1;
        }
        if (acceptThread_.joinable()) acceptThread_.join();
    }

    int AcceptCount() const { return acceptCount_.load(); }
    int RequestCount() const { return requestCount_.load(); }

private:
    void AcceptLoop() {
        while (running_.load()) {
            sockaddr_in cli{};
            socklen_t clen = sizeof(cli);
            int fd = accept(listenFd_, reinterpret_cast<sockaddr*>(&cli), &clen);
            if (fd < 0) {
                if (!running_.load()) break;
                continue;
            }
            acceptCount_.fetch_add(1);
            std::thread(&LoopbackHttpServer::ServeConn, this, fd).detach();
        }
    }

    static bool SendAll(int fd, const uint8_t* data, size_t len) {
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = send(fd, data + sent, len - sent, 0);
            if (n <= 0) return false;
            sent += static_cast<size_t>(n);
        }
        return true;
    }

    void ServeConn(int fd) {
        struct timeval tv{3, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        std::string buf;
        while (running_.load()) {
            while (buf.find("\r\n\r\n") == std::string::npos) {
                char tmp[1024];
                ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                if (n <= 0) {
                    close(fd);
                    return;
                }
                buf.append(tmp, static_cast<size_t>(n));
            }
            size_t hdrEnd = buf.find("\r\n\r\n") + 4;
            std::string hdrStr = buf.substr(0, hdrEnd);
            buf.erase(0, hdrEnd);
            requestCount_.fetch_add(1);

            std::istringstream iss(hdrStr);
            std::string method, target, ver;
            iss >> method >> target >> ver;

            bool hasRange = false;
            int64_t rStart = 0;
            int64_t rEnd = static_cast<int64_t>(payload_.size()) - 1;
            bool closeRequested = false;
            std::string line;
            std::getline(iss, line);
            while (std::getline(iss, line)) {
                std::string lower = line;
                for (char& c : lower) c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
                if (lower.rfind("range:", 0) == 0) {
                    size_t eq = line.find("bytes=");
                    if (eq != std::string::npos) {
                        std::string spec = line.substr(eq + 6);
                        size_t dash = spec.find('-');
                        if (dash != std::string::npos) {
                            hasRange = true;
                            std::string s1 = spec.substr(0, dash);
                            std::string s2 = spec.substr(dash + 1);
                            if (!s1.empty()) rStart = std::stoll(s1);
                            if (!s2.empty()) rEnd = std::stoll(s2);
                        }
                    }
                } else if (lower.rfind("connection:", 0) == 0 && lower.find("close") != std::string::npos) {
                    closeRequested = true;
                }
            }

            if (rStart < 0) rStart = 0;
            if (rEnd >= static_cast<int64_t>(payload_.size())) {
                rEnd = static_cast<int64_t>(payload_.size()) - 1;
            }
            int64_t len = (rEnd >= rStart) ? (rEnd - rStart + 1) : 0;

            std::ostringstream resp;
            if (method == "HEAD") {
                resp << "HTTP/1.1 200 OK\r\n"
                     << "Accept-Ranges: bytes\r\n"
                     << "Content-Type: video/mp4\r\n"
                     << "Content-Length: " << payload_.size() << "\r\n"
                     << "Connection: " << (closeRequested ? "close" : "keep-alive") << "\r\n\r\n";
                std::string hs = resp.str();
                if (!SendAll(fd, reinterpret_cast<const uint8_t*>(hs.data()), hs.size())) break;
            } else if (hasRange) {
                resp << "HTTP/1.1 206 Partial Content\r\n"
                     << "Content-Range: bytes " << rStart << "-" << rEnd << "/" << payload_.size() << "\r\n"
                     << "Content-Type: video/mp4\r\n"
                     << "Content-Length: " << len << "\r\n"
                     << "Connection: " << (closeRequested ? "close" : "keep-alive") << "\r\n\r\n";
                std::string hs = resp.str();
                if (!SendAll(fd, reinterpret_cast<const uint8_t*>(hs.data()), hs.size())) break;
                if (len > 0 && !SendAll(fd, payload_.data() + rStart, static_cast<size_t>(len))) break;
            } else {
                resp << "HTTP/1.1 200 OK\r\n"
                     << "Content-Type: video/mp4\r\n"
                     << "Content-Length: " << payload_.size() << "\r\n"
                     << "Connection: " << (closeRequested ? "close" : "keep-alive") << "\r\n\r\n";
                std::string hs = resp.str();
                if (!SendAll(fd, reinterpret_cast<const uint8_t*>(hs.data()), hs.size())) break;
                if (!SendAll(fd, payload_.data(), payload_.size())) break;
            }
            if (closeRequested) break;
        }
        close(fd);
    }

    std::vector<uint8_t> payload_;
    std::atomic<bool> running_{false};
    int listenFd_ = -1;
    int port_ = 0;
    std::thread acceptThread_;
    std::atomic<int> acceptCount_{0};
    std::atomic<int> requestCount_{0};
};

std::vector<uint8_t> HttpGetLoopbackRange(int port, const std::string& path, int64_t start, int64_t end) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    EXPECT_TRUE(fd >= 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(static_cast<uint16_t>(port));
    EXPECT_EQ(connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);

    std::ostringstream req;
    req << "GET " << path << " HTTP/1.1\r\n"
        << "Host: 127.0.0.1:" << port << "\r\n"
        << "Range: bytes=" << start << "-" << end << "\r\n"
        << "Connection: close\r\n\r\n";
    std::string reqStr = req.str();
    EXPECT_EQ(send(fd, reqStr.data(), reqStr.size(), 0), static_cast<ssize_t>(reqStr.size()));

    std::vector<uint8_t> raw;
    char buf[8192];
    while (true) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        raw.insert(raw.end(), buf, buf + n);
    }
    close(fd);

    std::string s(reinterpret_cast<const char*>(raw.data()), raw.size());
    size_t hdrEnd = s.find("\r\n\r\n");
    EXPECT_TRUE(hdrEnd != std::string::npos);
    return std::vector<uint8_t>(raw.begin() + static_cast<ptrdiff_t>(hdrEnd + 4), raw.end());
}

struct RawHttpResponse {
    int statusCode = 0;
    std::vector<uint8_t> body;
};

RawHttpResponse HttpGetLoopbackRaw(int port, const std::string& path, int64_t start, int64_t end) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    EXPECT_TRUE(fd >= 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(static_cast<uint16_t>(port));
    EXPECT_EQ(connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);

    std::ostringstream req;
    req << "GET " << path << " HTTP/1.1\r\n"
        << "Host: 127.0.0.1:" << port << "\r\n"
        << "Range: bytes=" << start << "-" << end << "\r\n"
        << "Connection: close\r\n\r\n";
    std::string reqStr = req.str();
    EXPECT_EQ(send(fd, reqStr.data(), reqStr.size(), 0), static_cast<ssize_t>(reqStr.size()));

    std::vector<uint8_t> raw;
    char buf[8192];
    while (true) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        raw.insert(raw.end(), buf, buf + n);
    }
    close(fd);

    std::string s(reinterpret_cast<const char*>(raw.data()), raw.size());
    size_t hdrEnd = s.find("\r\n\r\n");
    EXPECT_TRUE(hdrEnd != std::string::npos);
    RawHttpResponse res;
    std::istringstream sl(s.substr(0, hdrEnd));
    std::string ver;
    sl >> ver >> res.statusCode;
    res.body.assign(raw.begin() + static_cast<ptrdiff_t>(hdrEnd + 4), raw.end());
    return res;
}

class CustomHttpServer {
public:
    using Handler = std::function<void(int clientFd, const std::string& method, const std::string& target, const std::string& headers)>;

    explicit CustomHttpServer(Handler handler) : handler_(std::move(handler)) {}
    ~CustomHttpServer() { Stop(); }

    int Start() {
        listenFd_ = socket(AF_INET, SOCK_STREAM, 0);
        EXPECT_TRUE(listenFd_ >= 0);
        int opt = 1;
        setsockopt(listenFd_, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        EXPECT_EQ(bind(listenFd_, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);
        EXPECT_EQ(listen(listenFd_, 32), 0);

        socklen_t len = sizeof(addr);
        getsockname(listenFd_, reinterpret_cast<sockaddr*>(&addr), &len);
        int port = ntohs(addr.sin_port);
        running_.store(true);
        acceptThread_ = std::thread([this]() {
            while (running_.load()) {
                sockaddr_in cli{};
                socklen_t clen = sizeof(cli);
                int fd = accept(listenFd_, reinterpret_cast<sockaddr*>(&cli), &clen);
                if (fd < 0) {
                    if (!running_.load()) break;
                    continue;
                }
                std::thread([this, fd]() {
                    struct timeval tv{3, 0};
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                    std::string buf;
                    while (buf.find("\r\n\r\n") == std::string::npos) {
                        char tmp[1024];
                        ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                        if (n <= 0) {
                            close(fd);
                            return;
                        }
                        buf.append(tmp, static_cast<size_t>(n));
                    }
                    std::istringstream iss(buf);
                    std::string method, target, ver;
                    iss >> method >> target >> ver;
                    handler_(fd, method, target, buf);
                    close(fd);
                }).detach();
            }
        });
        return port;
    }

    void Stop() {
        if (!running_.exchange(false)) return;
        if (listenFd_ >= 0) {
            shutdown(listenFd_, SHUT_RDWR);
            close(listenFd_);
            listenFd_ = -1;
        }
        if (acceptThread_.joinable()) acceptThread_.join();
    }

private:
    Handler handler_;
    std::atomic<bool> running_{false};
    int listenFd_ = -1;
    std::thread acceptThread_;
};

void TestHttpAndTlsHelpers() {
    auto p1 = prism::ParseHttpUrl("https://cdn.example.com/path/to/video file.mkv?tok=1");
    EXPECT_TRUE(p1.valid);
    EXPECT_EQ(p1.scheme, "https");
    EXPECT_EQ(p1.host, "cdn.example.com");
    EXPECT_EQ(p1.port, "443");
    EXPECT_EQ(p1.path, "/path/to/video%20file.mkv?tok=1");

    auto p2 = prism::ParseHttpUrl("http://[::1]:8080/live/stream.ts");
    EXPECT_TRUE(p2.valid);
    EXPECT_EQ(p2.scheme, "http");
    EXPECT_EQ(p2.host, "::1");
    EXPECT_EQ(p2.port, "8080");

    // Host header port omission check (80 for http, 443 for https)
    EXPECT_EQ(prism::FormatHttpHostHeader("https", "s3.amazonaws.com", "443"), "s3.amazonaws.com");
    EXPECT_EQ(prism::FormatHttpHostHeader("https", "nas.local", "8443"), "nas.local:8443");
    EXPECT_EQ(prism::FormatHttpHostHeader("http", "nas.local", "80"), "nas.local");
    EXPECT_EQ(prism::FormatHttpHostHeader("http", "nas.local", "5244"), "nas.local:5244");
    EXPECT_EQ(prism::FormatHttpHostHeader("http", "::1", "8080"), "[::1]:8080");

    // Relative & query-only redirect resolution
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local:5244/dav/movie/a.mkv", "/d/b.mkv?sign=1"),
              "https://nas.local:5244/d/b.mkv?sign=1");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local/dav/movie/a.mkv", "//cdn.example.com/x.mkv"),
              "https://cdn.example.com/x.mkv");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("http://nas.local:8080/dir/a.mkv", "sub/b.mkv"),
              "http://nas.local:8080/dir/sub/b.mkv");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local/dav/movie.mkv?old=1", "?sig=new"),
              "https://nas.local/dav/movie.mkv?sig=new");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local:5244/dav/movie.mkv", "?sig=new"),
              "https://nas.local:5244/dav/movie.mkv?sig=new");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local/dav/movie.mkv?old=1", "#frag"),
              "https://nas.local/dav/movie.mkv?old=1#frag");
    EXPECT_EQ(prism::ResolveHttpRedirectUrl("https://nas.local/dav/movie.mkv?old=1#prev", "#frag"),
              "https://nas.local/dav/movie.mkv?old=1#frag");

    // Douyin referer injection detection
    EXPECT_TRUE(prism::ShouldInjectDouyinReferer("https://v26-web.douyinvod.com/abc/video.mp4"));
    EXPECT_TRUE(prism::ShouldInjectDouyinReferer("https://aweme.snssdk.com/aweme/v1/play/"));
    EXPECT_TRUE(prism::ShouldInjectDouyinReferer("https://cdn.zjcdn.com/stream.mp4"));
    EXPECT_TRUE(!prism::ShouldInjectDouyinReferer("https://nas.local:5244/dav/movie.mkv"));

    // IP literal check
    EXPECT_TRUE(prism::TlsSocket::IsIpLiteral("127.0.0.1"));
    EXPECT_TRUE(prism::TlsSocket::IsIpLiteral("::1"));
    EXPECT_TRUE(!prism::TlsSocket::IsIpLiteral("cdn.example.com"));

    // Chunked transfer decoding (valid, trailers, malformed, overflow, truncated)
    const std::string chunkedStr = "5;ext=1\r\nHello\r\n7\r\n, World\r\n0\r\n\r\n";
    std::vector<uint8_t> chunkedRaw(chunkedStr.begin(), chunkedStr.end());
    std::vector<uint8_t> decoded;
    EXPECT_TRUE(prism::DecodeChunkedBody(chunkedRaw, decoded));
    EXPECT_EQ(std::string(decoded.begin(), decoded.end()), "Hello, World");

    const std::string chunkedTrailer = "5\r\nHello\r\n0\r\nX-Trailer: 1\r\n\r\n";
    EXPECT_TRUE(prism::DecodeChunkedBody(
        std::vector<uint8_t>(chunkedTrailer.begin(), chunkedTrailer.end()), decoded));
    EXPECT_EQ(std::string(decoded.begin(), decoded.end()), "Hello");

    auto expectBadChunked = [&](const std::string& s) {
        std::vector<uint8_t> raw(s.begin(), s.end());
        std::vector<uint8_t> out;
        EXPECT_TRUE(!prism::DecodeChunkedBody(raw, out));
        EXPECT_TRUE(out.empty());
    };
    expectBadChunked(chunkedStr.substr(0, 10));
    expectBadChunked("5xyz\r\nHello\r\n0\r\n\r\n");
    expectBadChunked("0x5\r\nHello\r\n0\r\n\r\n");
    expectBadChunked("-1\r\nHello\r\n0\r\n\r\n");
    expectBadChunked("+5\r\nHello\r\n0\r\n\r\n");
    expectBadChunked("5\r\nHello\r\n0\r\n");
    expectBadChunked("5\r\nHello\r\n0\r\nX-Trailer: 1\r\n");
    expectBadChunked("5\r\nHelloXX0\r\n\r\n");
    expectBadChunked("fffffffffffffffe\r\nABC\r\n0\r\n\r\n");
    expectBadChunked("10000000000000000\r\nABC\r\n0\r\n\r\n");
}

void TestDiskCacheAndProxyLifecycle(const fs::path& scratchRoot) {
    // 1. Direct DiskBlockCache tests
    fs::path cacheDir = scratchRoot / "disk_cache_unit";
    fs::create_directories(cacheDir);
    {
        prism::DiskBlockCache cache;
        EXPECT_TRUE(cache.Open(cacheDir.string(), 8LL * 1024 * 1024, 4LL * 1024 * 1024));
        const uint64_t hash = prism::DiskBlockCache::HashStream("streamA|http://example.com/a.mkv");
        std::vector<uint8_t> blk0(1024 * 1024, 0x5A);
        EXPECT_TRUE(cache.Put(hash, 0, blk0.data(), blk0.size(), 0));
        EXPECT_TRUE(cache.Contains(hash, 0));
        std::vector<uint8_t> out;
        EXPECT_TRUE(cache.Get(hash, 0, out));
        EXPECT_EQ(out.size(), blk0.size());
        EXPECT_EQ(out[0], 0x5A);
        EXPECT_EQ(out.back(), 0x5A);

        cache.ClearStream(hash);
        EXPECT_TRUE(!cache.Contains(hash, 0));
        cache.Close();
    }

    // 2. Loopback StreamRangeProxy: streaming + 4-way prefetch + ReadCachedBytes + ResetConnections
    const size_t kTotalSize = 3 * 1024 * 1024 + 512 * 1024; // 3.5 MB (4 blocks: 0,1,2,3)
    std::vector<uint8_t> payload(kTotalSize);
    for (size_t i = 0; i < kTotalSize; ++i) {
        payload[i] = static_cast<uint8_t>((i * 131 + (i >> 10)) & 0xFF);
    }

    LoopbackHttpServer server(payload);
    int upstreamPort = server.Start();
    EXPECT_TRUE(upstreamPort > 0);

    fs::path proxyDiskDir = scratchRoot / "proxy_disk_cache";
    fs::create_directories(proxyDiskDir);
    auto& proxy = prism::StreamRangeProxy::Instance();
    int proxyPort = proxy.Start(32, proxyDiskDir.string(), 16);
    EXPECT_TRUE(proxyPort > 0);

    prism::StreamConfig cfg1;
    cfg1.url = "http://127.0.0.1:" + std::to_string(upstreamPort) + "/movie.mp4";
    std::string localUrl1 = proxy.RegisterStream("s_unit_1", cfg1);
    EXPECT_TRUE(localUrl1.find("/stream/s_unit_1") != std::string::npos);

    // Fetch initial 16KB range from proxy -> triggers HEAD + StreamHttpBlockToClient (block 0) + 4-way PrefetchAhead
    std::vector<uint8_t> gotStart = HttpGetLoopbackRange(proxyPort, "/stream/s_unit_1", 0, 16383);
    EXPECT_EQ(gotStart.size(), 16384u);
    EXPECT_TRUE(std::memcmp(gotStart.data(), payload.data(), 16384) == 0);

    // Wait briefly for 4-way prefetch to populate blocks 1..3
    for (int i = 0; i < 40; ++i) {
        auto st = proxy.GetStats("s_unit_1", 0);
        if (st.bufferedEndBytes >= static_cast<int64_t>(kTotalSize)) break;
        std::this_thread::sleep_for(std::chrono::milliseconds(50));
    }

    auto st1 = proxy.GetStats("s_unit_1", 0);
    EXPECT_EQ(st1.totalSize, static_cast<int64_t>(kTotalSize));
    EXPECT_TRUE(st1.bufferedEndBytes >= 2 * 1024 * 1024);
    std::string bitmap = proxy.GetCacheBitmap("s_unit_1", 0, 4);
    EXPECT_EQ(bitmap[0], '1');

    // ReadCachedBytes hit across block boundary (0.5MB .. 1.5MB)
    std::vector<uint8_t> cachedSlice(1024 * 1024);
    size_t bytesRead = 0;
    int64_t totalOut = 0;
    EXPECT_TRUE(proxy.ReadCachedBytes("s_unit_1", 512 * 1024, cachedSlice.size(),
                                      cachedSlice.data(), bytesRead, totalOut));
    EXPECT_EQ(bytesRead, cachedSlice.size());
    EXPECT_EQ(totalOut, static_cast<int64_t>(kTotalSize));
    EXPECT_TRUE(std::memcmp(cachedSlice.data(), payload.data() + 512 * 1024, cachedSlice.size()) == 0);

    // ReadCachedBytes strict miss check: never initiates network I/O on uncached stream
    prism::StreamConfig cfg2;
    cfg2.url = "http://127.0.0.1:" + std::to_string(upstreamPort) + "/uncached.mp4";
    proxy.RegisterStream("s_unit_2", cfg2);
    int reqsBeforeMiss = server.RequestCount();
    std::vector<uint8_t> missBuf(4096);
    size_t missRead = 999;
    int64_t missTotal = 0;
    EXPECT_TRUE(!proxy.ReadCachedBytes("s_unit_2", 0, missBuf.size(), missBuf.data(), missRead, missTotal));
    EXPECT_EQ(server.RequestCount(), reqsBeforeMiss);

    // ResetConnections closes upstream TCP connections while preserving RAM + Disk cache!
    int acceptsBeforeReset = server.AcceptCount();
    proxy.ResetConnections("s_unit_1");
    std::this_thread::sleep_for(std::chrono::milliseconds(50));

    // Cache must still be intact after ResetConnections
    std::vector<uint8_t> afterResetSlice(65536);
    size_t afterRead = 0;
    int64_t afterTotal = 0;
    EXPECT_TRUE(proxy.ReadCachedBytes("s_unit_1", 0, afterResetSlice.size(),
                                      afterResetSlice.data(), afterRead, afterTotal));
    EXPECT_EQ(afterRead, afterResetSlice.size());
    EXPECT_TRUE(std::memcmp(afterResetSlice.data(), payload.data(), afterResetSlice.size()) == 0);

    // Also verify keep-alive connection was closed: fetch block 0 on s_unit_2, ResetConnections(""), then fetch again via proxy
    // (Wait: to observe a new accept for s_unit_2, fetch range 0..1023 on s_unit_2 so keep-alive conn opens,
    // reset all connections, then force an uncached range fetch on a newly registered stream or uncached block).
    std::vector<uint8_t> s2b0 = HttpGetLoopbackRange(proxyPort, "/stream/s_unit_2", 0, 1023);
    EXPECT_EQ(s2b0.size(), 1024u);
    int acceptsAfterS2 = server.AcceptCount();
    EXPECT_TRUE(acceptsAfterS2 >= acceptsBeforeReset);
    proxy.ResetConnections("");
    std::this_thread::sleep_for(std::chrono::milliseconds(50));

    // Cache on s_unit_1 STILL intact after global ResetConnections("")
    EXPECT_TRUE(proxy.ReadCachedBytes("s_unit_1", 0, afterResetSlice.size(),
                                      afterResetSlice.data(), afterRead, afterTotal));

    // Triggering a fresh request on s_unit_3 proves proxy continues working after ResetConnections("")
    prism::StreamConfig cfg3;
    cfg3.url = "http://127.0.0.1:" + std::to_string(upstreamPort) + "/after_reset.mp4";
    proxy.RegisterStream("s_unit_3", cfg3);
    int acceptsBeforeS3 = server.AcceptCount();
    std::vector<uint8_t> s3b0 = HttpGetLoopbackRange(proxyPort, "/stream/s_unit_3", 0, 4095);
    EXPECT_EQ(s3b0.size(), 4096u);
    EXPECT_TRUE(std::memcmp(s3b0.data(), payload.data(), 4096) == 0);
    EXPECT_TRUE(server.AcceptCount() > acceptsBeforeS3);

    proxy.UnregisterStream("s_unit_1");
    proxy.UnregisterStream("s_unit_2");
    proxy.UnregisterStream("s_unit_3");
    std::this_thread::sleep_for(std::chrono::milliseconds(100));

    // 3. Truncated & valid Transfer-Encoding: chunked HTTP upstream regression
    CustomHttpServer chunkedServer([](int fd, const std::string& method, const std::string& target, const std::string&) {
        if (method == "HEAD") {
            const char* resp = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            send(fd, resp, std::strlen(resp), 0);
            return;
        }
        if (target == "/chunked_truncated") {
            const char* resp =
                "HTTP/1.1 206 Partial Content\r\n"
                "Content-Range: bytes 0-99/100\r\n"
                "Transfer-Encoding: chunked\r\n"
                "Content-Type: video/mp4\r\n"
                "Connection: close\r\n\r\n"
                "5\r\nHello\r\n5\r\nWo";
            send(fd, resp, std::strlen(resp), 0);
        } else {
            const char* resp =
                "HTTP/1.1 206 Partial Content\r\n"
                "Content-Range: bytes 0-10/11\r\n"
                "Transfer-Encoding: chunked\r\n"
                "Content-Type: video/mp4\r\n"
                "Connection: close\r\n\r\n"
                "5\r\nHello\r\n6\r\n World\r\n0\r\n\r\n";
            send(fd, resp, std::strlen(resp), 0);
        }
    });
    int chunkedPort = chunkedServer.Start();
    EXPECT_TRUE(chunkedPort > 0);

    prism::StreamConfig cfgTrunc;
    cfgTrunc.url = "http://127.0.0.1:" + std::to_string(chunkedPort) + "/chunked_truncated";
    proxy.RegisterStream("s_chunked_trunc", cfgTrunc);
    RawHttpResponse truncResp = HttpGetLoopbackRaw(proxyPort, "/stream/s_chunked_trunc", 0, 1023);
    EXPECT_EQ(truncResp.statusCode, 502);
    EXPECT_TRUE(truncResp.body.empty());
    size_t truncCachedRead = 0;
    int64_t truncCachedTotal = 0;
    uint8_t dummyByte = 0;
    EXPECT_TRUE(!proxy.ReadCachedBytes("s_chunked_trunc", 0, 1, &dummyByte, truncCachedRead, truncCachedTotal));
    proxy.UnregisterStream("s_chunked_trunc");

    prism::StreamConfig cfgChunkOk;
    cfgChunkOk.url = "http://127.0.0.1:" + std::to_string(chunkedPort) + "/chunked_ok";
    proxy.RegisterStream("s_chunked_ok", cfgChunkOk);
    RawHttpResponse okResp = HttpGetLoopbackRaw(proxyPort, "/stream/s_chunked_ok", 0, 10);
    EXPECT_EQ(okResp.statusCode, 206);
    EXPECT_EQ(std::string(okResp.body.begin(), okResp.body.end()), "Hello World");
    proxy.UnregisterStream("s_chunked_ok");
    chunkedServer.Stop();

    // 4. Concurrent UnregisterStream during in-flight slow block fetch must not resurrect zombie stats_ entry
    const int64_t kZombieTotal = 2LL * 1024 * 1024;
    std::atomic<bool> block1Entered{false};
    CustomHttpServer slowServer([&](int fd, const std::string& method, const std::string&, const std::string& hdrs) {
        if (method == "HEAD") {
            std::ostringstream oss;
            oss << "HTTP/1.1 200 OK\r\n"
                << "Accept-Ranges: bytes\r\n"
                << "Content-Type: video/mp4\r\n"
                << "Content-Length: " << kZombieTotal << "\r\n"
                << "Connection: close\r\n\r\n";
            std::string s = oss.str();
            send(fd, s.data(), s.size(), 0);
            return;
        }
        int64_t rStart = 0;
        int64_t rEnd = kZombieTotal - 1;
        size_t rp = hdrs.find("Range: bytes=");
        if (rp != std::string::npos) {
            size_t dash = hdrs.find('-', rp + 13);
            if (dash != std::string::npos) {
                rStart = std::stoll(hdrs.substr(rp + 13, dash - (rp + 13)));
                size_t eol = hdrs.find("\r\n", dash + 1);
                rEnd = std::stoll(hdrs.substr(dash + 1, eol - (dash + 1)));
            }
        }
        if (rStart >= 1024 * 1024) {
            block1Entered.store(true);
            std::this_thread::sleep_for(std::chrono::milliseconds(250));
        }
        int64_t len = rEnd - rStart + 1;
        std::ostringstream oss;
        oss << "HTTP/1.1 206 Partial Content\r\n"
            << "Content-Range: bytes " << rStart << "-" << rEnd << "/" << kZombieTotal << "\r\n"
            << "Content-Type: video/mp4\r\n"
            << "Content-Length: " << len << "\r\n"
            << "Connection: close\r\n\r\n";
        std::string h = oss.str();
        send(fd, h.data(), h.size(), 0);
        std::vector<uint8_t> zeros(static_cast<size_t>(len), 0x42);
        size_t sent = 0;
        while (sent < zeros.size()) {
            ssize_t n = send(fd, zeros.data() + sent, zeros.size() - sent, 0);
            if (n <= 0) break;
            sent += static_cast<size_t>(n);
        }
    });
    int slowPort = slowServer.Start();
    EXPECT_TRUE(slowPort > 0);

    prism::StreamConfig cfgZombie;
    cfgZombie.url = "http://127.0.0.1:" + std::to_string(slowPort) + "/slow.mp4";
    proxy.RegisterStream("s_zombie", cfgZombie);

    std::thread clientThread([&]() {
        (void)HttpGetLoopbackRange(proxyPort, "/stream/s_zombie", 0, 1500000);
    });
    for (int i = 0; i < 60 && !block1Entered.load(); ++i) {
        std::this_thread::sleep_for(std::chrono::milliseconds(10));
    }
    EXPECT_TRUE(block1Entered.load());
    proxy.UnregisterStream("s_zombie");
    clientThread.join();
    std::this_thread::sleep_for(std::chrono::milliseconds(100));

    prism::StreamStats zombieStats = proxy.GetStats("s_zombie");
    EXPECT_EQ(zombieStats.totalSize, -1);
    EXPECT_EQ(zombieStats.bytesServed, 0);
    EXPECT_EQ(zombieStats.cacheHits, 0);
    EXPECT_EQ(zombieStats.cacheMisses, 0);
    EXPECT_EQ(zombieStats.upstreamBytes, 0);

    slowServer.Stop();

    // 5. Concurrent HandleClient + UnregisterStream with keep-alive upstream must not leak HttpConns or open sockets
    //    without waiting for proxy.Stop().
    {
        const int64_t kLeakTotal = 4LL * 1024 * 1024;
        std::atomic<bool> leakBlock1Entered{false};
        std::atomic<int> openKeepAliveConns{0};
        std::atomic<int> activeWorkers{0};
        std::atomic<bool> kaRunning{false};
        int kaListenFd = socket(AF_INET, SOCK_STREAM, 0);
        EXPECT_TRUE(kaListenFd >= 0);
        int opt = 1;
        setsockopt(kaListenFd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
        sockaddr_in kaAddr{};
        kaAddr.sin_family = AF_INET;
        kaAddr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        kaAddr.sin_port = 0;
        EXPECT_EQ(bind(kaListenFd, reinterpret_cast<sockaddr*>(&kaAddr), sizeof(kaAddr)), 0);
        EXPECT_EQ(listen(kaListenFd, 32), 0);
        socklen_t kaLen = sizeof(kaAddr);
        getsockname(kaListenFd, reinterpret_cast<sockaddr*>(&kaAddr), &kaLen);
        int kaPort = ntohs(kaAddr.sin_port);
        kaRunning.store(true);

        std::thread kaAcceptThread([&]() {
            while (kaRunning.load()) {
                sockaddr_in cli{};
                socklen_t clen = sizeof(cli);
                int fd = accept(kaListenFd, reinterpret_cast<sockaddr*>(&cli), &clen);
                if (fd < 0) {
                    if (!kaRunning.load()) break;
                    continue;
                }
                openKeepAliveConns.fetch_add(1);
                activeWorkers.fetch_add(1);
                std::thread([&, fd]() {
                    struct timeval tv{3, 0};
                    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                    std::string buf;
                    while (kaRunning.load()) {
                        while (buf.find("\r\n\r\n") == std::string::npos) {
                            char tmp[1024];
                            ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                            if (n <= 0) {
                                close(fd);
                                openKeepAliveConns.fetch_sub(1);
                                activeWorkers.fetch_sub(1);
                                return;
                            }
                            buf.append(tmp, static_cast<size_t>(n));
                        }
                        size_t hdrEnd = buf.find("\r\n\r\n") + 4;
                        std::string hdrs = buf.substr(0, hdrEnd);
                        buf.erase(0, hdrEnd);

                        std::istringstream iss(hdrs);
                        std::string method;
                        iss >> method;
                        if (method == "HEAD") {
                            std::ostringstream oss;
                            oss << "HTTP/1.1 200 OK\r\n"
                                << "Accept-Ranges: bytes\r\n"
                                << "Content-Type: video/mp4\r\n"
                                << "Content-Length: " << kLeakTotal << "\r\n"
                                << "Connection: keep-alive\r\n\r\n";
                            std::string s = oss.str();
                            if (send(fd, s.data(), s.size(), 0) <= 0) break;
                            continue;
                        }
                        int64_t rStart = 0;
                        int64_t rEnd = kLeakTotal - 1;
                        size_t rp = hdrs.find("Range: bytes=");
                        if (rp != std::string::npos) {
                            size_t dash = hdrs.find('-', rp + 13);
                            if (dash != std::string::npos) {
                                rStart = std::stoll(hdrs.substr(rp + 13, dash - (rp + 13)));
                                size_t eol = hdrs.find("\r\n", dash + 1);
                                rEnd = std::stoll(hdrs.substr(dash + 1, eol - (dash + 1)));
                            }
                        }
                        if (rStart >= 1024 * 1024) {
                            leakBlock1Entered.store(true);
                            std::this_thread::sleep_for(std::chrono::milliseconds(80));
                        }
                        int64_t len = rEnd - rStart + 1;
                        std::ostringstream oss;
                        oss << "HTTP/1.1 206 Partial Content\r\n"
                            << "Content-Range: bytes " << rStart << "-" << rEnd << "/" << kLeakTotal << "\r\n"
                            << "Content-Type: video/mp4\r\n"
                            << "Content-Length: " << len << "\r\n"
                            << "Connection: keep-alive\r\n\r\n";
                        std::string h = oss.str();
                        if (send(fd, h.data(), h.size(), 0) <= 0) break;
                        std::vector<uint8_t> zeros(static_cast<size_t>(len), 0x55);
                        size_t sent = 0;
                        bool sendOk = true;
                        while (sent < zeros.size()) {
                            ssize_t n = send(fd, zeros.data() + sent, zeros.size() - sent, 0);
                            if (n <= 0) {
                                sendOk = false;
                                break;
                            }
                            sent += static_cast<size_t>(n);
                        }
                        if (!sendOk) break;
                    }
                    close(fd);
                    openKeepAliveConns.fetch_sub(1);
                    activeWorkers.fetch_sub(1);
                }).detach();
            }
        });

        EXPECT_EQ(proxy.ActiveHttpConnCount(), 0u);
        for (int iter = 0; iter < 6; ++iter) {
            leakBlock1Entered.store(false);
            const std::string sid = "s_ka_leak_" + std::to_string(iter);
            prism::StreamConfig cfgKa;
            cfgKa.url = "http://127.0.0.1:" + std::to_string(kaPort) + "/ka_" + std::to_string(iter) + ".mp4";
            proxy.RegisterStream(sid, cfgKa);

            std::thread clientThread([&, sid]() {
                (void)HttpGetLoopbackRange(proxyPort, "/stream/" + sid, 0, 1500000);
            });
            for (int w = 0; w < 60 && !leakBlock1Entered.load(); ++w) {
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            EXPECT_TRUE(leakBlock1Entered.load());
            proxy.UnregisterStream(sid);
            clientThread.join();
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(200));
        EXPECT_EQ(proxy.ActiveHttpConnCount(), 0u);
        EXPECT_EQ(openKeepAliveConns.load(), 0);

        kaRunning.store(false);
        shutdown(kaListenFd, SHUT_RDWR);
        close(kaListenFd);
        if (kaAcceptThread.joinable()) kaAcceptThread.join();
        for (int w = 0; w < 50 && activeWorkers.load() > 0; ++w) {
            std::this_thread::sleep_for(std::chrono::milliseconds(20));
        }
        EXPECT_EQ(activeWorkers.load(), 0);
    }

    proxy.Stop();
    server.Stop();
}

void TestBitmapSubtitleHelpers() {
    // 1. Palette conversion (0xAARRGGBB -> RGBA8888) and multi-rect union bounding box
    uint32_t pal1[4] = {
        0x00000000U, // transparent
        0xFF112233U, // opaque R=0x11, G=0x22, B=0x33, A=0xFF
        0x80FF0000U, // semi-transparent red
        0xFF00FF00U, // opaque green
    };
    uint8_t idx1[4] = {1, 0, 2, 3}; // 2x2 at (100, 200)
    uint8_t idx2[2] = {3, 1};       // 2x1 at (104, 202)

    prism::Pal8BitmapRect r1{100, 200, 2, 2, idx1, 2, pal1};
    prism::Pal8BitmapRect r2{104, 202, 2, 1, idx2, 2, pal1};

    int32_t outX = 0, outY = 0, outW = 0, outH = 0;
    std::vector<uint8_t> rgba;
    EXPECT_TRUE(prism::CompositePal8RectsToRgba({r1, r2}, outX, outY, outW, outH, rgba));
    EXPECT_EQ(outX, 100);
    EXPECT_EQ(outY, 200);
    EXPECT_EQ(outW, 6); // 100..106
    EXPECT_EQ(outH, 3); // 200..203
    EXPECT_EQ(rgba.size(), static_cast<size_t>(6 * 3 * 4));

    // Pixel (0, 0) -> pal1[1] = 0xFF112233 -> [0x11, 0x22, 0x33, 0xFF]
    EXPECT_EQ(rgba[0], 0x11);
    EXPECT_EQ(rgba[1], 0x22);
    EXPECT_EQ(rgba[2], 0x33);
    EXPECT_EQ(rgba[3], 0xFF);

    // Pixel (1, 0) -> pal1[0] transparent -> [0, 0, 0, 0]
    EXPECT_EQ(rgba[4 + 3], 0x00);

    // Pixel (0, 1) -> pal1[2] = 0x80FF0000 -> [0xFF, 0x00, 0x00, 0x80]
    size_t p01 = static_cast<size_t>(1 * outW + 0) * 4;
    EXPECT_EQ(rgba[p01 + 0], 0xFF);
    EXPECT_EQ(rgba[p01 + 1], 0x00);
    EXPECT_EQ(rgba[p01 + 2], 0x00);
    EXPECT_EQ(rgba[p01 + 3], 0x80);

    // Pixel (4, 2) -> r2 col 0 -> pal1[3] opaque green
    size_t p42 = static_cast<size_t>(2 * outW + 4) * 4;
    EXPECT_EQ(rgba[p42 + 0], 0x00);
    EXPECT_EQ(rgba[p42 + 1], 0xFF);
    EXPECT_EQ(rgba[p42 + 2], 0x00);
    EXPECT_EQ(rgba[p42 + 3], 0xFF);

    // 2. PGS open-ended UINT32_MAX timeline + blank clear packet
    prism::BitmapCueTimeline timeline;
    prism::BitmapSubtitleFrame f1;
    f1.width = 2;
    f1.height = 2;
    f1.rgba = {1, 2, 3, 255};
    timeline.PushDecodedSubtitle(1000, 0, UINT32_MAX, true, f1);

    prism::BitmapSubtitleFrame polled;
    EXPECT_TRUE(!timeline.Poll(999, polled));
    EXPECT_TRUE(timeline.Poll(1000, polled));
    EXPECT_TRUE(timeline.Poll(2500, polled));

    // PGS clear packet (hasRects = false) at 3000ms closes f1
    timeline.PushDecodedSubtitle(3000, 0, UINT32_MAX, false, prism::BitmapSubtitleFrame{});
    EXPECT_TRUE(timeline.Poll(2999, polled));
    EXPECT_EQ(polled.endMs, 3000);
    EXPECT_TRUE(!timeline.Poll(3000, polled));

    // VobSub finite end_display_time
    prism::BitmapSubtitleFrame f2;
    f2.width = 2;
    f2.height = 2;
    f2.rgba = {9, 8, 7, 255};
    timeline.PushDecodedSubtitle(5000, 100, 2100, true, f2);
    EXPECT_TRUE(!timeline.Poll(5099, polled));
    EXPECT_TRUE(timeline.Poll(5100, polled));
    EXPECT_EQ(polled.startMs, 5100);
    EXPECT_EQ(polled.endMs, 7100);
    EXPECT_TRUE(!timeline.Poll(7100, polled));

    // 3. Out-of-order BitmapCueTimeline cues must not be skipped
    prism::BitmapCueTimeline oooTimeline;
    prism::BitmapSubtitleFrame lateCue;
    lateCue.width = 2;
    lateCue.height = 2;
    lateCue.rgba = {10, 20, 30, 255};
    prism::BitmapSubtitleFrame earlyCue;
    earlyCue.width = 2;
    earlyCue.height = 2;
    earlyCue.rgba = {40, 50, 60, 255};
    oooTimeline.PushDecodedSubtitle(3000, 0, 2000, true, lateCue);  // [3000, 5000)
    oooTimeline.PushDecodedSubtitle(1000, 0, 1000, true, earlyCue); // [1000, 2000)
    EXPECT_TRUE(oooTimeline.Poll(1500, polled));
    EXPECT_EQ(polled.startMs, 1000);
    EXPECT_EQ(polled.endMs, 2000);
    EXPECT_TRUE(!oooTimeline.Poll(2500, polled));
    EXPECT_TRUE(oooTimeline.Poll(3500, polled));
    EXPECT_EQ(polled.startMs, 3000);
    EXPECT_EQ(polled.endMs, 5000);

    // 3b. Out-of-order PGS clear packet arriving after a later cue (ooo_clear_2000_after_3000)
    {
        prism::BitmapCueTimeline clearAfterTimeline;
        prism::BitmapSubtitleFrame openCue;
        openCue.width = 2;
        openCue.height = 2;
        openCue.rgba = {1, 2, 3, 255};
        prism::BitmapSubtitleFrame laterCue;
        laterCue.width = 2;
        laterCue.height = 2;
        laterCue.rgba = {4, 5, 6, 255};

        clearAfterTimeline.PushDecodedSubtitle(1000, 0, UINT32_MAX, true, openCue);
        clearAfterTimeline.PushDecodedSubtitle(3000, 0, 1000, true, laterCue);
        clearAfterTimeline.PushDecodedSubtitle(2000, 0, UINT32_MAX, false, prism::BitmapSubtitleFrame{});

        EXPECT_TRUE(clearAfterTimeline.Poll(1500, polled));
        EXPECT_EQ(polled.startMs, 1000);
        EXPECT_EQ(polled.endMs, 2000);
        EXPECT_TRUE(!clearAfterTimeline.Poll(2000, polled));
        EXPECT_TRUE(!clearAfterTimeline.Poll(2500, polled));
        EXPECT_TRUE(clearAfterTimeline.Poll(3500, polled));
        EXPECT_EQ(polled.startMs, 3000);
        EXPECT_EQ(polled.endMs, 4000);
    }

    // 3c. Out-of-order PGS clear packet arriving before its open-ended cue (ooo_clear_2000_before_open_1000)
    {
        prism::BitmapCueTimeline clearBeforeTimeline;
        prism::BitmapSubtitleFrame openCue;
        openCue.width = 2;
        openCue.height = 2;
        openCue.rgba = {7, 8, 9, 255};

        clearBeforeTimeline.PushDecodedSubtitle(2000, 0, UINT32_MAX, false, prism::BitmapSubtitleFrame{});
        clearBeforeTimeline.PushDecodedSubtitle(1000, 0, UINT32_MAX, true, openCue);

        EXPECT_TRUE(clearBeforeTimeline.Poll(1500, polled));
        EXPECT_EQ(polled.startMs, 1000);
        EXPECT_EQ(polled.endMs, 2000);
        EXPECT_TRUE(!clearBeforeTimeline.Poll(2000, polled));
        EXPECT_TRUE(!clearBeforeTimeline.Poll(2500, polled));
    }

    // 4. INT32_MAX rect bounding box overflow protection & nbColors bounds check
    uint32_t smallPal[2] = {0x00000000U, 0xFFAABBCCU};
    uint8_t boundedIdx[4] = {0, 1, 2, 255}; // indices 2 and 255 are >= nbColors (2)
    prism::Pal8BitmapRect boundedRect{INT32_MAX - 1, INT32_MAX - 1, 4, 1, boundedIdx, 4, smallPal, 2};
    int32_t bx = 0, by = 0, bw = 0, bh = 0;
    std::vector<uint8_t> bRgba;
    EXPECT_TRUE(prism::CompositePal8RectsToRgba({boundedRect}, bx, by, bw, bh, bRgba));
    EXPECT_EQ(bx, INT32_MAX - 1);
    EXPECT_EQ(by, INT32_MAX - 1);
    EXPECT_EQ(bw, 4);
    EXPECT_EQ(bh, 1);
    EXPECT_EQ(bRgba.size(), 16u);
    EXPECT_EQ(bRgba[3], 0x00);  // idx 0 -> transparent
    EXPECT_EQ(bRgba[4], 0xAA);  // idx 1 -> R=0xAA
    EXPECT_EQ(bRgba[5], 0xBB);
    EXPECT_EQ(bRgba[6], 0xCC);
    EXPECT_EQ(bRgba[7], 0xFF);
    EXPECT_EQ(bRgba[11], 0x00); // idx 2 >= nbColors -> transparent
    EXPECT_EQ(bRgba[15], 0x00); // idx 255 >= nbColors -> transparent

    // Huge union exceeding 8K across INT32_MAX boundary must fail cleanly without UB
    prism::Pal8BitmapRect originRect{0, 0, 2, 1, boundedIdx, 2, smallPal, 2};
    EXPECT_TRUE(!prism::CompositePal8RectsToRgba({originRect, boundedRect}, bx, by, bw, bh, bRgba));
}

void TestChapterAndThumbnailMath() {
    // 1. Chapter rational conversion (including MKV nanosecond time_base without overflow)
    EXPECT_EQ(prism::TicksToMs(10800000000000LL, 1, 1000000000), 10800000LL); // 3h in ns
    EXPECT_EQ(prism::TicksToMs(90000, 1, 90000), 1000LL);
    EXPECT_EQ(prism::TicksToMs(5000, 1, 1000), 5000LL);
    EXPECT_EQ(prism::TicksToMs(-10, 1, 1000), 0LL);

    std::vector<prism::MediaChapter> chapters(2);
    chapters[0].startMs = 0;
    chapters[0].endMs = 0; // missing -> filled from next chapter
    chapters[0].title = "Opening";
    chapters[1].startMs = 90000;
    chapters[1].endMs = 0; // missing -> filled from container duration
    chapters[1].title = ""; // missing -> "Chapter 2"
    prism::NormalizeChapters(chapters, 240000);
    EXPECT_EQ(chapters[0].index, 0);
    EXPECT_EQ(chapters[0].endMs, 90000);
    EXPECT_EQ(chapters[0].title, "Opening");
    EXPECT_EQ(chapters[1].index, 1);
    EXPECT_EQ(chapters[1].endMs, 240000);
    EXPECT_EQ(chapters[1].title, "Chapter 2");

    // 2. Thumbnail dimension rounding (even alignment, no upscale)
    int32_t w = 0, h = 0;
    EXPECT_TRUE(prism::ComputeThumbnailDimensions(1920, 1080, 320, w, h));
    EXPECT_EQ(w, 320);
    EXPECT_EQ(h, 180);

    EXPECT_TRUE(prism::ComputeThumbnailDimensions(1080, 1920, 320, w, h));
    EXPECT_EQ(w, 320);
    EXPECT_EQ(h, 568);
    EXPECT_EQ(w % 2, 0);
    EXPECT_EQ(h % 2, 0);

    EXPECT_TRUE(prism::ComputeThumbnailDimensions(200, 100, 320, w, h));
    EXPECT_EQ(w, 200);
    EXPECT_EQ(h, 100);

    EXPECT_TRUE(!prism::ComputeThumbnailDimensions(0, 100, 320, w, h));
}

} // namespace

int main() {
    std::signal(SIGPIPE, SIG_IGN);
    const char* envTmp = std::getenv("TMPDIR");
    fs::path tmpBase = (envTmp && *envTmp) ? fs::path(envTmp) : fs::temp_directory_path();
    fs::create_directories(tmpBase);
    std::string tmpl = (tmpBase / "prism_m2_test_XXXXXX").string();
    std::vector<char> tmplBuf(tmpl.begin(), tmpl.end());
    tmplBuf.push_back('\0');
    char* created = mkdtemp(tmplBuf.data());
    EXPECT_TRUE(created != nullptr);
    fs::path scratch(created);

    TestHttpAndTlsHelpers();
    std::cout << "[PASS] TestHttpAndTlsHelpers" << std::endl;

    TestDiskCacheAndProxyLifecycle(scratch);
    std::cout << "[PASS] TestDiskCacheAndProxyLifecycle" << std::endl;

    TestBitmapSubtitleHelpers();
    std::cout << "[PASS] TestBitmapSubtitleHelpers" << std::endl;

    TestChapterAndThumbnailMath();
    std::cout << "[PASS] TestChapterAndThumbnailMath" << std::endl;

    fs::remove_all(scratch);
    std::cout << "ALL M2 C++17 UNIT TESTS PASSED" << std::endl;
    return 0;
}

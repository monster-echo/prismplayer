#pragma once

#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <cmath>
#include <csignal>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <functional>
#include <iostream>
#include <map>
#include <mutex>
#include <netinet/in.h>
#include <poll.h>
#include <sstream>
#include <stdexcept>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace prism_e2e {

enum class Tier {
    T1 = 1,
    T2 = 2,
    T3 = 3,
    T4 = 4
};

inline const char* TierName(Tier t) {
    switch (t) {
        case Tier::T1: return "T1";
        case Tier::T2: return "T2";
        case Tier::T3: return "T3";
        case Tier::T4: return "T4";
    }
    return "T?";
}

struct AssertionError : public std::runtime_error {
    AssertionError(const char* file, int line, const std::string& msg)
        : std::runtime_error(std::string(file) + ":" + std::to_string(line) + " " + msg) {}
};

struct TestCase {
    Tier tier;
    std::string name;
    std::function<void()> fn;
};

inline std::vector<TestCase>& GetTestRegistry() {
    static std::vector<TestCase> reg;
    return reg;
}

struct TestRegistrar {
    TestRegistrar(Tier tier, const char* name, std::function<void()> fn) {
        GetTestRegistry().push_back(TestCase{tier, name, std::move(fn)});
    }
};

#define E2E_CONCAT_INNER(a, b) a##b
#define E2E_CONCAT(a, b) E2E_CONCAT_INNER(a, b)

#define E2E_TEST(tier_val, test_name)                                                    \
    static void test_name();                                                             \
    static ::prism_e2e::TestRegistrar E2E_CONCAT(reg_, test_name)(                       \
        ::prism_e2e::Tier::tier_val, #test_name, test_name);                             \
    static void test_name()

#define E2E_FAIL(msg)                                                                    \
    throw ::prism_e2e::AssertionError(__FILE__, __LINE__, (msg))

#define E2E_ASSERT_TRUE(cond)                                                            \
    do {                                                                                 \
        if (!(cond)) {                                                                   \
            E2E_FAIL(std::string("Expected true: ") + #cond);                            \
        }                                                                                \
    } while (0)

#define E2E_ASSERT_FALSE(cond)                                                           \
    do {                                                                                 \
        if (cond) {                                                                      \
            E2E_FAIL(std::string("Expected false: ") + #cond);                           \
        }                                                                                \
    } while (0)

template <typename A, typename B>
inline std::string FormatMismatch(const char* exprA, const char* exprB, const A& a, const B& b) {
    std::ostringstream oss;
    oss << exprA << " (" << a << ") != " << exprB << " (" << b << ")";
    return oss.str();
}

#define E2E_ASSERT_EQ(a, b)                                                              \
    do {                                                                                 \
        auto _va = (a);                                                                  \
        auto _vb = (b);                                                                  \
        if (!(_va == _vb)) {                                                             \
            E2E_FAIL(::prism_e2e::FormatMismatch(#a, #b, _va, _vb));                     \
        }                                                                                \
    } while (0)

#define E2E_ASSERT_NE(a, b)                                                              \
    do {                                                                                 \
        auto _va = (a);                                                                  \
        auto _vb = (b);                                                                  \
        if (_va == _vb) {                                                                \
            std::ostringstream _oss;                                                     \
            _oss << "Expected " << #a << " != " << #b << " (both " << _va << ")";        \
            E2E_FAIL(_oss.str());                                                        \
        }                                                                                \
    } while (0)

#define E2E_ASSERT_GE(a, b)                                                              \
    do {                                                                                 \
        auto _va = (a);                                                                  \
        auto _vb = (b);                                                                  \
        if (!(_va >= _vb)) {                                                             \
            std::ostringstream _oss;                                                     \
            _oss << "Expected " << #a << " (" << _va << ") >= " << #b << " (" << _vb << ")"; \
            E2E_FAIL(_oss.str());                                                        \
        }                                                                                \
    } while (0)

#define E2E_ASSERT_LE(a, b)                                                              \
    do {                                                                                 \
        auto _va = (a);                                                                  \
        auto _vb = (b);                                                                  \
        if (!(_va <= _vb)) {                                                             \
            std::ostringstream _oss;                                                     \
            _oss << "Expected " << #a << " (" << _va << ") <= " << #b << " (" << _vb << ")"; \
            E2E_FAIL(_oss.str());                                                        \
        }                                                                                \
    } while (0)

#define E2E_ASSERT_NEAR(a, b, eps)                                                       \
    do {                                                                                 \
        double _va = static_cast<double>(a);                                             \
        double _vb = static_cast<double>(b);                                             \
        double _ve = static_cast<double>(eps);                                           \
        if (std::isnan(_va) || std::isnan(_vb) || std::fabs(_va - _vb) > _ve) {          \
            std::ostringstream _oss;                                                     \
            _oss << "Expected |" << #a << " (" << _va << ") - " << #b << " (" << _vb     \
                 << ")| <= " << _ve;                                                     \
            E2E_FAIL(_oss.str());                                                        \
        }                                                                                \
    } while (0)

inline int RunAllE2ETests(const char* suiteName) {
    std::signal(SIGPIPE, SIG_IGN);
    int total = 0;
    int passed = 0;
    int failed = 0;
    int tierCounts[5] = {0, 0, 0, 0, 0};

    std::cout << "=== Running E2E Suite: " << suiteName << " ===" << std::endl;
    for (const auto& tc : GetTestRegistry()) {
        ++total;
        tierCounts[static_cast<int>(tc.tier)]++;
        try {
            tc.fn();
            ++passed;
            std::cout << "[PASS] [" << TierName(tc.tier) << "] " << tc.name << std::endl;
        } catch (const std::exception& ex) {
            ++failed;
            std::cout << "[FAIL] [" << TierName(tc.tier) << "] " << tc.name
                      << " :: " << ex.what() << std::endl;
        } catch (...) {
            ++failed;
            std::cout << "[FAIL] [" << TierName(tc.tier) << "] " << tc.name
                      << " :: unknown exception" << std::endl;
        }
    }

    std::cout << "SUMMARY suite=" << suiteName
              << " total=" << total
              << " passed=" << passed
              << " failed=" << failed
              << " T1=" << tierCounts[1]
              << " T2=" << tierCounts[2]
              << " T3=" << tierCounts[3]
              << " T4=" << tierCounts[4]
              << std::endl;
    return (failed == 0 && total > 0) ? 0 : 1;
}

inline void RemoveDirRecursive(const std::string& path) {
    DIR* dir = opendir(path.c_str());
    if (!dir) {
        unlink(path.c_str());
        return;
    }
    struct dirent* ent = nullptr;
    while ((ent = readdir(dir)) != nullptr) {
        std::string name(ent->d_name);
        if (name == "." || name == "..") continue;
        std::string child = path + "/" + name;
        struct stat st{};
        if (lstat(child.c_str(), &st) == 0 && S_ISDIR(st.st_mode)) {
            RemoveDirRecursive(child);
        } else {
            unlink(child.c_str());
        }
    }
    closedir(dir);
    rmdir(path.c_str());
}

class TempDir {
public:
    explicit TempDir(const std::string& prefix = "prism_e2e_") {
        const char* envTmp = std::getenv("TMPDIR");
        std::string base = (envTmp && envTmp[0] != '\0') ? std::string(envTmp) : std::string("/tmp");
        while (base.size() > 1 && base.back() == '/') base.pop_back();
        std::string tmpl = base + "/" + prefix + "XXXXXX";
        std::vector<char> buf(tmpl.begin(), tmpl.end());
        buf.push_back('\0');
        char* res = mkdtemp(buf.data());
        if (!res) {
            throw std::runtime_error("mkdtemp failed");
        }
        path_ = res;
    }

    ~TempDir() {
        if (!path_.empty()) {
            RemoveDirRecursive(path_);
        }
    }

    TempDir(const TempDir&) = delete;
    TempDir& operator=(const TempDir&) = delete;

    const std::string& Path() const { return path_; }

private:
    std::string path_;
};

inline std::string ToLowerAscii(std::string s) {
    for (char& c : s) {
        if (c >= 'A' && c <= 'Z') c = static_cast<char>(c - 'A' + 'a');
    }
    return s;
}

inline std::string TrimAscii(const std::string& s) {
    size_t a = 0;
    while (a < s.size() && (s[a] == ' ' || s[a] == '\t' || s[a] == '\r' || s[a] == '\n')) ++a;
    size_t b = s.size();
    while (b > a && (s[b - 1] == ' ' || s[b - 1] == '\t' || s[b - 1] == '\r' || s[b - 1] == '\n')) --b;
    return s.substr(a, b - a);
}

struct HttpRequestInfo {
    std::string method;
    std::string target;
    std::map<std::string, std::string> headers;
    bool hasRange = false;
    int64_t rangeStart = 0;
    int64_t rangeEnd = -1;
};

struct HttpRouteResponse {
    int statusCode = 200;
    std::string statusText;
    std::string contentType = "application/octet-stream";
    std::string location;
    std::vector<uint8_t> body;
    int64_t overrideContentLength = -1;
    std::string contentRange;
    std::vector<std::pair<std::string, std::string>> extraHeaders;
    bool closeConnection = false;
    bool simulateAbruptClose = false;
    int delayMs = 0;
    size_t sendHeadOnlyBytes = 0; // if > 0 and simulateAbruptClose, send partial bytes then drop
};

inline bool SendAllFd(int fd, const void* data, size_t len) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, p + sent, len - sent, MSG_NOSIGNAL);
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

class LoopbackHttpServer {
public:
    using Handler = std::function<HttpRouteResponse(const HttpRequestInfo&)>;

    LoopbackHttpServer() = default;
    ~LoopbackHttpServer() { Stop(); }

    LoopbackHttpServer(const LoopbackHttpServer&) = delete;
    LoopbackHttpServer& operator=(const LoopbackHttpServer&) = delete;

    bool Start(Handler handler, bool ipv6 = false) {
        Stop();
        handler_ = std::move(handler);
        ipv6_ = ipv6;
        totalAccepted_.store(0);

        if (pipe(wakePipe_) < 0) {
            wakePipe_[0] = -1;
            wakePipe_[1] = -1;
            return false;
        }
        for (int i = 0; i < 2; ++i) {
            int flags = fcntl(wakePipe_[i], F_GETFL, 0);
            if (flags >= 0) fcntl(wakePipe_[i], F_SETFL, flags | O_NONBLOCK);
            int fdFlags = fcntl(wakePipe_[i], F_GETFD, 0);
            if (fdFlags >= 0) fcntl(wakePipe_[i], F_SETFD, fdFlags | FD_CLOEXEC);
        }

        int lfd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0);
        if (lfd < 0) {
            CloseWakePipe();
            return false;
        }

        int opt = 1;
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));

        if (ipv6) {
            int v6only = 1;
            setsockopt(lfd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
            sockaddr_in6 addr6{};
            addr6.sin6_family = AF_INET6;
            addr6.sin6_addr = in6addr_loopback;
            addr6.sin6_port = 0;
            if (bind(lfd, reinterpret_cast<sockaddr*>(&addr6), sizeof(addr6)) < 0 ||
                listen(lfd, 32) < 0) {
                close(lfd);
                CloseWakePipe();
                return false;
            }
            socklen_t len = sizeof(addr6);
            getsockname(lfd, reinterpret_cast<sockaddr*>(&addr6), &len);
            port_ = ntohs(addr6.sin6_port);
        } else {
            sockaddr_in addr4{};
            addr4.sin_family = AF_INET;
            addr4.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            addr4.sin_port = 0;
            if (bind(lfd, reinterpret_cast<sockaddr*>(&addr4), sizeof(addr4)) < 0 ||
                listen(lfd, 32) < 0) {
                close(lfd);
                CloseWakePipe();
                return false;
            }
            socklen_t len = sizeof(addr4);
            getsockname(lfd, reinterpret_cast<sockaddr*>(&addr4), &len);
            port_ = ntohs(addr4.sin_port);
        }

        listenFd_.store(lfd);
        running_.store(true);
        acceptThread_ = std::thread(&LoopbackHttpServer::AcceptLoop, this);
        return true;
    }

    void Stop() {
        if (!running_.exchange(false)) {
            int lfd = listenFd_.exchange(-1);
            if (lfd >= 0) close(lfd);
            CloseWakePipe();
            return;
        }
        if (wakePipe_[1] >= 0) {
            uint8_t b = 1;
            ssize_t wr = write(wakePipe_[1], &b, 1);
            (void)wr;
        }
        {
            std::lock_guard<std::mutex> lock(clientMutex_);
            for (int fd : activeClientFds_) {
                shutdown(fd, SHUT_RDWR);
            }
        }
        if (acceptThread_.joinable()) acceptThread_.join();
        int lfd = listenFd_.exchange(-1);
        if (lfd >= 0) {
            shutdown(lfd, SHUT_RDWR);
            close(lfd);
        }
        CloseWakePipe();
        std::vector<std::thread> workers;
        {
            std::lock_guard<std::mutex> lock(workerMutex_);
            workers.swap(workers_);
        }
        for (auto& t : workers) {
            if (t.joinable()) t.join();
        }
        port_ = 0;
    }

    int Port() const { return port_; }

    std::string BaseUrl() const {
        if (ipv6_) return "http://[::1]:" + std::to_string(port_);
        return "http://127.0.0.1:" + std::to_string(port_);
    }

    int AcceptCount() const { return totalAccepted_.load(); }
    int ActiveConnections() const { return activeConcurrent_.load(); }
    int PeakConcurrentConnections() const { return peakConcurrent_.load(); }
    int TotalRequests() const {
        std::lock_guard<std::mutex> lock(logMutex_);
        return static_cast<int>(requests_.size());
    }

    std::vector<HttpRequestInfo> Requests() const {
        std::lock_guard<std::mutex> lock(logMutex_);
        return requests_;
    }

    void ClearRequests() {
        std::lock_guard<std::mutex> lock(logMutex_);
        requests_.clear();
    }

    static HttpRouteResponse ServeBytesRange(const HttpRequestInfo& req,
                                             const std::vector<uint8_t>& fileData,
                                             const std::string& contentType = "video/mp4") {
        HttpRouteResponse resp;
        resp.contentType = contentType;
        int64_t total = static_cast<int64_t>(fileData.size());
        if (req.method == "HEAD") {
            resp.statusCode = 200;
            resp.overrideContentLength = total;
            return resp;
        }
        if (req.hasRange) {
            int64_t start = req.rangeStart;
            int64_t end = (req.rangeEnd >= 0 && req.rangeEnd < total) ? req.rangeEnd : (total - 1);
            if (start < 0 || start >= total || end < start) {
                resp.statusCode = 416;
                resp.contentRange = "bytes */" + std::to_string(total);
                return resp;
            }
            resp.statusCode = 206;
            resp.contentRange = "bytes " + std::to_string(start) + "-" + std::to_string(end) + "/" + std::to_string(total);
            resp.body.assign(fileData.begin() + start, fileData.begin() + end + 1);
            return resp;
        }
        resp.statusCode = 200;
        resp.body = fileData;
        return resp;
    }

private:
    void CloseWakePipe() {
        for (int i = 0; i < 2; ++i) {
            if (wakePipe_[i] >= 0) {
                close(wakePipe_[i]);
                wakePipe_[i] = -1;
            }
        }
    }

    void AcceptLoop() {
        while (running_.load()) {
            int lfd = listenFd_.load();
            if (lfd < 0) break;
            struct pollfd pfds[2] = {
                {lfd, POLLIN, 0},
                {wakePipe_[0], POLLIN, 0}
            };
            int nfds = (wakePipe_[0] >= 0) ? 2 : 1;
            int pr = poll(pfds, static_cast<nfds_t>(nfds), -1);
            if (pr < 0) {
                if (errno == EINTR) continue;
                break;
            }
            if (!running_.load() || (nfds == 2 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)))) {
                break;
            }
            if (!(pfds[0].revents & POLLIN)) continue;

            sockaddr_storage ss{};
            socklen_t slen = sizeof(ss);
            int fd = accept(lfd, reinterpret_cast<sockaddr*>(&ss), &slen);
            if (fd < 0) {
                if (!running_.load()) break;
                continue;
            }
            totalAccepted_.fetch_add(1);
            std::lock_guard<std::mutex> lock(workerMutex_);
            if (!running_.load()) {
                close(fd);
                break;
            }
            workers_.emplace_back(&LoopbackHttpServer::HandleConn, this, fd);
        }
    }

    void HandleConn(int fd) {
        {
            std::lock_guard<std::mutex> lock(clientMutex_);
            activeClientFds_.push_back(fd);
        }
        int cur = activeConcurrent_.fetch_add(1) + 1;
        int prevPeak = peakConcurrent_.load();
        while (cur > prevPeak && !peakConcurrent_.compare_exchange_weak(prevPeak, cur)) {}

        struct timeval tv{5, 0};
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));

        while (running_.load()) {
            std::string reqBuf;
            char tmp[2048];
            size_t headerEnd = std::string::npos;
            while (running_.load()) {
                ssize_t n = recv(fd, tmp, sizeof(tmp), 0);
                if (n <= 0) break;
                reqBuf.append(tmp, static_cast<size_t>(n));
                size_t pos = reqBuf.find("\r\n\r\n");
                if (pos != std::string::npos) {
                    headerEnd = pos + 4;
                    break;
                }
                if (reqBuf.size() > 32768) break;
            }
            if (headerEnd == std::string::npos) break;

            HttpRequestInfo req;
            std::istringstream iss(reqBuf.substr(0, headerEnd));
            std::string line;
            std::string version;
            if (std::getline(iss, line)) {
                std::istringstream rl(line);
                rl >> req.method >> req.target >> version;
            }
            while (std::getline(iss, line)) {
                line = TrimAscii(line);
                if (line.empty()) continue;
                size_t col = line.find(':');
                if (col != std::string::npos) {
                    std::string k = ToLowerAscii(TrimAscii(line.substr(0, col)));
                    std::string v = TrimAscii(line.substr(col + 1));
                    req.headers[k] = v;
                }
            }
            auto rit = req.headers.find("range");
            if (rit != req.headers.end() && rit->second.rfind("bytes=", 0) == 0) {
                req.hasRange = true;
                std::string spec = rit->second.substr(6);
                size_t dash = spec.find('-');
                if (dash != std::string::npos) {
                    std::string s1 = TrimAscii(spec.substr(0, dash));
                    std::string s2 = TrimAscii(spec.substr(dash + 1));
                    try {
                        if (!s1.empty()) req.rangeStart = std::stoll(s1);
                        if (!s2.empty()) req.rangeEnd = std::stoll(s2);
                    } catch (...) {}
                }
            }

            {
                std::lock_guard<std::mutex> lock(logMutex_);
                requests_.push_back(req);
            }

            HttpRouteResponse resp = handler_ ? handler_(req) : HttpRouteResponse{404, "Not Found", "text/plain", "", {}, -1, "", {}, true, false, 0, 0};
            if (resp.delayMs > 0) {
                std::this_thread::sleep_for(std::chrono::milliseconds(resp.delayMs));
            }
            if (resp.simulateAbruptClose && resp.sendHeadOnlyBytes == 0) {
                break;
            }

            std::string statusText = resp.statusText;
            if (statusText.empty()) {
                switch (resp.statusCode) {
                    case 200: statusText = "OK"; break;
                    case 206: statusText = "Partial Content"; break;
                    case 302: statusText = "Found"; break;
                    case 401: statusText = "Unauthorized"; break;
                    case 403: statusText = "Forbidden"; break;
                    case 404: statusText = "Not Found"; break;
                    case 405: statusText = "Method Not Allowed"; break;
                    case 416: statusText = "Range Not Satisfiable"; break;
                    case 500: statusText = "Internal Server Error"; break;
                    case 503: statusText = "Service Unavailable"; break;
                    default: statusText = "Status"; break;
                }
            }

            int64_t contentLen = (resp.overrideContentLength >= 0)
                                     ? resp.overrideContentLength
                                     : static_cast<int64_t>(resp.body.size());
            bool clientClose = false;
            auto cit = req.headers.find("connection");
            if (cit != req.headers.end() && ToLowerAscii(cit->second).find("close") != std::string::npos) {
                clientClose = true;
            }
            bool doClose = resp.closeConnection || clientClose;

            std::ostringstream hdr;
            hdr << "HTTP/1.1 " << resp.statusCode << " " << statusText << "\r\n"
                << "Accept-Ranges: bytes\r\n"
                << "Content-Type: " << resp.contentType << "\r\n"
                << "Content-Length: " << contentLen << "\r\n";
            if (!resp.location.empty()) hdr << "Location: " << resp.location << "\r\n";
            if (!resp.contentRange.empty()) hdr << "Content-Range: " << resp.contentRange << "\r\n";
            for (const auto& kv : resp.extraHeaders) {
                hdr << kv.first << ": " << kv.second << "\r\n";
            }
            hdr << "Connection: " << (doClose ? "close" : "keep-alive") << "\r\n\r\n";

            std::string hStr = hdr.str();
            if (!SendAllFd(fd, hStr.data(), hStr.size())) break;

            if (resp.simulateAbruptClose) {
                if (!resp.body.empty() && resp.sendHeadOnlyBytes > 0) {
                    size_t n = std::min(resp.sendHeadOnlyBytes, resp.body.size());
                    SendAllFd(fd, resp.body.data(), n);
                }
                break;
            }

            if (req.method != "HEAD" && !resp.body.empty()) {
                if (!SendAllFd(fd, resp.body.data(), resp.body.size())) break;
            }

            if (doClose) break;
        }

        activeConcurrent_.fetch_sub(1);
        {
            std::lock_guard<std::mutex> lock(clientMutex_);
            for (auto it = activeClientFds_.begin(); it != activeClientFds_.end(); ++it) {
                if (*it == fd) {
                    activeClientFds_.erase(it);
                    break;
                }
            }
        }
        close(fd);
    }

    Handler handler_;
    bool ipv6_ = false;
    std::atomic<int> listenFd_{-1};
    int wakePipe_[2]{-1, -1};
    int port_ = 0;
    std::atomic<bool> running_{false};
    std::atomic<int> totalAccepted_{0};
    std::atomic<int> activeConcurrent_{0};
    std::atomic<int> peakConcurrent_{0};
    std::thread acceptThread_;
    std::mutex workerMutex_;
    std::vector<std::thread> workers_;
    std::mutex clientMutex_;
    std::vector<int> activeClientFds_;
    mutable std::mutex logMutex_;
    std::vector<HttpRequestInfo> requests_;
};

struct HttpClientResponse {
    bool ok = false;
    int statusCode = 0;
    std::map<std::string, std::string> headers;
    std::vector<uint8_t> body;
};

inline HttpClientResponse HttpRawRequest(int port, const std::string& rawRequest) {
    HttpClientResponse res;
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return res;

    struct timeval tv{8, 0};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(static_cast<uint16_t>(port));

    if (connect(fd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) < 0) {
        close(fd);
        return res;
    }

    if (!SendAllFd(fd, rawRequest.data(), rawRequest.size())) {
        close(fd);
        return res;
    }

    std::vector<uint8_t> raw;
    uint8_t buf[16384];
    while (true) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        raw.insert(raw.end(), buf, buf + n);
    }
    close(fd);

    std::string rawStr(reinterpret_cast<const char*>(raw.data()), raw.size());
    size_t hdrEnd = rawStr.find("\r\n\r\n");
    if (hdrEnd == std::string::npos) return res;

    std::istringstream hiss(rawStr.substr(0, hdrEnd));
    std::string statusLine;
    if (std::getline(hiss, statusLine)) {
        std::istringstream sl(statusLine);
        std::string ver;
        sl >> ver >> res.statusCode;
    }
    std::string line;
    while (std::getline(hiss, line)) {
        line = TrimAscii(line);
        if (line.empty()) continue;
        size_t col = line.find(':');
        if (col != std::string::npos) {
            res.headers[ToLowerAscii(TrimAscii(line.substr(0, col)))] = TrimAscii(line.substr(col + 1));
        }
    }

    res.body.assign(raw.begin() + static_cast<ptrdiff_t>(hdrEnd + 4), raw.end());
    res.ok = (res.statusCode > 0);
    return res;
}

inline HttpClientResponse HttpLocalRequest(int port,
                                           const std::string& target,
                                           const std::string& rangeHeader = "",
                                           const std::string& method = "GET") {
    std::ostringstream req;
    req << method << " " << target << " HTTP/1.1\r\n"
        << "Host: 127.0.0.1:" << port << "\r\n";
    if (!rangeHeader.empty()) {
        req << "Range: " << rangeHeader << "\r\n";
    }
    req << "Connection: close\r\n\r\n";
    return HttpRawRequest(port, req.str());
}

inline std::vector<uint8_t> MakeDeterministicPayload(size_t sizeBytes, uint8_t seed = 0x5A) {
    std::vector<uint8_t> buf(sizeBytes);
    for (size_t i = 0; i < sizeBytes; ++i) {
        buf[i] = static_cast<uint8_t>(((i * 131U) ^ (i >> 8) ^ seed) & 0xFFU);
    }
    return buf;
}

} // namespace prism_e2e

#include "e2e_harness.h"
#include "smb2_client.h"

#include <algorithm>
#include <arpa/inet.h>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstring>
#include <errno.h>
#include <fcntl.h>
#include <fstream>
#include <netinet/in.h>
#include <poll.h>
#include <regex>
#include <set>
#include <sstream>
#include <string>
#include <sys/socket.h>
#include <thread>
#include <unistd.h>
#include <vector>

namespace {

using namespace prism;
using namespace prism_e2e;

// ============================================================================
// Helpers: Binary MPLS & ISO9660 Fixture Builders + Spec-Derived Parsers
// ============================================================================

inline void WriteBE16(std::vector<uint8_t>& buf, size_t off, uint16_t v) {
    buf[off] = static_cast<uint8_t>((v >> 8) & 0xFF);
    buf[off + 1] = static_cast<uint8_t>(v & 0xFF);
}

inline void WriteBE32(std::vector<uint8_t>& buf, size_t off, uint32_t v) {
    buf[off] = static_cast<uint8_t>((v >> 24) & 0xFF);
    buf[off + 1] = static_cast<uint8_t>((v >> 16) & 0xFF);
    buf[off + 2] = static_cast<uint8_t>((v >> 8) & 0xFF);
    buf[off + 3] = static_cast<uint8_t>(v & 0xFF);
}

inline uint16_t ReadBE16(const uint8_t* p) {
    return (static_cast<uint16_t>(p[0]) << 8) | static_cast<uint16_t>(p[1]);
}

inline uint32_t ReadBE32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) |
           (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) |
           static_cast<uint32_t>(p[3]);
}

inline void WriteLE16(std::vector<uint8_t>& buf, size_t off, uint16_t v) {
    buf[off] = static_cast<uint8_t>(v & 0xFF);
    buf[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
}

inline void WriteLE32(std::vector<uint8_t>& buf, size_t off, uint32_t v) {
    buf[off] = static_cast<uint8_t>(v & 0xFF);
    buf[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
    buf[off + 2] = static_cast<uint8_t>((v >> 16) & 0xFF);
    buf[off + 3] = static_cast<uint8_t>((v >> 24) & 0xFF);
}

inline uint16_t ReadLE16(const uint8_t* p) {
    return static_cast<uint16_t>(p[0]) | (static_cast<uint16_t>(p[1]) << 8);
}

inline uint32_t ReadLE32(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) |
           (static_cast<uint32_t>(p[1]) << 8) |
           (static_cast<uint32_t>(p[2]) << 16) |
           (static_cast<uint32_t>(p[3]) << 24);
}

struct MplsPlayItem {
    std::string clipName;
    uint32_t inTime45k = 0;
    uint32_t outTime45k = 0;
    int64_t durationMs = 0;
};

struct MplsPlaylist {
    bool ok = false;
    std::string name;
    std::string version;
    std::vector<MplsPlayItem> items;
    int64_t totalDurationMs = 0;
};

std::vector<uint8_t> BuildMplsFixture(const std::string& version,
                                      const std::vector<MplsPlayItem>& items) {
    const uint32_t playListStart = 64;
    const size_t itemBytes = 32; // >= 22 bytes PlayItem payload + 2 bytes length prefix
    const size_t totalSize = playListStart + 10 + items.size() * (2 + itemBytes);
    std::vector<uint8_t> buf(totalSize, 0);

    std::memcpy(buf.data(), "MPLS", 4);
    std::memcpy(buf.data() + 4, version.data(), std::min<size_t>(4, version.size()));
    WriteBE32(buf, 8, playListStart);

    // PlayList header
    WriteBE32(buf, playListStart, static_cast<uint32_t>(6 + items.size() * (2 + itemBytes)));
    WriteBE16(buf, playListStart + 6, static_cast<uint16_t>(items.size()));
    WriteBE16(buf, playListStart + 8, 0);

    size_t pos = playListStart + 10;
    for (const auto& item : items) {
        WriteBE16(buf, pos, static_cast<uint16_t>(itemBytes));
        std::string clip5 = item.clipName.substr(0, 5);
        while (clip5.size() < 5) clip5 = "0" + clip5;
        std::memcpy(buf.data() + pos + 2, clip5.data(), 5);
        std::memcpy(buf.data() + pos + 7, "M2TS", 4);
        WriteBE32(buf, pos + 14, item.inTime45k);
        WriteBE32(buf, pos + 18, item.outTime45k);
        pos += 2 + itemBytes;
    }
    return buf;
}

MplsPlaylist ParseMplsBytes(const std::vector<uint8_t>& buf, const std::string& name = "") {
    MplsPlaylist out;
    out.name = name;
    if (buf.size() < 58) return out;
    if (std::memcmp(buf.data(), "MPLS", 4) != 0) return out;
    std::string ver(reinterpret_cast<const char*>(buf.data() + 4), 4);
    if (ver != "0100" && ver != "0200" && ver != "0300") return out;
    out.version = ver;

    uint32_t plStart = ReadBE32(buf.data() + 8);
    if (static_cast<size_t>(plStart) + 10 > buf.size()) return out;

    uint16_t numItems = ReadBE16(buf.data() + plStart + 6);
    size_t pos = static_cast<size_t>(plStart) + 10;
    for (uint16_t i = 0; i < numItems; ++i) {
        if (pos + 2 > buf.size()) return MplsPlaylist{};
        uint16_t itemLen = ReadBE16(buf.data() + pos);
        if (itemLen < 20 || pos + 2 + itemLen > buf.size()) return MplsPlaylist{};
        const uint8_t* p = buf.data() + pos + 2;
        std::string clip(reinterpret_cast<const char*>(p), 5);
        uint32_t inT = ReadBE32(p + 12);
        uint32_t outT = ReadBE32(p + 16);
        int64_t durMs = (outT > inT) ? static_cast<int64_t>((outT - inT) / 45U) : 0;

        MplsPlayItem pi;
        pi.clipName = clip + ".m2ts";
        pi.inTime45k = inT;
        pi.outTime45k = outT;
        pi.durationMs = durMs;
        out.items.push_back(std::move(pi));
        out.totalDurationMs += durMs;
        pos += 2 + itemLen;
    }
    out.ok = true;
    return out;
}

struct IsoDirEntry {
    std::string name;
    bool isDir = false;
    uint32_t extentLba = 0;
    uint32_t dataLength = 0;
};

struct IsoPvdInfo {
    bool ok = false;
    std::string volumeId;
    uint16_t logicalBlockSize = 0;
    uint32_t rootExtentLba = 0;
    uint32_t rootDataLength = 0;
};

void AppendIsoDirRecord(std::vector<uint8_t>& sectorBuf,
                        size_t& cursor,
                        const std::string& id,
                        uint32_t lba,
                        uint32_t len,
                        bool isDir) {
    uint8_t recLen = static_cast<uint8_t>(33 + id.size() + ((id.size() % 2 == 0) ? 1 : 0));
    if (cursor + recLen > sectorBuf.size()) return;
    sectorBuf[cursor] = recLen;
    WriteLE32(sectorBuf, cursor + 2, lba);
    WriteBE32(sectorBuf, cursor + 6, lba);
    WriteLE32(sectorBuf, cursor + 10, len);
    WriteBE32(sectorBuf, cursor + 14, len);
    sectorBuf[cursor + 25] = isDir ? 0x02 : 0x00;
    sectorBuf[cursor + 32] = static_cast<uint8_t>(id.size());
    std::memcpy(sectorBuf.data() + cursor + 33, id.data(), id.size());
    cursor += recLen;
}

IsoPvdInfo ParseIsoPvd(const std::vector<uint8_t>& img) {
    IsoPvdInfo info;
    constexpr size_t pvdOff = 16 * 2048;
    if (img.size() < pvdOff + 2048) return info;
    const uint8_t* pvd = img.data() + pvdOff;
    if (pvd[0] != 0x01 || std::memcmp(pvd + 1, "CD001", 5) != 0 || pvd[6] != 0x01) {
        return info;
    }
    uint16_t blkSize = ReadLE16(pvd + 128);
    if (blkSize == 0 || (blkSize & (blkSize - 1)) != 0) return info;

    std::string vol(reinterpret_cast<const char*>(pvd + 40), 32);
    while (!vol.empty() && (vol.back() == ' ' || vol.back() == '\0')) vol.pop_back();

    const uint8_t* root = pvd + 156;
    if (root[0] < 34) return info;

    info.ok = true;
    info.volumeId = vol;
    info.logicalBlockSize = blkSize;
    info.rootExtentLba = ReadLE32(root + 2);
    info.rootDataLength = ReadLE32(root + 10);
    return info;
}

std::vector<IsoDirEntry> ReadIsoDirectory(const std::vector<uint8_t>& img,
                                          uint16_t blockSize,
                                          uint32_t lba,
                                          uint32_t len) {
    std::vector<IsoDirEntry> entries;
    size_t start = static_cast<size_t>(lba) * blockSize;
    size_t end = std::min(img.size(), start + len);
    size_t pos = start;
    while (pos < end) {
        uint8_t recLen = img[pos];
        if (recLen == 0) {
            size_t nextSec = ((pos / blockSize) + 1) * blockSize;
            if (nextSec >= end) break;
            pos = nextSec;
            continue;
        }
        if (pos + recLen > end || recLen < 34) break;
        uint8_t idLen = img[pos + 32];
        if (33 + idLen <= recLen) {
            std::string rawId(reinterpret_cast<const char*>(img.data() + pos + 33), idLen);
            if (!(idLen == 1 && (rawId[0] == '\x00' || rawId[0] == '\x01'))) {
                size_t semi = rawId.find(';');
                if (semi != std::string::npos) rawId = rawId.substr(0, semi);
                IsoDirEntry e;
                e.name = rawId;
                e.isDir = (img[pos + 25] & 0x02) != 0;
                e.extentLba = ReadLE32(img.data() + pos + 2);
                e.dataLength = ReadLE32(img.data() + pos + 10);
                entries.push_back(std::move(e));
            }
        }
        pos += recLen;
    }
    return entries;
}

// ============================================================================
// Helpers: Loopback Minimal SMB2 Server & File Reader
// ============================================================================

inline void PutU16Le(std::vector<uint8_t>& b, size_t off, uint16_t v) {
    b[off] = static_cast<uint8_t>(v & 0xFF);
    b[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
}

inline void PutU32Le(std::vector<uint8_t>& b, size_t off, uint32_t v) {
    b[off] = static_cast<uint8_t>(v & 0xFF);
    b[off + 1] = static_cast<uint8_t>((v >> 8) & 0xFF);
    b[off + 2] = static_cast<uint8_t>((v >> 16) & 0xFF);
    b[off + 3] = static_cast<uint8_t>((v >> 24) & 0xFF);
}

inline void PutU64Le(std::vector<uint8_t>& b, size_t off, uint64_t v) {
    for (int i = 0; i < 8; ++i) b[off + i] = static_cast<uint8_t>((v >> (8 * i)) & 0xFF);
}

std::vector<uint8_t> BuildSmb2Reply(uint16_t cmd, uint32_t status, uint64_t msgId,
                                    uint32_t treeId, uint64_t sessId,
                                    const std::vector<uint8_t>& body) {
    uint32_t smbLen = static_cast<uint32_t>(64 + body.size());
    std::vector<uint8_t> pkt(4 + smbLen, 0);
    pkt[0] = 0x00;
    pkt[1] = static_cast<uint8_t>((smbLen >> 16) & 0xFF);
    pkt[2] = static_cast<uint8_t>((smbLen >> 8) & 0xFF);
    pkt[3] = static_cast<uint8_t>(smbLen & 0xFF);

    pkt[4] = 0xFE; pkt[5] = 'S'; pkt[6] = 'M'; pkt[7] = 'B';
    PutU16Le(pkt, 4 + 4, 64);
    PutU32Le(pkt, 4 + 8, status);
    PutU16Le(pkt, 4 + 12, cmd);
    PutU16Le(pkt, 4 + 14, 32);
    PutU32Le(pkt, 4 + 16, 1); // SMB2_FLAGS_SERVER_TO_REDIR
    PutU64Le(pkt, 4 + 24, msgId);
    PutU32Le(pkt, 4 + 36, treeId);
    PutU64Le(pkt, 4 + 40, sessId);
    if (!body.empty()) {
        std::memcpy(pkt.data() + 68, body.data(), body.size());
    }
    return pkt;
}

bool RecvExactFd(int fd, uint8_t* dst, size_t n) {
    size_t got = 0;
    while (got < n) {
        ssize_t r = recv(fd, dst + got, n - got, 0);
        if (r <= 0) return false;
        got += static_cast<size_t>(r);
    }
    return true;
}

std::string ReadWholeFile(const std::string& path) {
    std::ifstream ifs(path);
    if (!ifs.is_open()) return "";
    std::ostringstream oss;
    oss << ifs.rdbuf();
    return oss.str();
}

std::string FindRepoRoot() {
    // Derive from __FILE__ (.../entry/src/main/cpp/tests/e2e/e2e_smb_disc_contract_test.cpp)
    std::string f(__FILE__);
    const std::string suffix = "/entry/src/main/cpp/tests/e2e/e2e_smb_disc_contract_test.cpp";
    size_t pos = f.rfind(suffix);
    if (pos != std::string::npos) {
        return f.substr(0, pos);
    }
    return ".";
}

class SmbLoopbackServerGuard {
public:
    SmbLoopbackServerGuard() = default;
    ~SmbLoopbackServerGuard() { Stop(); }

    SmbLoopbackServerGuard(const SmbLoopbackServerGuard&) = delete;
    SmbLoopbackServerGuard& operator=(const SmbLoopbackServerGuard&) = delete;

    bool Start() {
        Stop();
        stopping_.store(false);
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

        int lfd = socket(AF_INET, SOCK_STREAM, 0);
        if (lfd < 0) {
            CloseWakePipe();
            return false;
        }
        int opt = 1;
        setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
        sockaddr_in addr{};
        addr.sin_family = AF_INET;
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
        addr.sin_port = 0;
        if (bind(lfd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
            listen(lfd, 4) != 0) {
            close(lfd);
            CloseWakePipe();
            return false;
        }
        socklen_t len = sizeof(addr);
        getsockname(lfd, reinterpret_cast<sockaddr*>(&addr), &len);
        port_ = ntohs(addr.sin_port);
        listenFd_.store(lfd);
        return true;
    }

    template <typename Fn>
    void Launch(Fn&& fn) {
        srv_ = std::thread(std::forward<Fn>(fn));
    }

    int Port() const { return port_; }
    bool IsStopping() const { return stopping_.load(); }

    int AcceptOne(int timeoutMs = 3000) {
        auto deadline = std::chrono::steady_clock::now() + std::chrono::milliseconds(timeoutMs);
        while (!stopping_.load()) {
            int lfd = listenFd_.load();
            if (lfd < 0) return -1;
            auto now = std::chrono::steady_clock::now();
            if (now >= deadline) return -1;
            int remMs = static_cast<int>(
                std::chrono::duration_cast<std::chrono::milliseconds>(deadline - now).count());
            if (remMs < 1) remMs = 1;
            struct pollfd pfds[2] = {
                {lfd, POLLIN, 0},
                {wakePipe_[0], POLLIN, 0}
            };
            int nfds = (wakePipe_[0] >= 0) ? 2 : 1;
            int pr = poll(pfds, static_cast<nfds_t>(nfds), remMs);
            if (pr < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            if (pr == 0) return -1;
            if (stopping_.load() || (nfds == 2 && (pfds[1].revents & (POLLIN | POLLHUP | POLLERR)))) {
                return -1;
            }
            if (!(pfds[0].revents & POLLIN)) continue;
            int cfd = accept(lfd, nullptr, nullptr);
            if (cfd >= 0) {
                activeClientFd_.store(cfd);
                return cfd;
            }
        }
        return -1;
    }

    void CloseClient(int cfd) {
        if (cfd >= 0) {
            int expected = cfd;
            activeClientFd_.compare_exchange_strong(expected, -1);
            close(cfd);
        }
    }

    void Stop() {
        stopping_.store(true);
        if (wakePipe_[1] >= 0) {
            uint8_t b = 1;
            ssize_t wr = write(wakePipe_[1], &b, 1);
            (void)wr;
        }
        int cfd = activeClientFd_.load();
        if (cfd >= 0) {
            shutdown(cfd, SHUT_RDWR);
        }
        if (srv_.joinable()) {
            srv_.join();
        }
        int lfd = listenFd_.exchange(-1);
        if (lfd >= 0) {
            shutdown(lfd, SHUT_RDWR);
            close(lfd);
        }
        CloseWakePipe();
        port_ = 0;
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

    std::atomic<int> listenFd_{-1};
    int wakePipe_[2]{-1, -1};
    std::atomic<int> activeClientFd_{-1};
    std::atomic<bool> stopping_{false};
    std::thread srv_;
    int port_ = 0;
};

// ============================================================================
// Tier 1 & Tier 2: Smb2Session & ParseSmbUrl E2E Tests
// ============================================================================

E2E_TEST(T1, SmbUrl_StandardUserPassPortShareSubpath) {
    std::string host, share, rel, user, pass;
    int port = 0;
    bool ok = ParseSmbUrl("smb://alice:s3cr3t@192.168.1.10:1445/Media/Movies/film.mkv",
                          host, port, share, rel, user, pass);
    E2E_ASSERT_TRUE(ok);
    E2E_ASSERT_EQ(host, "192.168.1.10");
    E2E_ASSERT_EQ(port, 1445);
    E2E_ASSERT_EQ(share, "Media");
    E2E_ASSERT_EQ(rel, "/Movies/film.mkv");
    E2E_ASSERT_EQ(user, "alice");
    E2E_ASSERT_EQ(pass, "s3cr3t");
}

E2E_TEST(T1, SmbUrl_DefaultPort445AndShareOnly) {
    std::string host, share, rel, user, pass;
    int port = 0;
    bool ok = ParseSmbUrl("smb://nas.local/Public",
                          host, port, share, rel, user, pass);
    E2E_ASSERT_TRUE(ok);
    E2E_ASSERT_EQ(host, "nas.local");
    E2E_ASSERT_EQ(port, 445);
    E2E_ASSERT_EQ(share, "Public");
    E2E_ASSERT_EQ(rel, "/");
    E2E_ASSERT_EQ(user, "");
    E2E_ASSERT_EQ(pass, "");
}

E2E_TEST(T1, SmbUrl_Ipv6BracketedAndUpperCaseScheme) {
    std::string host, share, rel, user, pass;
    int port = 0;
    bool ok = ParseSmbUrl("SMB://bob@[fe80::1]:4450/share/dir/a.mp4",
                          host, port, share, rel, user, pass);
    E2E_ASSERT_TRUE(ok);
    E2E_ASSERT_EQ(host, "fe80::1");
    E2E_ASSERT_EQ(port, 4450);
    E2E_ASSERT_EQ(share, "share");
    E2E_ASSERT_EQ(rel, "/dir/a.mp4");
    E2E_ASSERT_EQ(user, "bob");
    E2E_ASSERT_EQ(pass, "");
}

E2E_TEST(T2, SmbUrl_SpacesSpecialCharsAndPasswordWithAtSign) {
    std::string host, share, rel, user, pass;
    int port = 0;
    bool ok = ParseSmbUrl("smb://user:p@ss:word@nas.lan/Share Name/My Movie (2025).mkv",
                          host, port, share, rel, user, pass);
    E2E_ASSERT_TRUE(ok);
    E2E_ASSERT_EQ(host, "nas.lan");
    E2E_ASSERT_EQ(port, 445);
    E2E_ASSERT_EQ(share, "Share Name");
    E2E_ASSERT_EQ(rel, "/My Movie (2025).mkv");
    E2E_ASSERT_EQ(user, "user");
    E2E_ASSERT_EQ(pass, "p@ss:word");
}

E2E_TEST(T2, SmbUrl_InvalidSchemesEmptyAndMalformedIpv6) {
    std::string host, share, rel, user, pass;
    int port = 0;
    E2E_ASSERT_FALSE(ParseSmbUrl("", host, port, share, rel, user, pass));
    E2E_ASSERT_FALSE(ParseSmbUrl("http://127.0.0.1/share/a.mp4", host, port, share, rel, user, pass));
    E2E_ASSERT_FALSE(ParseSmbUrl("smb://[::1/share/a.mp4", host, port, share, rel, user, pass));
    E2E_ASSERT_FALSE(ParseSmbUrl("smb:///share/a.mp4", host, port, share, rel, user, pass));
}

E2E_TEST(T2, Smb2Session_RejectsEmptyHostOrShareWithoutSocket) {
    Smb2Session session;
    std::string err;

    SmbConnectionConfig noHost;
    noHost.share = "Media";
    E2E_ASSERT_FALSE(session.Connect(noHost, err));
    E2E_ASSERT_FALSE(session.IsConnected());
    E2E_ASSERT_FALSE(err.empty());

    SmbConnectionConfig noShare;
    noShare.host = "127.0.0.1";
    E2E_ASSERT_FALSE(session.Connect(noShare, err));
    E2E_ASSERT_FALSE(session.IsConnected());
    E2E_ASSERT_FALSE(err.empty());
}

E2E_TEST(T2, Smb2Session_LoopbackTruncatedAndInvalidNegotiate) {
    SmbLoopbackServerGuard guard;
    E2E_ASSERT_TRUE(guard.Start());

    guard.Launch([&guard]() {
        // Conn 1: non-SMB2 magic
        int c1 = guard.AcceptOne();
        if (c1 >= 0) {
            uint8_t nb[4];
            if (RecvExactFd(c1, nb, 4)) {
                uint32_t plen = (uint32_t(nb[1]) << 16) | (uint32_t(nb[2]) << 8) | nb[3];
                std::vector<uint8_t> tmp(plen);
                RecvExactFd(c1, tmp.data(), plen);
            }
            uint8_t bad[4 + 64] = {0};
            bad[3] = 64;
            std::memcpy(bad + 4, "HTTP", 4);
            SendAllFd(c1, bad, sizeof(bad));
            guard.CloseClient(c1);
        }
        // Conn 2: truncated 10-byte packet then EOF
        int c2 = guard.AcceptOne();
        if (c2 >= 0) {
            uint8_t nb[4];
            if (RecvExactFd(c2, nb, 4)) {
                uint32_t plen = (uint32_t(nb[1]) << 16) | (uint32_t(nb[2]) << 8) | nb[3];
                std::vector<uint8_t> tmp(plen);
                RecvExactFd(c2, tmp.data(), plen);
            }
            uint8_t trunc[10] = {0, 0, 0, 64, 0xFE, 'S', 'M', 'B', 64, 0};
            SendAllFd(c2, trunc, sizeof(trunc));
            guard.CloseClient(c2);
        }
    });

    SmbConnectionConfig cfg;
    cfg.host = "127.0.0.1";
    cfg.port = guard.Port();
    cfg.share = "Media";

    Smb2Session s1;
    std::string err1;
    E2E_ASSERT_FALSE(s1.Connect(cfg, err1));
    E2E_ASSERT_FALSE(s1.IsConnected());
    E2E_ASSERT_FALSE(err1.empty());

    Smb2Session s2;
    std::string err2;
    E2E_ASSERT_FALSE(s2.Connect(cfg, err2));
    E2E_ASSERT_FALSE(s2.IsConnected());
    E2E_ASSERT_FALSE(err2.empty());

    guard.Stop();
}

E2E_TEST(T2, Smb2Session_LoopbackNegotiateErrorAndFullMockRead) {
    std::atomic<bool> sawValidNegotiate{false};
    // Include a binary SUP segment with NULs. The subtitle path must not
    // accidentally convert bytes to a C string or run a text decoder.
    const char segment[] = "PG\x00\x01\x5f\x90\x00\x00\x00\x00\x80\x00\x00";
    const std::string fileBytes = std::string(segment, sizeof(segment) - 1) + "PRISM_SMB2_LOOPBACK_PAYLOAD_OK";
    SmbLoopbackServerGuard guard;
    E2E_ASSERT_TRUE(guard.Start());

    guard.Launch([&guard, &sawValidNegotiate, fileBytes]() {
        // Conn 1: return STATUS_NOT_SUPPORTED (0xC00000BB) to NEGOTIATE
        int c1 = guard.AcceptOne();
        if (c1 >= 0) {
            uint8_t nb[4];
            if (RecvExactFd(c1, nb, 4)) {
                uint32_t plen = (uint32_t(nb[1]) << 16) | (uint32_t(nb[2]) << 8) | nb[3];
                std::vector<uint8_t> req(plen);
                if (RecvExactFd(c1, req.data(), plen) && plen >= 64 &&
                    req[0] == 0xFE && req[1] == 'S' && req[2] == 'M' && req[3] == 'B') {
                    sawValidNegotiate.store(true);
                }
                auto rep = BuildSmb2Reply(0x0000, 0xC00000BBU, 0, 0, 0, std::vector<uint8_t>(8, 0));
                SendAllFd(c1, rep.data(), rep.size());
            }
            guard.CloseClient(c1);
        }

        // Conn 2: full NEGOTIATE -> anonymous SESSION_SETUP -> TREE_CONNECT -> CREATE -> READ -> CLOSE -> TREE_DISCONNECT -> LOGOFF
        int c2 = guard.AcceptOne();
        if (c2 >= 0) {
            while (!guard.IsStopping()) {
                uint8_t nb[4];
                if (!RecvExactFd(c2, nb, 4)) break;
                uint32_t plen = (uint32_t(nb[1]) << 16) | (uint32_t(nb[2]) << 8) | nb[3];
                if (plen < 64) break;
                std::vector<uint8_t> req(plen);
                if (!RecvExactFd(c2, req.data(), plen)) break;
                uint16_t cmd = ReadLE16(req.data() + 12);
                uint64_t msgId = 0;
                for (int i = 0; i < 8; ++i) msgId |= uint64_t(req[24 + i]) << (8 * i);

                if (cmd == 0x0000) { // NEGOTIATE
                    std::vector<uint8_t> body(64, 0);
                    PutU16Le(body, 0, 65);
                    PutU32Le(body, 32, 1048576); // MaxReadSize
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0, 0, body);
                    SendAllFd(c2, rep.data(), rep.size());
                } else if (cmd == 0x0001) { // SESSION_SETUP (accept immediately)
                    std::vector<uint8_t> body(8, 0);
                    PutU16Le(body, 0, 9);
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0, 0x1122334455667788ULL, body);
                    SendAllFd(c2, rep.data(), rep.size());
                } else if (cmd == 0x0003) { // TREE_CONNECT
                    std::vector<uint8_t> body(16, 0);
                    PutU16Le(body, 0, 16);
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0x42, 0x1122334455667788ULL, body);
                    SendAllFd(c2, rep.data(), rep.size());
                } else if (cmd == 0x0005) { // CREATE
                    std::vector<uint8_t> body(88, 0);
                    PutU16Le(body, 0, 89);
                    PutU64Le(body, 48, fileBytes.size()); // EndOfFile
                    for (int i = 0; i < 16; ++i) body[64 + i] = static_cast<uint8_t>(0xA0 + i);
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0x42, 0x1122334455667788ULL, body);
                    SendAllFd(c2, rep.data(), rep.size());
                } else if (cmd == 0x0008) { // READ
                    std::vector<uint8_t> body(16 + fileBytes.size(), 0);
                    PutU16Le(body, 0, 17);
                    body[2] = 64 + 16; // DataOffset
                    PutU32Le(body, 4, static_cast<uint32_t>(fileBytes.size()));
                    std::memcpy(body.data() + 16, fileBytes.data(), fileBytes.size());
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0x42, 0x1122334455667788ULL, body);
                    SendAllFd(c2, rep.data(), rep.size());
                } else { // CLOSE / TREE_DISCONNECT / LOGOFF
                    std::vector<uint8_t> body(4, 0);
                    PutU16Le(body, 0, 4);
                    auto rep = BuildSmb2Reply(cmd, 0, msgId, 0x42, 0x1122334455667788ULL, body);
                    SendAllFd(c2, rep.data(), rep.size());
                    if (cmd == 0x0002) break;
                }
            }
            guard.CloseClient(c2);
        }
    });

    SmbConnectionConfig cfg;
    cfg.host = "127.0.0.1";
    cfg.port = guard.Port();
    cfg.share = "Bluray";

    Smb2Session sErr;
    std::string err;
    E2E_ASSERT_FALSE(sErr.Connect(cfg, err));
    E2E_ASSERT_TRUE(sawValidNegotiate.load());
    E2E_ASSERT_TRUE(err.find("0xC00000BB") != std::string::npos);

    Smb2Session sOk;
    E2E_ASSERT_TRUE(sOk.Connect(cfg, err));
    E2E_ASSERT_TRUE(sOk.IsConnected());
    uint8_t fid[16]{};
    int64_t fsize = 0;
    E2E_ASSERT_TRUE(sOk.OpenFile("/BDMV/PLAYLIST/00001.mpls", fid, fsize, err));
    E2E_ASSERT_EQ(fsize, static_cast<int64_t>(fileBytes.size()));
    std::vector<uint8_t> readBuf;
    E2E_ASSERT_TRUE(sOk.ReadFile(fid, 0, static_cast<uint32_t>(fileBytes.size()), readBuf, err));
    E2E_ASSERT_EQ(std::string(readBuf.begin(), readBuf.end()), fileBytes);
    sOk.CloseFile(fid);
    std::vector<uint8_t> subtitle;
    E2E_ASSERT_TRUE(sOk.ReadSmallFile("/Film.zh.sup", 128 * 1024 * 1024, subtitle, err));
    E2E_ASSERT_EQ(std::string(subtitle.begin(), subtitle.end()), fileBytes);
    sOk.Disconnect();
    E2E_ASSERT_FALSE(sOk.IsConnected());

    guard.Stop();
}

E2E_TEST(T2, Smb2Session_ShutdownInterruptsStalledNegotiateAndRefusedPort) {
    // Part 1: Server accepts connection, reads NEGOTIATE, then stalls without replying;
    // Smb2Session::ShutdownSocket() must interrupt Connect() well under the 12s SO_RCVTIMEO.
    std::atomic<bool> acceptedNegotiate{false};
    SmbLoopbackServerGuard guard;
    E2E_ASSERT_TRUE(guard.Start());

    guard.Launch([&guard, &acceptedNegotiate]() {
        int c = guard.AcceptOne();
        if (c >= 0) {
            uint8_t nb[4];
            if (RecvExactFd(c, nb, 4)) {
                uint32_t plen = (uint32_t(nb[1]) << 16) | (uint32_t(nb[2]) << 8) | nb[3];
                std::vector<uint8_t> req(plen);
                if (RecvExactFd(c, req.data(), plen)) {
                    acceptedNegotiate.store(true);
                }
            }
            for (int i = 0; i < 300 && !guard.IsStopping(); ++i) {
                std::this_thread::sleep_for(std::chrono::milliseconds(10));
            }
            guard.CloseClient(c);
        }
    });

    SmbConnectionConfig cfg;
    cfg.host = "127.0.0.1";
    cfg.port = guard.Port();
    cfg.share = "Media";

    Smb2Session session;
    std::string err;
    std::atomic<bool> connectReturned{false};
    std::atomic<bool> connectOk{true};
    auto t0 = std::chrono::steady_clock::now();
    std::thread clientThread([&]() {
        connectOk.store(session.Connect(cfg, err));
        connectReturned.store(true);
    });

    auto waitStart = std::chrono::steady_clock::now();
    while (!acceptedNegotiate.load() &&
           std::chrono::steady_clock::now() - waitStart < std::chrono::milliseconds(2000)) {
        std::this_thread::sleep_for(std::chrono::milliseconds(5));
    }
    E2E_ASSERT_TRUE(acceptedNegotiate.load());

    session.ShutdownSocket();
    clientThread.join();
    auto elapsedMs = std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now() - t0).count();

    E2E_ASSERT_TRUE(connectReturned.load());
    E2E_ASSERT_FALSE(connectOk.load());
    E2E_ASSERT_FALSE(session.IsConnected());
    E2E_ASSERT_FALSE(err.empty());
    E2E_ASSERT_LE(elapsedMs, static_cast<long long>(1500));
    guard.Stop();

    // Part 2: Unused closed loopback port fails immediately with connection error
    int probeFd = socket(AF_INET, SOCK_STREAM, 0);
    E2E_ASSERT_TRUE(probeFd >= 0);
    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    E2E_ASSERT_EQ(bind(probeFd, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)), 0);
    socklen_t len = sizeof(addr);
    getsockname(probeFd, reinterpret_cast<sockaddr*>(&addr), &len);
    int closedPort = ntohs(addr.sin_port);
    close(probeFd);

    SmbConnectionConfig refusedCfg;
    refusedCfg.host = "127.0.0.1";
    refusedCfg.port = closedPort;
    refusedCfg.share = "Media";

    Smb2Session sRefused;
    std::string errRefused;
    E2E_ASSERT_FALSE(sRefused.Connect(refusedCfg, errRefused));
    E2E_ASSERT_FALSE(sRefused.IsConnected());
    E2E_ASSERT_FALSE(errRefused.empty());
}

// ============================================================================
// Tier 1 & Tier 2: BDMV .mpls & ISO9660 Binary Fixture Tests
// ============================================================================

E2E_TEST(T1, BdmvMpls_ParseMpls0200SinglePlayItemDuration) {
    // 18000000 ticks at 45kHz = 400,000 ms (400 seconds)
    auto bytes = BuildMplsFixture("0200", {{"00001", 270000, 18270000, 0}});
    auto pl = ParseMplsBytes(bytes, "00001.mpls");
    E2E_ASSERT_TRUE(pl.ok);
    E2E_ASSERT_EQ(pl.version, "0200");
    E2E_ASSERT_EQ(pl.items.size(), static_cast<size_t>(1));
    E2E_ASSERT_EQ(pl.items[0].clipName, "00001.m2ts");
    E2E_ASSERT_EQ(pl.items[0].durationMs, 400000);
    E2E_ASSERT_EQ(pl.totalDurationMs, 400000);
}

E2E_TEST(T1, BdmvMpls_ParseMpls0100MultiPlayItemSumAndMainFeatureSelection) {
    auto trailerBytes = BuildMplsFixture("0100", {{"00000", 0, 120 * 45000U, 0}});
    auto mainBytes = BuildMplsFixture("0100", {
        {"00001", 45000U, (3601U * 45000U), 0},
        {"00002", 45000U, (3601U * 45000U), 0},
    });

    auto trailer = ParseMplsBytes(trailerBytes, "00000.mpls");
    auto mainPl = ParseMplsBytes(mainBytes, "00001.mpls");
    E2E_ASSERT_TRUE(trailer.ok);
    E2E_ASSERT_TRUE(mainPl.ok);
    E2E_ASSERT_EQ(trailer.totalDurationMs, 120000);
    E2E_ASSERT_EQ(mainPl.items.size(), static_cast<size_t>(2));
    E2E_ASSERT_EQ(mainPl.items[0].clipName, "00001.m2ts");
    E2E_ASSERT_EQ(mainPl.items[1].clipName, "00002.m2ts");
    E2E_ASSERT_EQ(mainPl.totalDurationMs, 7200000);

    std::vector<MplsPlaylist> all{trailer, mainPl};
    auto best = std::max_element(all.begin(), all.end(), [](const MplsPlaylist& a, const MplsPlaylist& b) {
        return a.totalDurationMs < b.totalDurationMs;
    });
    E2E_ASSERT_EQ(best->name, "00001.mpls");
}

E2E_TEST(T2, BdmvMpls_RejectInvalidMagicTruncatedAndInvertedTimestamps) {
    auto truncated = std::vector<uint8_t>(24, 0);
    E2E_ASSERT_FALSE(ParseMplsBytes(truncated).ok);

    auto badMagic = BuildMplsFixture("0200", {{"00001", 0, 90000, 0}});
    badMagic[0] = 'X';
    E2E_ASSERT_FALSE(ParseMplsBytes(badMagic).ok);

    auto badVer = BuildMplsFixture("9999", {{"00001", 0, 90000, 0}});
    E2E_ASSERT_FALSE(ParseMplsBytes(badVer).ok);

    auto inverted = BuildMplsFixture("0200", {{"00001", 500000, 100000, 0}});
    auto plInv = ParseMplsBytes(inverted);
    E2E_ASSERT_TRUE(plInv.ok);
    E2E_ASSERT_EQ(plInv.totalDurationMs, 0);
}

E2E_TEST(T1, Iso9660_ParsePvdVolumeIdBlockSizeAndRootDir) {
    constexpr size_t kSec = 2048;
    std::vector<uint8_t> img(20 * kSec, 0);

    // PVD at sector 16
    size_t pvd = 16 * kSec;
    img[pvd] = 0x01;
    std::memcpy(img.data() + pvd + 1, "CD001", 5);
    img[pvd + 6] = 0x01;
    std::string vol = "PRISM_BD_DISC";
    std::memset(img.data() + pvd + 40, ' ', 32);
    std::memcpy(img.data() + pvd + 40, vol.data(), vol.size());
    WriteLE32(img, pvd + 80, 20);
    WriteLE16(img, pvd + 128, 2048);

    // Root dir at sector 17
    img[pvd + 156] = 34;
    WriteLE32(img, pvd + 156 + 2, 17);
    WriteLE32(img, pvd + 156 + 10, 2048);
    img[pvd + 156 + 25] = 0x02;

    // Sector 17 contents: "." , "..", "BDMV" dir (LBA 18), "MOVIE.MP4;1" file (LBA 19, size 4096)
    size_t cur = 17 * kSec;
    AppendIsoDirRecord(img, cur, std::string("\x00", 1), 17, 2048, true);
    AppendIsoDirRecord(img, cur, std::string("\x01", 1), 17, 2048, true);
    AppendIsoDirRecord(img, cur, "BDMV", 18, 2048, true);
    AppendIsoDirRecord(img, cur, "MOVIE.MP4;1", 19, 4096, false);

    auto pvdInfo = ParseIsoPvd(img);
    E2E_ASSERT_TRUE(pvdInfo.ok);
    E2E_ASSERT_EQ(pvdInfo.volumeId, "PRISM_BD_DISC");
    E2E_ASSERT_EQ(pvdInfo.logicalBlockSize, 2048);
    E2E_ASSERT_EQ(pvdInfo.rootExtentLba, 17U);

    auto entries = ReadIsoDirectory(img, pvdInfo.logicalBlockSize, pvdInfo.rootExtentLba, pvdInfo.rootDataLength);
    E2E_ASSERT_EQ(entries.size(), static_cast<size_t>(2));
    E2E_ASSERT_EQ(entries[0].name, "BDMV");
    E2E_ASSERT_TRUE(entries[0].isDir);
    E2E_ASSERT_EQ(entries[0].extentLba, 18U);
    E2E_ASSERT_EQ(entries[1].name, "MOVIE.MP4");
    E2E_ASSERT_FALSE(entries[1].isDir);
    E2E_ASSERT_EQ(entries[1].extentLba, 19U);
    E2E_ASSERT_EQ(entries[1].dataLength, 4096U);
}

E2E_TEST(T2, Iso9660_RejectInvalidMagicAndZeroBlockSize) {
    std::vector<uint8_t> tooSmall(1024, 0);
    E2E_ASSERT_FALSE(ParseIsoPvd(tooSmall).ok);

    std::vector<uint8_t> badMagic(18 * 2048, 0);
    badMagic[16 * 2048] = 0x01;
    std::memcpy(badMagic.data() + 16 * 2048 + 1, "XXXXX", 5);
    WriteLE16(badMagic, 16 * 2048 + 128, 2048);
    E2E_ASSERT_FALSE(ParseIsoPvd(badMagic).ok);

    std::vector<uint8_t> zeroBlk(18 * 2048, 0);
    zeroBlk[16 * 2048] = 0x01;
    std::memcpy(zeroBlk.data() + 16 * 2048 + 1, "CD001", 5);
    zeroBlk[16 * 2048 + 6] = 0x01;
    WriteLE16(zeroBlk, 16 * 2048 + 128, 0);
    E2E_ASSERT_FALSE(ParseIsoPvd(zeroBlk).ok);
}

// ============================================================================
// Tier 1 & Tier 2: Source-Level N-API Contract Parity Tests
// ============================================================================

E2E_TEST(T1, NapiContract_IndexDtsExportsMatchNapiInit) {
    std::string root = FindRepoRoot();
    std::string dts = ReadWholeFile(root + "/entry/src/main/cpp/types/libprismplayer/Index.d.ts");
    std::string napi = ReadWholeFile(root + "/entry/src/main/cpp/napi_init.cpp");
    std::string rar = ReadWholeFile(root + "/entry/src/main/cpp/rar_archive.cpp");
    E2E_ASSERT_FALSE(dts.empty());
    E2E_ASSERT_FALSE(napi.empty());
    E2E_ASSERT_FALSE(rar.empty());

    // Extract every `export const <fn>:` or `export function <fn>(` from Index.d.ts
    std::regex dtsRe(R"(export\s+(?:const|function)\s+([A-Za-z0-9_]+)\s*[:(])");
    std::set<std::string> dtsExports;
    for (std::sregex_iterator it(dts.begin(), dts.end(), dtsRe), end; it != end; ++it) {
        dtsExports.insert((*it)[1].str());
    }
    E2E_ASSERT_GE(dtsExports.size(), static_cast<size_t>(43));

    // Extract every `{"<name>", nullptr,` and `DECLARE_NAPI_FUNCTION("<name>"` from napi_init.cpp and rar_archive.cpp
    std::regex napiRe("\\{\\s*\"([A-Za-z0-9_]+)\"\\s*,\\s*nullptr\\s*,");
    std::regex macroRe("DECLARE_NAPI_FUNCTION\\s*\\(\\s*\"([A-Za-z0-9_]+)\"");
    std::set<std::string> nativeExports;
    for (const std::string* src : {&napi, &rar}) {
        for (std::sregex_iterator it(src->begin(), src->end(), napiRe), end; it != end; ++it) {
            nativeExports.insert((*it)[1].str());
        }
        for (std::sregex_iterator it(src->begin(), src->end(), macroRe), end; it != end; ++it) {
            nativeExports.insert((*it)[1].str());
        }
    }

    const std::vector<std::string> baselineP0Exports = {
        "startStreamProxy", "stopStreamProxy", "clearProxyDiskCache", "registerProxyStream",
        "unregisterProxyStream", "getProxyStats", "getProxyCacheBitmap", "setHttpsFetchHandler",
        "resolveHttpsChunk", "createPlayer", "destroyPlayer", "bindSurface", "setUrlSource",
        "setFdSource", "preparePlayer", "playPlayer", "pausePlayer", "stopPlayer", "resetPlayer",
        "seekPlayer", "setPlayerRate", "setPlayerVolume", "selectPlayerTrack",
        "deselectPlayerTrack", "getPlayerTracks", "setPlayerEventCallback", "probeLocalMedia",
        "listDirectoryFd", "queryVideoDecoderCapability", "smbTestConnection",
        "smbListDirectory", "smbReadTextFile", "smbReadFileBytes", "rarExtractTo"
    };

    for (const auto& fn : baselineP0Exports) {
        if (dtsExports.find(fn) == dtsExports.end()) {
            E2E_FAIL("Baseline P0 export missing in Index.d.ts: " + fn);
        }
        if (nativeExports.find(fn) == nativeExports.end()) {
            E2E_FAIL("Baseline P0 export missing in napi_init.cpp/rar_archive.cpp: " + fn);
        }
    }

    // Strict bidirectional parity:
    // 1) Every native export in napi_init.cpp / rar_archive.cpp must be declared in Index.d.ts
    for (const auto& fn : nativeExports) {
        if (dtsExports.find(fn) == dtsExports.end()) {
            E2E_FAIL("Native N-API export missing declaration in Index.d.ts: " + fn);
        }
    }

    // 2) Every declared export in Index.d.ts must be registered in napi_init.cpp / rar_archive.cpp
    size_t pendingM2M4 = 0;
    std::string missingNative;
    for (const auto& fn : dtsExports) {
        if (nativeExports.find(fn) == nativeExports.end()) {
            ++pendingM2M4;
            if (!missingNative.empty()) missingNative += ", ";
            missingNative += fn;
        }
    }
    if (pendingM2M4 != 0) {
        E2E_FAIL("Index.d.ts exports missing native N-API registration: " + missingNative);
    }
    E2E_ASSERT_EQ(pendingM2M4, static_cast<size_t>(0));
    E2E_ASSERT_EQ(dtsExports.size(), nativeExports.size());
}

E2E_TEST(T1, NapiContract_MockExportsCoverCorePlayerAndProxySurface) {
    std::string root = FindRepoRoot();
    std::string dts = ReadWholeFile(root + "/entry/src/main/cpp/types/libprismplayer/Index.d.ts");
    std::string mock = ReadWholeFile(root + "/entry/src/mock/Libprismplayer.mock.ets");
    E2E_ASSERT_FALSE(dts.empty());
    E2E_ASSERT_FALSE(mock.empty());

    std::regex dtsRe(R"(export\s+(?:const|function)\s+([A-Za-z0-9_]+)\s*[:(])");
    std::set<std::string> dtsExports;
    for (std::sregex_iterator it(dts.begin(), dts.end(), dtsRe), end; it != end; ++it) {
        dtsExports.insert((*it)[1].str());
    }
    E2E_ASSERT_GE(dtsExports.size(), static_cast<size_t>(43));

    std::regex fnRe(R"(export\s+(?:async\s+)?function\s+([A-Za-z0-9_]+)\s*\()");
    std::set<std::string> mockFns;
    for (std::sregex_iterator it(mock.begin(), mock.end(), fnRe), end; it != end; ++it) {
        mockFns.insert((*it)[1].str());
    }

    size_t clsStart = mock.find("class MockPrismPlayerModule");
    E2E_ASSERT_TRUE(clsStart != std::string::npos);
    size_t clsEnd = mock.find('}', clsStart);
    E2E_ASSERT_TRUE(clsEnd != std::string::npos);
    std::string clsBody = mock.substr(clsStart, clsEnd - clsStart);

    std::regex propRe(R"(\b([A-Za-z0-9_]+)\s*=)");
    std::set<std::string> mockClassProps;
    for (std::sregex_iterator it(clsBody.begin(), clsBody.end(), propRe), end; it != end; ++it) {
        mockClassProps.insert((*it)[1].str());
    }

    for (const auto& fn : dtsExports) {
        if (mockFns.find(fn) == mockFns.end()) {
            E2E_FAIL("Index.d.ts export missing named function in Libprismplayer.mock.ets: " + fn);
        }
        if (mockClassProps.find(fn) == mockClassProps.end()) {
            E2E_FAIL("Index.d.ts export missing in MockPrismPlayerModule default class: " + fn);
        }
    }
}

E2E_TEST(T2, NapiContract_TypeScriptInterfacesHaveRequiredFields) {
    std::string root = FindRepoRoot();
    std::string dts = ReadWholeFile(root + "/entry/src/main/cpp/types/libprismplayer/Index.d.ts");
    E2E_ASSERT_FALSE(dts.empty());

    E2E_ASSERT_TRUE(dts.find("export interface ProxyStreamStats") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("bufferedAheadBytes: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("upstreamBytes: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("diskBytes: number;") != std::string::npos);

    E2E_ASSERT_TRUE(dts.find("export interface LocalMediaMeta") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("durationMs: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("artist: string;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("album: string;") != std::string::npos);

    E2E_ASSERT_TRUE(dts.find("export interface NativeTrackInfo") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("trackType: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("mimeType: string;") != std::string::npos);

    E2E_ASSERT_TRUE(dts.find("export interface MediaChapter") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("index: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("startMs: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("endMs: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("title: string;") != std::string::npos);

    E2E_ASSERT_TRUE(dts.find("export interface ScrubThumbnail") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("ok: boolean;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("width: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("height: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("rgba: ArrayBuffer;") != std::string::npos);

    E2E_ASSERT_TRUE(dts.find("export interface BitmapSubtitleFrame") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("x: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("y: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("canvasWidth: number;") != std::string::npos);
    E2E_ASSERT_TRUE(dts.find("canvasHeight: number;") != std::string::npos);
}

// ============================================================================
// Tier 3 & Tier 4: Cross-Feature SMB + Disc + ISO Workload Tests
// ============================================================================

E2E_TEST(T3, SmbPlusBdmv_SmbUrlRoutesToMplsPlaylist) {
    std::string host, share, rel, user, pass;
    int port = 0;
    E2E_ASSERT_TRUE(ParseSmbUrl(
        "smb://reader:pass@nas.home:445/Bluray/DunePart2/BDMV/PLAYLIST/00001.mpls",
        host, port, share, rel, user, pass));
    E2E_ASSERT_EQ(share, "Bluray");
    E2E_ASSERT_EQ(rel, "/DunePart2/BDMV/PLAYLIST/00001.mpls");

    auto bytes = BuildMplsFixture("0200", {{"00012", 0, 5400U * 45000U, 0}});
    auto pl = ParseMplsBytes(bytes, "00001.mpls");
    E2E_ASSERT_TRUE(pl.ok);
    size_t plPos = rel.rfind("/PLAYLIST/");
    E2E_ASSERT_TRUE(plPos != std::string::npos);
    std::string streamPath = rel.substr(0, plPos) + "/STREAM/" + pl.items[0].clipName;
    E2E_ASSERT_EQ(streamPath, "/DunePart2/BDMV/STREAM/00012.m2ts");
    E2E_ASSERT_EQ(pl.totalDurationMs, 5400000);
}

E2E_TEST(T4, DiscAndSmb_Tier4IsoBdmvDiscDiscoveryWorkload) {
    // Build a complete synthetic ISO9660 Blu-ray image layout:
    // Sector 16: PVD ("DUNE_BD_4K") -> Root LBA 17
    // Sector 17: Root dir -> BDMV dir (LBA 18)
    // Sector 18: BDMV dir -> INDEX.BDMV (LBA 19), PLAYLIST dir (LBA 20), STREAM dir (LBA 21)
    // Sector 20: PLAYLIST dir -> 00000.mpls (30s menu, LBA 22), 00001.mpls (5400s feature across 2 clips, LBA 23)
    // Sector 21: STREAM dir -> 00001.m2ts (LBA 24, 65536B), 00002.m2ts (LBA 56, 32768B)
    constexpr size_t kSec = 2048;
    std::vector<uint8_t> iso(75 * kSec, 0);

    // Sector 16: PVD
    size_t pvd = 16 * kSec;
    iso[pvd] = 0x01;
    std::memcpy(iso.data() + pvd + 1, "CD001", 5);
    iso[pvd + 6] = 0x01;
    std::memset(iso.data() + pvd + 40, ' ', 32);
    std::memcpy(iso.data() + pvd + 40, "DUNE_BD_4K", 10);
    WriteLE32(iso, pvd + 80, 75);
    WriteLE16(iso, pvd + 128, 2048);
    iso[pvd + 156] = 34;
    WriteLE32(iso, pvd + 156 + 2, 17);
    WriteLE32(iso, pvd + 156 + 10, 2048);
    iso[pvd + 156 + 25] = 0x02;

    // Sector 17: Root
    size_t c17 = 17 * kSec;
    AppendIsoDirRecord(iso, c17, "BDMV", 18, 2048, true);

    // Sector 18: BDMV
    size_t c18 = 18 * kSec;
    AppendIsoDirRecord(iso, c18, "INDEX.BDMV", 19, 128, false);
    AppendIsoDirRecord(iso, c18, "PLAYLIST", 20, 2048, true);
    AppendIsoDirRecord(iso, c18, "STREAM", 21, 2048, true);

    auto mplsMenu = BuildMplsFixture("0200", {{"00000", 0, 30U * 45000U, 0}});
    auto mplsMain = BuildMplsFixture("0200", {
        {"00001", 0, 2700U * 45000U, 0},
        {"00002", 0, 2700U * 45000U, 0},
    });
    std::memcpy(iso.data() + 22 * kSec, mplsMenu.data(), mplsMenu.size());
    std::memcpy(iso.data() + 23 * kSec, mplsMain.data(), mplsMain.size());

    // Sector 20: PLAYLIST
    size_t c20 = 20 * kSec;
    AppendIsoDirRecord(iso, c20, "00000.MPLS;1", 22, static_cast<uint32_t>(mplsMenu.size()), false);
    AppendIsoDirRecord(iso, c20, "00001.MPLS;1", 23, static_cast<uint32_t>(mplsMain.size()), false);

    // Sector 21: STREAM
    size_t c21 = 21 * kSec;
    AppendIsoDirRecord(iso, c21, "00001.M2TS;1", 24, 65536, false);
    AppendIsoDirRecord(iso, c21, "00002.M2TS;1", 56, 32768, false);

    // Step 1: Parse ISO PVD -> locate BDMV -> PLAYLIST & STREAM
    auto pvdInfo = ParseIsoPvd(iso);
    E2E_ASSERT_TRUE(pvdInfo.ok);
    E2E_ASSERT_EQ(pvdInfo.volumeId, "DUNE_BD_4K");

    auto rootEntries = ReadIsoDirectory(iso, pvdInfo.logicalBlockSize, pvdInfo.rootExtentLba, pvdInfo.rootDataLength);
    E2E_ASSERT_EQ(rootEntries.size(), static_cast<size_t>(1));
    E2E_ASSERT_EQ(rootEntries[0].name, "BDMV");

    auto bdmvEntries = ReadIsoDirectory(iso, pvdInfo.logicalBlockSize, rootEntries[0].extentLba, rootEntries[0].dataLength);
    uint32_t plLba = 0, plLen = 0, stLba = 0, stLen = 0;
    for (const auto& e : bdmvEntries) {
        if (e.name == "PLAYLIST") { plLba = e.extentLba; plLen = e.dataLength; }
        if (e.name == "STREAM") { stLba = e.extentLba; stLen = e.dataLength; }
    }
    E2E_ASSERT_TRUE(plLba > 0 && stLba > 0);

    // Step 2: Parse all .mpls playlists and select main feature
    auto plEntries = ReadIsoDirectory(iso, pvdInfo.logicalBlockSize, plLba, plLen);
    std::vector<MplsPlaylist> parsedPlaylists;
    for (const auto& pe : plEntries) {
        size_t off = static_cast<size_t>(pe.extentLba) * pvdInfo.logicalBlockSize;
        std::vector<uint8_t> bytes(iso.begin() + off, iso.begin() + off + pe.dataLength);
        auto parsed = ParseMplsBytes(bytes, pe.name);
        if (parsed.ok) parsedPlaylists.push_back(std::move(parsed));
    }
    E2E_ASSERT_EQ(parsedPlaylists.size(), static_cast<size_t>(2));

    auto mainFeature = *std::max_element(parsedPlaylists.begin(), parsedPlaylists.end(),
        [](const MplsPlaylist& a, const MplsPlaylist& b) {
            return a.totalDurationMs < b.totalDurationMs;
        });
    E2E_ASSERT_EQ(mainFeature.name, "00001.MPLS");
    E2E_ASSERT_EQ(mainFeature.totalDurationMs, 5400000);
    E2E_ASSERT_EQ(mainFeature.items.size(), static_cast<size_t>(2));

    // Step 3: Resolve each PlayItem clip to exact ISO byte extent
    auto streamEntries = ReadIsoDirectory(iso, pvdInfo.logicalBlockSize, stLba, stLen);
    uint32_t clip1Off = 0, clip2Off = 0;
    for (const auto& se : streamEntries) {
        if (se.name == "00001.M2TS") clip1Off = se.extentLba * pvdInfo.logicalBlockSize;
        if (se.name == "00002.M2TS") clip2Off = se.extentLba * pvdInfo.logicalBlockSize;
    }
    E2E_ASSERT_EQ(clip1Off, 24U * 2048U);
    E2E_ASSERT_EQ(clip2Off, 56U * 2048U);
}

} // namespace

int main() {
    return prism_e2e::RunAllE2ETests("e2e_smb_disc_contract_test");
}

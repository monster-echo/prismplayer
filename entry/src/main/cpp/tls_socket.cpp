#include "tls_socket.h"

#include <arpa/inet.h>
#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <dlfcn.h>
#include <mutex>
#include <poll.h>
#include <sys/stat.h>
#include <vector>

#ifdef __OHOS__
#include <hilog/log.h>
#undef LOG_TAG
#define LOG_TAG "PrismTlsSocket"
#define TLS_LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define TLS_LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define TLS_LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)
#else
#define TLS_LOGI(...) ((void)0)
#define TLS_LOGW(...) ((void)0)
#define TLS_LOGE(...) ((void)0)
#endif

namespace prism {

namespace {

// OpenSSL 3.x ABI types & constants (avoiding compile-time OpenSSL header dependency)
struct SSL_METHOD;
struct SSL_CTX;
struct SSL;
struct X509;
struct X509_VERIFY_PARAM;
struct OPENSSL_STACK;

constexpr long kSslCtrlMode = 33;
constexpr long kSslModeAutoRetry = 0x00000004L;
constexpr long kSslCtrlSetTlsextHostname = 55;
constexpr long kTlsextNametypeHostName = 0;

constexpr int kSslVerifyNone = 0x00;
constexpr int kSslVerifyPeer = 0x01;

constexpr int kSslErrorWantRead = 2;
constexpr int kSslErrorWantWrite = 3;
constexpr int kSslErrorSyscall = 5;
constexpr int kSslErrorZeroReturn = 6;

// HarmonyOS libnet_ssl.so ABI structs (from network/netstack/net_ssl/net_ssl_c_type.h)
enum NetStackCertType {
    kNetStackCertPem = 0,
    kNetStackCertDer = 1,
    kNetStackCertInvalid = 2,
};

struct NetStackCertBlob {
    NetStackCertType type;
    uint32_t size;
    uint8_t* data;
};

struct OpenSslFns {
    bool loaded = false;
    bool hasLocalCaStore = false;
    void* libCrypto = nullptr;
    void* libSsl = nullptr;
    void* libNetSsl = nullptr;

    SSL_CTX* verifyCtx = nullptr;
    SSL_CTX* insecureCtx = nullptr;

    // libssl.so.3
    const SSL_METHOD* (*TLS_client_method)() = nullptr;
    SSL_CTX* (*SSL_CTX_new)(const SSL_METHOD*) = nullptr;
    void (*SSL_CTX_free)(SSL_CTX*) = nullptr;
    long (*SSL_CTX_ctrl)(SSL_CTX*, int, long, void*) = nullptr;
    int (*SSL_CTX_set_default_verify_paths)(SSL_CTX*) = nullptr;
    int (*SSL_CTX_load_verify_locations)(SSL_CTX*, const char*, const char*) = nullptr;
    void (*SSL_CTX_set_verify)(SSL_CTX*, int, void*) = nullptr;
    SSL* (*SSL_new)(SSL_CTX*) = nullptr;
    void (*SSL_free)(SSL*) = nullptr;
    int (*SSL_set_fd)(SSL*, int) = nullptr;
    long (*SSL_ctrl)(SSL*, int, long, void*) = nullptr;
    int (*SSL_set1_host)(SSL*, const char*) = nullptr;
    X509_VERIFY_PARAM* (*SSL_get0_param)(SSL*) = nullptr;
    int (*SSL_connect)(SSL*) = nullptr;
    int (*SSL_read)(SSL*, void*, int) = nullptr;
    int (*SSL_write)(SSL*, const void*, int) = nullptr;
    int (*SSL_shutdown)(SSL*) = nullptr;
    int (*SSL_get_error)(const SSL*, int) = nullptr;
    long (*SSL_get_verify_result)(const SSL*) = nullptr;
    X509* (*SSL_get1_peer_certificate)(const SSL*) = nullptr;
    OPENSSL_STACK* (*SSL_get_peer_cert_chain)(const SSL*) = nullptr;

    // libcrypto.so.3
    unsigned long (*ERR_get_error)() = nullptr;
    void (*ERR_error_string_n)(unsigned long, char*, size_t) = nullptr;
    int (*X509_VERIFY_PARAM_set1_ip_asc)(X509_VERIFY_PARAM*, const char*) = nullptr;
    int (*X509_check_host)(X509*, const char*, size_t, unsigned int, char**) = nullptr;
    int (*X509_check_ip_asc)(X509*, const char*, unsigned int) = nullptr;
    int (*i2d_X509)(X509*, unsigned char**) = nullptr;
    int (*OPENSSL_sk_num)(const OPENSSL_STACK*) = nullptr;
    void* (*OPENSSL_sk_value)(const OPENSSL_STACK*, int) = nullptr;
    void (*X509_free)(X509*) = nullptr;
    void (*CRYPTO_free)(void*, const char*, int) = nullptr;

    // libnet_ssl.so (optional HarmonyOS system CA fallback)
    uint32_t (*OH_NetStack_CreateAndVerifySortedCertChain)(
        const NetStackCertBlob*, size_t, const NetStackCertBlob*, const char*,
        NetStackCertBlob**, size_t*) = nullptr;
    void (*OH_NetStack_FreeCertChain)(NetStackCertBlob*, size_t) = nullptr;
    uint32_t (*OH_NetStack_CertVerification)(const NetStackCertBlob*, const NetStackCertBlob*) = nullptr;
};

template <typename T>
bool LoadSym(void* handle, const char* name, T& outFn) {
    void* sym = dlsym(handle, name);
    if (!sym) sym = dlsym(RTLD_DEFAULT, name);
    if (!sym) return false;
    outFn = reinterpret_cast<T>(sym);
    return true;
}

bool FileExistsReadable(const char* path) {
    struct stat st{};
    if (stat(path, &st) != 0) return false;
    return S_ISREG(st.st_mode) && st.st_size > 0;
}

bool DirHasCaFiles(const char* path) {
    struct stat st{};
    if (stat(path, &st) != 0 || !S_ISDIR(st.st_mode)) return false;
    DIR* dir = opendir(path);
    if (!dir) return false;
    bool found = false;
    struct dirent* ent = nullptr;
    while ((ent = readdir(dir)) != nullptr) {
        if (ent->d_name[0] == '.') continue;
        found = true;
        break;
    }
    closedir(dir);
    return found;
}

std::string LastOpenSslError(const OpenSslFns& api) {
    if (!api.ERR_get_error || !api.ERR_error_string_n) return "openssl error";
    unsigned long err = api.ERR_get_error();
    if (err == 0) return "tls handshake/io failed";
    char buf[256] = {0};
    api.ERR_error_string_n(err, buf, sizeof(buf));
    return std::string(buf);
}

bool WaitForSocket(int fd, bool wantWrite, int timeoutMs) {
    struct pollfd pfd{};
    pfd.fd = fd;
    pfd.events = wantWrite ? POLLOUT : POLLIN;
    int rc = poll(&pfd, 1, timeoutMs);
    if (rc <= 0) return false;
    if (pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) {
        // Let SSL_read/SSL_write inspect socket error/EOF cleanly
        return true;
    }
    return true;
}

const OpenSslFns& GetOpenSsl() {
    static OpenSslFns api;
    static std::once_flag once;
    std::call_once(once, []() {
        api.libCrypto = dlopen("libcrypto.so.3", RTLD_NOW | RTLD_LOCAL);
        if (!api.libCrypto) api.libCrypto = dlopen("libcrypto.so", RTLD_NOW | RTLD_LOCAL);
        api.libSsl = dlopen("libssl.so.3", RTLD_NOW | RTLD_LOCAL);
        if (!api.libSsl) api.libSsl = dlopen("libssl.so", RTLD_NOW | RTLD_LOCAL);
        if (!api.libCrypto || !api.libSsl) {
            TLS_LOGW("OpenSSL dynamic libs unavailable (crypto=%{public}p ssl=%{public}p)",
                     api.libCrypto, api.libSsl);
            return;
        }

        bool ok = true;
        ok &= LoadSym(api.libSsl, "TLS_client_method", api.TLS_client_method);
        ok &= LoadSym(api.libSsl, "SSL_CTX_new", api.SSL_CTX_new);
        ok &= LoadSym(api.libSsl, "SSL_CTX_free", api.SSL_CTX_free);
        ok &= LoadSym(api.libSsl, "SSL_CTX_ctrl", api.SSL_CTX_ctrl);
        ok &= LoadSym(api.libSsl, "SSL_CTX_set_default_verify_paths", api.SSL_CTX_set_default_verify_paths);
        ok &= LoadSym(api.libSsl, "SSL_CTX_load_verify_locations", api.SSL_CTX_load_verify_locations);
        ok &= LoadSym(api.libSsl, "SSL_CTX_set_verify", api.SSL_CTX_set_verify);
        ok &= LoadSym(api.libSsl, "SSL_new", api.SSL_new);
        ok &= LoadSym(api.libSsl, "SSL_free", api.SSL_free);
        ok &= LoadSym(api.libSsl, "SSL_set_fd", api.SSL_set_fd);
        ok &= LoadSym(api.libSsl, "SSL_ctrl", api.SSL_ctrl);
        ok &= LoadSym(api.libSsl, "SSL_set1_host", api.SSL_set1_host);
        ok &= LoadSym(api.libSsl, "SSL_get0_param", api.SSL_get0_param);
        ok &= LoadSym(api.libSsl, "SSL_connect", api.SSL_connect);
        ok &= LoadSym(api.libSsl, "SSL_read", api.SSL_read);
        ok &= LoadSym(api.libSsl, "SSL_write", api.SSL_write);
        ok &= LoadSym(api.libSsl, "SSL_shutdown", api.SSL_shutdown);
        ok &= LoadSym(api.libSsl, "SSL_get_error", api.SSL_get_error);
        ok &= LoadSym(api.libSsl, "SSL_get_verify_result", api.SSL_get_verify_result);
        ok &= LoadSym(api.libSsl, "SSL_get1_peer_certificate", api.SSL_get1_peer_certificate);
        ok &= LoadSym(api.libSsl, "SSL_get_peer_cert_chain", api.SSL_get_peer_cert_chain);

        ok &= LoadSym(api.libCrypto, "ERR_get_error", api.ERR_get_error);
        ok &= LoadSym(api.libCrypto, "ERR_error_string_n", api.ERR_error_string_n);
        ok &= LoadSym(api.libCrypto, "X509_VERIFY_PARAM_set1_ip_asc", api.X509_VERIFY_PARAM_set1_ip_asc);
        ok &= LoadSym(api.libCrypto, "X509_check_host", api.X509_check_host);
        ok &= LoadSym(api.libCrypto, "X509_check_ip_asc", api.X509_check_ip_asc);
        ok &= LoadSym(api.libCrypto, "i2d_X509", api.i2d_X509);
        ok &= LoadSym(api.libCrypto, "OPENSSL_sk_num", api.OPENSSL_sk_num);
        ok &= LoadSym(api.libCrypto, "OPENSSL_sk_value", api.OPENSSL_sk_value);
        ok &= LoadSym(api.libCrypto, "X509_free", api.X509_free);
        ok &= LoadSym(api.libCrypto, "CRYPTO_free", api.CRYPTO_free);

        if (!ok) {
            TLS_LOGE("Failed to resolve required OpenSSL 3 symbols");
            return;
        }

        const SSL_METHOD* method = api.TLS_client_method();
        if (!method) return;

        api.insecureCtx = api.SSL_CTX_new(method);
        api.verifyCtx = api.SSL_CTX_new(method);
        if (!api.insecureCtx || !api.verifyCtx) {
            if (api.insecureCtx) api.SSL_CTX_free(api.insecureCtx);
            if (api.verifyCtx) api.SSL_CTX_free(api.verifyCtx);
            api.insecureCtx = nullptr;
            api.verifyCtx = nullptr;
            return;
        }

        api.SSL_CTX_ctrl(api.insecureCtx, static_cast<int>(kSslCtrlMode), kSslModeAutoRetry, nullptr);
        api.SSL_CTX_set_verify(api.insecureCtx, kSslVerifyNone, nullptr);

        api.SSL_CTX_ctrl(api.verifyCtx, static_cast<int>(kSslCtrlMode), kSslModeAutoRetry, nullptr);
        api.SSL_CTX_set_verify(api.verifyCtx, kSslVerifyPeer, nullptr);
        api.SSL_CTX_set_default_verify_paths(api.verifyCtx);

        // Probe OpenHarmony / Linux CA locations because ijkplayer's libcrypto.so.3
        // has a hardcoded CI build-time OPENSSLDIR.
        static const char* kCaFiles[] = {
            "/etc/ssl/certs/cacert.pem",
            "/etc/ssl/certs/ca-certificates.crt",
            "/system/etc/security/cacerts/cacert.pem",
        };
        static const char* kCaDirs[] = {
            "/system/etc/security/cacerts",
            "/etc/security/certificates",
            "/etc/ssl/certs",
        };
        for (const char* caFile : kCaFiles) {
            if (FileExistsReadable(caFile) &&
                api.SSL_CTX_load_verify_locations(api.verifyCtx, caFile, nullptr) == 1) {
                api.hasLocalCaStore = true;
            }
        }
        for (const char* caDir : kCaDirs) {
            if (DirHasCaFiles(caDir) &&
                api.SSL_CTX_load_verify_locations(api.verifyCtx, nullptr, caDir) == 1) {
                api.hasLocalCaStore = true;
            }
        }

        // Load libnet_ssl.so for HarmonyOS system preset CA fallback verification
        api.libNetSsl = dlopen("libnet_ssl.so", RTLD_NOW | RTLD_LOCAL);
        if (api.libNetSsl) {
            LoadSym(api.libNetSsl, "OH_NetStack_CreateAndVerifySortedCertChain",
                    api.OH_NetStack_CreateAndVerifySortedCertChain);
            LoadSym(api.libNetSsl, "OH_NetStack_FreeCertChain", api.OH_NetStack_FreeCertChain);
            LoadSym(api.libNetSsl, "OH_NetStack_CertVerification", api.OH_NetStack_CertVerification);
        }

        api.loaded = true;
        TLS_LOGI("OpenSSL 3 loaded; hasLocalCaStore=%{public}d hasNetSsl=%{public}d",
                 api.hasLocalCaStore ? 1 : 0,
                 (api.OH_NetStack_CreateAndVerifySortedCertChain || api.OH_NetStack_CertVerification) ? 1 : 0);
    });
    return api;
}

bool VerifyHostnameAndSystemCert(const OpenSslFns& api, SSL* ssl, const std::string& host, std::string& errOut) {
    X509* leaf = api.SSL_get1_peer_certificate(ssl);
    if (!leaf) {
        errOut = "peer provided no TLS certificate";
        return false;
    }

    int hostOk = 0;
    if (TlsSocket::IsIpLiteral(host)) {
        hostOk = api.X509_check_ip_asc(leaf, host.c_str(), 0);
    } else {
        hostOk = api.X509_check_host(leaf, host.c_str(), host.size(), 0, nullptr);
    }
    if (hostOk != 1) {
        api.X509_free(leaf);
        errOut = "TLS hostname verification failed for " + host;
        return false;
    }

    if (!api.OH_NetStack_CreateAndVerifySortedCertChain && !api.OH_NetStack_CertVerification) {
        api.X509_free(leaf);
        errOut = "no system CA store or libnet_ssl.so verifier available";
        return false;
    }

    struct OwnedDer {
        uint8_t* ptr = nullptr;
        uint32_t size = 0;
    };
    std::vector<OwnedDer> owned;
    auto pushX509 = [&](X509* x) {
        if (!x) return;
        unsigned char* der = nullptr;
        int len = api.i2d_X509(x, &der);
        if (len > 0 && der != nullptr) {
            owned.push_back(OwnedDer{der, static_cast<uint32_t>(len)});
        }
    };

    pushX509(leaf);
    OPENSSL_STACK* chain = api.SSL_get_peer_cert_chain(ssl);
    if (chain) {
        int n = api.OPENSSL_sk_num(chain);
        for (int i = 0; i < n; ++i) {
            X509* cert = static_cast<X509*>(api.OPENSSL_sk_value(chain, i));
            if (!cert) continue;
            // Avoid duplicating leaf if already index 0
            if (i == 0 && !owned.empty()) {
                unsigned char* tmp = nullptr;
                int tmpLen = api.i2d_X509(cert, &tmp);
                if (tmpLen > 0 && tmp != nullptr) {
                    bool same = (static_cast<uint32_t>(tmpLen) == owned[0].size &&
                                 std::memcmp(tmp, owned[0].ptr, owned[0].size) == 0);
                    api.CRYPTO_free(tmp, __FILE__, __LINE__);
                    if (same) continue;
                }
            }
            pushX509(cert);
        }
    }
    api.X509_free(leaf);

    if (owned.empty()) {
        errOut = "failed to serialize peer certificate to DER";
        return false;
    }

    std::vector<NetStackCertBlob> blobs;
    blobs.reserve(owned.size());
    for (const auto& d : owned) {
        blobs.push_back(NetStackCertBlob{kNetStackCertDer, d.size, d.ptr});
    }

    uint32_t rc = 1;
    if (api.OH_NetStack_CreateAndVerifySortedCertChain) {
        size_t sortedCount = 0;
        rc = api.OH_NetStack_CreateAndVerifySortedCertChain(
            blobs.data(), blobs.size(), nullptr, host.c_str(), nullptr, &sortedCount);
    } else if (api.OH_NetStack_CertVerification) {
        rc = api.OH_NetStack_CertVerification(&blobs[0], nullptr);
    }

    for (auto& d : owned) {
        api.CRYPTO_free(d.ptr, __FILE__, __LINE__);
    }

    if (rc != 0) {
        errOut = "system TLS cert chain verification failed code=" + std::to_string(rc);
        return false;
    }
    return true;
}

} // namespace

TlsSocket::~TlsSocket() {
    Close();
}

bool TlsSocket::IsAvailable() {
    return GetOpenSsl().loaded;
}

bool TlsSocket::IsIpLiteral(const std::string& host) {
    if (host.empty()) return false;
    struct in_addr v4{};
    if (inet_pton(AF_INET, host.c_str(), &v4) == 1) return true;
    struct in6_addr v6{};
    return inet_pton(AF_INET6, host.c_str(), &v6) == 1;
}

bool TlsSocket::Attach(int fd, const std::string& host, bool allowInsecure, std::string& errOut) {
    Close();
    const OpenSslFns& api = GetOpenSsl();
    if (!api.loaded) {
        errOut = "OpenSSL dynamic library unavailable";
        return false;
    }
    if (fd < 0) {
        errOut = "invalid socket fd";
        return false;
    }

    const bool useLocalCaVerify = (!allowInsecure && api.hasLocalCaStore);
    SSL_CTX* ctx = (allowInsecure || !api.hasLocalCaStore) ? api.insecureCtx : api.verifyCtx;
    SSL* ssl = api.SSL_new(ctx);
    if (!ssl) {
        errOut = LastOpenSslError(api);
        return false;
    }

    if (api.SSL_set_fd(ssl, fd) != 1) {
        errOut = LastOpenSslError(api);
        api.SSL_free(ssl);
        return false;
    }

    if (!host.empty() && !IsIpLiteral(host)) {
        api.SSL_ctrl(ssl, static_cast<int>(kSslCtrlSetTlsextHostname),
                     kTlsextNametypeHostName, const_cast<char*>(host.c_str()));
    }

    if (useLocalCaVerify) {
        if (IsIpLiteral(host)) {
            X509_VERIFY_PARAM* param = api.SSL_get0_param(ssl);
            if (!param || api.X509_VERIFY_PARAM_set1_ip_asc(param, host.c_str()) != 1) {
                errOut = "failed to configure TLS IP verification";
                api.SSL_free(ssl);
                return false;
            }
        } else {
            if (api.SSL_set1_host(ssl, host.c_str()) != 1) {
                errOut = "failed to configure TLS host verification";
                api.SSL_free(ssl);
                return false;
            }
        }
    }

    while (true) {
        int rc = api.SSL_connect(ssl);
        if (rc == 1) break;
        int err = api.SSL_get_error(ssl, rc);
        if (err == kSslErrorWantRead || err == kSslErrorWantWrite) {
            if (!WaitForSocket(fd, err == kSslErrorWantWrite, 8000)) {
                errOut = "TLS handshake timed out";
                api.SSL_free(ssl);
                return false;
            }
            continue;
        }
        errOut = LastOpenSslError(api);
        api.SSL_free(ssl);
        return false;
    }

    if (useLocalCaVerify) {
        long verifyRc = api.SSL_get_verify_result(ssl);
        if (verifyRc != 0) {
            errOut = "TLS certificate verify error=" + std::to_string(verifyRc);
            api.SSL_shutdown(ssl);
            api.SSL_free(ssl);
            return false;
        }
    } else if (!allowInsecure) {
        if (!VerifyHostnameAndSystemCert(api, ssl, host, errOut)) {
            api.SSL_shutdown(ssl);
            api.SSL_free(ssl);
            return false;
        }
    }

    ssl_ = ssl;
    fd_ = fd;
    connected_ = true;
    return true;
}

ssize_t TlsSocket::Send(const void* data, size_t len) {
    if (!ssl_ || !connected_) return -1;
    if (len == 0) return 0;
    const OpenSslFns& api = GetOpenSsl();
    SSL* ssl = static_cast<SSL*>(ssl_);
    while (true) {
        int n = api.SSL_write(ssl, data, static_cast<int>(len));
        if (n > 0) return n;
        int err = api.SSL_get_error(ssl, n);
        if (err == kSslErrorWantRead || err == kSslErrorWantWrite) {
            if (!WaitForSocket(fd_, err == kSslErrorWantWrite, 8000)) return -1;
            continue;
        }
        return -1;
    }
}

bool TlsSocket::SendAll(const void* data, size_t len) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = Send(p + sent, len - sent);
        if (n <= 0) return false;
        sent += static_cast<size_t>(n);
    }
    return true;
}

ssize_t TlsSocket::Recv(void* buf, size_t len) {
    if (!ssl_ || !connected_) return -1;
    if (len == 0) return 0;
    const OpenSslFns& api = GetOpenSsl();
    SSL* ssl = static_cast<SSL*>(ssl_);
    while (true) {
        int n = api.SSL_read(ssl, buf, static_cast<int>(len));
        if (n > 0) return n;
        int err = api.SSL_get_error(ssl, n);
        if (err == kSslErrorZeroReturn) return 0;
        if (err == kSslErrorWantRead || err == kSslErrorWantWrite) {
            if (!WaitForSocket(fd_, err == kSslErrorWantWrite, 8000)) return -1;
            continue;
        }
        if (err == kSslErrorSyscall && errno == EINTR) continue;
        return -1;
    }
}

void TlsSocket::Close() {
    if (!ssl_) return;
    const OpenSslFns& api = GetOpenSsl();
    SSL* ssl = static_cast<SSL*>(ssl_);
    if (connected_ && api.SSL_shutdown) {
        api.SSL_shutdown(ssl);
    }
    if (api.SSL_free) {
        api.SSL_free(ssl);
    }
    ssl_ = nullptr;
    fd_ = -1;
    connected_ = false;
}

} // namespace prism

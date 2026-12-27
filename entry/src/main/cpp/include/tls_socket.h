#pragma once

#include <cstddef>
#include <cstdint>
#include <string>
#include <sys/types.h>

namespace prism {

/**
 * Dynamic OpenSSL 3.4.3 (libssl.so.3 / libcrypto.so.3) TLS socket wrapper.
 * Does NOT own the underlying TCP file descriptor; caller (e.g. HttpConn) owns fd
 * and may call shutdown(fd, SHUT_RDWR) from another thread to unblock I/O.
 */
class TlsSocket {
public:
    TlsSocket() = default;
    ~TlsSocket();

    TlsSocket(const TlsSocket&) = delete;
    TlsSocket& operator=(const TlsSocket&) = delete;

    /** Returns true if libssl.so.3 & libcrypto.so.3 symbols loaded cleanly. */
    static bool IsAvailable();

    /** Returns true if host is an IPv4 or IPv6 numeric address literal. */
    static bool IsIpLiteral(const std::string& host);

    /**
     * Attaches TLS to an already-connected TCP socket fd.
     * Performs SNI setup, TLS handshake, and certificate + hostname verification
     * (unless allowInsecure is true).
     */
    bool Attach(int fd, const std::string& host, bool allowInsecure, std::string& errOut);

    ssize_t Send(const void* data, size_t len);
    bool SendAll(const void* data, size_t len);
    ssize_t Recv(void* buf, size_t len);

    void Close();
    bool IsConnected() const { return ssl_ != nullptr && connected_; }

private:
    void* ssl_ = nullptr; // opaque SSL*
    int fd_ = -1;
    bool connected_ = false;
};

} // namespace prism

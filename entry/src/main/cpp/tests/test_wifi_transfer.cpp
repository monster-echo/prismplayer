#include "wifi_transfer_server.h"

#include <arpa/inet.h>
#include <cassert>
#include <cstdio>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <netinet/in.h>
#include <string>
#include <sys/socket.h>
#include <unistd.h>
#include <vector>

namespace fs = std::filesystem;

namespace {

std::string SendRawHttp(int port, const std::string& req) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    assert(fd >= 0);

    struct sockaddr_in addr;
    std::memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(static_cast<uint16_t>(port));
    inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

    int rc = connect(fd, reinterpret_cast<struct sockaddr*>(&addr), sizeof(addr));
    assert(rc == 0);

    size_t sent = 0;
    while (sent < req.size()) {
        ssize_t n = send(fd, req.data() + sent, req.size() - sent, 0);
        assert(n > 0);
        sent += static_cast<size_t>(n);
    }

    std::string resp;
    char buf[4096];
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        resp.append(buf, static_cast<size_t>(n));
    }
    close(fd);
    return resp;
}

void TestSanitizeAndDecode() {
    assert(prism::WifiTransferServer::UrlDecode("%E7%AC%AC%E4%B8%80%E8%AF%BE+01.mp4") == "第一课 01.mp4");
    assert(prism::WifiTransferServer::SanitizeFileName("../../etc/passwd") == "passwd");
    assert(prism::WifiTransferServer::SanitizeFileName(".hidden") == "hidden");
    assert(prism::WifiTransferServer::SanitizeFileName("...") == "");
    assert(prism::WifiTransferServer::SanitizeFileName("a:b*c?d.mkv") == "a_b_c_d.mkv");
    std::cout << "[PASS] TestSanitizeAndDecode\n";
}

void TestServerLifecycleAndEndpoints() {
    fs::path tmpDir = fs::temp_directory_path() / "prism_wifi_transfer_test";
    fs::remove_all(tmpDir);

    auto& srv = prism::WifiTransferServer::Instance();
    int32_t port = srv.Start(tmpDir.string(), 18088);
    assert(port >= 18088);

    auto st0 = srv.GetStatus();
    assert(st0.running);
    assert(st0.port == port);

    // 1) GET / serves Chinese upload page
    std::string idxResp = SendRawHttp(port, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    assert(idxResp.find("HTTP/1.1 200 OK") == 0);
    assert(idxResp.find("Wi-Fi 传片") != std::string::npos);

    // 2) POST /api/upload with UTF-8 Chinese filename and 512 KB payload
    std::string payload(512 * 1024, 'A');
    for (size_t i = 0; i < payload.size(); i += 1024) payload[i] = static_cast<char>('0' + (i / 1024) % 10);
    std::string req1 =
        "POST /api/upload?name=%E6%B5%8B%E8%AF%95%E7%BD%91%E8%AF%BE.mp4 HTTP/1.1\r\n"
        "Host: localhost\r\n"
        "Content-Type: application/octet-stream\r\n"
        "Content-Length: " + std::to_string(payload.size()) + "\r\n"
        "Connection: close\r\n\r\n" + payload;
    std::string upResp1 = SendRawHttp(port, req1);
    assert(upResp1.find("HTTP/1.1 200 OK") == 0);
    assert(upResp1.find("\"ok\":true") != std::string::npos);

    fs::path uploadedPath = tmpDir / "测试网课.mp4";
    assert(fs::exists(uploadedPath));
    assert(fs::file_size(uploadedPath) == payload.size());

    // 3) Duplicate upload auto-renames to "测试网课 (1).mp4"
    std::string req2 =
        "POST /api/upload?name=%E6%B5%8B%E8%AF%95%E7%BD%91%E8%AF%BE.mp4 HTTP/1.1\r\n"
        "Host: localhost\r\n"
        "Content-Length: 5\r\n"
        "Connection: close\r\n\r\nhello";
    std::string upResp2 = SendRawHttp(port, req2);
    assert(upResp2.find("HTTP/1.1 200 OK") == 0);
    assert(upResp2.find("测试网课 (1).mp4") != std::string::npos);
    assert(fs::exists(tmpDir / "测试网课 (1).mp4"));

    // 4) GET /api/files lists both files
    std::string listResp = SendRawHttp(port, "GET /api/files HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    assert(listResp.find("HTTP/1.1 200 OK") == 0);
    assert(listResp.find("测试网课.mp4") != std::string::npos);
    assert(listResp.find("测试网课 (1).mp4") != std::string::npos);

    // 5) Path traversal DELETE must be rejected (400)
    std::string badDel = SendRawHttp(
        port,
        "DELETE /api/files?name=..%2F..%2Fetc%2Fpasswd HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    assert(badDel.find("HTTP/1.1 400 Bad Request") == 0);

    // 6) Valid DELETE removes the file
    std::string okDel = SendRawHttp(
        port,
        "DELETE /api/files?name=%E6%B5%8B%E8%AF%95%E7%BD%91%E8%AF%BE.mp4 HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n");
    assert(okDel.find("HTTP/1.1 200 OK") == 0);
    assert(!fs::exists(uploadedPath));

    auto st1 = srv.GetStatus();
    assert(st1.uploadedCount == 2);
    assert(st1.lastCompletedFile == "测试网课 (1).mp4");

    srv.Stop();
    assert(!srv.GetStatus().running);
    fs::remove_all(tmpDir);
    std::cout << "[PASS] TestServerLifecycleAndEndpoints\n";
}

} // namespace

int main() {
    TestSanitizeAndDecode();
    TestServerLifecycleAndEndpoints();
    std::cout << "ALL WIFI TRANSFER TESTS PASSED\n";
    return 0;
}

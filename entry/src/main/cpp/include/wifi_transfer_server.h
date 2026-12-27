#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace prism {

struct WifiTransferStatus {
    bool running = false;
    int32_t port = 0;
    uint64_t revision = 0;
    uint32_t uploadedCount = 0;
    std::string activeFile;
    int64_t activeReceivedBytes = 0;
    int64_t activeTotalBytes = 0;
    std::string lastCompletedFile;
};

struct WifiUploadedFile {
    std::string name;
    int64_t size = 0;
    int64_t modifiedMs = 0;
};

/**
 * Lightweight, zero-bloat LAN HTTP file-upload server for Wi-Fi Transfer.
 * Streams multi-GB videos/courses/subtitles directly to `<uploadDir>/<safeName>.part`
 * using fixed 64 KB buffers and atomically renames on completion.
 * Only runs while the user has the Wi-Fi Transfer screen open.
 */
class WifiTransferServer {
public:
    static WifiTransferServer& Instance();

    /** Starts listening on `0.0.0.0` (preferredPort..preferredPort+20). Returns bound port, or 0 on error. */
    int32_t Start(const std::string& uploadDir, int32_t preferredPort = 8088);

    /** Stops accepting new connections and waits for the accept loop to exit cleanly. */
    void Stop();

    /** Thread-safe snapshot of current server & upload progress state. */
    WifiTransferStatus GetStatus() const;

    /** Sanitizes a user-supplied filename to a single safe path segment (no /, \, .., or control chars). */
    static std::string SanitizeFileName(const std::string& raw);

    /** Decodes percent-encoded UTF-8 query values (supports %XX and '+'). */
    static std::string UrlDecode(const std::string& encoded);

private:
    WifiTransferServer() = default;
    ~WifiTransferServer();
    WifiTransferServer(const WifiTransferServer&) = delete;
    WifiTransferServer& operator=(const WifiTransferServer&) = delete;

    void AcceptLoop();
    void HandleClient(int clientFd);

    void ServeIndexPage(int clientFd);
    void ServeFileList(int clientFd);
    void HandleUpload(int clientFd, const std::string& query, int64_t contentLength,
                      bool expectContinue, const std::string& initialBody);
    void HandleDelete(int clientFd, const std::string& query);
    void SendResponse(int clientFd, int statusCode, const char* statusText,
                      const char* contentType, const std::string& body);

    std::vector<WifiUploadedFile> ListFilesLocked(const std::string& dir) const;
    std::string ResolveUniqueName(const std::string& dir, const std::string& safeName) const;

    mutable std::mutex stateMutex_;
    std::string uploadDir_;
    int listenFd_ = -1;
    std::atomic<bool> running_{false};
    std::atomic<int32_t> port_{0};
    std::atomic<uint64_t> revision_{0};
    std::atomic<uint32_t> uploadedCount_{0};
    std::atomic<int64_t> activeReceivedBytes_{0};
    std::atomic<int64_t> activeTotalBytes_{0};
    std::string activeFile_;
    std::string lastCompletedFile_;
    std::thread acceptThread_;
};

} // namespace prism

#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <unordered_map>
#include <vector>

namespace prism {

struct BitmapSubtitleFrame {
    int64_t startMs = 0;
    int64_t endMs = 0;
    int32_t x = 0;
    int32_t y = 0;
    int32_t width = 0;
    int32_t height = 0;
    int32_t canvasWidth = 1920;
    int32_t canvasHeight = 1080;
    std::vector<uint8_t> rgba;
    bool openEnded = false;
    bool closedByCue = false;
};

struct Pal8BitmapRect {
    int32_t x = 0;
    int32_t y = 0;
    int32_t width = 0;
    int32_t height = 0;
    const uint8_t* indices = nullptr;
    int32_t linesize = 0;
    const uint32_t* paletteArgb = nullptr; // 0xAARRGGBB entries
    size_t nbColors = 256;
};

/**
 * Composites one or more FFmpeg AV_PIX_FMT_PAL8 bitmap subtitle rects (0xAARRGGBB palette)
 * into a tight union bounding box in RGBA8888 byte order.
 */
bool CompositePal8RectsToRgba(const std::vector<Pal8BitmapRect>& rects,
                              int32_t& outX, int32_t& outY,
                              int32_t& outWidth, int32_t& outHeight,
                              std::vector<uint8_t>& outRgba);

/**
 * Pure cue timeline state machine handling PGS open-ended cues (UINT32_MAX) and
 * empty clear packets (hasRects == false).
 */
class BitmapCueTimeline {
public:
    static constexpr int64_t kOpenEndedFallbackDurationMs = 300000;
    static constexpr size_t kMaxClearPoints = 256;

    void PushDecodedSubtitle(int64_t ptsMs,
                             uint32_t startDisplayMs,
                             uint32_t endDisplayMs,
                             bool hasRects,
                             BitmapSubtitleFrame frame);
    void Clear();
    bool Poll(int64_t positionMs, BitmapSubtitleFrame& out);
    size_t Size() const { return cues_.size(); }
    const std::deque<BitmapSubtitleFrame>& Cues() const { return cues_; }

private:
    std::deque<BitmapSubtitleFrame> cues_;
    std::vector<int64_t> clearPointsMs_;
};

class BitmapSubtitleSession;

class BitmapSubtitleManager {
public:
    static BitmapSubtitleManager& Instance();

    int32_t OpenFromUrl(const std::string& url, int32_t streamIndex = -1);
    int32_t OpenFromFd(int32_t dupFd, int64_t offset, int64_t size, int32_t streamIndex = -1);
    void Seek(int32_t sessionId, int64_t positionMs);
    bool PollFrame(int32_t sessionId, int64_t positionMs, BitmapSubtitleFrame& out);
    void Close(int32_t sessionId);

private:
    BitmapSubtitleManager() = default;
    ~BitmapSubtitleManager();

    std::mutex mapMutex_;
    std::atomic<int32_t> nextId_{1};
    std::unordered_map<int32_t, std::shared_ptr<BitmapSubtitleSession>> sessions_;
};

} // namespace prism

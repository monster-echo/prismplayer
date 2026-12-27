#pragma once

#include "track_info.h"

#include <cstdint>
#include <string>
#include <vector>

namespace prism {

struct LocalMediaMeta {
    int64_t durationMs = 0;
    int32_t width = 0;
    int32_t height = 0;
    std::string title;
    std::string mimeType;
    // 音频标签：音乐库分组优先用内嵌 tag，缺失时再由文件名 / 目录推断
    std::string artist;
    std::string album;
};

struct MediaChapter {
    int32_t index = 0;
    int64_t startMs = 0;
    int64_t endMs = 0;
    std::string title;
};

struct ScrubThumbnail {
    bool ok = false;
    int32_t width = 0;
    int32_t height = 0;
    std::vector<uint8_t> rgba;
};

LocalMediaMeta ProbeLocalMediaFd(int32_t fd, int64_t offset, int64_t size);

std::vector<MediaChapter> ProbeChaptersFromUrl(const std::string& url,
                                                std::vector<TrackInfo>* tracks = nullptr);
std::vector<MediaChapter> ProbeChaptersFromFd(int32_t dupFd, int64_t offset, int64_t size,
                                               std::vector<TrackInfo>* tracks = nullptr);

ScrubThumbnail ExtractThumbnailFromFd(int32_t dupFd, int64_t offset, int64_t size,
                                      int64_t timeMs, int32_t maxWidth = 320);
ScrubThumbnail ExtractThumbnailFromProxy(const std::string& streamId, const std::string& url,
                                         int64_t timeMs, int32_t maxWidth = 320);

// Pure testable helpers
int64_t TicksToMs(int64_t ticks, int32_t num, int32_t den);
void NormalizeChapters(std::vector<MediaChapter>& chapters, int64_t containerDurationMs);
bool ComputeThumbnailDimensions(int32_t srcW, int32_t srcH, int32_t maxWidth,
                                int32_t& outW, int32_t& outH);

} // namespace prism

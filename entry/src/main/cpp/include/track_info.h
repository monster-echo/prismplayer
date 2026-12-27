#pragma once

#include <cstdint>
#include <string>

namespace prism {

struct TrackInfo {
    int32_t index = -1;
    int32_t trackType = -1; // 0: audio, 1: video, 2: subtitle
    std::string mimeType;
    std::string language;
    std::string title;
    int32_t sampleRate = 0;
    int32_t channels = 0;
    int32_t width = 0;
    int32_t height = 0;
    double frameRate = 0;
};

} // namespace prism

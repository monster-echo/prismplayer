#include "e2e_harness.h"

#if __has_include("bitmap_subtitle_decoder.h")
#include "bitmap_subtitle_decoder.h"
#define PRISM_HAS_BITMAP_SUB_H 1
#else
#define PRISM_HAS_BITMAP_SUB_H 0
#endif

#if __has_include("metadata_probe.h")
#include "metadata_probe.h"
#define PRISM_HAS_METADATA_PROBE_H 1
#else
#define PRISM_HAS_METADATA_PROBE_H 0
#endif

#if __has_include("unified_player.h")
#include "unified_player.h"
#define PRISM_HAS_UNIFIED_PLAYER_H 1
#else
#define PRISM_HAS_UNIFIED_PLAYER_H 0
#endif

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <deque>
#include <limits>
#include <string>
#include <vector>

namespace {

using namespace prism_e2e;

// ============================================================================
// Reference Media & DSP Models (Derived from FFmpeg / Blu-ray / DVD / OHAudio Specs)
// ============================================================================

struct RgbaColor {
    uint8_t r = 0;
    uint8_t g = 0;
    uint8_t b = 0;
    uint8_t a = 0;
};

struct YCbCrAEntry {
    uint8_t y = 16;
    uint8_t cb = 128;
    uint8_t cr = 128;
    uint8_t a = 0;
};

inline uint8_t ClampU8(int v) {
    if (v < 0) return 0;
    if (v > 255) return 255;
    return static_cast<uint8_t>(v);
}

inline RgbaColor YCbCrABt601ToRgba(const YCbCrAEntry& p) {
    int c = static_cast<int>(p.y) - 16;
    int d = static_cast<int>(p.cb) - 128;
    int e = static_cast<int>(p.cr) - 128;
    RgbaColor out;
    out.r = ClampU8((298 * c + 409 * e + 128) >> 8);
    out.g = ClampU8((298 * c - 100 * d - 208 * e + 128) >> 8);
    out.b = ClampU8((298 * c + 516 * d + 128) >> 8);
    out.a = p.a;
    return out;
}

struct DecodedBitmapSub {
    bool ok = false;
    int x = 0;
    int y = 0;
    int width = 0;
    int height = 0;
    int canvasWidth = 0;
    int canvasHeight = 0;
    std::vector<uint8_t> rgba;
};

DecodedBitmapSub DecodePgsRleBitmap(const std::vector<uint8_t>& rle,
                                    const std::vector<RgbaColor>& palette,
                                    int x, int y, int width, int height,
                                    int canvasWidth, int canvasHeight) {
    DecodedBitmapSub out;
    if (width <= 0 || height <= 0 || canvasWidth <= 0 || canvasHeight <= 0 || palette.empty()) {
        return out;
    }
    int clipX = std::max(0, x);
    int clipY = std::max(0, y);
    int clipRight = std::min(canvasWidth, x + width);
    int clipBottom = std::min(canvasHeight, y + height);
    if (clipX >= clipRight || clipY >= clipBottom) {
        return out;
    }
    int outW = clipRight - clipX;
    int outH = clipBottom - clipY;
    out.x = clipX;
    out.y = clipY;
    out.width = outW;
    out.height = outH;
    out.canvasWidth = canvasWidth;
    out.canvasHeight = canvasHeight;
    out.rgba.assign(static_cast<size_t>(outW) * outH * 4, 0);

    size_t i = 0;
    int curX = 0;
    int curY = 0;
    auto putPixel = [&](uint8_t colorIdx) {
        if (curY < height && curX < width) {
            int gx = x + curX;
            int gy = y + curY;
            if (gx >= clipX && gx < clipRight && gy >= clipY && gy < clipBottom) {
                const RgbaColor& c = (colorIdx < palette.size()) ? palette[colorIdx] : RgbaColor{};
                size_t dst = (static_cast<size_t>(gy - clipY) * outW + (gx - clipX)) * 4;
                out.rgba[dst + 0] = c.r;
                out.rgba[dst + 1] = c.g;
                out.rgba[dst + 2] = c.b;
                out.rgba[dst + 3] = c.a;
            }
        }
        ++curX;
    };

    while (i < rle.size() && curY < height) {
        uint8_t b = rle[i++];
        if (b != 0) {
            putPixel(b);
            continue;
        }
        if (i >= rle.size()) return DecodedBitmapSub{};
        uint8_t b2 = rle[i++];
        if (b2 == 0) {
            curX = 0;
            ++curY;
            continue;
        }
        uint8_t flag = b2 & 0xC0;
        int count = 0;
        uint8_t color = 0;
        if (flag == 0x00) {
            count = b2 & 0x3F;
            color = 0;
        } else if (flag == 0x40) {
            if (i >= rle.size()) return DecodedBitmapSub{};
            count = ((b2 & 0x3F) << 8) | rle[i++];
            color = 0;
        } else if (flag == 0x80) {
            if (i >= rle.size()) return DecodedBitmapSub{};
            count = b2 & 0x3F;
            color = rle[i++];
        } else { // 0xC0
            if (i + 1 >= rle.size()) return DecodedBitmapSub{};
            count = ((b2 & 0x3F) << 8) | rle[i++];
            color = rle[i++];
        }
        for (int k = 0; k < count; ++k) putPixel(color);
    }

    if (curY < height && curX == 0 && i == rle.size()) {
        // Accept exact lines decoded even if final EOL omitted or consumed
    } else if (curY == 0 && curX == 0) {
        return DecodedBitmapSub{};
    }
    out.ok = true;
    return out;
}

DecodedBitmapSub DecodeVobSub2BitRle(const std::vector<uint8_t>& nibblesBytes,
                                       const RgbaColor clut4[4],
                                       int x, int y, int width, int height,
                                       int canvasWidth, int canvasHeight) {
    DecodedBitmapSub out;
    if (width <= 0 || height <= 0 || canvasWidth <= 0 || canvasHeight <= 0 || nibblesBytes.empty()) {
        return out;
    }
    out.x = x;
    out.y = y;
    out.width = width;
    out.height = height;
    out.canvasWidth = canvasWidth;
    out.canvasHeight = canvasHeight;
    out.rgba.assign(static_cast<size_t>(width) * height * 4, 0);

    size_t nibblePos = 0;
    size_t totalNibbles = nibblesBytes.size() * 2;
    auto nextNibble = [&]() -> int {
        if (nibblePos >= totalNibbles) return -1;
        uint8_t byte = nibblesBytes[nibblePos / 2];
        int v = (nibblePos % 2 == 0) ? ((byte >> 4) & 0xF) : (byte & 0xF);
        ++nibblePos;
        return v;
    };

    for (int row = 0; row < height; ++row) {
        int col = 0;
        while (col < width) {
            int n1 = nextNibble();
            if (n1 < 0) return DecodedBitmapSub{};
            int code = 0;
            if (n1 >= 4) {
                code = n1;
            } else {
                int n2 = nextNibble();
                if (n2 < 0) return DecodedBitmapSub{};
                if (n1 >= 1) {
                    code = (n1 << 4) | n2;
                } else {
                    int n3 = nextNibble();
                    if (n3 < 0) return DecodedBitmapSub{};
                    if (n2 >= 4) {
                        code = (n2 << 4) | n3;
                    } else {
                        int n4 = nextNibble();
                        if (n4 < 0) return DecodedBitmapSub{};
                        code = (n2 << 12) | (n3 << 4) | n4;
                    }
                }
            }
            int run = code >> 2;
            uint8_t idx = static_cast<uint8_t>(code & 3);
            if (run == 0) run = width - col; // fill to end of line
            for (int k = 0; k < run && col < width; ++k, ++col) {
                size_t dst = (static_cast<size_t>(row) * width + col) * 4;
                out.rgba[dst + 0] = clut4[idx].r;
                out.rgba[dst + 1] = clut4[idx].g;
                out.rgba[dst + 2] = clut4[idx].b;
                out.rgba[dst + 3] = clut4[idx].a;
            }
        }
        if ((nibblePos % 2) != 0) ++nibblePos; // byte align at EOL
    }
    out.ok = true;
    return out;
}

struct ChapterInput {
    int index = 0;
    int32_t tbNum = 1;
    int32_t tbDen = 1000;
    int64_t startTicks = 0;
    int64_t endTicks = 0;
    std::string title;
};

struct MediaChapterOut {
    int index = 0;
    int64_t startMs = 0;
    int64_t endMs = 0;
    std::string title;
};

inline int64_t RescaleToMs(int64_t ticks, int32_t num, int32_t den) {
#if PRISM_HAS_METADATA_PROBE_H
    return prism::TicksToMs(ticks, num, den);
#else
    if (ticks <= 0 || den <= 0 || num <= 0) return 0;
    __int128 scaled = static_cast<__int128>(ticks) * static_cast<__int128>(num) * 1000;
    scaled /= static_cast<__int128>(den);
    if (scaled < 0) return 0;
    return static_cast<int64_t>(scaled);
#endif
}

std::vector<MediaChapterOut> NormalizeChapters(const std::vector<ChapterInput>& raw,
                                               int64_t containerDurationMs = 0) {
    struct IndexedChapter {
        int origIndex = 0;
        int64_t startMs = 0;
        int64_t endMs = 0;
        std::string title;
    };
    std::vector<IndexedChapter> sorted;
    sorted.reserve(raw.size());
    for (size_t i = 0; i < raw.size(); ++i) {
        const auto& r = raw[i];
        if (r.tbDen <= 0 || r.tbNum <= 0) continue;
        IndexedChapter c;
        c.origIndex = r.index;
        c.startMs = RescaleToMs(r.startTicks, r.tbNum, r.tbDen);
        c.endMs = RescaleToMs(r.endTicks, r.tbNum, r.tbDen);
        c.title = r.title;
        sorted.push_back(std::move(c));
    }
    std::sort(sorted.begin(), sorted.end(), [](const IndexedChapter& a, const IndexedChapter& b) {
        if (a.startMs != b.startMs) return a.startMs < b.startMs;
        return a.origIndex < b.origIndex;
    });

    std::vector<MediaChapterOut> out;
#if PRISM_HAS_METADATA_PROBE_H
    std::vector<prism::MediaChapter> prod(sorted.size());
    for (size_t i = 0; i < sorted.size(); ++i) {
        prod[i].index = static_cast<int32_t>(i);
        prod[i].startMs = sorted[i].startMs;
        prod[i].endMs = sorted[i].endMs;
        prod[i].title = sorted[i].title;
    }
    prism::NormalizeChapters(prod, containerDurationMs);
    out.reserve(prod.size());
    for (const auto& ch : prod) {
        out.push_back(MediaChapterOut{ch.index, ch.startMs, ch.endMs, ch.title});
    }
#else
    out.reserve(sorted.size());
    for (size_t i = 0; i < sorted.size(); ++i) {
        MediaChapterOut c;
        c.index = static_cast<int>(i);
        c.startMs = std::max<int64_t>(0, sorted[i].startMs);
        c.endMs = sorted[i].endMs;
        if (c.endMs <= c.startMs) {
            if (i + 1 < sorted.size() && sorted[i + 1].startMs > c.startMs) {
                c.endMs = sorted[i + 1].startMs;
            } else if (containerDurationMs > c.startMs) {
                c.endMs = containerDurationMs;
            } else {
                c.endMs = c.startMs;
            }
        }
        c.title = sorted[i].title.empty() ? ("Chapter " + std::to_string(i + 1)) : sorted[i].title;
        out.push_back(std::move(c));
    }
#endif
    return out;
}

struct ThumbResult {
    bool ok = false;
    int width = 0;
    int height = 0;
    std::vector<uint8_t> rgba;
};

ThumbResult ScaleRgbaThumbnail(int srcW, int srcH, const std::vector<uint8_t>& srcRgba, int maxWidth) {
    ThumbResult res;
    if (srcW <= 0 || srcH <= 0 || maxWidth <= 0) return res;
    if (srcRgba.size() != static_cast<size_t>(srcW) * srcH * 4) return res;

    int32_t dstW = 0;
    int32_t dstH = 0;
#if PRISM_HAS_METADATA_PROBE_H
    if (!prism::ComputeThumbnailDimensions(srcW, srcH, maxWidth, dstW, dstH)) return res;
#else
    int clampedMax = std::clamp(maxWidth, 32, 1920);
    dstW = std::min(srcW, clampedMax);
    dstH = static_cast<int32_t>((static_cast<int64_t>(srcH) * dstW + srcW / 2) / srcW);
    dstW = std::max<int32_t>(2, (dstW / 2) * 2);
    dstH = std::max<int32_t>(2, (dstH / 2) * 2);
#endif

    res.width = dstW;
    res.height = dstH;
    res.rgba.resize(static_cast<size_t>(dstW) * dstH * 4);

    for (int y = 0; y < dstH; ++y) {
        int sy0 = static_cast<int>(static_cast<int64_t>(y) * srcH / dstH);
        int sy1 = std::max(sy0 + 1, static_cast<int>(static_cast<int64_t>(y + 1) * srcH / dstH));
        for (int x = 0; x < dstW; ++x) {
            int sx0 = static_cast<int>(static_cast<int64_t>(x) * srcW / dstW);
            int sx1 = std::max(sx0 + 1, static_cast<int>(static_cast<int64_t>(x + 1) * srcW / dstW));
            uint64_t sum[4] = {0, 0, 0, 0};
            uint64_t cnt = 0;
            for (int sy = sy0; sy < sy1 && sy < srcH; ++sy) {
                for (int sx = sx0; sx < sx1 && sx < srcW; ++sx) {
                    size_t sidx = (static_cast<size_t>(sy) * srcW + sx) * 4;
                    sum[0] += srcRgba[sidx + 0];
                    sum[1] += srcRgba[sidx + 1];
                    sum[2] += srcRgba[sidx + 2];
                    sum[3] += srcRgba[sidx + 3];
                    ++cnt;
                }
            }
            size_t didx = (static_cast<size_t>(y) * dstW + x) * 4;
            for (int c = 0; c < 4; ++c) {
                res.rgba[didx + c] = static_cast<uint8_t>(sum[c] / std::max<uint64_t>(1, cnt));
            }
        }
    }
    res.ok = true;
    return res;
}

inline float SanitizeSample(float v) {
    return std::isfinite(v) ? v : 0.0f;
}

inline float ApplyGainAndSoftClip(float sample, float gainPct) {
    float s = SanitizeSample(sample);
    float clampedPct = std::max(100.0f, std::min(200.0f, gainPct));
    float g = clampedPct / 100.0f;
    float x = s * g;
    if (g == 1.0f && std::fabs(x) <= 1.0f) {
        return x;
    }
    constexpr float kKnee = 0.90f;
    float ax = std::fabs(x);
    if (ax <= kKnee) return x;
    float clipped = kKnee + (1.0f - kKnee) * std::tanh((ax - kKnee) / (1.0f - kKnee));
    return (x >= 0.0f) ? clipped : -clipped;
}

std::vector<float> ApplyAudioDelayStereo(const std::vector<float>& interleavedStereo,
                                         int sampleRate,
                                         int delayMs) {
    if (interleavedStereo.empty() || sampleRate <= 0) return {};
    int clampedMs = std::max(-2000, std::min(2000, delayMs));
    int64_t shiftFrames = std::llround(static_cast<double>(clampedMs) * sampleRate / 1000.0);
    size_t inFrames = interleavedStereo.size() / 2;
    std::vector<float> out;
    if (shiftFrames >= 0) {
        size_t pad = static_cast<size_t>(shiftFrames) * 2;
        out.assign(pad + inFrames * 2, 0.0f);
        std::copy(interleavedStereo.begin(), interleavedStereo.begin() + static_cast<ptrdiff_t>(inFrames * 2),
                  out.begin() + static_cast<ptrdiff_t>(pad));
    } else {
        size_t skipFrames = static_cast<size_t>(-shiftFrames);
        if (skipFrames >= inFrames) return {};
        out.assign(interleavedStereo.begin() + static_cast<ptrdiff_t>(skipFrames * 2),
                   interleavedStereo.begin() + static_cast<ptrdiff_t>(inFrames * 2));
    }
    return out;
}

std::vector<float> Downmix51ToStereo(const std::vector<float>& ch6) {
    constexpr float kC = 0.70710678f;
    constexpr float kNorm = 1.0f / (1.0f + kC + kC);
    size_t frames = ch6.size() / 6;
    std::vector<float> stereo(frames * 2, 0.0f);
    for (size_t i = 0; i < frames; ++i) {
        const float* f = &ch6[i * 6];
        float fl = SanitizeSample(f[0]);
        float fr = SanitizeSample(f[1]);
        float fc = SanitizeSample(f[2]);
        // f[3] is LFE (excluded or optionally low-gain; standard ITU excludes LFE)
        float bl = SanitizeSample(f[4]);
        float br = SanitizeSample(f[5]);
        stereo[i * 2 + 0] = std::max(-1.0f, std::min(1.0f, kNorm * (fl + kC * fc + kC * bl)));
        stereo[i * 2 + 1] = std::max(-1.0f, std::min(1.0f, kNorm * (fr + kC * fc + kC * br)));
    }
    return stereo;
}

std::vector<float> Downmix71ToStereo(const std::vector<float>& ch8) {
    constexpr float kC = 0.70710678f;
    constexpr float kNorm = 1.0f / (1.0f + kC + kC + kC);
    size_t frames = ch8.size() / 8;
    std::vector<float> stereo(frames * 2, 0.0f);
    for (size_t i = 0; i < frames; ++i) {
        const float* f = &ch8[i * 8];
        float fl = SanitizeSample(f[0]);
        float fr = SanitizeSample(f[1]);
        float fc = SanitizeSample(f[2]);
        float bl = SanitizeSample(f[4]);
        float br = SanitizeSample(f[5]);
        float sl = SanitizeSample(f[6]);
        float sr = SanitizeSample(f[7]);
        stereo[i * 2 + 0] = std::max(-1.0f, std::min(1.0f, kNorm * (fl + kC * fc + kC * bl + kC * sl)));
        stereo[i * 2 + 1] = std::max(-1.0f, std::min(1.0f, kNorm * (fr + kC * fc + kC * br + kC * sr)));
    }
    return stereo;
}

inline int64_t ComputeAudioMasterClockMs(int64_t basePtsMs,
                                         int64_t playedFrames,
                                         int sampleRate,
                                         double playbackRate,
                                         int audioDelayMs) {
    if (sampleRate <= 0) return basePtsMs;
    int clampedDelay = std::max(-2000, std::min(2000, audioDelayMs));
    double elapsedMs = (static_cast<double>(playedFrames) * 1000.0 / sampleRate) * playbackRate;
    int64_t pts = basePtsMs + static_cast<int64_t>(std::llround(elapsedMs)) - clampedDelay;
    return pts < 0 ? 0 : pts;
}

// ============================================================================
// Tier 1 & Tier 2: PGS / VobSub Bitmap Subtitle Tests
// ============================================================================

E2E_TEST(T1, BitmapSub_YCbCrBt601ToRgba8888KnownColors) {
    auto white = YCbCrABt601ToRgba({235, 128, 128, 255});
    E2E_ASSERT_EQ(white.r, 255);
    E2E_ASSERT_EQ(white.g, 255);
    E2E_ASSERT_EQ(white.b, 255);
    E2E_ASSERT_EQ(white.a, 255);

    auto black = YCbCrABt601ToRgba({16, 128, 128, 255});
    E2E_ASSERT_EQ(black.r, 0);
    E2E_ASSERT_EQ(black.g, 0);
    E2E_ASSERT_EQ(black.b, 0);
    E2E_ASSERT_EQ(black.a, 255);

    auto red = YCbCrABt601ToRgba({81, 90, 240, 200});
    E2E_ASSERT_GE(red.r, 250);
    E2E_ASSERT_LE(red.g, 5);
    E2E_ASSERT_LE(red.b, 5);
    E2E_ASSERT_EQ(red.a, 200);

    auto transparent = YCbCrABt601ToRgba({235, 128, 128, 0});
    E2E_ASSERT_EQ(transparent.a, 0);
}

E2E_TEST(T1, BitmapSub_PgsRleDecodeAndRectComposition) {
    std::vector<RgbaColor> pal{
        YCbCrABt601ToRgba({16, 128, 128, 0}),    // 0: transparent
        YCbCrABt601ToRgba({235, 128, 128, 255}), // 1: opaque white
        YCbCrABt601ToRgba({81, 90, 240, 255}),   // 2: opaque red
    };
    // 8x3 bitmap:
    // Row 0: 4x color 0, 4x color 1
    // Row 1: literal color 2, color 1, 6x color 2
    // Row 2: 8x color 1
    std::vector<uint8_t> rle{
        0x00, 0x04,             // 4x color 0
        0x00, 0x84, 0x01,       // 4x color 1
        0x00, 0x00,             // EOL
        0x02, 0x01,             // literal 2, 1
        0x00, 0x86, 0x02,       // 6x color 2
        0x00, 0x00,             // EOL
        0x00, 0xC0, 0x08, 0x01, // long run 8x color 1
        0x00, 0x00              // EOL
    };

    auto sub = DecodePgsRleBitmap(rle, pal, 100, 900, 8, 3, 1920, 1080);
    E2E_ASSERT_TRUE(sub.ok);
    E2E_ASSERT_EQ(sub.x, 100);
    E2E_ASSERT_EQ(sub.y, 900);
    E2E_ASSERT_EQ(sub.width, 8);
    E2E_ASSERT_EQ(sub.height, 3);
    E2E_ASSERT_EQ(sub.rgba.size(), static_cast<size_t>(8 * 3 * 4));

    // Pixel (0, 0) transparent, pixel (4, 0) white
    E2E_ASSERT_EQ(sub.rgba[3], 0);
    E2E_ASSERT_EQ(sub.rgba[4 * 4 + 0], 255);
    E2E_ASSERT_EQ(sub.rgba[4 * 4 + 3], 255);
    // Row 1 pixel 0 is red
    size_t r1p0 = (1 * 8 + 0) * 4;
    E2E_ASSERT_GE(sub.rgba[r1p0 + 0], 250);
    E2E_ASSERT_LE(sub.rgba[r1p0 + 1], 5);
    // Row 2 pixel 7 is white
    size_t r2p7 = (2 * 8 + 7) * 4;
    E2E_ASSERT_EQ(sub.rgba[r2p7 + 0], 255);
    E2E_ASSERT_EQ(sub.rgba[r2p7 + 1], 255);
    E2E_ASSERT_EQ(sub.rgba[r2p7 + 2], 255);
}

E2E_TEST(T1, BitmapSub_VobSub4ColorClutAnd2BitNibbleDecode) {
    RgbaColor clut[4] = {
        {0, 0, 0, 0},
        {255, 255, 255, 255},
        {255, 220, 0, 255},
        {20, 20, 20, 180}
    };
    // 4x2 bitmap:
    // Row 0: 2 pixels color 1 (nibble (2<<2)|1 = 0x9), 2 pixels color 2 (nibble (2<<2)|2 = 0xA) -> byte 0x9A
    // Row 1: 1 pixel color 3 (nibble (1<<2)|3 = 0x7), rest of line color 0 (4 zero nibbles 0,0,0,0) -> 0x70, 0x00, 0x00
    std::vector<uint8_t> vobRle{0x9A, 0x70, 0x00, 0x00};
    auto sub = DecodeVobSub2BitRle(vobRle, clut, 200, 800, 4, 2, 1920, 1080);
    E2E_ASSERT_TRUE(sub.ok);
    E2E_ASSERT_EQ(sub.rgba.size(), static_cast<size_t>(4 * 2 * 4));
    // Row 0: (255,255,255,255), (255,255,255,255), (255,220,0,255), (255,220,0,255)
    E2E_ASSERT_EQ(sub.rgba[0], 255);
    E2E_ASSERT_EQ(sub.rgba[2 * 4 + 1], 220);
    E2E_ASSERT_EQ(sub.rgba[2 * 4 + 2], 0);
    // Row 1 pixel 0 = color 3 (alpha 180), pixel 1 = transparent (alpha 0)
    E2E_ASSERT_EQ(sub.rgba[(1 * 4 + 0) * 4 + 3], 180);
    E2E_ASSERT_EQ(sub.rgba[(1 * 4 + 1) * 4 + 3], 0);
}

E2E_TEST(T2, BitmapSub_ZeroDimensionsClippedBoundsAndInvalidRle) {
    std::vector<RgbaColor> pal{{0, 0, 0, 0}, {255, 255, 255, 255}};
    std::vector<uint8_t> simpleRle{0x00, 0x84, 0x01, 0x00, 0x00};

    E2E_ASSERT_FALSE(DecodePgsRleBitmap(simpleRle, pal, 0, 0, 0, 10, 1920, 1080).ok);
    E2E_ASSERT_FALSE(DecodePgsRleBitmap(simpleRle, pal, 0, 0, 4, 0, 1920, 1080).ok);
    E2E_ASSERT_FALSE(DecodePgsRleBitmap(simpleRle, {}, 0, 0, 4, 1, 1920, 1080).ok);
    E2E_ASSERT_FALSE(DecodePgsRleBitmap({0x00}, pal, 0, 0, 4, 1, 1920, 1080).ok);

    // Rect partially outside canvas right edge (1918 + 4 > 1920) -> safely clips to width=2
    auto clipped = DecodePgsRleBitmap(simpleRle, pal, 1918, 10, 4, 1, 1920, 1080);
    E2E_ASSERT_TRUE(clipped.ok);
    E2E_ASSERT_EQ(clipped.width, 2);
    E2E_ASSERT_EQ(clipped.rgba.size(), static_cast<size_t>(2 * 1 * 4));
}

// ============================================================================
// Tier 1 & Tier 2: AVChapter Timebase & Thumbnail RGBA Scaling Tests
// ============================================================================

E2E_TEST(T1, Chapter_RationalTimebaseToMsConversion) {
    std::vector<ChapterInput> inputs{
        {2, 1, 90000, 270000000LL, 540000000LL, "Act II"},   // 3,000,000 ms .. 6,000,000 ms
        {0, 1, 1000,  0LL,         120000LL,    "Opening"},  // 0 .. 120,000 ms
        {1, 1001, 30000, 30LL,     60LL,        "Intro"},    // 1001 ms .. 2002 ms
    };
    auto out = NormalizeChapters(inputs);
    E2E_ASSERT_EQ(out.size(), static_cast<size_t>(3));
    E2E_ASSERT_EQ(out[0].title, "Opening");
    E2E_ASSERT_EQ(out[0].startMs, 0);
    E2E_ASSERT_EQ(out[0].endMs, 120000);
    E2E_ASSERT_EQ(out[1].title, "Intro");
    E2E_ASSERT_EQ(out[1].startMs, 1001);
    E2E_ASSERT_EQ(out[1].endMs, 2002);
    E2E_ASSERT_EQ(out[2].title, "Act II");
    E2E_ASSERT_EQ(out[2].startMs, 3000000);
    E2E_ASSERT_EQ(out[2].endMs, 6000000);
}

E2E_TEST(T2, Chapter_BoundaryZeroDenNegativeStartAndFallbackTitle) {
    std::vector<ChapterInput> inputs{
        {0, 1, 0,    100,  200,  "InvalidZeroDen"},
        {1, 1, 1000, -500, 1500, ""},
        {2, 1, 1000, 5000, 4000, "InvertedEnd"},
    };
    auto out = NormalizeChapters(inputs);
    E2E_ASSERT_EQ(out.size(), static_cast<size_t>(2));
    E2E_ASSERT_EQ(out[0].startMs, 0);
    E2E_ASSERT_EQ(out[0].endMs, 1500);
    E2E_ASSERT_EQ(out[0].title, "Chapter 1");
    E2E_ASSERT_EQ(out[1].startMs, 5000);
    E2E_ASSERT_EQ(out[1].endMs, 5000);
}

E2E_TEST(T1, Thumbnail_AspectRatioPreservingMaxWidthScale) {
    // 640x360 uniform color (200, 100, 50, 255) -> maxWidth=320 -> 320x180
    std::vector<uint8_t> src(640 * 360 * 4);
    for (size_t i = 0; i < 640 * 360; ++i) {
        src[i * 4 + 0] = 200;
        src[i * 4 + 1] = 100;
        src[i * 4 + 2] = 50;
        src[i * 4 + 3] = 255;
    }
    auto t = ScaleRgbaThumbnail(640, 360, src, 320);
    E2E_ASSERT_TRUE(t.ok);
    E2E_ASSERT_EQ(t.width, 320);
    E2E_ASSERT_EQ(t.height, 180);
    E2E_ASSERT_EQ(t.rgba.size(), static_cast<size_t>(320 * 180 * 4));
    E2E_ASSERT_EQ(t.rgba[0], 200);
    E2E_ASSERT_EQ(t.rgba[1], 100);
    E2E_ASSERT_EQ(t.rgba[2], 50);
    E2E_ASSERT_EQ(t.rgba[3], 255);

    // Vertical 360x640 -> maxWidth=180 -> 180x320
    auto tVert = ScaleRgbaThumbnail(360, 640, src, 180);
    E2E_ASSERT_TRUE(tVert.ok);
    E2E_ASSERT_EQ(tVert.width, 180);
    E2E_ASSERT_EQ(tVert.height, 320);
}

E2E_TEST(T2, Thumbnail_BoundaryZeroSourceTinyMaxWidthAndBufferMismatch) {
    std::vector<uint8_t> small(32 * 32 * 4, 128);
    E2E_ASSERT_FALSE(ScaleRgbaThumbnail(0, 32, small, 320).ok);
    E2E_ASSERT_FALSE(ScaleRgbaThumbnail(32, -1, small, 320).ok);
    E2E_ASSERT_FALSE(ScaleRgbaThumbnail(32, 32, small, 0).ok);
    E2E_ASSERT_FALSE(ScaleRgbaThumbnail(64, 64, small, 320).ok);

    // maxWidth < 32 clamps to 32 (matching prism::ComputeThumbnailDimensions); maxWidth > srcW does not upscale
    auto tMin = ScaleRgbaThumbnail(32, 32, small, 4);
    E2E_ASSERT_TRUE(tMin.ok);
    E2E_ASSERT_EQ(tMin.width, 32);
    E2E_ASSERT_EQ(tMin.height, 32);

    std::vector<uint8_t> medium(64 * 64 * 4, 128);
    auto tClampedMin = ScaleRgbaThumbnail(64, 64, medium, 4);
    E2E_ASSERT_TRUE(tClampedMin.ok);
    E2E_ASSERT_EQ(tClampedMin.width, 32);
    E2E_ASSERT_EQ(tClampedMin.height, 32);

    auto tNoUpscale = ScaleRgbaThumbnail(32, 32, small, 640);
    E2E_ASSERT_TRUE(tNoUpscale.ok);
    E2E_ASSERT_EQ(tNoUpscale.width, 32);
    E2E_ASSERT_EQ(tNoUpscale.height, 32);
}

// ============================================================================
// Tier 1 - Tier 4: PCM Audio Gain, Delay, 5.1/7.1 Downmix & Master Clock Tests
// ============================================================================

E2E_TEST(T1, AudioGain_Unity100PctIdentityAnd200PctBoost) {
    E2E_ASSERT_EQ(ApplyGainAndSoftClip(0.375f, 100.0f), 0.375f);
    E2E_ASSERT_EQ(ApplyGainAndSoftClip(-1.0f, 100.0f), -1.0f);
    E2E_ASSERT_NEAR(ApplyGainAndSoftClip(0.25f, 200.0f), 0.50f, 1e-6);
    E2E_ASSERT_NEAR(ApplyGainAndSoftClip(-0.30f, 150.0f), -0.45f, 1e-6);
}

E2E_TEST(T2, AudioGain_ClampingAndSoftClippingHighAmplitude) {
    // Gain below 100 clamps to 100; above 200 clamps to 200
    E2E_ASSERT_NEAR(ApplyGainAndSoftClip(0.4f, 50.0f), 0.4f, 1e-6);
    E2E_ASSERT_NEAR(ApplyGainAndSoftClip(0.4f, 400.0f), 0.8f, 1e-6);

    // High amplitude under 200% boost is soft-clipped inside [-1.0, 1.0] and monotonic
    float lo = ApplyGainAndSoftClip(0.55f, 200.0f);
    float hi = ApplyGainAndSoftClip(0.95f, 200.0f);
    float neg = ApplyGainAndSoftClip(-0.95f, 200.0f);
    E2E_ASSERT_TRUE(lo > 0.90f && lo < 1.0f);
    E2E_ASSERT_TRUE(hi > lo && hi <= 1.0f);
    E2E_ASSERT_TRUE(neg < -0.90f && neg >= -1.0f);
    E2E_ASSERT_NEAR(hi, -neg, 1e-6);
}

E2E_TEST(T1, AudioDelay_PositiveAndNegativeSampleShift) {
    constexpr int kRate = 48000;
    // 10,000 stereo frames with an impulse at frame 5000
    std::vector<float> pcm(10000 * 2, 0.0f);
    pcm[5000 * 2 + 0] = 0.75f;
    pcm[5000 * 2 + 1] = -0.75f;

    auto passthru = ApplyAudioDelayStereo(pcm, kRate, 0);
    E2E_ASSERT_EQ(passthru.size(), pcm.size());
    E2E_ASSERT_EQ(passthru[5000 * 2], 0.75f);

    // +100ms at 48kHz = +4800 frames -> impulse shifts from 5000 to 9800
    auto delayed = ApplyAudioDelayStereo(pcm, kRate, 100);
    E2E_ASSERT_EQ(delayed.size(), static_cast<size_t>((10000 + 4800) * 2));
    E2E_ASSERT_EQ(delayed[0], 0.0f);
    E2E_ASSERT_EQ(delayed[9800 * 2 + 0], 0.75f);
    E2E_ASSERT_EQ(delayed[9800 * 2 + 1], -0.75f);

    // -100ms at 48kHz = skip 4800 frames -> impulse shifts from 5000 to 200
    auto advanced = ApplyAudioDelayStereo(pcm, kRate, -100);
    E2E_ASSERT_EQ(advanced.size(), static_cast<size_t>((10000 - 4800) * 2));
    E2E_ASSERT_EQ(advanced[200 * 2 + 0], 0.75f);
    E2E_ASSERT_EQ(advanced[200 * 2 + 1], -0.75f);
}

E2E_TEST(T2, AudioDelay_ClampBoundsMinus2000ToPlus2000AndEmptyInput) {
    constexpr int kRate = 48000;
    E2E_ASSERT_TRUE(ApplyAudioDelayStereo({}, kRate, 500).empty());

    std::vector<float> pcm(1000 * 2, 0.5f);
    // +5000ms clamps to +2000ms (+96000 frames)
    auto plusMax = ApplyAudioDelayStereo(pcm, kRate, 5000);
    E2E_ASSERT_EQ(plusMax.size(), static_cast<size_t>((1000 + 96000) * 2));

    // -5000ms clamps to -2000ms (96000 > 1000 frames -> empty)
    auto minusMax = ApplyAudioDelayStereo(pcm, kRate, -5000);
    E2E_ASSERT_TRUE(minusMax.empty());
}

E2E_TEST(T1, AudioDownmix_51ToStereoMatrixCoefficients) {
    // Frame 0: Center-only (1.0f) -> equal L and R
    // Frame 1: BL-only (1.0f) -> L > 0, R == 0
    // Frame 2: BR-only (1.0f) -> L == 0, R > 0
    // Frame 3: All 6 channels 1.0f -> bounded <= 1.0f
    std::vector<float> ch51{
        0, 0, 1.0f, 0, 0, 0,
        0, 0, 0, 0, 1.0f, 0,
        0, 0, 0, 0, 0, 1.0f,
        1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f,
    };
    auto st = Downmix51ToStereo(ch51);
    E2E_ASSERT_EQ(st.size(), static_cast<size_t>(8));
    E2E_ASSERT_NEAR(st[0], st[1], 1e-6);
    E2E_ASSERT_TRUE(st[0] > 0.25f && st[0] < 0.35f);
    E2E_ASSERT_TRUE(st[2] > 0.25f);
    E2E_ASSERT_NEAR(st[3], 0.0f, 1e-6);
    E2E_ASSERT_NEAR(st[4], 0.0f, 1e-6);
    E2E_ASSERT_TRUE(st[5] > 0.25f);
    E2E_ASSERT_NEAR(st[6], 1.0f, 1e-5);
    E2E_ASSERT_NEAR(st[7], 1.0f, 1e-5);
}

E2E_TEST(T1, AudioDownmix_71ToStereoMatrixCoefficients) {
    // Frame 0: SL only -> L > 0, R == 0
    // Frame 1: SR only -> L == 0, R > 0
    // Frame 2: Full-scale all 8 channels -> <= 1.0f
    std::vector<float> ch71{
        0, 0, 0, 0, 0, 0, 1.0f, 0,
        0, 0, 0, 0, 0, 0, 0, 1.0f,
        1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f, 1.0f,
    };
    auto st = Downmix71ToStereo(ch71);
    E2E_ASSERT_EQ(st.size(), static_cast<size_t>(6));
    E2E_ASSERT_TRUE(st[0] > 0.20f);
    E2E_ASSERT_NEAR(st[1], 0.0f, 1e-6);
    E2E_ASSERT_NEAR(st[2], 0.0f, 1e-6);
    E2E_ASSERT_TRUE(st[3] > 0.20f);
    E2E_ASSERT_NEAR(st[4], 1.0f, 1e-5);
    E2E_ASSERT_NEAR(st[5], 1.0f, 1e-5);
}

E2E_TEST(T2, AudioDownmix_NanInfDenormalSanitization) {
    float nanVal = std::numeric_limits<float>::quiet_NaN();
    float infVal = std::numeric_limits<float>::infinity();
    std::vector<float> dirty51{nanVal, infVal, -infVal, nanVal, 0.5f, -0.5f};
    auto st = Downmix51ToStereo(dirty51);
    E2E_ASSERT_EQ(st.size(), static_cast<size_t>(2));
    E2E_ASSERT_TRUE(std::isfinite(st[0]));
    E2E_ASSERT_TRUE(std::isfinite(st[1]));
    float gained = ApplyGainAndSoftClip(nanVal, 200.0f);
    E2E_ASSERT_EQ(gained, 0.0f);
}

E2E_TEST(T2, AudioClock_PlaybackRateSpeedMasterClock) {
    // 48000 frames played @ 48kHz = 1000ms raw; at 2.0x speed = 2000ms media progression
    int64_t pts2x = ComputeAudioMasterClockMs(10000, 48000, 48000, 2.0, 0);
    E2E_ASSERT_EQ(pts2x, 12000);

    // +300ms audio delay shifts audio clock earlier by 300ms
    int64_t ptsDelay = ComputeAudioMasterClockMs(10000, 48000, 48000, 1.0, 300);
    E2E_ASSERT_EQ(ptsDelay, 10700);

    // -500ms audio delay advances audio clock by 500ms
    int64_t ptsAdvance = ComputeAudioMasterClockMs(10000, 48000, 48000, 1.0, -500);
    E2E_ASSERT_EQ(ptsAdvance, 11500);

    // Clamp below 0 -> 0
    E2E_ASSERT_EQ(ComputeAudioMasterClockMs(100, 0, 48000, 1.0, 500), 0);
}

E2E_TEST(T3, MediaDsp_51DownmixPlus200PctGainPlus500MsDelayChain) {
    constexpr int kRate = 48000;
    // 1000 frames of 5.1 PCM with FC=0.8f on frame 0
    std::vector<float> ch51(1000 * 6, 0.0f);
    ch51[2] = 0.8f; // FC

    auto stereo = Downmix51ToStereo(ch51);
    auto delayed = ApplyAudioDelayStereo(stereo, kRate, 500); // +24000 silent frames
    for (float& s : delayed) {
        s = ApplyGainAndSoftClip(s, 200.0f);
    }

    E2E_ASSERT_EQ(delayed.size(), static_cast<size_t>((24000 + 1000) * 2));
    E2E_ASSERT_EQ(delayed[0], 0.0f);
    size_t impulseIdx = 24000 * 2;
    E2E_ASSERT_NEAR(delayed[impulseIdx + 0], delayed[impulseIdx + 1], 1e-6);
    E2E_ASSERT_TRUE(delayed[impulseIdx + 0] > 0.40f && delayed[impulseIdx + 0] <= 1.0f);
}

E2E_TEST(T3, MediaDsp_ChapterSeekToPgsBitmapAndThumbnailSync) {
    auto chapters = NormalizeChapters({
        {0, 1, 90000, 0, 5400000, "Intro"},
        {1, 1, 90000, 5400000, 10800000, "Act I"},
    });
    int64_t seekMs = chapters[1].startMs; // 60,000 ms
    E2E_ASSERT_EQ(seekMs, 60000);

    // Active PGS cue [59500, 62500] matches seekMs
    int64_t cueStart = 59500, cueEnd = 62500;
    E2E_ASSERT_TRUE(seekMs >= cueStart && seekMs < cueEnd);

    std::vector<RgbaColor> pal{{0, 0, 0, 0}, YCbCrABt601ToRgba({235, 128, 128, 255})};
    std::vector<uint8_t> rle{0x00, 0x84, 0x01, 0x00, 0x00};
    auto sub = DecodePgsRleBitmap(rle, pal, 400, 950, 4, 1, 1920, 1080);
    E2E_ASSERT_TRUE(sub.ok);

    // Scrub thumbnail at seekMs (640x360 -> 320x180)
    std::vector<uint8_t> frame(640 * 360 * 4, 96);
    auto thumb = ScaleRgbaThumbnail(640, 360, frame, 320);
    E2E_ASSERT_TRUE(thumb.ok);
    E2E_ASSERT_EQ(thumb.width, 320);
    E2E_ASSERT_EQ(thumb.height, 180);
}

E2E_TEST(T4, MediaDsp_Tier4Bluray4kHdrDtsHdPgsChapterWorkload) {
    // Realistic 4K HDR Blu-ray playback pipeline step:
    // 12 chapters (1/90000), 7.1 DTS-HD audio -> stereo -> -150ms BT offset -> 150% gain,
    // PGS 4K subtitle cue -> 3840x2160 canvas, and 4K scrub thumbnail -> 320x180.
    std::vector<ChapterInput> rawCh;
    for (int i = 0; i < 12; ++i) {
        rawCh.push_back({i, 1, 90000, static_cast<int64_t>(i) * 27000000LL,
                         static_cast<int64_t>(i + 1) * 27000000LL, ""});
    }
    auto chapters = NormalizeChapters(rawCh);
    E2E_ASSERT_EQ(chapters.size(), static_cast<size_t>(12));
    E2E_ASSERT_EQ(chapters[5].startMs, 1500000);
    E2E_ASSERT_EQ(chapters[5].title, "Chapter 6");

    // 7.1 PCM chunk (9600 frames = 200ms @ 48kHz)
    constexpr int kRate = 48000;
    std::vector<float> ch71(9600 * 8, 0.0f);
    for (int f = 7200; f < 9600; ++f) {
        ch71[f * 8 + 0] = 0.6f; // FL
        ch71[f * 8 + 1] = 0.6f; // FR
        ch71[f * 8 + 2] = 0.8f; // FC
    }
    auto st = Downmix71ToStereo(ch71);
    auto shifted = ApplyAudioDelayStereo(st, kRate, -150); // skips 7200 frames -> signal starts at frame 0!
    E2E_ASSERT_EQ(shifted.size(), static_cast<size_t>(2400 * 2));
    for (float& s : shifted) s = ApplyGainAndSoftClip(s, 150.0f);
    E2E_ASSERT_TRUE(shifted[0] > 0.45f && shifted[0] <= 1.0f);
    E2E_ASSERT_NEAR(shifted[0], shifted[1], 1e-6);

    // Master clock at chapter 5 with 1.0x speed and -150ms delay
    int64_t clk = ComputeAudioMasterClockMs(chapters[5].startMs, 7200, kRate, 1.0, -150);
    E2E_ASSERT_EQ(clk, 1500300);

    // PGS 4K subtitle on 3840x2160 canvas
    std::vector<RgbaColor> pal{{0, 0, 0, 0}, YCbCrABt601ToRgba({235, 128, 128, 255})};
    std::vector<uint8_t> rle{0x00, 0x88, 0x01, 0x00, 0x00};
    auto sub = DecodePgsRleBitmap(rle, pal, 1800, 1960, 8, 1, 3840, 2160);
    E2E_ASSERT_TRUE(sub.ok);
    E2E_ASSERT_EQ(sub.canvasWidth, 3840);
    E2E_ASSERT_EQ(sub.canvasHeight, 2160);

    // Scrub thumbnail from 1280x720 proxy frame -> 320x180
    std::vector<uint8_t> frame720(1280 * 720 * 4, 180);
    auto thumb = ScaleRgbaThumbnail(1280, 720, frame720, 320);
    E2E_ASSERT_TRUE(thumb.ok);
    E2E_ASSERT_EQ(thumb.width, 320);
    E2E_ASSERT_EQ(thumb.height, 180);
}

#if PRISM_HAS_BITMAP_SUB_H
// ============================================================================
// Tier 1 & Tier 2: Production M2 Bitmap Subtitle Tests (bitmap_subtitle_decoder.cpp)
// ============================================================================

E2E_TEST(T1, BitmapSub_ProdCompositePal8MultiRectUnionAndAlphaBlend) {
    // Rect 1 at (10, 20), 2x2 with stride (linesize) = 4 > width:
    //   (0,0)=idx 1 opaque red, (1,0)=idx 0 transparent
    //   (0,1)=idx 2 opaque green, (1,1)=idx 3 semi-transparent blue (A=128)
    // Rect 2 at (11, 21), 2x2 with stride = 2:
    //   (0,0)=idx 1 semi-transparent red (A=128) overlapping Rect 1 (1,1) -> source-over blend
    //   (1,0)=idx 0 transparent
    //   (0,1)=idx 0 transparent, (1,1)=idx 2 opaque white
    const uint32_t pal1[4] = {
        0x00000000U, // transparent
        0xFFFF0000U, // opaque red
        0xFF00FF00U, // opaque green
        0x800000FFU, // semi-transparent blue
    };
    const uint8_t idx1[8] = {
        1, 0, 99, 99,
        2, 3, 99, 99,
    };

    const uint32_t pal2[3] = {
        0x00000000U, // transparent
        0x80FF0000U, // semi-transparent red
        0xFFFFFFFFU, // opaque white
    };
    const uint8_t idx2[4] = {
        1, 0,
        0, 2,
    };

    prism::Pal8BitmapRect r1;
    r1.x = 10; r1.y = 20; r1.width = 2; r1.height = 2;
    r1.indices = idx1; r1.linesize = 4;
    r1.paletteArgb = pal1; r1.nbColors = 4;

    prism::Pal8BitmapRect r2;
    r2.x = 11; r2.y = 21; r2.width = 2; r2.height = 2;
    r2.indices = idx2; r2.linesize = 2;
    r2.paletteArgb = pal2; r2.nbColors = 3;

    int32_t outX = 0, outY = 0, outW = 0, outH = 0;
    std::vector<uint8_t> outRgba;
    E2E_ASSERT_TRUE(prism::CompositePal8RectsToRgba({r1, r2}, outX, outY, outW, outH, outRgba));
    E2E_ASSERT_EQ(outX, 10);
    E2E_ASSERT_EQ(outY, 20);
    E2E_ASSERT_EQ(outW, 3);
    E2E_ASSERT_EQ(outH, 3);
    E2E_ASSERT_EQ(outRgba.size(), static_cast<size_t>(3 * 3 * 4));

    // Pixel (0,0): opaque red from Rect 1
    E2E_ASSERT_EQ(outRgba[0], 255);
    E2E_ASSERT_EQ(outRgba[1], 0);
    E2E_ASSERT_EQ(outRgba[2], 0);
    E2E_ASSERT_EQ(outRgba[3], 255);

    // Pixel (1,0): transparent
    E2E_ASSERT_EQ(outRgba[1 * 4 + 3], 0);

    // Pixel (0,1): opaque green from Rect 1
    size_t p01 = (1 * 3 + 0) * 4;
    E2E_ASSERT_EQ(outRgba[p01 + 0], 0);
    E2E_ASSERT_EQ(outRgba[p01 + 1], 255);
    E2E_ASSERT_EQ(outRgba[p01 + 2], 0);
    E2E_ASSERT_EQ(outRgba[p01 + 3], 255);

    // Pixel (1,1): source-over blend of A=128 red over A=128 blue
    // R = (255*128 + 0*127 + 127)/255 = 128, G = 0, B = (0*128 + 255*127 + 127)/255 = 127, A = 128 + 64 = 192
    size_t p11 = (1 * 3 + 1) * 4;
    E2E_ASSERT_EQ(outRgba[p11 + 0], 128);
    E2E_ASSERT_EQ(outRgba[p11 + 1], 0);
    E2E_ASSERT_EQ(outRgba[p11 + 2], 127);
    E2E_ASSERT_EQ(outRgba[p11 + 3], 192);

    // Pixel (2,2): opaque white from Rect 2
    size_t p22 = (2 * 3 + 2) * 4;
    E2E_ASSERT_EQ(outRgba[p22 + 0], 255);
    E2E_ASSERT_EQ(outRgba[p22 + 1], 255);
    E2E_ASSERT_EQ(outRgba[p22 + 2], 255);
    E2E_ASSERT_EQ(outRgba[p22 + 3], 255);
}

E2E_TEST(T2, BitmapSub_ProdCompositeInvalidAndOversizedBounds) {
    int32_t outX = -1, outY = -1, outW = -1, outH = -1;
    std::vector<uint8_t> outRgba(16, 0xAA);

    // Empty rect vector
    E2E_ASSERT_FALSE(prism::CompositePal8RectsToRgba({}, outX, outY, outW, outH, outRgba));
    E2E_ASSERT_TRUE(outRgba.empty());

    // Null indices / palette and zero dimensions
    const uint32_t pal[2] = {0x00000000U, 0xFFFFFFFFU};
    const uint8_t idx[4] = {1, 1, 1, 1};
    prism::Pal8BitmapRect badNull{0, 0, 2, 2, nullptr, 2, pal, 2};
    prism::Pal8BitmapRect badPal{0, 0, 2, 2, idx, 2, nullptr, 2};
    prism::Pal8BitmapRect badZero{0, 0, 0, 2, idx, 2, pal, 2};
    E2E_ASSERT_FALSE(prism::CompositePal8RectsToRgba({badNull, badPal, badZero},
                                                     outX, outY, outW, outH, outRgba));
    E2E_ASSERT_TRUE(outRgba.empty());

    // Oversized union width (> 7680) / height (> 4320) rejected
    prism::Pal8BitmapRect hugeW{0, 0, 7681, 1, idx, 7681, pal, 2};
    E2E_ASSERT_FALSE(prism::CompositePal8RectsToRgba({hugeW}, outX, outY, outW, outH, outRgba));
    E2E_ASSERT_TRUE(outRgba.empty());

    prism::Pal8BitmapRect hugeH{0, 0, 1, 4321, idx, 1, pal, 2};
    E2E_ASSERT_FALSE(prism::CompositePal8RectsToRgba({hugeH}, outX, outY, outW, outH, outRgba));
    E2E_ASSERT_TRUE(outRgba.empty());
}

E2E_TEST(T1, BitmapSub_ProdCueTimelinePgsOpenEndedAndVobSubFinite) {
    prism::BitmapCueTimeline timeline;

    prism::BitmapSubtitleFrame f1;
    f1.width = 4; f1.height = 2;
    f1.rgba.assign(4 * 2 * 4, 255);

    // Open-ended PGS cue (endDisplayMs == UINT32_MAX)
    timeline.PushDecodedSubtitle(1000, 0, UINT32_MAX, true, f1);
    E2E_ASSERT_EQ(timeline.Size(), static_cast<size_t>(1));

    prism::BitmapSubtitleFrame polled;
    E2E_ASSERT_TRUE(timeline.Poll(1000, polled));
    E2E_ASSERT_EQ(polled.startMs, 1000);
    E2E_ASSERT_TRUE(polled.openEnded);
    E2E_ASSERT_EQ(polled.endMs, 1000 + prism::BitmapCueTimeline::kOpenEndedFallbackDurationMs);

    // Empty PGS clear packet at 3500ms closes previous open-ended cue
    timeline.PushDecodedSubtitle(3500, 0, 0, false, prism::BitmapSubtitleFrame{});
    E2E_ASSERT_TRUE(timeline.Poll(3499, polled));
    E2E_ASSERT_FALSE(polled.openEnded);
    E2E_ASSERT_EQ(polled.endMs, 3500);
    E2E_ASSERT_FALSE(timeline.Poll(3500, polled));
    E2E_ASSERT_EQ(timeline.Size(), static_cast<size_t>(0));

    // VobSub finite duration cue [10100, 12500)
    prism::BitmapSubtitleFrame f2;
    f2.width = 2; f2.height = 2;
    f2.rgba.assign(2 * 2 * 4, 128);
    timeline.PushDecodedSubtitle(10000, 100, 2500, true, f2);
    E2E_ASSERT_FALSE(timeline.Poll(10099, polled));
    E2E_ASSERT_TRUE(timeline.Poll(10100, polled));
    E2E_ASSERT_EQ(polled.startMs, 10100);
    E2E_ASSERT_EQ(polled.endMs, 12500);
    E2E_ASSERT_FALSE(timeline.Poll(12500, polled));

    timeline.PushDecodedSubtitle(20000, 0, 1000, true, f2);
    E2E_ASSERT_EQ(timeline.Size(), static_cast<size_t>(1));
    timeline.Clear();
    E2E_ASSERT_EQ(timeline.Size(), static_cast<size_t>(0));
}
#endif // PRISM_HAS_BITMAP_SUB_H

#if PRISM_HAS_METADATA_PROBE_H
// ============================================================================
// Tier 1 & Tier 2: Production M2 Chapter & Thumbnail Tests (metadata_probe.cpp)
// ============================================================================

E2E_TEST(T1, Chapter_ProdTicksToMsAndNormalizeBackfill) {
    // 128-bit safe Matroska nanosecond timebase: 10800s -> 10,800,000 ms
    E2E_ASSERT_EQ(prism::TicksToMs(10800000000000LL, 1, 1000000000), 10800000LL);
    // Truncation semantics: (1 * 1001 * 1000) / 2000 = 500 (not rounded 501)
    E2E_ASSERT_EQ(prism::TicksToMs(1, 1001, 2000), 500LL);
    // Invalid / non-positive inputs -> 0
    E2E_ASSERT_EQ(prism::TicksToMs(-5, 1, 1000), 0LL);
    E2E_ASSERT_EQ(prism::TicksToMs(100, 0, 1000), 0LL);
    E2E_ASSERT_EQ(prism::TicksToMs(100, 1, 0), 0LL);

    std::vector<prism::MediaChapter> chapters{
        {9, -250, 0, ""},
        {4, 60000, 60000, "Act I"},
        {7, 180000, 0, ""},
    };
    prism::NormalizeChapters(chapters, 300000);
    E2E_ASSERT_EQ(chapters.size(), static_cast<size_t>(3));

    E2E_ASSERT_EQ(chapters[0].index, 0);
    E2E_ASSERT_EQ(chapters[0].startMs, 0);
    E2E_ASSERT_EQ(chapters[0].endMs, 60000);
    E2E_ASSERT_EQ(chapters[0].title, "Chapter 1");

    E2E_ASSERT_EQ(chapters[1].index, 1);
    E2E_ASSERT_EQ(chapters[1].startMs, 60000);
    E2E_ASSERT_EQ(chapters[1].endMs, 180000);
    E2E_ASSERT_EQ(chapters[1].title, "Act I");

    E2E_ASSERT_EQ(chapters[2].index, 2);
    E2E_ASSERT_EQ(chapters[2].startMs, 180000);
    E2E_ASSERT_EQ(chapters[2].endMs, 300000);
    E2E_ASSERT_EQ(chapters[2].title, "Chapter 3");
}

E2E_TEST(T2, Thumbnail_ProdComputeDimensionsClampAndEvenAlign) {
    int32_t w = 0, h = 0;
    E2E_ASSERT_FALSE(prism::ComputeThumbnailDimensions(0, 720, 320, w, h));
    E2E_ASSERT_FALSE(prism::ComputeThumbnailDimensions(1280, -10, 320, w, h));

    // maxWidth <= 0 defaults to 320
    E2E_ASSERT_TRUE(prism::ComputeThumbnailDimensions(1280, 720, 0, w, h));
    E2E_ASSERT_EQ(w, 320);
    E2E_ASSERT_EQ(h, 180);

    // maxWidth < 32 clamps to 32
    E2E_ASSERT_TRUE(prism::ComputeThumbnailDimensions(64, 64, 4, w, h));
    E2E_ASSERT_EQ(w, 32);
    E2E_ASSERT_EQ(h, 32);

    // maxWidth > 1920 clamps to 1920
    E2E_ASSERT_TRUE(prism::ComputeThumbnailDimensions(3840, 2160, 4096, w, h));
    E2E_ASSERT_EQ(w, 1920);
    E2E_ASSERT_EQ(h, 1080);

    // Odd aspect-ratio result aligns down to even >= 2
    E2E_ASSERT_TRUE(prism::ComputeThumbnailDimensions(100, 101, 50, w, h));
    E2E_ASSERT_EQ(w, 50);
    E2E_ASSERT_EQ(h, 50);

    // Portrait 1080x1920 @ maxWidth=320 -> 320x568
    E2E_ASSERT_TRUE(prism::ComputeThumbnailDimensions(1080, 1920, 320, w, h));
    E2E_ASSERT_EQ(w, 320);
    E2E_ASSERT_EQ(h, 568);
}
#endif // PRISM_HAS_METADATA_PROBE_H

#if PRISM_HAS_UNIFIED_PLAYER_H
// Reserved for progressive M4 UnifiedPlayer native host tests once unified_player.h lands.
#endif

} // namespace

int main() {
    return prism_e2e::RunAllE2ETests("e2e_media_dsp_test");
}

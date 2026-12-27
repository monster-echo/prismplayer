#include "unified_player.h"
#include "xcomponent_bridge.h"

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstring>
#include <unistd.h>

#ifdef __OHOS__
#include <sys/mman.h>
#include <hilog/log.h>
#include <multimedia/player_framework/native_avbuffer.h>
#include <multimedia/player_framework/native_avcapability.h>
#include <multimedia/player_framework/native_avcodec_base.h>
#include <multimedia/player_framework/native_avcodec_videodecoder.h>
#include <multimedia/player_framework/native_avformat.h>
#include <native_buffer/native_buffer.h>
#include <native_window/external_window.h>
#include <ohaudio/native_audiorenderer.h>
#include <ohaudio/native_audiostreambuilder.h>
#ifdef PRISM_ENABLE_DAV1D
#include <dav1d/dav1d.h>
#endif
#undef LOG_TAG
#define LOG_TAG "PrismUnified"
#define UP_LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define UP_LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define UP_LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)
#else
#define UP_LOGI(...) ((void)0)
#define UP_LOGW(...) ((void)0)
#define UP_LOGE(...) ((void)0)
#endif

#if defined(__OHOS__) || defined(PRISM_ENABLE_FFMPEG)
#include "ffmpeg_tracks.h"
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavcodec/bsf.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/channel_layout.h>
#include <libavutil/dict.h>
#include <libavutil/imgutils.h>
#include <libavutil/mathematics.h>
#include <libswresample/swresample.h>
#include <libswscale/swscale.h>
}
#endif

namespace prism {

void ApplySoftwareVolumeGainS16(int16_t* samples, size_t sampleCount, float volume, int32_t gainPct) {
    if (!samples || sampleCount == 0) return;
    const float clampedVol = std::max(0.0f, std::min(1.0f, volume));
    const float clampedGain = std::max(0.0f, std::min(200.0f, static_cast<float>(gainPct))) / 100.0f;
    const float scale = clampedVol * clampedGain;
    if (std::fabs(scale - 1.0f) < 1e-4f) return;
    if (scale <= 1e-5f) {
        std::memset(samples, 0, sampleCount * sizeof(int16_t));
        return;
    }
    for (size_t i = 0; i < sampleCount; ++i) {
        float x = static_cast<float>(samples[i]) * scale;
        // Soft-knee limiter above 28000 prevents harsh square-wave clipping ("电流破音") at 150%-200% gain
        if (x > 28000.0f) {
            x = 28000.0f + 4767.0f * std::tanh((x - 28000.0f) / 4767.0f);
        } else if (x < -28000.0f) {
            x = -28000.0f + 4767.0f * std::tanh((x + 28000.0f) / 4767.0f);
        }
        int32_t scaled = static_cast<int32_t>(std::lrintf(x));
        if (scaled > 32767) scaled = 32767;
        else if (scaled < -32768) scaled = -32768;
        samples[i] = static_cast<int16_t>(scaled);
    }
}

int64_t ComputeAvSyncDelayMs(int64_t videoPtsMs, int64_t audioClockMs, int32_t audioDelayMs, float rate) {
    const float safeRate = std::max(0.5f, std::min(3.0f, rate));
    const int64_t effectiveAudioMs = audioClockMs - static_cast<int64_t>(audioDelayMs);
    const int64_t diffMs = videoPtsMs - effectiveAudioMs;
    return static_cast<int64_t>(static_cast<double>(diffMs) / static_cast<double>(safeRate));
}

#if defined(__OHOS__)

namespace {

constexpr int32_t kAudioSampleRate = 48000;
constexpr int32_t kAudioChannels = 2;
constexpr int32_t kAudioBytesPerSec = kAudioSampleRate * kAudioChannels * 2;
constexpr size_t kAudioRingCapacityBytes = static_cast<size_t>(kAudioBytesPerSec) * 2; // 2s PCM buffer

struct AudioRingBuffer {
    std::mutex mutex;
    std::vector<uint8_t> buf;
    size_t readPos = 0;
    size_t writePos = 0;
    size_t size = 0;

    AudioRingBuffer() : buf(kAudioRingCapacityBytes, 0) {}

    void Clear() {
        std::lock_guard<std::mutex> lock(mutex);
        readPos = 0;
        writePos = 0;
        size = 0;
    }

    size_t Write(const uint8_t* data, size_t len) {
        std::lock_guard<std::mutex> lock(mutex);
        size_t avail = buf.size() - size;
        // Align to 4-byte S16LE stereo frame boundary to prevent channel/byte-order misalignment static
        size_t toWrite = std::min(len, avail) & ~static_cast<size_t>(3);
        if (toWrite == 0) return 0;
        size_t first = std::min(toWrite, buf.size() - writePos);
        std::memcpy(buf.data() + writePos, data, first);
        if (toWrite > first) {
            std::memcpy(buf.data(), data + first, toWrite - first);
        }
        writePos = (writePos + toWrite) % buf.size();
        size += toWrite;
        return toWrite;
    }

    size_t Read(uint8_t* out, size_t len) {
        std::lock_guard<std::mutex> lock(mutex);
        size_t toRead = std::min(len, size) & ~static_cast<size_t>(3);
        if (toRead == 0) return 0;
        size_t first = std::min(toRead, buf.size() - readPos);
        std::memcpy(out, buf.data() + readPos, first);
        if (toRead > first) {
            std::memcpy(out + first, buf.data(), toRead - first);
        }
        readPos = (readPos + toRead) % buf.size();
        size -= toRead;
        return toRead;
    }

    size_t BufferedBytes() {
        std::lock_guard<std::mutex> lock(mutex);
        return size;
    }
};

struct AudioRendererContext {
    AudioRingBuffer ring;
    std::atomic<bool> paused{false};
    std::atomic<float>* volume = nullptr;
    std::atomic<int32_t>* gainPct = nullptr;
};

int32_t OnAudioWriteData(OH_AudioRenderer* /*renderer*/, void* userData, void* buffer, int32_t length) {
    if (!userData || !buffer || length <= 0) return 0;
    auto* ctx = static_cast<AudioRendererContext*>(userData);
    auto* dst = static_cast<uint8_t*>(buffer);
    if (ctx->paused.load(std::memory_order_relaxed)) {
        std::memset(dst, 0, static_cast<size_t>(length));
        return 0;
    }
    size_t got = ctx->ring.Read(dst, static_cast<size_t>(length));
    if (got > 0 && ctx->volume && ctx->gainPct) {
        ApplySoftwareVolumeGainS16(reinterpret_cast<int16_t*>(dst),
                                   got / sizeof(int16_t),
                                   ctx->volume->load(std::memory_order_relaxed),
                                   ctx->gainPct->load(std::memory_order_relaxed));
    }
    if (got < static_cast<size_t>(length)) {
        // Short fade-out ramp on underrun tail avoids sharp DC step clicks
        if (got >= 32) {
            auto* s16 = reinterpret_cast<int16_t*>(dst);
            size_t totalSamples = got / 2;
            size_t ramp = std::min<size_t>(16, totalSamples);
            for (size_t i = 0; i < ramp; ++i) {
                float factor = static_cast<float>(ramp - 1 - i) / static_cast<float>(ramp);
                s16[totalSamples - ramp + i] = static_cast<int16_t>(s16[totalSamples - ramp + i] * factor);
            }
        }
        std::memset(dst + got, 0, static_cast<size_t>(length) - got);
    }
    return 0;
}

struct QueuedPacket {
    AVPacket* pkt = nullptr;
    int32_t serial = 0;
};

class PacketQueue {
public:
    explicit PacketQueue(size_t maxCount) : maxCount_(maxCount) {}

    ~PacketQueue() {
        Flush(0);
    }

    bool Push(AVPacket* pkt, int32_t serial, const std::atomic<bool>& stopFlag, const std::atomic<bool>& seekFlag) {
        std::unique_lock<std::mutex> lk(mutex_);
        cvNotFull_.wait(lk, [&]() {
            return aborted_ || stopFlag.load() || seekFlag.load() || queue_.size() < maxCount_;
        });
        if (aborted_ || stopFlag.load() || seekFlag.load()) {
            av_packet_free(&pkt);
            return false;
        }
        queue_.push_back({pkt, serial});
        cvNotEmpty_.notify_one();
        return true;
    }

    bool Pop(QueuedPacket& out, const std::atomic<bool>& stopFlag) {
        std::unique_lock<std::mutex> lk(mutex_);
        cvNotEmpty_.wait_for(lk, std::chrono::milliseconds(15), [&]() {
            return aborted_ || stopFlag.load() || !queue_.empty();
        });
        if (aborted_ || stopFlag.load() || queue_.empty()) return false;
        out = queue_.front();
        queue_.pop_front();
        cvNotFull_.notify_one();
        return true;
    }

    void Flush(int32_t newSerial) {
        std::lock_guard<std::mutex> lk(mutex_);
        while (!queue_.empty()) {
            AVPacket* p = queue_.front().pkt;
            queue_.pop_front();
            av_packet_free(&p);
        }
        serial_ = newSerial;
        cvNotFull_.notify_all();
        cvNotEmpty_.notify_all();
    }

    void Abort() {
        std::lock_guard<std::mutex> lk(mutex_);
        aborted_ = true;
        cvNotFull_.notify_all();
        cvNotEmpty_.notify_all();
    }

    size_t Size() {
        std::lock_guard<std::mutex> lk(mutex_);
        return queue_.size();
    }

private:
    size_t maxCount_;
    std::mutex mutex_;
    std::condition_variable cvNotEmpty_;
    std::condition_variable cvNotFull_;
    std::deque<QueuedPacket> queue_;
    int32_t serial_ = 0;
    bool aborted_ = false;
};

struct HwVideoDecoderCtx {
    OH_AVCodec* codec = nullptr;
    std::mutex inMutex;
    std::condition_variable inCv;
    std::deque<std::pair<uint32_t, OH_AVBuffer*>> freeInputs;
    std::atomic<bool> hasError{false};
    std::atomic<int64_t> lastRenderedPtsMs{0};
};

void OnVdecError(OH_AVCodec* /*codec*/, int32_t errorCode, void* userData) {
    if (!userData) return;
    auto* ctx = static_cast<HwVideoDecoderCtx*>(userData);
    UP_LOGW("OH_VideoDecoder error code=%{public}d, will fallback to SW", errorCode);
    ctx->hasError.store(true);
    ctx->inCv.notify_all();
}

void OnVdecStreamChanged(OH_AVCodec* /*codec*/, OH_AVFormat* /*format*/, void* /*userData*/) {}

void OnVdecNeedInputBuffer(OH_AVCodec* /*codec*/, uint32_t index, OH_AVBuffer* buffer, void* userData) {
    if (!userData || !buffer) return;
    auto* ctx = static_cast<HwVideoDecoderCtx*>(userData);
    {
        std::lock_guard<std::mutex> lock(ctx->inMutex);
        ctx->freeInputs.emplace_back(index, buffer);
    }
    ctx->inCv.notify_one();
}

void OnVdecNewOutputBuffer(OH_AVCodec* codec, uint32_t index, OH_AVBuffer* buffer, void* userData) {
    if (!codec || !userData) return;
    auto* ctx = static_cast<HwVideoDecoderCtx*>(userData);
    if (buffer) {
        OH_AVCodecBufferAttr attr{};
        if (OH_AVBuffer_GetBufferAttr(buffer, &attr) == AV_ERR_OK) {
            ctx->lastRenderedPtsMs.store(attr.pts / 1000, std::memory_order_relaxed);
        }
    }
    OH_VideoDecoder_RenderOutputBuffer(codec, index);
}

const char* MapAvCodecToOhosMime(AVCodecID id) {
    switch (id) {
        case AV_CODEC_ID_HEVC: return OH_AVCODEC_MIMETYPE_VIDEO_HEVC;
        case AV_CODEC_ID_H264: return OH_AVCODEC_MIMETYPE_VIDEO_AVC;
        case AV_CODEC_ID_VP9: return "video/x-vnd.on2.vp9";
        case AV_CODEC_ID_AV1: return "video/av01";
        default: return nullptr;
    }
}

struct FdAvioState {
    int fd = -1;
    int64_t offset = 0;
    int64_t size = 0;
    int64_t pos = 0;
};

int ReadFdAvio(void* opaque, uint8_t* buf, int bufSize) {
    auto* st = static_cast<FdAvioState*>(opaque);
    if (!st || st->fd < 0 || bufSize <= 0) return AVERROR_EOF;
    int64_t toRead = bufSize;
    if (st->size > 0) {
        int64_t remain = st->size - st->pos;
        if (remain <= 0) return AVERROR_EOF;
        if (toRead > remain) toRead = remain;
    }
    ssize_t n = pread(st->fd, buf, static_cast<size_t>(toRead), static_cast<off_t>(st->offset + st->pos));
    if (n <= 0) return AVERROR_EOF;
    st->pos += n;
    return static_cast<int>(n);
}

int64_t SeekFdAvio(void* opaque, int64_t offset, int whence) {
    auto* st = static_cast<FdAvioState*>(opaque);
    if (!st || st->fd < 0) return -1;
    if (whence == AVSEEK_SIZE) {
        return st->size > 0 ? st->size : -1;
    }
    int64_t target = 0;
    if (whence == SEEK_SET) target = offset;
    else if (whence == SEEK_CUR) target = st->pos + offset;
    else if (whence == SEEK_END) target = (st->size > 0 ? st->size : 0) + offset;
    else return -1;
    if (target < 0) target = 0;
    if (st->size > 0 && target > st->size) target = st->size;
    st->pos = target;
    return target;
}

/**
 * Zero-swscale fast path: writes 8-bit or 10-bit YUV420 directly to OHNativeWindow in
 * NATIVEBUFFER_PIXEL_FMT_YCBCR_420_SP (NV12), letting GPU/Display hardware perform YUV->RGB!
 * For 4K (>1920px wide), performs fast 2x downscale to ~1920x1080 NV12 (~1.5ms/frame on ARM64).
 */
void RenderYuv420ToNv12Window(OHNativeWindow* win,
                              int& winGeomW, int& winGeomH, int& winFmt,
                              const uint8_t* srcY, const uint8_t* srcU, const uint8_t* srcV,
                              int strideY, int strideUV,
                              int srcW, int srcH, int bpc) {
    if (!win || !srcY || !srcU || !srcV || srcW <= 0 || srcH <= 0) return;
    const bool halfScale = (srcW > 1920 && srcH > 1080);
    const int dstW = std::max(2, (halfScale ? (srcW / 2) : srcW) & ~1);
    const int dstH = std::max(2, (halfScale ? (srcH / 2) : srcH) & ~1);

    if (winGeomW != dstW || winGeomH != dstH || winFmt != NATIVEBUFFER_PIXEL_FMT_YCBCR_420_SP) {
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_BUFFER_GEOMETRY, dstW, dstH);
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_FORMAT, NATIVEBUFFER_PIXEL_FMT_YCBCR_420_SP);
        OH_NativeWindow_NativeWindowHandleOpt(
            win, SET_USAGE,
            NATIVEBUFFER_USAGE_CPU_READ | NATIVEBUFFER_USAGE_CPU_WRITE | NATIVEBUFFER_USAGE_MEM_DMA);
        winGeomW = dstW;
        winGeomH = dstH;
        winFmt = NATIVEBUFFER_PIXEL_FMT_YCBCR_420_SP;
    }

    OHNativeWindowBuffer* nwBuf = nullptr;
    int fenceFd = -1;
    if (OH_NativeWindow_NativeWindowRequestBuffer(win, &nwBuf, &fenceFd) != 0 || !nwBuf) return;
    BufferHandle* handle = OH_NativeWindow_GetBufferHandleFromNative(nwBuf);
    if (handle) {
        void* mapped = handle->virAddr;
        bool didMmap = false;
        if (!mapped && handle->fd >= 0 && handle->size > 0) {
            void* ptr = mmap(nullptr, static_cast<size_t>(handle->size),
                             PROT_READ | PROT_WRITE, MAP_SHARED, handle->fd, 0);
            if (ptr != MAP_FAILED) {
                mapped = ptr;
                didMmap = true;
            }
        }
        if (mapped) {
            uint8_t* dstBase = static_cast<uint8_t*>(mapped);
            const int dstStride = handle->stride > 0 ? handle->stride : dstW;
            // NV12 plane offset: Y plane is dstStride * dstH bytes, followed by interleaved UV plane
            uint8_t* dstUVBase = dstBase + static_cast<size_t>(dstStride) * static_cast<size_t>(dstH);
            const int uvH = dstH / 2;
            const int uvW = dstW / 2;

            if (bpc <= 8) {
                if (!halfScale) {
                    for (int y = 0; y < dstH; ++y) {
                        std::memcpy(dstBase + static_cast<size_t>(y) * dstStride,
                                    srcY + static_cast<size_t>(y) * strideY,
                                    static_cast<size_t>(dstW));
                    }
                    for (int y = 0; y < uvH; ++y) {
                        const uint8_t* uRow = srcU + static_cast<size_t>(y) * strideUV;
                        const uint8_t* vRow = srcV + static_cast<size_t>(y) * strideUV;
                        uint8_t* dRow = dstUVBase + static_cast<size_t>(y) * dstStride;
                        for (int x = 0; x < uvW; ++x) {
                            dRow[x * 2] = uRow[x];
                            dRow[x * 2 + 1] = vRow[x];
                        }
                    }
                } else {
                    for (int y = 0; y < dstH; ++y) {
                        const uint8_t* sRow = srcY + static_cast<size_t>(y * 2) * strideY;
                        uint8_t* dRow = dstBase + static_cast<size_t>(y) * dstStride;
                        for (int x = 0; x < dstW; ++x) {
                            dRow[x] = sRow[x * 2];
                        }
                    }
                    for (int y = 0; y < uvH; ++y) {
                        const uint8_t* uRow = srcU + static_cast<size_t>(y * 2) * strideUV;
                        const uint8_t* vRow = srcV + static_cast<size_t>(y * 2) * strideUV;
                        uint8_t* dRow = dstUVBase + static_cast<size_t>(y) * dstStride;
                        for (int x = 0; x < uvW; ++x) {
                            dRow[x * 2] = uRow[x * 2];
                            dRow[x * 2 + 1] = vRow[x * 2];
                        }
                    }
                }
            } else {
                const int shift = (bpc > 8) ? (bpc - 8) : 2;
                const int step = halfScale ? 2 : 1;
                for (int y = 0; y < dstH; ++y) {
                    const uint16_t* sRow = reinterpret_cast<const uint16_t*>(
                        srcY + static_cast<size_t>(y * step) * strideY);
                    uint8_t* dRow = dstBase + static_cast<size_t>(y) * dstStride;
                    for (int x = 0; x < dstW; ++x) {
                        dRow[x] = static_cast<uint8_t>(sRow[x * step] >> shift);
                    }
                }
                for (int y = 0; y < uvH; ++y) {
                    const uint16_t* uRow = reinterpret_cast<const uint16_t*>(
                        srcU + static_cast<size_t>(y * step) * strideUV);
                    const uint16_t* vRow = reinterpret_cast<const uint16_t*>(
                        srcV + static_cast<size_t>(y * step) * strideUV);
                    uint8_t* dRow = dstUVBase + static_cast<size_t>(y) * dstStride;
                    for (int x = 0; x < uvW; ++x) {
                        dRow[x * 2] = static_cast<uint8_t>(uRow[x * step] >> shift);
                        dRow[x * 2 + 1] = static_cast<uint8_t>(vRow[x * step] >> shift);
                    }
                }
            }

            if (didMmap) {
                munmap(mapped, static_cast<size_t>(handle->size));
            }
        }
    }
    Region region{nullptr, 0};
    OH_NativeWindow_NativeWindowFlushBuffer(win, nwBuf, fenceFd, region);
}

void RenderSwFrameRgbaFallback(OHNativeWindow* win,
                               SwsContext*& swsCtx,
                               int& swsSrcW, int& swsSrcH, int& swsSrcFmt,
                               int& winGeomW, int& winGeomH, int& winFmt,
                               const uint8_t* const srcData[4],
                               const int srcLinesize[4],
                               int srcW, int srcH, AVPixelFormat srcFmt) {
    if (!win || srcW <= 0 || srcH <= 0 || srcFmt == AV_PIX_FMT_NONE) return;
    int dstW = srcW;
    int dstH = srcH;
    if (dstW > 1920) {
        dstH = static_cast<int>((static_cast<int64_t>(srcH) * 1920) / srcW);
        dstW = 1920;
    }
    dstW = std::max(2, dstW & ~1);
    dstH = std::max(2, dstH & ~1);

    if (winGeomW != dstW || winGeomH != dstH || winFmt != NATIVEBUFFER_PIXEL_FMT_RGBA_8888) {
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_BUFFER_GEOMETRY, dstW, dstH);
        OH_NativeWindow_NativeWindowHandleOpt(win, SET_FORMAT, NATIVEBUFFER_PIXEL_FMT_RGBA_8888);
        OH_NativeWindow_NativeWindowHandleOpt(
            win, SET_USAGE,
            NATIVEBUFFER_USAGE_CPU_READ | NATIVEBUFFER_USAGE_CPU_WRITE | NATIVEBUFFER_USAGE_MEM_DMA);
        winGeomW = dstW;
        winGeomH = dstH;
        winFmt = NATIVEBUFFER_PIXEL_FMT_RGBA_8888;
    }
    if (!swsCtx || swsSrcW != srcW || swsSrcH != srcH || swsSrcFmt != static_cast<int>(srcFmt)) {
        if (swsCtx) sws_freeContext(swsCtx);
        swsCtx = sws_getContext(srcW, srcH, srcFmt, dstW, dstH, AV_PIX_FMT_RGBA,
                                SWS_FAST_BILINEAR, nullptr, nullptr, nullptr);
        swsSrcW = srcW;
        swsSrcH = srcH;
        swsSrcFmt = static_cast<int>(srcFmt);
    }
    if (!swsCtx) return;

    OHNativeWindowBuffer* nwBuf = nullptr;
    int fenceFd = -1;
    if (OH_NativeWindow_NativeWindowRequestBuffer(win, &nwBuf, &fenceFd) != 0 || !nwBuf) return;
    BufferHandle* handle = OH_NativeWindow_GetBufferHandleFromNative(nwBuf);
    if (handle) {
        void* mapped = handle->virAddr;
        bool didMmap = false;
        if (!mapped && handle->fd >= 0 && handle->size > 0) {
            void* ptr = mmap(nullptr, static_cast<size_t>(handle->size),
                             PROT_READ | PROT_WRITE, MAP_SHARED, handle->fd, 0);
            if (ptr != MAP_FAILED) {
                mapped = ptr;
                didMmap = true;
            }
        }
        if (mapped) {
            uint8_t* dstSlice[4] = { static_cast<uint8_t*>(mapped), nullptr, nullptr, nullptr };
            int dstStride[4] = { handle->stride > 0 ? handle->stride : dstW * 4, 0, 0, 0 };
            sws_scale(swsCtx, srcData, srcLinesize, 0, srcH, dstSlice, dstStride);
            if (didMmap) {
                munmap(mapped, static_cast<size_t>(handle->size));
            }
        }
    }
    Region region{nullptr, 0};
    OH_NativeWindow_NativeWindowFlushBuffer(win, nwBuf, fenceFd, region);
}

#ifdef PRISM_ENABLE_DAV1D
AVPixelFormat Dav1dToAvPixFmt(Dav1dPixelLayout layout, int bpc) {
    if (bpc <= 8) {
        if (layout == DAV1D_PIXEL_LAYOUT_I420) return AV_PIX_FMT_YUV420P;
        if (layout == DAV1D_PIXEL_LAYOUT_I422) return AV_PIX_FMT_YUV422P;
        if (layout == DAV1D_PIXEL_LAYOUT_I444) return AV_PIX_FMT_YUV444P;
        return AV_PIX_FMT_GRAY8;
    }
    if (bpc == 10) {
        if (layout == DAV1D_PIXEL_LAYOUT_I420) return AV_PIX_FMT_YUV420P10LE;
        if (layout == DAV1D_PIXEL_LAYOUT_I422) return AV_PIX_FMT_YUV422P10LE;
        if (layout == DAV1D_PIXEL_LAYOUT_I444) return AV_PIX_FMT_YUV444P10LE;
        return AV_PIX_FMT_GRAY10LE;
    }
    return AV_PIX_FMT_NONE;
}
#endif

} // namespace

#endif // __OHOS__

UnifiedPlayerEngine::UnifiedPlayerEngine(int32_t id) : id_(id) {}

UnifiedPlayerEngine::~UnifiedPlayerEngine() {
    Destroy();
}

void UnifiedPlayerEngine::EmitEvent(const UnifiedPlayerEvent& event) {
    UnifiedPlayerEventCallback cb;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        cb = eventCallback_;
    }
    if (cb) {
        cb(event);
    }
}

bool UnifiedPlayerEngine::BindSurface(const std::string& surfaceId) {
    if (destroyed_.load() || surfaceId.empty()) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    surfaceId_ = surfaceId;
#ifdef __OHOS__
    window_ = XComponentBridge::Instance().GetWindow(surfaceId);
#endif
    return true;
}

bool UnifiedPlayerEngine::SetUrlSource(const std::string& url, const std::string& headersJson) {
    if (destroyed_.load() || url.empty()) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (sourceFd_ >= 0) {
        close(sourceFd_);
        sourceFd_ = -1;
    }
    sourceUrl_ = url;
    headersJson_ = headersJson;
    useFdSource_ = false;
    return true;
}

bool UnifiedPlayerEngine::SetFdSource(int32_t fd, int64_t offset, int64_t size) {
    if (destroyed_.load() || fd < 0) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    if (sourceFd_ >= 0) {
        close(sourceFd_);
        sourceFd_ = -1;
    }
    sourceFd_ = dup(fd);
    if (sourceFd_ < 0) return false;
    sourceOffset_ = std::max<int64_t>(0, offset);
    sourceSize_ = std::max<int64_t>(0, size);
    useFdSource_ = true;
    sourceUrl_.clear();
    return true;
}

bool UnifiedPlayerEngine::Prepare() {
    if (destroyed_.load()) return false;
    StopWorkerThreads();
    {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!useFdSource_ && sourceUrl_.empty()) return false;
        stopRequested_.store(false);
        prepared_.store(false);
        playing_.store(false);
        paused_.store(false);
        seekRequested_.store(false);
        positionMs_.store(0);
    }
    workerThread_ = std::thread(&UnifiedPlayerEngine::DemuxAndDecodeLoop, this);
    return true;
}

bool UnifiedPlayerEngine::Play() {
    if (destroyed_.load()) return false;
    playing_.store(true);
    paused_.store(false);
    cv_.notify_all();
    UnifiedPlayerEvent ev;
    ev.type = "state";
    ev.state = 3;
    EmitEvent(ev);
    return true;
}

bool UnifiedPlayerEngine::Pause() {
    if (destroyed_.load()) return false;
    paused_.store(true);
    playing_.store(false);
    cv_.notify_all();
    UnifiedPlayerEvent ev;
    ev.type = "state";
    ev.state = 4;
    EmitEvent(ev);
    return true;
}

bool UnifiedPlayerEngine::Stop() {
    if (destroyed_.load()) return false;
    StopWorkerThreads();
    UnifiedPlayerEvent ev;
    ev.type = "state";
    ev.state = 5;
    EmitEvent(ev);
    return true;
}

bool UnifiedPlayerEngine::Seek(int64_t positionMs) {
    if (destroyed_.load()) return false;
    const int64_t clamped = std::max<int64_t>(0, positionMs);
    seekTargetMs_.store(clamped);
    seekRequested_.store(true);
    positionMs_.store(clamped);
    cv_.notify_all();
    return true;
}

bool UnifiedPlayerEngine::SetRate(float rate) {
    if (destroyed_.load()) return false;
    rate_.store(std::max(0.5f, std::min(3.0f, rate)));
    return true;
}

bool UnifiedPlayerEngine::SetVolume(float volume) {
    if (destroyed_.load()) return false;
    volume_.store(std::max(0.0f, std::min(1.0f, volume)));
    return true;
}

bool UnifiedPlayerEngine::SetVolumeGain(int32_t gainPct) {
    if (destroyed_.load()) return false;
    volumeGainPct_.store(std::max(0, std::min(200, gainPct)));
    return true;
}

bool UnifiedPlayerEngine::SetAudioDelay(int32_t delayMs) {
    if (destroyed_.load()) return false;
    audioDelayMs_.store(std::max(-2000, std::min(2000, delayMs)));
    return true;
}

std::vector<TrackInfo> UnifiedPlayerEngine::GetTracks() {
    if (destroyed_.load()) return {};
    std::lock_guard<std::mutex> lock(mutex_);
    return tracks_;
}

bool UnifiedPlayerEngine::SelectTrack(int32_t trackIndex) {
    if (destroyed_.load() || trackIndex < 0) return false;
    std::lock_guard<std::mutex> lock(mutex_);
    for (const auto& t : tracks_) {
        if (t.index == trackIndex && t.trackType == 0) {
            pendingAudioStream_.store(trackIndex);
            return true;
        }
    }
    return false;
}

void UnifiedPlayerEngine::SetEventCallback(UnifiedPlayerEventCallback callback) {
    std::lock_guard<std::mutex> lock(mutex_);
    eventCallback_ = std::move(callback);
}

void UnifiedPlayerEngine::StopWorkerThreads() {
    stopRequested_.store(true);
    playing_.store(false);
    paused_.store(false);
    cv_.notify_all();
    if (workerThread_.joinable()) {
        workerThread_.join();
    }
}

void UnifiedPlayerEngine::Destroy() {
    if (destroyed_.exchange(true)) return;
    StopWorkerThreads();
    std::lock_guard<std::mutex> lock(mutex_);
    eventCallback_ = nullptr;
    if (sourceFd_ >= 0) {
        close(sourceFd_);
        sourceFd_ = -1;
    }
    tracks_.clear();
}

void UnifiedPlayerEngine::DemuxAndDecodeLoop() {
#if !defined(__OHOS__)
    prepared_.store(true);
    UnifiedPlayerEvent prep;
    prep.type = "state";
    prep.state = 2;
    EmitEvent(prep);
    return;
#else
    AVFormatContext* fmtCtx = nullptr;
    AVIOContext* avioCtx = nullptr;
    uint8_t* avioBuf = nullptr;
    FdAvioState fdState;

    std::string url;
    bool useFd = false;
    OHNativeWindow* win = nullptr;
    {
        std::lock_guard<std::mutex> lock(mutex_);
        url = sourceUrl_;
        useFd = useFdSource_;
        if (useFd) {
            fdState.fd = sourceFd_;
            fdState.offset = sourceOffset_;
            fdState.size = sourceSize_;
            fdState.pos = 0;
        }
        win = window_ ? window_ : (!surfaceId_.empty() ? XComponentBridge::Instance().GetWindow(surfaceId_) : nullptr);
    }

    int openRc = -1;
    if (useFd && fdState.fd >= 0) {
        fmtCtx = avformat_alloc_context();
        avioBuf = static_cast<uint8_t*>(av_malloc(65536));
        avioCtx = avio_alloc_context(avioBuf, 65536, 0, &fdState, &ReadFdAvio, nullptr, &SeekFdAvio);
        fmtCtx->pb = avioCtx;
        openRc = avformat_open_input(&fmtCtx, nullptr, nullptr, nullptr);
    } else if (!url.empty()) {
        AVDictionary* opts = nullptr;
        av_dict_set(&opts, "reconnect", "1", 0);
        av_dict_set(&opts, "reconnect_streamed", "1", 0);
        av_dict_set(&opts, "rw_timeout", "10000000", 0);
        openRc = avformat_open_input(&fmtCtx, url.c_str(), nullptr, &opts);
        av_dict_free(&opts);
    }

    if (openRc < 0 || !fmtCtx || avformat_find_stream_info(fmtCtx, nullptr) < 0) {
        UnifiedPlayerEvent err;
        err.type = "error";
        err.errorCode = openRc;
        err.errorMsg = "Unified pipeline failed to open media stream";
        EmitEvent(err);
        if (fmtCtx) avformat_close_input(&fmtCtx);
        if (avioCtx) {
            av_freep(&avioCtx->buffer);
            avio_context_free(&avioCtx);
        }
        return;
    }

    int videoIdx = av_find_best_stream(fmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
    std::atomic<int> audioIdx{av_find_best_stream(fmtCtx, AVMEDIA_TYPE_AUDIO, -1, -1, nullptr, 0)};
    selectedAudioStream_.store(audioIdx.load());

    auto discovered = ReadContainerTracks(fmtCtx);
    {
        std::lock_guard<std::mutex> lock(mutex_);
        tracks_ = discovered;
    }

    int64_t durMs = (fmtCtx->duration > 0) ? (fmtCtx->duration / 1000) : 0;
    durationMs_.store(durMs);
    if (durMs > 0) {
        UnifiedPlayerEvent de;
        de.type = "duration";
        de.durationMs = durMs;
        EmitEvent(de);
    }

    if (videoIdx >= 0) {
        AVStream* vst = fmtCtx->streams[videoIdx];
        UnifiedPlayerEvent re;
        re.type = "resolution";
        re.width = vst->codecpar->width;
        re.height = vst->codecpar->height;
        EmitEvent(re);
    }

    // Shared 3-thread queues & clocks
    PacketQueue audioQ(240);
    PacketQueue videoQ(90);
    std::atomic<int32_t> serial{1};
    std::atomic<int64_t> audioClockMs{0};
    std::atomic<int64_t> videoClockMs{0};

    AudioRendererContext audioCtx;
    audioCtx.volume = &volume_;
    audioCtx.gainPct = &volumeGainPct_;

    // Independent Audio Decode + OHAudio Renderer Thread (never blocked by 4K video decode!)
    std::thread audioThread([&]() {
        AVCodecContext* aDec = nullptr;
        SwrContext* swrCtx = nullptr;
        OH_AudioStreamBuilder* aBuilder = nullptr;
        OH_AudioRenderer* aRenderer = nullptr;
        bool rendererRunning = false;
        int openedIdx = -1;
        int32_t lastSerial = serial.load();
        int swrInFmt = -1;
        int swrInRate = 0;
        int swrInCh = 0;
        float appliedSpeed = 1.0f;

        auto openAudio = [&](int idx) {
            if (swrCtx) swr_free(&swrCtx);
            swrInFmt = -1;
            swrInRate = 0;
            swrInCh = 0;
            if (aDec) avcodec_free_context(&aDec);
            openedIdx = -1;
            if (idx < 0 || idx >= static_cast<int>(fmtCtx->nb_streams)) return;
            AVStream* ast = fmtCtx->streams[idx];
            const AVCodec* dec = avcodec_find_decoder(ast->codecpar->codec_id);
            if (!dec) return;
            aDec = avcodec_alloc_context3(dec);
            if (!aDec || avcodec_parameters_to_context(aDec, ast->codecpar) < 0 ||
                avcodec_open2(aDec, dec, nullptr) < 0) {
                avcodec_free_context(&aDec);
                return;
            }
            openedIdx = idx;
        };

        auto ensureSwrForFrame = [&](AVFrame* f) -> bool {
            const int inFmt = f->format;
            const int inRate = f->sample_rate > 0 ? f->sample_rate : (aDec->sample_rate > 0 ? aDec->sample_rate : kAudioSampleRate);
            const int inCh = f->ch_layout.nb_channels > 0 ? f->ch_layout.nb_channels : 2;
            if (swrCtx && swrInFmt == inFmt && swrInRate == inRate && swrInCh == inCh) {
                return true;
            }
            if (swrCtx) swr_free(&swrCtx);
            AVChannelLayout outLayout = AV_CHANNEL_LAYOUT_STEREO;
            AVChannelLayout inLayout{};
            if (f->ch_layout.nb_channels > 0) {
                av_channel_layout_copy(&inLayout, &f->ch_layout);
            } else {
                av_channel_layout_default(&inLayout, inCh);
            }
            int rc = swr_alloc_set_opts2(
                &swrCtx, &outLayout, AV_SAMPLE_FMT_S16, kAudioSampleRate,
                &inLayout, static_cast<AVSampleFormat>(inFmt), inRate,
                0, nullptr);
            av_channel_layout_uninit(&inLayout);
            if (rc < 0 || !swrCtx || swr_init(swrCtx) < 0) {
                swr_free(&swrCtx);
                return false;
            }
            swrInFmt = inFmt;
            swrInRate = inRate;
            swrInCh = inCh;
            UP_LOGI("Unified SwrContext initialized: fmt=%{public}d rate=%{public}d ch=%{public}d -> S16 48000 stereo",
                    inFmt, inRate, inCh);
            return true;
        };

        if (audioIdx.load() >= 0) {
            openAudio(audioIdx.load());
            if (OH_AudioStreamBuilder_Create(&aBuilder, AUDIOSTREAM_TYPE_RENDERER) == AUDIOSTREAM_SUCCESS) {
                OH_AudioStreamBuilder_SetSamplingRate(aBuilder, kAudioSampleRate);
                OH_AudioStreamBuilder_SetChannelCount(aBuilder, kAudioChannels);
                OH_AudioStreamBuilder_SetSampleFormat(aBuilder, AUDIOSTREAM_SAMPLE_S16LE);
                OH_AudioStreamBuilder_SetEncodingType(aBuilder, AUDIOSTREAM_ENCODING_TYPE_RAW);
                OH_AudioStreamBuilder_SetRendererInfo(aBuilder, AUDIOSTREAM_USAGE_MOVIE);
                OH_AudioRenderer_Callbacks acbs{};
                acbs.OH_AudioRenderer_OnWriteData = &OnAudioWriteData;
                OH_AudioStreamBuilder_SetRendererCallback(aBuilder, acbs, &audioCtx);
                if (OH_AudioStreamBuilder_GenerateRenderer(aBuilder, &aRenderer) != AUDIOSTREAM_SUCCESS) {
                    aRenderer = nullptr;
                }
            }
        }

        AVFrame* aFrame = av_frame_alloc();
        std::vector<uint8_t> pcmScratch(65536);

        while (!stopRequested_.load()) {
            const bool active = playing_.load() && !paused_.load();
            if (!active) {
                if (rendererRunning && aRenderer) {
                    audioCtx.paused.store(true);
                    OH_AudioRenderer_Pause(aRenderer);
                    rendererRunning = false;
                }
                std::this_thread::sleep_for(std::chrono::milliseconds(15));
                continue;
            }
            if (!rendererRunning && aRenderer && audioCtx.ring.BufferedBytes() >= 38400) {
                audioCtx.paused.store(false);
                OH_AudioRenderer_Start(aRenderer);
                rendererRunning = true;
            }
            if (aRenderer) {
                float wantSpeed = rate_.load(std::memory_order_relaxed);
                if (std::fabs(wantSpeed - appliedSpeed) > 0.01f) {
                    OH_AudioRenderer_SetSpeed(aRenderer, wantSpeed);
                    appliedSpeed = wantSpeed;
                }
            }

            int curAudioIdx = audioIdx.load();
            if (curAudioIdx != openedIdx) {
                audioCtx.ring.Clear();
                openAudio(curAudioIdx);
            }

            QueuedPacket qp;
            if (!audioQ.Pop(qp, stopRequested_)) continue;
            if (qp.serial != serial.load()) {
                av_packet_free(&qp.pkt);
                continue;
            }
            if (qp.serial != lastSerial) {
                lastSerial = qp.serial;
                if (aDec) avcodec_flush_buffers(aDec);
                audioCtx.ring.Clear();
            }

            if (aDec && avcodec_send_packet(aDec, qp.pkt) == 0) {
                while (avcodec_receive_frame(aDec, aFrame) == 0) {
                    if (qp.serial != serial.load() || stopRequested_.load()) {
                        av_frame_unref(aFrame);
                        break;
                    }
                    if (!ensureSwrForFrame(aFrame)) {
                        av_frame_unref(aFrame);
                        continue;
                    }
                    int64_t framePtsMs = -1;
                    if (aFrame->pts != AV_NOPTS_VALUE && openedIdx >= 0) {
                        AVRational tb = fmtCtx->streams[openedIdx]->time_base;
                        framePtsMs = static_cast<int64_t>(av_rescale_q(aFrame->pts, tb, {1, 1000}));
                    }
                    int maxOut = av_rescale_rnd(
                        swr_get_delay(swrCtx, swrInRate) + aFrame->nb_samples,
                        kAudioSampleRate, swrInRate > 0 ? swrInRate : kAudioSampleRate, AV_ROUND_UP);
                    size_t needed = static_cast<size_t>(maxOut) * kAudioChannels * 2;
                    if (needed > pcmScratch.size()) pcmScratch.resize(needed);
                    uint8_t* outPtrs[1] = { pcmScratch.data() };
                    int converted = swr_convert(
                        swrCtx, outPtrs, maxOut,
                        const_cast<const uint8_t**>(aFrame->extended_data), aFrame->nb_samples);
                    if (converted > 0) {
                        size_t bytes = static_cast<size_t>(converted) * kAudioChannels * 2;
                        size_t written = 0;
                        while (written < bytes && !stopRequested_.load() && qp.serial == serial.load()) {
                            size_t n = audioCtx.ring.Write(pcmScratch.data() + written, bytes - written);
                            written += n;
                            if (written < bytes) {
                                std::this_thread::sleep_for(std::chrono::milliseconds(4));
                            }
                        }
                        if (framePtsMs >= 0) {
                            int64_t bufferedMs = static_cast<int64_t>(
                                (audioCtx.ring.BufferedBytes() * 1000ULL) / static_cast<size_t>(kAudioBytesPerSec));
                            audioClockMs.store(std::max<int64_t>(0, framePtsMs - bufferedMs), std::memory_order_relaxed);
                        }
                    }
                    av_frame_unref(aFrame);
                }
            }
            av_packet_free(&qp.pkt);
        }

        av_frame_free(&aFrame);
        if (aRenderer) {
            OH_AudioRenderer_Stop(aRenderer);
            OH_AudioRenderer_Release(aRenderer);
        }
        if (aBuilder) OH_AudioStreamBuilder_Destroy(aBuilder);
        if (swrCtx) swr_free(&swrCtx);
        if (aDec) avcodec_free_context(&aDec);
    });

    // Independent Video Decode + Render Thread (OH_AVCodec HW -> dav1d ARM64 NEON -> FFmpeg SW)
    std::thread videoThread([&]() {
        HwVideoDecoderCtx hwCtx;
        AVBSFContext* bsfCtx = nullptr;
        AVCodecContext* swVdec = nullptr;
#ifdef PRISM_ENABLE_DAV1D
        Dav1dContext* dav1dCtx = nullptr;
#endif
        SwsContext* swsCtx = nullptr;
        int swsSrcW = 0, swsSrcH = 0, swsSrcFmt = -1;
        int winGeomW = 0, winGeomH = 0, winFmt = -1;
        bool usingHwVideo = false;
        int32_t lastSerial = serial.load();

        if (videoIdx >= 0) {
            AVStream* vst = fmtCtx->streams[videoIdx];
            const char* mime = MapAvCodecToOhosMime(vst->codecpar->codec_id);
            if (mime && win) {
                OH_AVCodec* vdec = OH_VideoDecoder_CreateByMime(mime);
                if (vdec) {
                    OH_AVFormat* fmt = OH_AVFormat_Create();
                    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_WIDTH, vst->codecpar->width);
                    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_HEIGHT, vst->codecpar->height);
                    OH_AVFormat_SetIntValue(fmt, OH_MD_KEY_PIXEL_FORMAT, AV_PIXEL_FORMAT_NV12);
                    OH_AVCodecCallback cbs{};
                    cbs.onError = &OnVdecError;
                    cbs.onStreamChanged = &OnVdecStreamChanged;
                    cbs.onNeedInputBuffer = &OnVdecNeedInputBuffer;
                    cbs.onNewOutputBuffer = &OnVdecNewOutputBuffer;
                    if (OH_VideoDecoder_RegisterCallback(vdec, cbs, &hwCtx) == AV_ERR_OK &&
                        OH_VideoDecoder_Configure(vdec, fmt) == AV_ERR_OK &&
                        OH_VideoDecoder_SetSurface(vdec, win) == AV_ERR_OK &&
                        OH_VideoDecoder_Prepare(vdec) == AV_ERR_OK &&
                        OH_VideoDecoder_Start(vdec) == AV_ERR_OK) {
                        hwCtx.codec = vdec;
                        usingHwVideo = true;
                        const char* bsfName = (vst->codecpar->codec_id == AV_CODEC_ID_HEVC)
                            ? "hevc_mp4toannexb"
                            : ((vst->codecpar->codec_id == AV_CODEC_ID_H264) ? "h264_mp4toannexb" : nullptr);
                        if (bsfName) {
                            const AVBitStreamFilter* bsf = av_bsf_get_by_name(bsfName);
                            if (bsf && av_bsf_alloc(bsf, &bsfCtx) == 0) {
                                avcodec_parameters_copy(bsfCtx->par_in, vst->codecpar);
                                if (av_bsf_init(bsfCtx) < 0) av_bsf_free(&bsfCtx);
                            }
                        }
                        UP_LOGI("Unified video thread: OH_AVCodec HW mime=%{public}s", mime);
                    } else {
                        OH_VideoDecoder_Destroy(vdec);
                    }
                    OH_AVFormat_Destroy(fmt);
                }
            }

            if (!usingHwVideo) {
#ifdef PRISM_ENABLE_DAV1D
                if (vst->codecpar->codec_id == AV_CODEC_ID_AV1) {
                    Dav1dSettings ds;
                    dav1d_default_settings(&ds);
                    ds.n_threads = 8;
                    ds.max_frame_delay = 8;
                    ds.apply_grain = 0;
                    if (dav1d_open(&dav1dCtx, &ds) == 0 && dav1dCtx) {
                        UP_LOGI("Unified video thread: dav1d 8-thread NEON + NV12 direct output");
                    } else {
                        dav1dCtx = nullptr;
                    }
                }
#endif
                bool hasDav1d = false;
#ifdef PRISM_ENABLE_DAV1D
                hasDav1d = (dav1dCtx != nullptr);
#endif
                if (!hasDav1d) {
                    const AVCodec* dec = avcodec_find_decoder(vst->codecpar->codec_id);
                    if (dec) {
                        swVdec = avcodec_alloc_context3(dec);
                        if (swVdec && avcodec_parameters_to_context(swVdec, vst->codecpar) >= 0) {
                            swVdec->thread_count = 6;
                            if (avcodec_open2(swVdec, dec, nullptr) < 0) avcodec_free_context(&swVdec);
                        }
                    }
                }
            }

            UnifiedPlayerEvent dm;
            dm.type = "decoderMode";
            dm.decoderMode = usingHwVideo ? "hw" : "sw";
            EmitEvent(dm);
        }

        AVPacket* bsfPkt = av_packet_alloc();
        AVFrame* vFrame = av_frame_alloc();

        while (!stopRequested_.load() && videoIdx >= 0) {
            if (!playing_.load() || paused_.load()) {
                std::this_thread::sleep_for(std::chrono::milliseconds(15));
                continue;
            }
            QueuedPacket qp;
            if (!videoQ.Pop(qp, stopRequested_)) continue;
            if (qp.serial != serial.load()) {
                av_packet_free(&qp.pkt);
                continue;
            }
            if (qp.serial != lastSerial) {
                lastSerial = qp.serial;
                if (swVdec) avcodec_flush_buffers(swVdec);
#ifdef PRISM_ENABLE_DAV1D
                if (dav1dCtx) dav1d_flush(dav1dCtx);
#endif
                if (hwCtx.codec) {
                    OH_VideoDecoder_Flush(hwCtx.codec);
                    OH_VideoDecoder_Start(hwCtx.codec);
                }
            }

            AVStream* vst = fmtCtx->streams[videoIdx];
            int64_t ptsMs = (qp.pkt->pts != AV_NOPTS_VALUE)
                ? static_cast<int64_t>(av_rescale_q(qp.pkt->pts, vst->time_base, {1, 1000}))
                : audioClockMs.load(std::memory_order_relaxed);

            if (usingHwVideo && hwCtx.hasError.load()) {
                usingHwVideo = false;
                if (hwCtx.codec) {
                    OH_VideoDecoder_Stop(hwCtx.codec);
                    OH_VideoDecoder_Destroy(hwCtx.codec);
                    hwCtx.codec = nullptr;
                }
                const AVCodec* dec = avcodec_find_decoder(vst->codecpar->codec_id);
                if (dec) {
                    swVdec = avcodec_alloc_context3(dec);
                    if (swVdec && avcodec_parameters_to_context(swVdec, vst->codecpar) >= 0) {
                        swVdec->thread_count = 6;
                        if (avcodec_open2(swVdec, dec, nullptr) < 0) avcodec_free_context(&swVdec);
                    }
                }
                UnifiedPlayerEvent dm;
                dm.type = "decoderMode";
                dm.decoderMode = "sw";
                EmitEvent(dm);
            }

            if (usingHwVideo && hwCtx.codec) {
                auto pushHwPacket = [&](AVPacket* p) {
                    std::pair<uint32_t, OH_AVBuffer*> slot{0, nullptr};
                    {
                        std::unique_lock<std::mutex> lk(hwCtx.inMutex);
                        if (!hwCtx.inCv.wait_for(lk, std::chrono::milliseconds(60), [&]() {
                            return !hwCtx.freeInputs.empty() || stopRequested_.load() || hwCtx.hasError.load();
                        })) return;
                        if (stopRequested_.load() || hwCtx.hasError.load() || hwCtx.freeInputs.empty()) return;
                        slot = hwCtx.freeInputs.front();
                        hwCtx.freeInputs.pop_front();
                    }
                    uint8_t* dstAddr = OH_AVBuffer_GetAddr(slot.second);
                    int32_t cap = OH_AVBuffer_GetCapacity(slot.second);
                    if (dstAddr && cap >= p->size && p->size > 0) {
                        std::memcpy(dstAddr, p->data, static_cast<size_t>(p->size));
                        OH_AVCodecBufferAttr attr{};
                        attr.offset = 0;
                        attr.size = p->size;
                        attr.pts = ptsMs * 1000;
                        attr.flags = AVCODEC_BUFFER_FLAGS_NONE;
                        OH_AVBuffer_SetBufferAttr(slot.second, &attr);
                        OH_VideoDecoder_PushInputBuffer(hwCtx.codec, slot.first);
                    }
                };
                if (bsfCtx) {
                    if (av_bsf_send_packet(bsfCtx, qp.pkt) == 0) {
                        while (av_bsf_receive_packet(bsfCtx, bsfPkt) == 0) {
                            pushHwPacket(bsfPkt);
                            av_packet_unref(bsfPkt);
                        }
                    }
                } else {
                    pushHwPacket(qp.pkt);
                }
                videoClockMs.store(hwCtx.lastRenderedPtsMs.load(std::memory_order_relaxed), std::memory_order_relaxed);
#ifdef PRISM_ENABLE_DAV1D
            } else if (dav1dCtx) {
                Dav1dData ddata{};
                uint8_t* dstBuf = (qp.pkt->size > 0) ? dav1d_data_create(&ddata, static_cast<size_t>(qp.pkt->size)) : nullptr;
                if (dstBuf) {
                    std::memcpy(dstBuf, qp.pkt->data, static_cast<size_t>(qp.pkt->size));
                    ddata.m.timestamp = ptsMs;
                    int sendRc = 0;
                    do {
                        sendRc = dav1d_send_data(dav1dCtx, &ddata);
                        Dav1dPicture pic{};
                        while (dav1d_get_picture(dav1dCtx, &pic) == 0) {
                            int64_t picPts = pic.m.timestamp > 0 ? pic.m.timestamp : ptsMs;
                            videoClockMs.store(picPts, std::memory_order_relaxed);
                            int64_t aClk = audioClockMs.load(std::memory_order_relaxed);
                            int64_t delayMs = (aClk > 0)
                                ? ComputeAvSyncDelayMs(picPts, aClk, audioDelayMs_.load(), rate_.load())
                                : 0;
                            if (delayMs > 4 && delayMs < 200) {
                                std::this_thread::sleep_for(std::chrono::milliseconds(delayMs));
                            }
                            // Drop late frames (>60ms behind audio) so playback stays fluid without falling behind
                            if (win && delayMs > -60 && qp.serial == serial.load()) {
                                if (pic.p.layout == DAV1D_PIXEL_LAYOUT_I420) {
                                    RenderYuv420ToNv12Window(
                                        win, winGeomW, winGeomH, winFmt,
                                        static_cast<const uint8_t*>(pic.data[0]),
                                        static_cast<const uint8_t*>(pic.data[1]),
                                        static_cast<const uint8_t*>(pic.data[2]),
                                        static_cast<int>(pic.stride[0]),
                                        static_cast<int>(pic.stride[1]),
                                        pic.p.w, pic.p.h, pic.p.bpc);
                                } else {
                                    const uint8_t* srcData[4] = {
                                        static_cast<const uint8_t*>(pic.data[0]),
                                        static_cast<const uint8_t*>(pic.data[1]),
                                        static_cast<const uint8_t*>(pic.data[2]),
                                        nullptr
                                    };
                                    const int srcLinesize[4] = {
                                        static_cast<int>(pic.stride[0]),
                                        static_cast<int>(pic.stride[1]),
                                        static_cast<int>(pic.stride[1]),
                                        0
                                    };
                                    RenderSwFrameRgbaFallback(
                                        win, swsCtx, swsSrcW, swsSrcH, swsSrcFmt, winGeomW, winGeomH, winFmt,
                                        srcData, srcLinesize, pic.p.w, pic.p.h,
                                        Dav1dToAvPixFmt(pic.p.layout, pic.p.bpc));
                                }
                            }
                            dav1d_picture_unref(&pic);
                        }
                    } while (sendRc == DAV1D_ERR(EAGAIN) && !stopRequested_.load() && qp.serial == serial.load());
                    if (ddata.sz > 0) dav1d_data_unref(&ddata);
                }
#endif
            } else if (swVdec) {
                if (avcodec_send_packet(swVdec, qp.pkt) == 0) {
                    while (avcodec_receive_frame(swVdec, vFrame) == 0) {
                        videoClockMs.store(ptsMs, std::memory_order_relaxed);
                        int64_t aClk = audioClockMs.load(std::memory_order_relaxed);
                        int64_t delayMs = (aClk > 0)
                            ? ComputeAvSyncDelayMs(ptsMs, aClk, audioDelayMs_.load(), rate_.load())
                            : 0;
                        if (delayMs > 4 && delayMs < 200) {
                            std::this_thread::sleep_for(std::chrono::milliseconds(delayMs));
                        }
                        if (win && vFrame->width > 0 && vFrame->height > 0 && delayMs > -60) {
                            if (vFrame->format == AV_PIX_FMT_YUV420P || vFrame->format == AV_PIX_FMT_YUV420P10LE) {
                                RenderYuv420ToNv12Window(
                                    win, winGeomW, winGeomH, winFmt,
                                    vFrame->data[0], vFrame->data[1], vFrame->data[2],
                                    vFrame->linesize[0], vFrame->linesize[1],
                                    vFrame->width, vFrame->height,
                                    vFrame->format == AV_PIX_FMT_YUV420P10LE ? 10 : 8);
                            } else {
                                const uint8_t* srcData[4] = { vFrame->data[0], vFrame->data[1], vFrame->data[2], vFrame->data[3] };
                                RenderSwFrameRgbaFallback(
                                    win, swsCtx, swsSrcW, swsSrcH, swsSrcFmt, winGeomW, winGeomH, winFmt,
                                    srcData, vFrame->linesize, vFrame->width, vFrame->height,
                                    static_cast<AVPixelFormat>(vFrame->format));
                            }
                        }
                        av_frame_unref(vFrame);
                    }
                }
            }
            av_packet_free(&qp.pkt);
        }

        av_packet_free(&bsfPkt);
        av_frame_free(&vFrame);
        if (swsCtx) sws_freeContext(swsCtx);
#ifdef PRISM_ENABLE_DAV1D
        if (dav1dCtx) dav1d_close(&dav1dCtx);
#endif
        if (swVdec) avcodec_free_context(&swVdec);
        if (bsfCtx) av_bsf_free(&bsfCtx);
        if (hwCtx.codec) {
            OH_VideoDecoder_Stop(hwCtx.codec);
            OH_VideoDecoder_Destroy(hwCtx.codec);
        }
    });

    prepared_.store(true);
    UnifiedPlayerEvent trEv;
    trEv.type = "tracksReady";
    EmitEvent(trEv);
    UnifiedPlayerEvent prepEv;
    prepEv.type = "state";
    prepEv.state = 2; // PREPARED
    EmitEvent(prepEv);

    auto lastPosEmit = std::chrono::steady_clock::now();

    // Demuxer loop: keeps audioQ and videoQ fed independently
    while (!stopRequested_.load()) {
        int32_t nextAudio = pendingAudioStream_.exchange(-1);
        if (nextAudio >= 0 && nextAudio != audioIdx.load()) {
            audioIdx.store(nextAudio);
            selectedAudioStream_.store(nextAudio);
            audioQ.Flush(serial.load());
        }

        if (seekRequested_.exchange(false)) {
            int64_t targetMs = seekTargetMs_.load();
            int32_t nextSer = serial.fetch_add(1) + 1;
            audioQ.Flush(nextSer);
            videoQ.Flush(nextSer);
            audioCtx.ring.Clear();
            av_seek_frame(fmtCtx, -1, targetMs * (AV_TIME_BASE / 1000), AVSEEK_FLAG_BACKWARD);
            audioClockMs.store(targetMs, std::memory_order_relaxed);
            videoClockMs.store(targetMs, std::memory_order_relaxed);
            positionMs_.store(targetMs);
            UnifiedPlayerEvent se;
            se.type = "seekDone";
            se.positionMs = static_cast<int32_t>(targetMs);
            EmitEvent(se);
        }

        if (!playing_.load() || paused_.load()) {
            std::unique_lock<std::mutex> lk(mutex_);
            cv_.wait_for(lk, std::chrono::milliseconds(20), [&]() {
                return stopRequested_.load() || (playing_.load() && !paused_.load()) || seekRequested_.load();
            });
            continue;
        }

        AVPacket* pkt = av_packet_alloc();
        int readRc = av_read_frame(fmtCtx, pkt);
        if (readRc < 0) {
            av_packet_free(&pkt);
            if (readRc == AVERROR_EOF) {
                if (audioQ.Size() == 0 && videoQ.Size() == 0) {
                    UnifiedPlayerEvent eosEv;
                    eosEv.type = "eos";
                    EmitEvent(eosEv);
                    UnifiedPlayerEvent compEv;
                    compEv.type = "state";
                    compEv.state = 6;
                    EmitEvent(compEv);
                    playing_.store(false);
                } else {
                    std::this_thread::sleep_for(std::chrono::milliseconds(20));
                }
                continue;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(10));
            continue;
        }

        int32_t curSer = serial.load();
        if (pkt->stream_index == audioIdx.load()) {
            audioQ.Push(pkt, curSer, stopRequested_, seekRequested_);
        } else if (pkt->stream_index == videoIdx) {
            videoQ.Push(pkt, curSer, stopRequested_, seekRequested_);
        } else {
            av_packet_free(&pkt);
        }

        auto now = std::chrono::steady_clock::now();
        if (std::chrono::duration_cast<std::chrono::milliseconds>(now - lastPosEmit).count() >= 250) {
            lastPosEmit = now;
            int64_t aClk = audioClockMs.load(std::memory_order_relaxed);
            int64_t vClk = videoClockMs.load(std::memory_order_relaxed);
            int64_t pos = aClk > 0 ? aClk : vClk;
            positionMs_.store(pos);
            UnifiedPlayerEvent pe;
            pe.type = "position";
            pe.positionMs = static_cast<int32_t>(pos);
            EmitEvent(pe);
        }
    }

    audioQ.Abort();
    videoQ.Abort();
    if (audioThread.joinable()) audioThread.join();
    if (videoThread.joinable()) videoThread.join();
    if (fmtCtx) avformat_close_input(&fmtCtx);
    if (avioCtx) {
        av_freep(&avioCtx->buffer);
        avio_context_free(&avioCtx);
    }
#endif
}

} // namespace prism

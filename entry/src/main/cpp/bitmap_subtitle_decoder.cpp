#include "bitmap_subtitle_decoder.h"

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <climits>
#include <cstring>
#include <unistd.h>

#ifdef __OHOS__
#include <hilog/log.h>
#undef LOG_TAG
#define LOG_TAG "PrismBitmapSub"
#define BSUB_LOGI(...) OH_LOG_INFO(LOG_APP, __VA_ARGS__)
#define BSUB_LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#define BSUB_LOGE(...) OH_LOG_ERROR(LOG_APP, __VA_ARGS__)
#else
#define BSUB_LOGI(...) ((void)0)
#define BSUB_LOGW(...) ((void)0)
#define BSUB_LOGE(...) ((void)0)
#endif

#if defined(__OHOS__) || defined(PRISM_ENABLE_FFMPEG)
#ifndef __STDC_CONSTANT_MACROS
#define __STDC_CONSTANT_MACROS
#endif
extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libavutil/avutil.h>
#include <libavutil/dict.h>
#include <libavutil/mathematics.h>
}
#endif

namespace prism {

bool CompositePal8RectsToRgba(const std::vector<Pal8BitmapRect>& rects,
                              int32_t& outX, int32_t& outY,
                              int32_t& outWidth, int32_t& outHeight,
                              std::vector<uint8_t>& outRgba) {
    outRgba.clear();
    outX = 0;
    outY = 0;
    outWidth = 0;
    outHeight = 0;

    bool hasValid = false;
    int64_t minX = INT64_MAX;
    int64_t minY = INT64_MAX;
    int64_t maxX = INT64_MIN;
    int64_t maxY = INT64_MIN;

    for (const auto& r : rects) {
        if (r.width <= 0 || r.height <= 0 || !r.indices || !r.paletteArgb) continue;
        const int64_t rx0 = static_cast<int64_t>(r.x);
        const int64_t ry0 = static_cast<int64_t>(r.y);
        const int64_t rx1 = rx0 + static_cast<int64_t>(r.width);
        const int64_t ry1 = ry0 + static_cast<int64_t>(r.height);
        if (rx0 < minX) minX = rx0;
        if (ry0 < minY) minY = ry0;
        if (rx1 > maxX) maxX = rx1;
        if (ry1 > maxY) maxY = ry1;
        hasValid = true;
    }
    if (!hasValid || maxX <= minX || maxY <= minY) {
        return false;
    }

    const int64_t totalW64 = maxX - minX;
    const int64_t totalH64 = maxY - minY;
    // Sanity bound against corrupt headers (max 8K) and int32_t limits
    if (totalW64 <= 0 || totalH64 <= 0 || totalW64 > 7680 || totalH64 > 4320 ||
        minX < INT32_MIN || minX > INT32_MAX || minY < INT32_MIN || minY > INT32_MAX) {
        return false;
    }
    const int32_t totalW = static_cast<int32_t>(totalW64);
    const int32_t totalH = static_cast<int32_t>(totalH64);

    outX = static_cast<int32_t>(minX);
    outY = static_cast<int32_t>(minY);
    outWidth = totalW;
    outHeight = totalH;
    outRgba.assign(static_cast<size_t>(totalW) * static_cast<size_t>(totalH) * 4, 0);

    for (const auto& r : rects) {
        if (r.width <= 0 || r.height <= 0 || !r.indices || !r.paletteArgb) continue;
        const int64_t offX = static_cast<int64_t>(r.x) - minX;
        const int64_t offY = static_cast<int64_t>(r.y) - minY;
        const int32_t stride = (r.linesize > 0) ? r.linesize : r.width;
        const size_t maxColors = std::min<size_t>(r.nbColors, 256);
        for (int32_t row = 0; row < r.height; ++row) {
            const uint8_t* srcRow = r.indices + static_cast<size_t>(row) * static_cast<size_t>(stride);
            uint8_t* dstRow = outRgba.data() +
                (static_cast<size_t>(offY + row) * static_cast<size_t>(totalW) + static_cast<size_t>(offX)) * 4;
            for (int32_t col = 0; col < r.width; ++col) {
                const uint8_t idx = srcRow[col];
                if (static_cast<size_t>(idx) >= maxColors) continue;
                uint32_t argb = r.paletteArgb[idx];
                uint8_t a = static_cast<uint8_t>((argb >> 24) & 0xFFU);
                if (a == 0) continue;
                uint8_t red = static_cast<uint8_t>((argb >> 16) & 0xFFU);
                uint8_t green = static_cast<uint8_t>((argb >> 8) & 0xFFU);
                uint8_t blue = static_cast<uint8_t>(argb & 0xFFU);

                uint8_t* px = dstRow + static_cast<size_t>(col) * 4;
                if (px[3] == 0 || a == 255) {
                    px[0] = red;
                    px[1] = green;
                    px[2] = blue;
                    px[3] = a;
                } else {
                    // Source-over blend when multiple rects overlap
                    uint32_t invA = 255U - a;
                    px[0] = static_cast<uint8_t>((red * a + px[0] * invA + 127U) / 255U);
                    px[1] = static_cast<uint8_t>((green * a + px[1] * invA + 127U) / 255U);
                    px[2] = static_cast<uint8_t>((blue * a + px[2] * invA + 127U) / 255U);
                    px[3] = static_cast<uint8_t>(a + (px[3] * invA + 127U) / 255U);
                }
            }
        }
    }
    return true;
}

void BitmapCueTimeline::PushDecodedSubtitle(int64_t ptsMs,
                                            uint32_t startDisplayMs,
                                            uint32_t endDisplayMs,
                                            bool hasRects,
                                            BitmapSubtitleFrame frame) {
    const int64_t cueStartMs = std::max<int64_t>(0, ptsMs + static_cast<int64_t>(startDisplayMs));

    if (!hasRects) {
        auto cpIt = std::lower_bound(clearPointsMs_.begin(), clearPointsMs_.end(), cueStartMs);
        if (cpIt == clearPointsMs_.end() || *cpIt != cueStartMs) {
            clearPointsMs_.insert(cpIt, cueStartMs);
            if (clearPointsMs_.size() > kMaxClearPoints) {
                clearPointsMs_.erase(clearPointsMs_.begin());
            }
        }
        for (auto& cue : cues_) {
            if (cue.startMs <= cueStartMs && (cue.openEnded || cue.closedByCue) && cueStartMs < cue.endMs) {
                cue.endMs = std::max(cue.startMs, cueStartMs);
                cue.openEnded = false;
                cue.closedByCue = false;
            }
        }
        return;
    }

    if (frame.rgba.empty() || frame.width <= 0 || frame.height <= 0) {
        return;
    }

    auto insertIt = std::upper_bound(
        cues_.begin(), cues_.end(), cueStartMs,
        [](int64_t t, const BitmapSubtitleFrame& existing) { return t < existing.startMs; });

    if (insertIt != cues_.begin()) {
        auto prev = std::prev(insertIt);
        if (prev->openEnded) {
            prev->endMs = std::max(prev->startMs, cueStartMs);
            prev->openEnded = false;
            prev->closedByCue = true;
        } else if (prev->closedByCue && cueStartMs < prev->endMs) {
            prev->endMs = std::max(prev->startMs, cueStartMs);
        }
    }

    frame.startMs = cueStartMs;
    if (endDisplayMs == UINT32_MAX || endDisplayMs <= startDisplayMs) {
        const bool hasNextCue = (insertIt != cues_.end());
        const int64_t nextCueMs = hasNextCue ? std::max(cueStartMs, insertIt->startMs) : INT64_MAX;

        auto cpIt = std::lower_bound(clearPointsMs_.begin(), clearPointsMs_.end(), cueStartMs);
        const bool hasClear = (cpIt != clearPointsMs_.end());
        const int64_t clearMs = hasClear ? *cpIt : INT64_MAX;

        if (hasClear && (!hasNextCue || clearMs <= nextCueMs)) {
            frame.endMs = clearMs;
            frame.openEnded = false;
            frame.closedByCue = false;
        } else if (hasNextCue) {
            frame.endMs = nextCueMs;
            frame.openEnded = false;
            frame.closedByCue = true;
        } else {
            frame.endMs = cueStartMs + kOpenEndedFallbackDurationMs;
            frame.openEnded = true;
            frame.closedByCue = false;
        }
    } else {
        frame.openEnded = false;
        frame.closedByCue = false;
        frame.endMs = std::max(cueStartMs, ptsMs + static_cast<int64_t>(endDisplayMs));
    }
    cues_.insert(insertIt, std::move(frame));
}

void BitmapCueTimeline::Clear() {
    cues_.clear();
    clearPointsMs_.clear();
}

bool BitmapCueTimeline::Poll(int64_t positionMs, BitmapSubtitleFrame& out) {
    while (!cues_.empty() && cues_.front().endMs <= positionMs) {
        cues_.pop_front();
    }
    for (const auto& cue : cues_) {
        if (cue.startMs > positionMs) {
            break;
        }
        if (positionMs < cue.endMs) {
            out = cue;
            return true;
        }
    }
    return false;
}

#if defined(__OHOS__) || defined(PRISM_ENABLE_FFMPEG)

namespace {

constexpr int kSubIoBufSize = 64 * 1024;
constexpr size_t kMaxLookaheadCues = 12;

// Raw SUP has no seek table. Index complete presentation epochs, never arbitrary
// segments: objects and palettes can be reused until the next epoch.
struct SupEpoch {
    int64_t ptsMs;
    int64_t offset;
};


struct SubFdRangeIo {
    int32_t fd = -1;
    int64_t baseOffset = 0;
    int64_t size = 0;
    int64_t pos = 0;
};

int SubFdRead(void* opaque, uint8_t* buf, int bufSize) {
    auto* io = static_cast<SubFdRangeIo*>(opaque);
    if (!io || io->fd < 0 || bufSize <= 0) return AVERROR_EOF;
    if (io->pos >= io->size) return AVERROR_EOF;
    int64_t avail = io->size - io->pos;
    size_t toRead = static_cast<size_t>(std::min<int64_t>(bufSize, avail));
    ssize_t n = pread(io->fd, buf, toRead, static_cast<off_t>(io->baseOffset + io->pos));
    if (n < 0) {
        if (errno == EINTR) return AVERROR(EAGAIN);
        return AVERROR(EIO);
    }
    if (n == 0) return AVERROR_EOF;
    io->pos += n;
    return static_cast<int>(n);
}

int64_t SubFdSeek(void* opaque, int64_t offset, int whence) {
    auto* io = static_cast<SubFdRangeIo*>(opaque);
    if (!io) return AVERROR(EINVAL);
    if (whence == AVSEEK_SIZE) return io->size;
    int64_t newPos = 0;
    if (whence == SEEK_SET) newPos = offset;
    else if (whence == SEEK_CUR) newPos = io->pos + offset;
    else if (whence == SEEK_END) newPos = io->size + offset;
    else return AVERROR(EINVAL);
    if (newPos < 0 || newPos > io->size) return AVERROR(EINVAL);
    io->pos = newPos;
    return io->pos;
}

bool ReadSupIndex(const SubFdRangeIo& io, std::vector<SupEpoch>& epochs) {
    if (io.fd < 0 || io.size <= 0 || io.size > 128LL * 1024 * 1024) return false;
    int64_t offset = 0;
    bool composing = false, hasObject = false, hasPalette = false;
    int segments = 0;
    while (offset < io.size) {
        if (++segments > 500000 || io.size - offset < 13) return false;
        uint8_t h[24]{};
        const auto len = static_cast<size_t>(std::min<int64_t>(sizeof(h), io.size - offset));
        if (pread(io.fd, h, len, io.baseOffset + offset) != static_cast<ssize_t>(len) ||
            h[0] != 'P' || h[1] != 'G') return false;
        const int n = (h[11] << 8) | h[12];
        if (offset + 13 + n > io.size) return false;
        switch (h[10]) {
            case 0x16: {
                if (n < 11 || composing) return false;
                composing = true;
                const int64_t pts = (int64_t(h[2]) << 24) | (h[3] << 16) | (h[4] << 8) | h[5];
                if (epochs.empty() || (h[20] & 0x80)) {
                    if (epochs.empty() || pts / 90 >= epochs.back().ptsMs) {
                        epochs.push_back({pts / 90, offset});
                    }
                }
                break;
            }
            case 0x14: if (n < 7) return false; hasPalette = true; break;
            case 0x15: if (n < 4) return false; hasObject = true; break;
            case 0x17: if (n < 1) return false; break;
            case 0x80: if (!composing || n != 0) return false; composing = false; break;
            default: return false;
        }
        offset += n + 13;
    }
    return !epochs.empty() && !composing && hasObject && hasPalette;
}

bool IsBitmapSubtitleCodec(AVCodecID id) {
    return id == AV_CODEC_ID_HDMV_PGS_SUBTITLE ||
           id == AV_CODEC_ID_DVD_SUBTITLE ||
           id == AV_CODEC_ID_DVB_SUBTITLE ||
           id == AV_CODEC_ID_XSUB;
}

} // namespace

class BitmapSubtitleSession {
public:
    ~BitmapSubtitleSession() {
        Stop();
    }

    static int InterruptCb(void* opaque) {
        auto* self = static_cast<BitmapSubtitleSession*>(opaque);
        return (self && self->stopRequested_.load()) ? 1 : 0;
    }

    bool OpenUrl(const std::string& url, int32_t streamIndex) {
        if (url.empty()) return false;
        fmtCtx_ = avformat_alloc_context();
        if (!fmtCtx_) return false;
        fmtCtx_->interrupt_callback.callback = InterruptCb;
        fmtCtx_->interrupt_callback.opaque = this;

        AVDictionary* opts = nullptr;
        av_dict_set(&opts, "rw_timeout", "8000000", 0);
        av_dict_set(&opts, "timeout", "8000000", 0);
        // Only private staged VobSub pairs use local paths here. Do not probe arbitrary formats.
        const bool pair = streamIndex == -1 && url.front() == '/' && url.size() > 4 &&
            url.compare(url.size() - 4, 4, ".idx") == 0;
        const auto* demuxer = pair ? av_find_input_format("vobsub") : nullptr;
        if (pair) av_dict_set(&opts, "protocol_whitelist", "file", 0);
        int rc = pair && !demuxer ? -1 : avformat_open_input(&fmtCtx_, url.c_str(), demuxer, &opts);
        av_dict_free(&opts);
        if (rc < 0 || !fmtCtx_) {
            if (fmtCtx_) avformat_free_context(fmtCtx_);
            fmtCtx_ = nullptr;
            return false;
        }
        return InitDecoderAndStart(streamIndex);
    }

    bool OpenFd(int32_t dupFd, int64_t offset, int64_t size, int32_t streamIndex) {
        if (dupFd < 0 || size <= 0) {
            if (dupFd >= 0) close(dupFd);
            return false;
        }
        fdIo_.fd = dupFd;
        fdIo_.baseOffset = std::max<int64_t>(0, offset);
        fdIo_.size = size;
        fdIo_.pos = 0;

        uint8_t* ioBuf = static_cast<uint8_t*>(av_malloc(kSubIoBufSize));
        if (!ioBuf) {
            close(dupFd);
            fdIo_.fd = -1;
            return false;
        }
        avio_ = avio_alloc_context(ioBuf, kSubIoBufSize, 0, &fdIo_, SubFdRead, nullptr, SubFdSeek);
        if (!avio_) {
            av_free(ioBuf);
            close(dupFd);
            fdIo_.fd = -1;
            return false;
        }
        fmtCtx_ = avformat_alloc_context();
        if (!fmtCtx_) {
            CleanupContexts();
            return false;
        }
        fmtCtx_->pb = avio_;
        fmtCtx_->flags |= AVFMT_FLAG_CUSTOM_IO;
        fmtCtx_->interrupt_callback.callback = InterruptCb;
        fmtCtx_->interrupt_callback.opaque = this;

        if (avformat_open_input(&fmtCtx_, "", nullptr, nullptr) < 0 || !fmtCtx_) {
            if (fmtCtx_) {
                fmtCtx_->pb = nullptr;
                avformat_free_context(fmtCtx_);
                fmtCtx_ = nullptr;
            }
            CleanupContexts();
            return false;
        }
        return InitDecoderAndStart(streamIndex);
    }

    void Seek(int64_t positionMs) {
        {
            std::lock_guard<std::mutex> lock(mutex_);
            playheadMs_ = std::max<int64_t>(0, positionMs);
            pendingSeekMs_ = playheadMs_;
            prerollMs_ = playheadMs_;
            timeline_.Clear();
            eofReached_ = false;
        }
        cv_.notify_all();
    }

    bool PollFrame(int64_t positionMs, BitmapSubtitleFrame& out) {
        std::lock_guard<std::mutex> lock(mutex_);
        playheadMs_ = positionMs;
        bool found = timeline_.Poll(positionMs, out);
        if (timeline_.Size() < kMaxLookaheadCues) {
            cv_.notify_one();
        }
        // An open-ended picture from the previous keyframe is not evidence
        // that it is still on screen. Let demux reach the seek target first.
        return found && prerollMs_ < 0 && pendingSeekMs_ < 0;
    }

    void Stop() {
        stopRequested_.store(true);
        cv_.notify_all();
        if (readerThread_.joinable()) {
            readerThread_.join();
        }
        CleanupContexts();
    }

private:
    bool InitDecoderAndStart(int32_t streamIndex) {
        // Matroska declares the track IDs and codecs in its header. An extra
        // stream-info scan can demux many MB of video for every language change.
        const bool declared = streamIndex >= 0 && static_cast<unsigned>(streamIndex) < fmtCtx_->nb_streams &&
            fmtCtx_->iformat && std::strstr(fmtCtx_->iformat->name, "matroska") &&
            IsBitmapSubtitleCodec(fmtCtx_->streams[streamIndex]->codecpar->codec_id);
        if (!declared && avformat_find_stream_info(fmtCtx_, nullptr) < 0) {
            CleanupContexts();
            return false;
        }

        int chosen = -1;
        if (streamIndex >= 0 && streamIndex < static_cast<int32_t>(fmtCtx_->nb_streams)) {
            if (fmtCtx_->streams[streamIndex]->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) {
                chosen = streamIndex;
            }
        }
        // An explicit selection must never silently open a different language.
        if (streamIndex >= 0 && chosen < 0) return false;
        if (chosen < 0) {
            for (unsigned int i = 0; i < fmtCtx_->nb_streams; ++i) {
                AVCodecParameters* par = fmtCtx_->streams[i]->codecpar;
                if (par->codec_type == AVMEDIA_TYPE_SUBTITLE && IsBitmapSubtitleCodec(par->codec_id)) {
                    chosen = static_cast<int>(i);
                    break;
                }
            }
        }
        if (chosen < 0) {
            chosen = av_find_best_stream(fmtCtx_, AVMEDIA_TYPE_SUBTITLE, -1, -1, nullptr, 0);
        }
        if (chosen < 0) {
            CleanupContexts();
            return false;
        }

        subStreamIdx_ = chosen;
        AVStream* st = fmtCtx_->streams[subStreamIdx_];
        if (!IsBitmapSubtitleCodec(st->codecpar->codec_id)) return false;
        if (fdIo_.fd >= 0 && fmtCtx_->iformat && !strcmp(fmtCtx_->iformat->name, "sup") &&
            !ReadSupIndex(fdIo_, supEpochs_)) return false;
        const AVCodec* codec = avcodec_find_decoder(st->codecpar->codec_id);
        if (!codec) {
            CleanupContexts();
            return false;
        }

        codecCtx_ = avcodec_alloc_context3(codec);
        if (!codecCtx_ ||
            avcodec_parameters_to_context(codecCtx_, st->codecpar) < 0 ||
            avcodec_open2(codecCtx_, codec, nullptr) < 0) {
            CleanupContexts();
            return false;
        }

        if (codecCtx_->width > 0 && codecCtx_->height > 0) {
            canvasWidth_ = codecCtx_->width;
            canvasHeight_ = codecCtx_->height;
        } else if (st->codecpar->codec_id == AV_CODEC_ID_DVD_SUBTITLE) {
            canvasWidth_ = 720;
            canvasHeight_ = 576;
        } else {
            canvasWidth_ = 1920;
            canvasHeight_ = 1080;
        }

        // Also check video stream dimensions for canvas if subtitle codecCtx lacks them
        if (codecCtx_->width <= 0 || codecCtx_->height <= 0) {
            int vidIdx = av_find_best_stream(fmtCtx_, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
            if (vidIdx >= 0) {
                AVCodecParameters* vpar = fmtCtx_->streams[vidIdx]->codecpar;
                if (vpar->width > 0 && vpar->height > 0) {
                    canvasWidth_ = vpar->width;
                    canvasHeight_ = vpar->height;
                }
            }
        }

        readerThread_ = std::thread(&BitmapSubtitleSession::ReaderLoop, this);
        return true;
    }

    void ReaderLoop() {
        AVPacket* pkt = av_packet_alloc();
        if (!pkt) return;
        AVStream* subStream = fmtCtx_->streams[subStreamIdx_];
        int64_t demuxMs = 0;
        int64_t seekTarget = -1;

        while (!stopRequested_.load()) {
            int64_t seekMs = -1;
            {
                std::unique_lock<std::mutex> lock(mutex_);
                cv_.wait(lock, [this, &demuxMs]() {
                    return stopRequested_.load() ||
                           pendingSeekMs_ >= 0 ||
                           (!eofReached_ && timeline_.Size() < kMaxLookaheadCues &&
                            demuxMs < playheadMs_ + 8000);
                });
                if (stopRequested_.load()) break;
                if (pendingSeekMs_ >= 0) {
                    seekMs = pendingSeekMs_;
                    pendingSeekMs_ = -1;
                    timeline_.Clear();
                    eofReached_ = false;
                }
            }

            if (seekMs >= 0) {
                demuxMs = 0;
                seekTarget = seekMs;
                bool ok = false;
                if (!supEpochs_.empty()) {
                    auto it = std::upper_bound(supEpochs_.begin(), supEpochs_.end(), seekMs,
                        [](int64_t t, const SupEpoch& e) { return t < e.ptsMs; });
                    if (it != supEpochs_.begin()) --it;
                    avformat_flush(fmtCtx_);
                    ok = avio_seek(fmtCtx_->pb, it->offset, SEEK_SET) >= 0;
                } else {
                    // Rebuild a cue whose start precedes the requested video keyframe.
                    const int64_t lead = fmtCtx_->nb_streams > 1 ? 6000 : 0;
                    const auto target = std::max<int64_t>(0, seekMs - lead);
                    ok = av_seek_frame(fmtCtx_, -1, target * 1000, AVSEEK_FLAG_BACKWARD) >= 0;
                }
                if (!ok) av_seek_frame(fmtCtx_, -1, 0, AVSEEK_FLAG_BACKWARD);
                avcodec_flush_buffers(codecCtx_);
                continue;
            }

            int r = av_read_frame(fmtCtx_, pkt);
            if (r < 0) {
                std::lock_guard<std::mutex> lock(mutex_);
                if (pendingSeekMs_ < 0) {
                    eofReached_ = true;
                    prerollMs_ = -1;
                }
                continue;
            }
            // Sparse tracks must not pull an entire high-bitrate movie while
            // waiting for the next caption. Pause on video timestamps too.
            const AVStream* stream = fmtCtx_->streams[pkt->stream_index];
            if (stream->codecpar->codec_type == AVMEDIA_TYPE_VIDEO && pkt->pts != AV_NOPTS_VALUE) {
                const auto ts = pkt->dts != AV_NOPTS_VALUE ? pkt->dts : pkt->pts;
                demuxMs = av_rescale_q(ts, stream->time_base, AVRational{1, 1000});
                if (demuxMs >= seekTarget + 250 && seekTarget >= 0) {
                    std::lock_guard<std::mutex> lock(mutex_);
                    if (pendingSeekMs_ < 0) prerollMs_ = -1;
                    seekTarget = -1;
                }
            }
            if (pkt->stream_index != subStreamIdx_) {
                av_packet_unref(pkt);
                continue;
            }

            AVSubtitle sub{};
            int gotSub = 0;
            int decRc = avcodec_decode_subtitle2(codecCtx_, &sub, &gotSub, pkt);
            int64_t pktPts = (pkt->pts != AV_NOPTS_VALUE) ? pkt->pts : pkt->dts;
            av_packet_unref(pkt);

            if (decRc < 0 || !gotSub) {
                continue;
            }

            int64_t ptsMs = 0;
            if (sub.pts != AV_NOPTS_VALUE) {
                ptsMs = av_rescale_q(sub.pts, AV_TIME_BASE_Q, AVRational{1, 1000});
            } else if (pktPts != AV_NOPTS_VALUE) {
                ptsMs = av_rescale_q(pktPts, subStream->time_base, AVRational{1, 1000});
            }

            std::vector<Pal8BitmapRect> palRects;
            palRects.reserve(sub.num_rects);
            for (unsigned int i = 0; i < sub.num_rects; ++i) {
                AVSubtitleRect* rect = sub.rects[i];
                if (!rect || rect->type != SUBTITLE_BITMAP) continue;
                if (rect->w <= 0 || rect->h <= 0 || !rect->data[0] || !rect->data[1]) continue;
                Pal8BitmapRect pr;
                pr.x = rect->x;
                pr.y = rect->y;
                pr.width = rect->w;
                pr.height = rect->h;
                pr.indices = rect->data[0];
                pr.linesize = rect->linesize[0];
                pr.paletteArgb = reinterpret_cast<const uint32_t*>(rect->data[1]);
                pr.nbColors = (rect->nb_colors > 0)
                    ? std::min<size_t>(static_cast<size_t>(rect->nb_colors), 256)
                    : 0;
                palRects.push_back(pr);
            }

            BitmapSubtitleFrame frame;
            // PGS may author its own 1080p plane on a 2160p video.
            frame.canvasWidth = codecCtx_->width > 0 ? codecCtx_->width : canvasWidth_;
            frame.canvasHeight = codecCtx_->height > 0 ? codecCtx_->height : canvasHeight_;
            bool hasRects = false;
            if (!palRects.empty()) {
                hasRects = CompositePal8RectsToRgba(
                    palRects, frame.x, frame.y, frame.width, frame.height, frame.rgba);
            }

            {
                std::lock_guard<std::mutex> lock(mutex_);
                if (pendingSeekMs_ < 0) {
                    if (prerollMs_ >= 0 && ptsMs > prerollMs_) prerollMs_ = -1;
                    timeline_.PushDecodedSubtitle(
                        ptsMs, sub.start_display_time, sub.end_display_time, hasRects, std::move(frame));
                }
            }
            avsubtitle_free(&sub);
        }

        av_packet_free(&pkt);
    }

    void CleanupContexts() {
        if (codecCtx_) {
            avcodec_free_context(&codecCtx_);
        }
        if (fmtCtx_) {
            if (avio_) fmtCtx_->pb = nullptr;
            avformat_close_input(&fmtCtx_);
        }
        if (avio_) {
            if (avio_->buffer) av_freep(&avio_->buffer);
            avio_context_free(&avio_);
        }
        if (fdIo_.fd >= 0) {
            close(fdIo_.fd);
            fdIo_.fd = -1;
        }
    }

    std::vector<SupEpoch> supEpochs_;
    int64_t playheadMs_ = 0;
    int64_t prerollMs_ = -1;
    SubFdRangeIo fdIo_;
    AVIOContext* avio_ = nullptr;
    AVFormatContext* fmtCtx_ = nullptr;
    AVCodecContext* codecCtx_ = nullptr;
    int subStreamIdx_ = -1;
    int32_t canvasWidth_ = 1920;
    int32_t canvasHeight_ = 1080;

    std::atomic<bool> stopRequested_{false};
    std::mutex mutex_;
    std::condition_variable cv_;
    int64_t pendingSeekMs_ = -1;
    bool eofReached_ = false;
    BitmapCueTimeline timeline_;
    std::thread readerThread_;
};

BitmapSubtitleManager& BitmapSubtitleManager::Instance() {
    static BitmapSubtitleManager inst;
    return inst;
}

BitmapSubtitleManager::~BitmapSubtitleManager() {
    std::vector<std::shared_ptr<BitmapSubtitleSession>> all;
    {
        std::lock_guard<std::mutex> lock(mapMutex_);
        for (auto& kv : sessions_) all.push_back(std::move(kv.second));
        sessions_.clear();
    }
    for (auto& s : all) {
        if (s) s->Stop();
    }
}

int32_t BitmapSubtitleManager::OpenFromUrl(const std::string& url, int32_t streamIndex) {
    auto session = std::make_shared<BitmapSubtitleSession>();
    if (!session->OpenUrl(url, streamIndex)) {
        return -1;
    }
    int32_t id = nextId_.fetch_add(1);
    std::lock_guard<std::mutex> lock(mapMutex_);
    sessions_[id] = std::move(session);
    return id;
}

int32_t BitmapSubtitleManager::OpenFromFd(int32_t dupFd, int64_t offset, int64_t size, int32_t streamIndex) {
    auto session = std::make_shared<BitmapSubtitleSession>();
    if (!session->OpenFd(dupFd, offset, size, streamIndex)) {
        return -1;
    }
    int32_t id = nextId_.fetch_add(1);
    std::lock_guard<std::mutex> lock(mapMutex_);
    sessions_[id] = std::move(session);
    return id;
}

void BitmapSubtitleManager::Seek(int32_t sessionId, int64_t positionMs) {
    std::shared_ptr<BitmapSubtitleSession> s;
    {
        std::lock_guard<std::mutex> lock(mapMutex_);
        auto it = sessions_.find(sessionId);
        if (it != sessions_.end()) s = it->second;
    }
    if (s) s->Seek(positionMs);
}

bool BitmapSubtitleManager::PollFrame(int32_t sessionId, int64_t positionMs, BitmapSubtitleFrame& out) {
    std::shared_ptr<BitmapSubtitleSession> s;
    {
        std::lock_guard<std::mutex> lock(mapMutex_);
        auto it = sessions_.find(sessionId);
        if (it != sessions_.end()) s = it->second;
    }
    return s ? s->PollFrame(positionMs, out) : false;
}

void BitmapSubtitleManager::Close(int32_t sessionId) {
    std::shared_ptr<BitmapSubtitleSession> s;
    {
        std::lock_guard<std::mutex> lock(mapMutex_);
        auto it = sessions_.find(sessionId);
        if (it != sessions_.end()) {
            s = std::move(it->second);
            sessions_.erase(it);
        }
    }
    if (s) s->Stop();
}

#else

class BitmapSubtitleSession {};

BitmapSubtitleManager& BitmapSubtitleManager::Instance() {
    static BitmapSubtitleManager inst;
    return inst;
}

BitmapSubtitleManager::~BitmapSubtitleManager() = default;

int32_t BitmapSubtitleManager::OpenFromUrl(const std::string& /*url*/, int32_t /*streamIndex*/) {
    return -1;
}

int32_t BitmapSubtitleManager::OpenFromFd(int32_t dupFd, int64_t /*offset*/, int64_t /*size*/, int32_t /*streamIndex*/) {
    if (dupFd >= 0) close(dupFd);
    return -1;
}

void BitmapSubtitleManager::Seek(int32_t /*sessionId*/, int64_t /*positionMs*/) {}

bool BitmapSubtitleManager::PollFrame(int32_t /*sessionId*/, int64_t /*positionMs*/, BitmapSubtitleFrame& /*out*/) {
    return false;
}

void BitmapSubtitleManager::Close(int32_t /*sessionId*/) {}

#endif

} // namespace prism

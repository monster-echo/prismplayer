#include "metadata_probe.h"
#include "stream_proxy.h"

#include <algorithm>
#include <atomic>
#include <cerrno>
#include <chrono>
#include <cstring>
#include <unistd.h>

#ifdef __OHOS__
#include <hilog/log.h>
#include <multimedia/player_framework/avmetadata_extractor.h>
#include <multimedia/player_framework/avmetadata_extractor_base.h>
#include <multimedia/player_framework/native_avformat.h>
#undef LOG_TAG
#define LOG_TAG "PrismMetaProbe"
#define MP_LOGW(...) OH_LOG_WARN(LOG_APP, __VA_ARGS__)
#else
#define MP_LOGW(...) ((void)0)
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
#include <libavutil/imgutils.h>
#include <libavutil/mathematics.h>
#include <libswscale/swscale.h>
}
#include "ffmpeg_tracks.h"
#endif

namespace prism {

int64_t TicksToMs(int64_t ticks, int32_t num, int32_t den) {
    if (ticks <= 0 || num <= 0 || den <= 0) return 0;
    // Use 128-bit arithmetic to prevent overflow on large timebases
    __int128 val = static_cast<__int128>(ticks) * static_cast<__int128>(num) * 1000;
    val /= static_cast<__int128>(den);
    if (val < 0) return 0;
    return static_cast<int64_t>(val);
}

void NormalizeChapters(std::vector<MediaChapter>& chapters, int64_t containerDurationMs) {
    for (size_t i = 0; i < chapters.size(); ++i) {
        chapters[i].index = static_cast<int32_t>(i);
        if (chapters[i].startMs < 0) chapters[i].startMs = 0;
        if (chapters[i].endMs <= chapters[i].startMs) {
            if (i + 1 < chapters.size() && chapters[i + 1].startMs > chapters[i].startMs) {
                chapters[i].endMs = chapters[i + 1].startMs;
            } else if (containerDurationMs > chapters[i].startMs) {
                chapters[i].endMs = containerDurationMs;
            } else {
                chapters[i].endMs = chapters[i].startMs;
            }
        }
        if (chapters[i].title.empty()) {
            chapters[i].title = "Chapter " + std::to_string(i + 1);
        }
    }
}

bool ComputeThumbnailDimensions(int32_t srcW, int32_t srcH, int32_t maxWidth,
                                int32_t& outW, int32_t& outH) {
    if (srcW <= 0 || srcH <= 0) return false;
    int32_t targetMaxW = (maxWidth > 0) ? std::clamp(maxWidth, 32, 1920) : 320;
    int32_t dstW = std::min(srcW, targetMaxW);
    int32_t dstH = static_cast<int32_t>(
        (static_cast<int64_t>(srcH) * dstW + srcW / 2) / srcW);
    // Align to even dimensions >= 2
    dstW = std::max<int32_t>(2, (dstW / 2) * 2);
    dstH = std::max<int32_t>(2, (dstH / 2) * 2);
    outW = dstW;
    outH = dstH;
    return true;
}

LocalMediaMeta ProbeLocalMediaFd(int32_t fd, int64_t offset, int64_t size) {
    LocalMediaMeta meta;
#ifdef __OHOS__
    if (fd < 0 || size <= 0) {
        return meta;
    }

    OH_AVMetadataExtractor* extractor = OH_AVMetadataExtractor_Create();
    if (!extractor) {
        return meta;
    }

    if (OH_AVMetadataExtractor_SetFDSource(extractor, fd, offset, size) == AV_ERR_OK) {
        OH_AVFormat* format = OH_AVFormat_Create();
        if (format) {
            if (OH_AVMetadataExtractor_FetchMetadata(extractor, format) == AV_ERR_OK) {
                int64_t dur = 0;
                if (OH_AVFormat_GetLongValue(format, OH_AVMETADATA_EXTRACTOR_DURATION, &dur)) {
                    meta.durationMs = dur;
                }
                int32_t w = 0;
                int32_t h = 0;
                if (OH_AVFormat_GetIntValue(format, OH_AVMETADATA_EXTRACTOR_VIDEO_WIDTH, &w)) {
                    meta.width = w;
                }
                if (OH_AVFormat_GetIntValue(format, OH_AVMETADATA_EXTRACTOR_VIDEO_HEIGHT, &h)) {
                    meta.height = h;
                }
                const char* title = nullptr;
                if (OH_AVFormat_GetStringValue(format, OH_AVMETADATA_EXTRACTOR_TITLE, &title) && title) {
                    meta.title = title;
                }
                const char* mime = nullptr;
                if (OH_AVFormat_GetStringValue(format, OH_AVMETADATA_EXTRACTOR_MIME_TYPE, &mime) && mime) {
                    meta.mimeType = mime;
                }
                const char* artist = nullptr;
                if (OH_AVFormat_GetStringValue(format, OH_AVMETADATA_EXTRACTOR_ARTIST, &artist) && artist) {
                    meta.artist = artist;
                }
                const char* album = nullptr;
                if (OH_AVFormat_GetStringValue(format, OH_AVMETADATA_EXTRACTOR_ALBUM, &album) && album) {
                    meta.album = album;
                }
            }
            OH_AVFormat_Destroy(format);
        }
    }

    OH_AVMetadataExtractor_Release(extractor);
#else
    (void)fd;
    (void)offset;
    (void)size;
#endif
    return meta;
}

#if defined(__OHOS__) || defined(PRISM_ENABLE_FFMPEG)
namespace {

constexpr int kIoBufSize = 64 * 1024;
constexpr int64_t kProxyMaxProbeBytes = 32LL * 1024LL * 1024LL;

struct TimeoutGuard {
    std::chrono::steady_clock::time_point deadline;
    std::atomic<bool> abortFlag{false};
};

int InterruptCallback(void* opaque) {
    auto* guard = static_cast<TimeoutGuard*>(opaque);
    if (!guard) return 0;
    if (guard->abortFlag.load()) return 1;
    if (std::chrono::steady_clock::now() >= guard->deadline) return 1;
    return 0;
}

struct FdRangeIo {
    int32_t fd = -1;
    int64_t baseOffset = 0;
    int64_t size = 0;
    int64_t pos = 0;
};

int FdReadPacket(void* opaque, uint8_t* buf, int bufSize) {
    auto* io = static_cast<FdRangeIo*>(opaque);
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

int64_t FdSeekPacket(void* opaque, int64_t offset, int whence) {
    auto* io = static_cast<FdRangeIo*>(opaque);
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

struct ProxyCacheIo {
    std::string streamId;
    int64_t totalSize = 0;
    int64_t pos = 0;
    int64_t bytesReadTotal = 0;
    bool cacheMissed = false;
    TimeoutGuard* guard = nullptr;
};

int ProxyCacheReadPacket(void* opaque, uint8_t* buf, int bufSize) {
    auto* io = static_cast<ProxyCacheIo*>(opaque);
    if (!io || bufSize <= 0 || io->cacheMissed) return AVERROR_EOF;
    if (io->pos >= io->totalSize || io->bytesReadTotal >= kProxyMaxProbeBytes) {
        return AVERROR_EOF;
    }
    int64_t remain = io->totalSize - io->pos;
    size_t want = static_cast<size_t>(std::min<int64_t>(bufSize, remain));
    size_t got = 0;
    int64_t totalOut = 0;
    if (!StreamRangeProxy::Instance().ReadCachedBytes(io->streamId, io->pos, want, buf, got, totalOut) ||
        got == 0) {
        io->cacheMissed = true;
        if (io->guard) io->guard->abortFlag.store(true);
        return AVERROR_EOF;
    }
    io->pos += static_cast<int64_t>(got);
    io->bytesReadTotal += static_cast<int64_t>(got);
    return static_cast<int>(got);
}

int64_t ProxyCacheSeekPacket(void* opaque, int64_t offset, int whence) {
    auto* io = static_cast<ProxyCacheIo*>(opaque);
    if (!io) return AVERROR(EINVAL);
    if (whence == AVSEEK_SIZE) return io->totalSize;
    int64_t newPos = 0;
    if (whence == SEEK_SET) newPos = offset;
    else if (whence == SEEK_CUR) newPos = io->pos + offset;
    else if (whence == SEEK_END) newPos = io->totalSize + offset;
    else return AVERROR(EINVAL);
    if (newPos < 0 || newPos > io->totalSize) return AVERROR(EINVAL);
    io->pos = newPos;
    return io->pos;
}

void FreeCustomAvio(AVFormatContext* fmtCtx, AVIOContext*& avio) {
    if (fmtCtx) {
        fmtCtx->pb = nullptr;
    }
    if (avio) {
        if (avio->buffer) {
            av_freep(&avio->buffer);
        }
        avio_context_free(&avio);
    }
}

std::vector<MediaChapter> ExtractChaptersFromContext(AVFormatContext* fmtCtx) {
    std::vector<MediaChapter> chapters;
    if (!fmtCtx || fmtCtx->nb_chapters == 0) return chapters;
    chapters.reserve(fmtCtx->nb_chapters);
    for (unsigned int i = 0; i < fmtCtx->nb_chapters; ++i) {
        const AVChapter* ch = fmtCtx->chapters[i];
        if (!ch) continue;
        MediaChapter item;
        item.index = static_cast<int32_t>(i);
        item.startMs = (ch->start != AV_NOPTS_VALUE)
            ? TicksToMs(ch->start, ch->time_base.num, ch->time_base.den)
            : 0;
        item.endMs = (ch->end != AV_NOPTS_VALUE)
            ? TicksToMs(ch->end, ch->time_base.num, ch->time_base.den)
            : 0;
        if (ch->metadata) {
            AVDictionaryEntry* titleEnt = av_dict_get(ch->metadata, "title", nullptr, 0);
            if (titleEnt && titleEnt->value) {
                item.title = titleEnt->value;
            }
        }
        chapters.push_back(std::move(item));
    }
    int64_t durationMs = 0;
    if (fmtCtx->duration != AV_NOPTS_VALUE && fmtCtx->duration > 0) {
        durationMs = fmtCtx->duration / 1000;
    }
    NormalizeChapters(chapters, durationMs);
    return chapters;
}

const AVCodec* FindSoftwareVideoDecoder(AVCodecID codecId) {
    const AVCodec* def = avcodec_find_decoder(codecId);
    if (def && !(def->capabilities & AV_CODEC_CAP_HARDWARE) &&
        std::strstr(def->name, "ohcodec") == nullptr) {
        return def;
    }
    void* iter = nullptr;
    const AVCodec* c = nullptr;
    while ((c = av_codec_iterate(&iter)) != nullptr) {
        if (av_codec_is_decoder(c) && c->id == codecId &&
            !(c->capabilities & AV_CODEC_CAP_HARDWARE) &&
            std::strstr(c->name, "ohcodec") == nullptr) {
            return c;
        }
    }
    return def;
}

ScrubThumbnail DecodeThumbnailFromContext(AVFormatContext* fmtCtx, int64_t timeMs, int32_t maxWidth) {
    ScrubThumbnail thumb;
    if (!fmtCtx) return thumb;

    if (avformat_find_stream_info(fmtCtx, nullptr) < 0) {
        return thumb;
    }

    int videoIdx = av_find_best_stream(fmtCtx, AVMEDIA_TYPE_VIDEO, -1, -1, nullptr, 0);
    if (videoIdx < 0 || videoIdx >= static_cast<int>(fmtCtx->nb_streams)) {
        return thumb;
    }

    AVStream* stream = fmtCtx->streams[videoIdx];
    const AVCodec* codec = FindSoftwareVideoDecoder(stream->codecpar->codec_id);
    if (!codec) {
        return thumb;
    }

    AVCodecContext* codecCtx = avcodec_alloc_context3(codec);
    if (!codecCtx) {
        return thumb;
    }

    if (avcodec_parameters_to_context(codecCtx, stream->codecpar) < 0 ||
        avcodec_open2(codecCtx, codec, nullptr) < 0) {
        avcodec_free_context(&codecCtx);
        return thumb;
    }

    if (timeMs > 0) {
        int64_t targetTs = av_rescale_q(timeMs, AVRational{1, 1000}, stream->time_base);
        if (stream->start_time != AV_NOPTS_VALUE) {
            targetTs += stream->start_time;
        }
        av_seek_frame(fmtCtx, videoIdx, targetTs, AVSEEK_FLAG_BACKWARD);
        avcodec_flush_buffers(codecCtx);
    }

    AVPacket* pkt = av_packet_alloc();
    AVFrame* frame = av_frame_alloc();
    if (!pkt || !frame) {
        if (pkt) av_packet_free(&pkt);
        if (frame) av_frame_free(&frame);
        avcodec_free_context(&codecCtx);
        return thumb;
    }

    bool gotFrame = false;
    int packetsRead = 0;
    constexpr int kMaxPackets = 300;
    while (!gotFrame && packetsRead < kMaxPackets) {
        int r = av_read_frame(fmtCtx, pkt);
        if (r < 0) break;
        if (pkt->stream_index != videoIdx) {
            av_packet_unref(pkt);
            continue;
        }
        ++packetsRead;
        if (avcodec_send_packet(codecCtx, pkt) >= 0) {
            if (avcodec_receive_frame(codecCtx, frame) == 0 && frame->width > 0 && frame->height > 0) {
                gotFrame = true;
            }
        }
        av_packet_unref(pkt);
    }

    if (!gotFrame) {
        avcodec_send_packet(codecCtx, nullptr);
        if (avcodec_receive_frame(codecCtx, frame) == 0 && frame->width > 0 && frame->height > 0) {
            gotFrame = true;
        }
    }

    if (gotFrame) {
        int32_t dstW = 0;
        int32_t dstH = 0;
        if (ComputeThumbnailDimensions(frame->width, frame->height, maxWidth, dstW, dstH)) {
            SwsContext* sws = sws_getContext(
                frame->width, frame->height, static_cast<AVPixelFormat>(frame->format),
                dstW, dstH, AV_PIX_FMT_RGBA, SWS_BILINEAR, nullptr, nullptr, nullptr);
            if (sws) {
                std::vector<uint8_t> rgba(static_cast<size_t>(dstW) * static_cast<size_t>(dstH) * 4);
                uint8_t* dstData[4] = {rgba.data(), nullptr, nullptr, nullptr};
                int dstLinesize[4] = {dstW * 4, 0, 0, 0};
                int scaledH = sws_scale(sws, frame->data, frame->linesize, 0, frame->height,
                                        dstData, dstLinesize);
                sws_freeContext(sws);
                if (scaledH > 0) {
                    thumb.ok = true;
                    thumb.width = dstW;
                    thumb.height = dstH;
                    thumb.rgba = std::move(rgba);
                }
            }
        }
    }

    av_frame_free(&frame);
    av_packet_free(&pkt);
    avcodec_free_context(&codecCtx);
    return thumb;
}

} // namespace

std::vector<MediaChapter> ProbeChaptersFromUrl(const std::string& url,
                                                std::vector<TrackInfo>* tracks) {
    if (tracks) tracks->clear();
    std::vector<MediaChapter> chapters;
    if (url.empty()) return chapters;

    TimeoutGuard guard{std::chrono::steady_clock::now() + std::chrono::seconds(8)};
    AVFormatContext* fmtCtx = avformat_alloc_context();
    if (!fmtCtx) return chapters;
    fmtCtx->interrupt_callback.callback = InterruptCallback;
    fmtCtx->interrupt_callback.opaque = &guard;

    AVDictionary* opts = nullptr;
    av_dict_set(&opts, "rw_timeout", "8000000", 0);
    av_dict_set(&opts, "timeout", "8000000", 0);

    int rc = avformat_open_input(&fmtCtx, url.c_str(), nullptr, &opts);
    av_dict_free(&opts);
    if (rc < 0 || !fmtCtx) {
        if (fmtCtx) avformat_free_context(fmtCtx);
        return chapters;
    }

    // Some containers (e.g. MP4/MKV) populate chapters on open_input, others during find_stream_info
    if (fmtCtx->nb_chapters == 0 || (tracks && fmtCtx->nb_streams == 0)) {
        avformat_find_stream_info(fmtCtx, nullptr);
    }
    chapters = ExtractChaptersFromContext(fmtCtx);
    if (tracks) *tracks = ReadContainerTracks(fmtCtx);
    avformat_close_input(&fmtCtx);
    return chapters;
}

std::vector<MediaChapter> ProbeChaptersFromFd(int32_t dupFd, int64_t offset, int64_t size,
                                                std::vector<TrackInfo>* tracks) {
    if (tracks) tracks->clear();
    std::vector<MediaChapter> chapters;
    if (dupFd < 0 || size <= 0) {
        if (dupFd >= 0) close(dupFd);
        return chapters;
    }

    FdRangeIo io{dupFd, std::max<int64_t>(0, offset), size, 0};
    uint8_t* ioBuf = static_cast<uint8_t*>(av_malloc(kIoBufSize));
    if (!ioBuf) {
        close(dupFd);
        return chapters;
    }
    AVIOContext* avio = avio_alloc_context(ioBuf, kIoBufSize, 0, &io, FdReadPacket, nullptr, FdSeekPacket);
    if (!avio) {
        av_free(ioBuf);
        close(dupFd);
        return chapters;
    }

    AVFormatContext* fmtCtx = avformat_alloc_context();
    if (!fmtCtx) {
        FreeCustomAvio(nullptr, avio);
        close(dupFd);
        return chapters;
    }
    fmtCtx->pb = avio;
    fmtCtx->flags |= AVFMT_FLAG_CUSTOM_IO;

    if (avformat_open_input(&fmtCtx, "", nullptr, nullptr) == 0 && fmtCtx) {
        if (fmtCtx->nb_chapters == 0 || (tracks && fmtCtx->nb_streams == 0)) {
            avformat_find_stream_info(fmtCtx, nullptr);
        }
        chapters = ExtractChaptersFromContext(fmtCtx);
        if (tracks) *tracks = ReadContainerTracks(fmtCtx);
        fmtCtx->pb = nullptr;
        avformat_close_input(&fmtCtx);
    } else if (fmtCtx) {
        avformat_free_context(fmtCtx);
    }

    FreeCustomAvio(nullptr, avio);
    close(dupFd);
    return chapters;
}

ScrubThumbnail ExtractThumbnailFromFd(int32_t dupFd, int64_t offset, int64_t size,
                                      int64_t timeMs, int32_t maxWidth) {
    ScrubThumbnail thumb;
    if (dupFd < 0 || size <= 0) {
        if (dupFd >= 0) close(dupFd);
        return thumb;
    }

    FdRangeIo io{dupFd, std::max<int64_t>(0, offset), size, 0};
    uint8_t* ioBuf = static_cast<uint8_t*>(av_malloc(kIoBufSize));
    if (!ioBuf) {
        close(dupFd);
        return thumb;
    }
    AVIOContext* avio = avio_alloc_context(ioBuf, kIoBufSize, 0, &io, FdReadPacket, nullptr, FdSeekPacket);
    if (!avio) {
        av_free(ioBuf);
        close(dupFd);
        return thumb;
    }

    TimeoutGuard guard{std::chrono::steady_clock::now() + std::chrono::seconds(8)};
    AVFormatContext* fmtCtx = avformat_alloc_context();
    if (!fmtCtx) {
        FreeCustomAvio(nullptr, avio);
        close(dupFd);
        return thumb;
    }
    fmtCtx->pb = avio;
    fmtCtx->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmtCtx->interrupt_callback.callback = InterruptCallback;
    fmtCtx->interrupt_callback.opaque = &guard;

    if (avformat_open_input(&fmtCtx, "", nullptr, nullptr) == 0 && fmtCtx) {
        thumb = DecodeThumbnailFromContext(fmtCtx, timeMs, maxWidth);
        fmtCtx->pb = nullptr;
        avformat_close_input(&fmtCtx);
    } else if (fmtCtx) {
        avformat_free_context(fmtCtx);
    }

    FreeCustomAvio(nullptr, avio);
    close(dupFd);
    return thumb;
}

ScrubThumbnail ExtractThumbnailFromProxy(const std::string& streamId, const std::string& url,
                                         int64_t timeMs, int32_t maxWidth) {
    ScrubThumbnail thumb;
    if (streamId.empty()) return thumb;

    size_t dummyRead = 0;
    int64_t totalSize = -1;
    if (!StreamRangeProxy::Instance().ReadCachedBytes(streamId, 0, 0, nullptr, dummyRead, totalSize) ||
        totalSize <= 0) {
        return thumb;
    }

    TimeoutGuard guard{std::chrono::steady_clock::now() + std::chrono::seconds(4)};
    ProxyCacheIo io;
    io.streamId = streamId;
    io.totalSize = totalSize;
    io.guard = &guard;

    uint8_t* ioBuf = static_cast<uint8_t*>(av_malloc(kIoBufSize));
    if (!ioBuf) return thumb;
    AVIOContext* avio = avio_alloc_context(ioBuf, kIoBufSize, 0, &io,
                                           ProxyCacheReadPacket, nullptr, ProxyCacheSeekPacket);
    if (!avio) {
        av_free(ioBuf);
        return thumb;
    }

    AVFormatContext* fmtCtx = avformat_alloc_context();
    if (!fmtCtx) {
        FreeCustomAvio(nullptr, avio);
        return thumb;
    }
    fmtCtx->pb = avio;
    fmtCtx->flags |= AVFMT_FLAG_CUSTOM_IO;
    fmtCtx->probesize = 2 * 1024 * 1024;
    fmtCtx->max_analyze_duration = 500000;
    fmtCtx->interrupt_callback.callback = InterruptCallback;
    fmtCtx->interrupt_callback.opaque = &guard;

    const char* hintUrl = url.empty() ? "" : url.c_str();
    if (avformat_open_input(&fmtCtx, hintUrl, nullptr, nullptr) == 0 && fmtCtx) {
        if (!io.cacheMissed) {
            thumb = DecodeThumbnailFromContext(fmtCtx, timeMs, maxWidth);
        }
        fmtCtx->pb = nullptr;
        avformat_close_input(&fmtCtx);
    } else if (fmtCtx) {
        avformat_free_context(fmtCtx);
    }

    FreeCustomAvio(nullptr, avio);
    if (io.cacheMissed) {
        return ScrubThumbnail{};
    }
    return thumb;
}

#else

std::vector<MediaChapter> ProbeChaptersFromUrl(const std::string& /*url*/,
                                                std::vector<TrackInfo>* tracks) {
    if (tracks) tracks->clear();
    return {};
}

std::vector<MediaChapter> ProbeChaptersFromFd(int32_t dupFd, int64_t /*offset*/, int64_t /*size*/,
                                                std::vector<TrackInfo>* tracks) {
    if (tracks) tracks->clear();
    if (dupFd >= 0) close(dupFd);
    return {};
}

ScrubThumbnail ExtractThumbnailFromFd(int32_t dupFd, int64_t /*offset*/, int64_t /*size*/,
                                      int64_t /*timeMs*/, int32_t /*maxWidth*/) {
    if (dupFd >= 0) close(dupFd);
    return {};
}

ScrubThumbnail ExtractThumbnailFromProxy(const std::string& /*streamId*/, const std::string& /*url*/,
                                         int64_t /*timeMs*/, int32_t /*maxWidth*/) {
    return {};
}

#endif

} // namespace prism

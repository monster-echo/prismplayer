#pragma once

#include "track_info.h"
#include <vector>

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
}

namespace prism {

// Preserve AVStream.index across video, data and attachment streams. IJK's selectTrack
// accepts the demuxer index, not an ordinal in the filtered list of audio tracks.
inline std::vector<TrackInfo> ReadContainerTracks(const AVFormatContext* fmtCtx) {
    std::vector<TrackInfo> discovered;
    for (unsigned int i = 0; i < fmtCtx->nb_streams; ++i) {
        AVStream* st = fmtCtx->streams[i];
        if (!st || !st->codecpar) continue;
        TrackInfo ti;
        ti.index = st->index;
        if (st->codecpar->codec_type == AVMEDIA_TYPE_AUDIO) ti.trackType = 0;
        else if (st->codecpar->codec_type == AVMEDIA_TYPE_VIDEO) ti.trackType = 1;
        else if (st->codecpar->codec_type == AVMEDIA_TYPE_SUBTITLE) ti.trackType = 2;
        else continue;
        const AVCodecDescriptor* desc = avcodec_descriptor_get(st->codecpar->codec_id);
        ti.mimeType = desc ? desc->name : "unknown";
        if (AVDictionaryEntry* lang = av_dict_get(st->metadata, "language", nullptr, 0)) {
            ti.language = lang->value ? lang->value : "";
        }
        if (AVDictionaryEntry* title = av_dict_get(st->metadata, "title", nullptr, 0)) {
            ti.title = title->value ? title->value : "";
        }
        ti.sampleRate = st->codecpar->sample_rate;
        ti.channels = st->codecpar->ch_layout.nb_channels;
        ti.width = st->codecpar->width;
        ti.height = st->codecpar->height;
        if (ti.trackType == 1 && st->avg_frame_rate.num > 0 && st->avg_frame_rate.den > 0) {
            ti.frameRate = av_q2d(st->avg_frame_rate);
        }
        discovered.push_back(ti);
    }
    return discovered;
}

} // namespace prism

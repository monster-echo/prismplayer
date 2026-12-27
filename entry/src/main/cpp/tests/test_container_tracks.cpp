// Build with -Ientry/src/main/cpp/include and pkg-config flags for libavformat,
// libavcodec and libavutil. Optional argument: video/AAC/AC3/SubRip MKV.
#include "ffmpeg_tracks.h"
#include <cassert>
#include <iostream>

#ifdef PRISM_ENABLE_FFMPEG
#include "metadata_probe.h"
#include <unistd.h>
#include <fcntl.h>
#include <cerrno>
static void TestFileDescriptorProbe(const char* path) {
    std::vector<prism::TrackInfo> tracks;
    int fd = open(path, O_RDONLY);
    assert(fd >= 0);
    const auto size = lseek(fd, 0, SEEK_END);
    assert(size > 0 && lseek(fd, 133, SEEK_SET) == 133);
    const int clone = dup(fd);
    auto ch = prism::ProbeChaptersFromFd(clone, 0, size, &tracks);
    assert(fcntl(clone, F_GETFD) == -1 && errno == EBADF);
    assert(lseek(fd, 0, SEEK_CUR) == 133);
    assert(tracks.size() == 4 && tracks[2].index == 2 && tracks[2].mimeType == "ac3");
    assert(tracks[3].mimeType == "subrip");
    assert(ch.size() == prism::ProbeChaptersFromFd(dup(fd), 0, size).size());
    prism::ProbeChaptersFromFd(dup(fd), 0, 0, &tracks);
    assert(tracks.empty());
    close(fd);
    std::cout << "PASS dup/offset, fd lifecycle, legacy API and invalid size\n";
}
#endif

int main(int argc, char** argv) {
    AVFormatContext* fmt = avformat_alloc_context();
    assert(fmt);
    for (AVMediaType kind : {AVMEDIA_TYPE_VIDEO, AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_ATTACHMENT,
                              AVMEDIA_TYPE_DATA, AVMEDIA_TYPE_AUDIO, AVMEDIA_TYPE_SUBTITLE}) {
        auto* stream = avformat_new_stream(fmt, nullptr);
        assert(stream && stream->codecpar);
        stream->codecpar->codec_type = kind;
    }
    av_dict_set(&fmt->streams[4]->metadata, "language", "chi", 0);
    av_dict_set(&fmt->streams[4]->metadata, "title", "second", 0);
    const auto tracks = prism::ReadContainerTracks(fmt);
    avformat_free_context(fmt);
    assert(tracks.size() == 4);
    assert(tracks[0].index == 0 && tracks[0].trackType == 1);
    assert(tracks[1].index == 1 && tracks[1].trackType == 0);
    assert(tracks[2].index == 4 && tracks[2].trackType == 0);
    assert(tracks[2].language == "chi" && tracks[2].title == "second");
    assert(tracks[3].index == 5 && tracks[3].trackType == 2);
    if (argc == 2) {
#ifdef PRISM_ENABLE_FFMPEG
        TestFileDescriptorProbe(argv[1]);
#endif
        fmt = nullptr;
        if (avformat_open_input(&fmt, argv[1], nullptr, nullptr) < 0) return 1;
        if (avformat_find_stream_info(fmt, nullptr) < 0) {
            avformat_close_input(&fmt);
            return 1;
        }
        const auto media = prism::ReadContainerTracks(fmt);
        avformat_close_input(&fmt);
        assert(media.size() == 4);
        assert(media[0].index == 0 && media[0].trackType == 1);
        assert(media[1].index == 1 && media[1].mimeType == "aac");
        assert(media[2].index == 2 && media[2].mimeType == "ac3");
        assert(media[3].index == 3 && media[3].mimeType == "subrip");
        assert(media[1].channels > 0 && media[2].sampleRate > 0);
    }
    std::cout << "PASS container track discovery\n";
}

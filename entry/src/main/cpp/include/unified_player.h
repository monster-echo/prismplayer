#pragma once

#ifdef __OHOS__
#include "player_engine.h"
#else
#include <cstdint>
#include <string>
struct OHNativeWindow;
#include "track_info.h"
#endif

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace prism {

struct UnifiedPlayerEvent {
    std::string type; // state, position, duration, resolution, buffering, eos, seekDone, tracksReady, decoderMode, error
    int32_t state = 0;
    int32_t positionMs = 0;
    int64_t durationMs = 0;
    int32_t width = 0;
    int32_t height = 0;
    int32_t errorCode = 0;
    std::string errorMsg;
    std::string decoderMode; // "hw" | "sw"
};

using UnifiedPlayerEventCallback = std::function<void(const UnifiedPlayerEvent& event)>;

/** Clamps volume [0..1] and gainPct [0..200], applying saturating gain to S16LE PCM samples. */
void ApplySoftwareVolumeGainS16(int16_t* samples, size_t sampleCount, float volume, int32_t gainPct);

/** Computes video frame delay (ms) relative to audio clock + audioDelayMs; negative = frame is late. */
int64_t ComputeAvSyncDelayMs(int64_t videoPtsMs, int64_t audioClockMs, int32_t audioDelayMs, float rate);

class UnifiedPlayerEngine {
public:
    explicit UnifiedPlayerEngine(int32_t id);
    ~UnifiedPlayerEngine();

    int32_t Id() const { return id_; }
    bool BindSurface(const std::string& surfaceId);
    bool SetUrlSource(const std::string& url, const std::string& headersJson = "");
    bool SetFdSource(int32_t fd, int64_t offset, int64_t size);
    bool Prepare();
    bool Play();
    bool Pause();
    bool Stop();
    bool Seek(int64_t positionMs);
    bool SetRate(float rate);
    bool SetVolume(float volume);
    bool SetVolumeGain(int32_t gainPct);
    bool SetAudioDelay(int32_t delayMs);
    std::vector<TrackInfo> GetTracks();
    bool SelectTrack(int32_t trackIndex);
    void SetEventCallback(UnifiedPlayerEventCallback callback);
    void Destroy();

private:
    void EmitEvent(const UnifiedPlayerEvent& event);
    void DemuxAndDecodeLoop();
    void StopWorkerThreads();

    int32_t id_ = 0;
    std::mutex mutex_;
    std::condition_variable cv_;

    std::string surfaceId_;
    OHNativeWindow* window_ = nullptr;
    std::string sourceUrl_;
    std::string headersJson_;
    int32_t sourceFd_ = -1;
    int64_t sourceOffset_ = 0;
    int64_t sourceSize_ = 0;
    bool useFdSource_ = false;

    std::atomic<bool> destroyed_{false};
    std::atomic<bool> stopRequested_{false};
    std::atomic<bool> prepared_{false};
    std::atomic<bool> playing_{false};
    std::atomic<bool> paused_{false};
    std::atomic<bool> seekRequested_{false};
    std::atomic<int64_t> seekTargetMs_{0};
    std::atomic<int64_t> positionMs_{0};
    std::atomic<int64_t> durationMs_{0};
    std::atomic<float> rate_{1.0f};
    std::atomic<float> volume_{1.0f};
    std::atomic<int32_t> volumeGainPct_{100};
    std::atomic<int32_t> audioDelayMs_{0};
    std::atomic<int32_t> selectedAudioStream_{-1};
    std::atomic<int32_t> pendingAudioStream_{-1};

    std::vector<TrackInfo> tracks_;
    UnifiedPlayerEventCallback eventCallback_;
    std::thread workerThread_;
};

} // namespace prism

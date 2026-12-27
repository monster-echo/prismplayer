#include "disk_cache.h"

#include <algorithm>
#include <cerrno>
#include <cstring>
#include <fcntl.h>
#ifdef __OHOS__
#include <hilog/log.h>
#undef LOG_TAG
#define LOG_TAG "PrismDiskCache"
#else
#define LOG_APP 0
#define OH_LOG_INFO(...) ((void)0)
#define OH_LOG_WARN(...) ((void)0)
#define OH_LOG_ERROR(...) ((void)0)
#define OH_LOG_DEBUG(...) ((void)0)
#endif
#include <mutex>
#include <sys/stat.h>
#include <sys/statvfs.h>
#if defined(__OHOS__) || defined(PRISM_USE_ZLIB)
#include <zlib.h>
#endif
#include <unistd.h>

namespace prism {

namespace {

constexpr uint64_t kMagic = 0x50524D4443414348ULL; // "PRMDCACH"
constexpr uint32_t kVersion = 1;
constexpr uint32_t kHeaderSize = 64;

#pragma pack(push, 1)
struct DiskHeader {
    uint64_t magic;
    uint32_t version;
    uint32_t slotSize;
    uint32_t maxSlots;
    uint32_t entrySize;
    uint8_t reserved[40];
};
static_assert(sizeof(DiskHeader) == kHeaderSize, "header size");

struct DiskEntry {
    uint64_t streamHash;
    int64_t blockIndex;
    uint32_t crc;
    uint32_t flags;
    uint64_t lastUsed;
    uint32_t length;
    uint32_t reserved;
};
static_assert(sizeof(DiskEntry) == 40, "entry size");
#pragma pack(pop)

bool PreadAll(int fd, void* data, size_t len, int64_t offset) {
    uint8_t* p = static_cast<uint8_t*>(data);
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, p + done, len - done, static_cast<off_t>(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        done += static_cast<size_t>(n);
    }
    return true;
}

bool PwriteAll(int fd, const void* data, size_t len, int64_t offset) {
    const uint8_t* p = static_cast<const uint8_t*>(data);
    size_t done = 0;
    while (done < len) {
        ssize_t n = pwrite(fd, p + done, len - done, static_cast<off_t>(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        done += static_cast<size_t>(n);
    }
    return true;
}

constexpr int64_t kMiB = 1024LL * 1024;
constexpr int64_t kReserve = 512 * kMiB;
int64_t FreeBytes(int fd) {
    struct statvfs info{};
    if (fstatvfs(fd, &info) != 0) return -1;
    return static_cast<int64_t>(info.f_bavail) * (info.f_frsize ? info.f_frsize : info.f_bsize);
}

uint32_t Crc32(const uint8_t* data, size_t len) {
#if defined(__OHOS__) || defined(PRISM_USE_ZLIB)
    return static_cast<uint32_t>(crc32(0, data, static_cast<uInt>(len)));
#else
    static uint32_t table[256];
    static std::once_flag once;
    std::call_once(once, []() {
        for (uint32_t i = 0; i < 256; ++i) {
            uint32_t c = i;
            for (int k = 0; k < 8; ++k) {
                c = (c & 1) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
            }
            table[i] = c;
        }
    });
    uint32_t c = 0xFFFFFFFFU;
    for (size_t i = 0; i < len; ++i) {
        c = table[(c ^ data[i]) & 0xFF] ^ (c >> 8);
    }
    return c ^ 0xFFFFFFFFU;
#endif
}

} // namespace

DiskBlockCache::DiskBlockCache() = default;

DiskBlockCache::~DiskBlockCache() {
    Close();
}

int64_t DiskBlockCache::SlotOffset(uint32_t slot) const {
    return static_cast<int64_t>(slot) * static_cast<int64_t>(slotSize_);
}

bool DiskBlockCache::WriteHeader() {
    DiskHeader h{};
    h.magic = kMagic;
    h.version = kVersion;
    h.slotSize = slotSize_;
    h.maxSlots = maxSlots_;
    h.entrySize = sizeof(DiskEntry);
    return PwriteAll(indexFd_, &h, sizeof(h), 0);
}

bool DiskBlockCache::ReadHeader(uint32_t& maxSlots, uint32_t& slotSize, uint32_t& entrySize) {
    DiskHeader h{};
    if (!PreadAll(indexFd_, &h, sizeof(h), 0)) return false;
    if (h.magic != kMagic || h.version != kVersion) return false;
    maxSlots = h.maxSlots;
    slotSize = h.slotSize;
    entrySize = h.entrySize;
    return slotSize == slotSize_ && entrySize == sizeof(DiskEntry) && maxSlots > 0;
}

bool DiskBlockCache::ReadEntry(uint32_t slot, Entry& out) const {
    DiskEntry e{};
    if (!PreadAll(indexFd_, &e, sizeof(e), kHeaderSize + static_cast<int64_t>(slot) * sizeof(DiskEntry))) {
        return false;
    }
    out.streamHash = e.streamHash;
    out.blockIndex = e.blockIndex;
    out.crc = e.crc;
    out.flags = e.flags;
    out.lastUsed = e.lastUsed;
    out.length = e.length;
    return true;
}

bool DiskBlockCache::WriteEntry(uint32_t slot, const Entry& entry) {
    DiskEntry e{};
    e.streamHash = entry.streamHash;
    e.blockIndex = entry.blockIndex;
    e.crc = entry.crc;
    e.flags = entry.flags;
    e.lastUsed = entry.lastUsed;
    e.length = entry.length;
    return PwriteAll(indexFd_, &e, sizeof(e), kHeaderSize + static_cast<int64_t>(slot) * sizeof(DiskEntry));
}

int64_t DiskBlockCache::BudgetBytes(int64_t requested, int64_t availableWithCache) {
    if (requested <= 0) return 0;
    if (availableWithCache < 0) return std::min<int64_t>(requested, 128 * kMiB);
    const auto safe = std::min(availableWithCache - kReserve, availableWithCache / 3);
    if (safe < 64 * kMiB) return 0;
    if (requested <= safe) return requested;
    int64_t tier = 64 * kMiB;
    while (tier * 2 <= safe && tier * 2 <= requested) tier *= 2;
    return tier;
}

bool DiskBlockCache::Open(const std::string& dir, int64_t maxBytes, int64_t perStreamBytes) {
    std::lock_guard<std::mutex> lock(mutex_);
    Close();
    if (dir.empty() || maxBytes <= 0) return false;

    dir_ = dir;
    dataPath_ = dir_ + "/media_cache.dat";
    indexPath_ = dir_ + "/media_cache.idx";
    if (mkdir(dir_.c_str(), 0700) != 0 && errno != EEXIST) {
        OH_LOG_ERROR(LOG_APP, "mkdir %{public}s failed errno=%{public}d", dir_.c_str(), errno);
        return false;
    }

    dataFd_ = open(dataPath_.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    indexFd_ = open(indexPath_.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (dataFd_ < 0 || indexFd_ < 0) {
        OH_LOG_ERROR(LOG_APP, "open cache failed errno=%{public}d", errno);
        Close();
        return false;
    }

    struct stat st{};
    int64_t dataSize = 0;
    if (fstat(dataFd_, &st) == 0) dataSize = static_cast<int64_t>(st.st_size);

    // A previously populated cache counts as reclaimable, never count sparse holes.
    const int64_t free = FreeBytes(dataFd_);
    const int64_t allocated = static_cast<int64_t>(st.st_blocks) * 512;
    const int64_t budget = BudgetBytes(maxBytes, free < 0 ? -1 : free + allocated);
    if (budget == 0) {
        // Only evict the regenerable media cache, never database or user downloads.
        if (ftruncate(indexFd_, 0) == 0) ftruncate(dataFd_, 0);
        Close();
        return false;
    }
    slotSize_ = kMiB;
    maxSlots_ = static_cast<uint32_t>(std::clamp<int64_t>(budget / slotSize_, 64, 4096));
    perStreamBytes_ = perStreamBytes > 0 ? std::min(perStreamBytes, budget) : budget;
    if (budget < maxBytes) perStreamBytes_ = std::min(perStreamBytes_, budget * 3 / 4);

    uint32_t oldMax = 0, oldSlot = 0, oldEntry = 0;
    bool valid = ReadHeader(oldMax, oldSlot, oldEntry) && oldMax == maxSlots_;
    if (!valid) {
        // 版本/槽位配置不一致：整盘失效重建，避免旧索引指向错误槽位
        if (ftruncate(dataFd_, 0) != 0) {
            OH_LOG_ERROR(LOG_APP, "truncate data failed errno=%{public}d", errno);
        }
        if (ftruncate(indexFd_, 0) != 0) {
            OH_LOG_ERROR(LOG_APP, "truncate index failed errno=%{public}d", errno);
        }
        const int64_t indexSize = kHeaderSize + static_cast<int64_t>(maxSlots_) * sizeof(DiskEntry);
        if (ftruncate(indexFd_, indexSize) != 0) {
            OH_LOG_ERROR(LOG_APP, "extend index failed errno=%{public}d", errno);
        }
        std::vector<uint8_t> zeros(static_cast<size_t>(maxSlots_) * sizeof(DiskEntry), 0);
        if (!PwriteAll(indexFd_, zeros.data(), zeros.size(), kHeaderSize)) {
            OH_LOG_ERROR(LOG_APP, "zero index failed errno=%{public}d", errno);
        }
        if (!WriteHeader()) {
            OH_LOG_ERROR(LOG_APP, "write header failed errno=%{public}d", errno);
        }
        dataSize = 0;
    } else {
        const int64_t expected = kHeaderSize + static_cast<int64_t>(maxSlots_) * sizeof(DiskEntry);
        struct stat ist{};
        if (fstat(indexFd_, &ist) == 0 && static_cast<int64_t>(ist.st_size) < expected) {
            if (ftruncate(indexFd_, expected) != 0) {
                OH_LOG_ERROR(LOG_APP, "repair index size failed errno=%{public}d", errno);
            }
        }
    }

    entries_.assign(maxSlots_, Entry{});
    map_.clear();
    streamBytes_.clear();
    streamCounts_.clear();
    freeSlots_.clear();
    writesBeforeSpaceCheck_ = 0;
    seq_ = 0;

    for (uint32_t slot = 0; slot < maxSlots_; ++slot) {
        Entry e;
        if (!ReadEntry(slot, e)) {
            freeSlots_.push_back(slot);
            continue;
        }
        bool ok = (e.flags & 1U) != 0 && e.blockIndex >= 0 && e.length > 0 &&
                  e.length <= slotSize_ &&
                  static_cast<int64_t>(slot) * slotSize_ + e.length <= dataSize;
        if (!ok) {
            freeSlots_.push_back(slot);
            continue;
        }
        entries_[slot] = e;
        Key k{e.streamHash, e.blockIndex};
        map_[k] = slot;
        streamBytes_[e.streamHash] += e.length;
        streamCounts_[e.streamHash]++;
        if (e.lastUsed > seq_) seq_ = e.lastUsed;
    }
    // pop_back must allocate slot 0 first. Every slot was already classified above.
    std::reverse(freeSlots_.begin(), freeSlots_.end());
    physicalBytes_ = dataSize;
    if (fstat(dataFd_, &st) == 0 && st.st_blocks > 0) {
        physicalBytes_ = static_cast<int64_t>(st.st_blocks) * 512;
    }
    OH_LOG_INFO(LOG_APP, "disk cache open slots=%{public}u used=%{public}zu physical=%{public}lld",
                maxSlots_, map_.size(), static_cast<long long>(physicalBytes_));
    return true;
}

void DiskBlockCache::Close() {
    if (dataFd_ >= 0) {
        close(dataFd_);
        dataFd_ = -1;
    }
    if (indexFd_ >= 0) {
        close(indexFd_);
        indexFd_ = -1;
    }
    entries_.clear();
    freeSlots_.clear();
    map_.clear();
    streamBytes_.clear();
    streamCounts_.clear();
    writesBeforeSpaceCheck_ = 0;
    seq_ = 0;
    physicalBytes_ = 0;
}

void DiskBlockCache::InvalidateSlot(uint32_t slot) {
    if (slot >= entries_.size()) return;
    Entry& old = entries_[slot];
    if ((old.flags & 1U) != 0) {
        Key k{old.streamHash, old.blockIndex};
        map_.erase(k);
        auto bit = streamBytes_.find(old.streamHash);
        if (bit != streamBytes_.end()) {
            bit->second -= old.length;
            if (bit->second < 0) bit->second = 0;
        }
        auto cit = streamCounts_.find(old.streamHash);
        if (cit != streamCounts_.end()) {
            cit->second--;
            if (cit->second <= 0) {
                streamCounts_.erase(cit);
                streamBytes_.erase(old.streamHash);
            }
        }
    }
    old.flags = 0;
    WriteEntry(slot, old);
    entries_[slot] = Entry{};
    freeSlots_.push_back(slot);
}

bool DiskBlockCache::EvictForStream(uint64_t streamHash, int64_t currentReadBlock, uint32_t& slotOut) {
    int64_t bestBlock = -1;
    uint32_t bestSlot = UINT32_MAX;
    uint64_t bestUsed = UINT64_MAX;
    // 优先回收播放点之前最远的旧块；没有则按 lastUsed 最旧回收
    for (uint32_t i = 0; i < entries_.size(); ++i) {
        const Entry& e = entries_[i];
        if ((e.flags & 1U) == 0 || e.streamHash != streamHash) continue;
        if (e.blockIndex == currentReadBlock) continue;
        if (e.blockIndex < currentReadBlock - 8 && (bestBlock < 0 || e.blockIndex < bestBlock)) {
            bestBlock = e.blockIndex;
            bestSlot = i;
        }
        if (e.lastUsed < bestUsed) {
            bestUsed = e.lastUsed;
            if (bestBlock < 0) bestSlot = i;
        }
    }
    if (bestSlot == UINT32_MAX) return false;
    InvalidateSlot(bestSlot);
    slotOut = bestSlot;
    return true;
}

bool DiskBlockCache::EvictGlobal(uint64_t activeHash, int64_t currentReadBlock, uint32_t& slotOut) {
    uint32_t bestSlot = UINT32_MAX;
    uint64_t bestUsed = UINT64_MAX;
    uint32_t fallbackSlot = UINT32_MAX;
    uint64_t fallbackUsed = UINT64_MAX;
    for (uint32_t i = 0; i < entries_.size(); ++i) {
        const Entry& e = entries_[i];
        if ((e.flags & 1U) == 0) continue;
        if (e.lastUsed < fallbackUsed) {
            fallbackUsed = e.lastUsed;
            fallbackSlot = i;
        }
        // 当前播放流的热窗口不淘汰；优先淘汰别的流
        if (e.streamHash == activeHash && e.blockIndex >= currentReadBlock - 8 &&
            e.blockIndex <= currentReadBlock + 32) {
            continue;
        }
        if (e.lastUsed < bestUsed) {
            bestUsed = e.lastUsed;
            bestSlot = i;
        }
    }
    if (bestSlot == UINT32_MAX) bestSlot = fallbackSlot;
    if (bestSlot == UINT32_MAX) return false;
    InvalidateSlot(bestSlot);
    slotOut = bestSlot;
    return true;
}

bool DiskBlockCache::Put(uint64_t streamHash, int64_t blockIndex, const uint8_t* data, size_t len,
                         int64_t currentReadBlock) {
    if (data == nullptr || len == 0 || len > slotSize_) return false;
    // CRC is CPU work over a caller-owned immutable packet. Do not serialize it
    // with reads and playback stats on the disk-cache mutex.
    const uint32_t checksum = Crc32(data, len);
    std::lock_guard<std::mutex> lock(mutex_);
    if (dataFd_ < 0 || indexFd_ < 0) return false;

    Key key{streamHash, blockIndex};
    auto found = map_.find(key);
    if (found != map_.end()) {
        Entry& e = entries_[found->second];
        e.lastUsed = ++seq_;
        WriteEntry(found->second, e);
        return true;
    }

    if (writesBeforeSpaceCheck_ == 0) {
        const int64_t free = FreeBytes(dataFd_);
        if (free >= 0 && free < kReserve + 8 * kMiB) return false;
        writesBeforeSpaceCheck_ = 8;
    }
    --writesBeforeSpaceCheck_;
    const int64_t perStreamSlots = perStreamBytes_ / slotSize_;
    auto cit = streamCounts_.find(streamHash);
    if (perStreamSlots > 0 && cit != streamCounts_.end() && cit->second >= perStreamSlots) {
        uint32_t ignored = 0;
        if (!EvictForStream(streamHash, currentReadBlock, ignored)) {
            return false;
        }
    }

    uint32_t slot = UINT32_MAX;
    if (!freeSlots_.empty()) {
        slot = freeSlots_.back();
        freeSlots_.pop_back();
    } else if (!EvictGlobal(streamHash, currentReadBlock, slot)) {
        return false;
    } else {
        // InvalidateSlot 会把它放回 freeSlots_；这里马上复用，必须摘掉，否则后续会被重复分配
        auto fit = std::find(freeSlots_.begin(), freeSlots_.end(), slot);
        if (fit != freeSlots_.end()) freeSlots_.erase(fit);
    }

    const int64_t offset = SlotOffset(slot);
    if (!PwriteAll(dataFd_, data, len, offset)) {
        OH_LOG_WARN(LOG_APP, "pwrite slot=%{public}u failed errno=%{public}d", slot, errno);
        freeSlots_.push_back(slot);
        return false;
    }

    Entry e{};
    e.streamHash = streamHash;
    e.blockIndex = blockIndex;
    e.crc = checksum;
    e.flags = 1;
    e.lastUsed = ++seq_;
    e.length = static_cast<uint32_t>(len);
    if (!WriteEntry(slot, e)) {
        OH_LOG_WARN(LOG_APP, "write index slot=%{public}u failed errno=%{public}d", slot, errno);
        freeSlots_.push_back(slot);
        return false;
    }
    entries_[slot] = e;
    map_[key] = slot;
    streamBytes_[streamHash] += len;
    streamCounts_[streamHash]++;

    struct stat st{};
    if (fstat(dataFd_, &st) == 0) {
        physicalBytes_ = st.st_blocks > 0 ? static_cast<int64_t>(st.st_blocks) * 512
                                          : static_cast<int64_t>(st.st_size);
    }
    return true;
}

bool DiskBlockCache::Get(uint64_t streamHash, int64_t blockIndex, std::vector<uint8_t>& out) {
    std::lock_guard<std::mutex> lock(mutex_);
    if (dataFd_ < 0) return false;
    Key key{streamHash, blockIndex};
    auto it = map_.find(key);
    if (it == map_.end()) return false;
    uint32_t slot = it->second;
    Entry& e = entries_[slot];
    if ((e.flags & 1U) == 0 || e.length == 0 || e.length > slotSize_) return false;
    out.resize(e.length);
    if (!PreadAll(dataFd_, out.data(), e.length, SlotOffset(slot))) {
        InvalidateSlot(slot);
        return false;
    }
    if (Crc32(out.data(), out.size()) != e.crc) {
        OH_LOG_WARN(LOG_APP, "crc mismatch slot=%{public}u block=%{public}lld", slot,
                    static_cast<long long>(blockIndex));
        InvalidateSlot(slot);
        return false;
    }
    e.lastUsed = ++seq_;
    WriteEntry(slot, e);
    return true;
}

bool DiskBlockCache::Contains(uint64_t streamHash, int64_t blockIndex) const {
    std::lock_guard<std::mutex> lock(mutex_);
    Key key{streamHash, blockIndex};
    auto it = map_.find(key);
    if (it == map_.end()) return false;
    return (entries_[it->second].flags & 1U) != 0;
}

int64_t DiskBlockCache::UsedBytes() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (dataFd_ >= 0) {
        struct stat st{};
        if (fstat(dataFd_, &st) == 0) {
            physicalBytes_ = st.st_blocks > 0 ? static_cast<int64_t>(st.st_blocks) * 512
                                              : static_cast<int64_t>(st.st_size);
        }
    }
    return physicalBytes_;
}

int64_t DiskBlockCache::CapacityBytes() const {
    return static_cast<int64_t>(maxSlots_) * slotSize_;
}

int64_t DiskBlockCache::PerStreamBytes() const {
    return perStreamBytes_;
}

int64_t DiskBlockCache::StreamBytes(uint64_t streamHash) const {
    std::lock_guard<std::mutex> lock(mutex_);
    auto it = streamBytes_.find(streamHash);
    return it == streamBytes_.end() ? 0 : it->second;
}

void DiskBlockCache::ClearStream(uint64_t streamHash) {
    std::lock_guard<std::mutex> lock(mutex_);
    std::vector<uint32_t> slots;
    for (uint32_t i = 0; i < entries_.size(); ++i) {
        if ((entries_[i].flags & 1U) != 0 && entries_[i].streamHash == streamHash) {
            slots.push_back(i);
        }
    }
    for (uint32_t slot : slots) InvalidateSlot(slot);
}

void DiskBlockCache::ClearAll() {
    std::lock_guard<std::mutex> lock(mutex_);
    if (dataFd_ >= 0) {
        if (ftruncate(dataFd_, 0) != 0) {
            OH_LOG_WARN(LOG_APP, "clear data failed errno=%{public}d", errno);
        }
    }
    if (indexFd_ >= 0) {
        if (ftruncate(indexFd_, 0) != 0) {
            OH_LOG_WARN(LOG_APP, "clear index failed errno=%{public}d", errno);
        }
        const int64_t indexSize = kHeaderSize + static_cast<int64_t>(maxSlots_) * sizeof(DiskEntry);
        if (ftruncate(indexFd_, indexSize) != 0) {
            OH_LOG_WARN(LOG_APP, "rebuild index failed errno=%{public}d", errno);
        }
        std::vector<uint8_t> zeros(static_cast<size_t>(maxSlots_) * sizeof(DiskEntry), 0);
        PwriteAll(indexFd_, zeros.data(), zeros.size(), kHeaderSize);
        WriteHeader();
    }
    entries_.assign(maxSlots_, Entry{});
    freeSlots_.clear();
    for (uint32_t i = maxSlots_; i > 0; --i) freeSlots_.push_back(i - 1);
    map_.clear();
    streamBytes_.clear();
    streamCounts_.clear();
    writesBeforeSpaceCheck_ = 0;
    seq_ = 0;
    physicalBytes_ = 0;
}

uint64_t DiskBlockCache::HashStream(const std::string& streamId) {
    uint64_t h = 1469598103934665603ULL;
    for (unsigned char c : streamId) {
        h ^= c;
        h *= 1099511628211ULL;
    }
    return h;
}

} // namespace prism

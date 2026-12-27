#pragma once

#include <cstddef>
#include <cstdint>
#include <mutex>
#include <string>
#include <unordered_map>
#include <vector>

namespace prism {

/**
 * 单文件块缓存：
 *  - media_cache.dat 只按 1MB 槽位顺序追加/复用，块号不参与文件偏移，因此不会出现
 *    “逻辑 20GB、实际 2MB”的稀疏文件；
 *  - media_cache.idx 记录 槽位 -> (streamHash, blockIndex, length, crc, lastUsed)；
 *  - 先 invalidate 旧索引项，再写数据，最后写新索引项，进程被杀最多丢一个块，不会把
 *    半块当命中；
 *  - 容量按 st_blocks 统计物理占用，同时用固定槽位数做硬上限。
 */
class DiskBlockCache {
public:
    DiskBlockCache();
    ~DiskBlockCache();

    bool Open(const std::string& dir, int64_t maxBytes, int64_t perStreamBytes);
    void Close();
    void ClearAll();
    void ClearStream(uint64_t streamHash);

    bool Get(uint64_t streamHash, int64_t blockIndex, std::vector<uint8_t>& out);
    bool Put(uint64_t streamHash, int64_t blockIndex, const uint8_t* data, size_t len,
             int64_t currentReadBlock);
    bool Contains(uint64_t streamHash, int64_t blockIndex) const;

    int64_t UsedBytes();
    int64_t CapacityBytes() const;
    int64_t PerStreamBytes() const;
    int64_t StreamBytes(uint64_t streamHash) const;

    // Select stable capacity tiers so small changes in free space do not invalidate the index.
    static int64_t BudgetBytes(int64_t requested, int64_t availableWithCache);
    static uint64_t HashStream(const std::string& streamId);

private:
    struct Entry {
        uint64_t streamHash = 0;
        int64_t blockIndex = -1;
        uint32_t crc = 0;
        uint32_t flags = 0; // bit0 valid
        uint64_t lastUsed = 0;
        uint32_t length = 0;
        uint32_t reserved = 0;
    };
    struct Key {
        uint64_t streamHash;
        int64_t blockIndex;
        bool operator==(const Key& o) const {
            return streamHash == o.streamHash && blockIndex == o.blockIndex;
        }
    };
    struct KeyHash {
        size_t operator()(const Key& k) const {
            return std::hash<uint64_t>{}(k.streamHash) ^ (std::hash<int64_t>{}(k.blockIndex) << 1);
        }
    };

    int64_t SlotOffset(uint32_t slot) const;
    bool ReadEntry(uint32_t slot, Entry& out) const;
    bool WriteEntry(uint32_t slot, const Entry& entry);
    bool WriteHeader();
    bool ReadHeader(uint32_t& maxSlots, uint32_t& slotSize, uint32_t& entrySize);
    void InvalidateSlot(uint32_t slot);
    bool EvictForStream(uint64_t streamHash, int64_t currentReadBlock, uint32_t& slotOut);
    bool EvictGlobal(uint64_t activeHash, int64_t currentReadBlock, uint32_t& slotOut);

    mutable std::mutex mutex_;
    std::string dir_;
    std::string dataPath_;
    std::string indexPath_;
    int dataFd_ = -1;
    int indexFd_ = -1;
    int64_t perStreamBytes_ = 0;
    uint32_t slotSize_ = 1024 * 1024;
    uint32_t maxSlots_ = 0;
    uint32_t writesBeforeSpaceCheck_ = 0;
    uint64_t seq_ = 0;
    int64_t physicalBytes_ = 0;

    std::vector<Entry> entries_;
    std::vector<uint32_t> freeSlots_;
    std::unordered_map<Key, uint32_t, KeyHash> map_;
    std::unordered_map<uint64_t, int64_t> streamBytes_;
    std::unordered_map<uint64_t, int> streamCounts_;
};

} // namespace prism

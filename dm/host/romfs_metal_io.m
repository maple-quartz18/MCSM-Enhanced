// Opportunistic lookahead for immutable RomFS entries. The I/O queue never
// writes to guest pages. Only completed shared buffers may satisfy a read.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "romfs_metal_io.h"
// The game-specific shared-page path can enable read-ahead by default.
__attribute__((weak)) int dm_mcsm_direct_auto_enable(void) { return 0; }

// Four 256 KiB Metal buffers and one bit per cached byte (128 KiB total).
// A stream may occupy at most two slots so another active entry can prefetch.
enum { Slots = 4, Window = 256 * 1024, Streams = 16, EntrySlots = 2 };
enum { CoverageWords = Window / 64 };
enum { Empty, Loading, Ready };
typedef struct {
    id<MTLBuffer> buffer;
    uint64_t start, length, entryBase, entryLength, lastUse, coveredBytes;
    uint64_t coverage[CoverageWords];
    atomic_int state;
} IOBlock;

typedef struct {
    uint64_t base, length, lastStart, lastEnd, lastUse;
    int valid;
} IOStream;

@interface DMRomReadAhead : NSObject {
@public
    NSLock *lock;
    id<MTLIOCommandQueue> queue;
    id<MTLIOFileHandle> file;
    dispatch_group_t pending;
    IOBlock blocks[Slots];
    uint64_t fileSize, sequence;
    IOStream streams[Streams];
    atomic_uint_fast64_t attempts, hits, fallbacks, hitBytes;
    atomic_uint_fast64_t sequentialReads, randomReads, repeatedReads, lockMisses;
    atomic_uint_fast64_t uniqueHitBytes, evictions, evictedUnusedBytes, shutdownUnusedBytes;
    atomic_uint_fast64_t submissions, completions, failures;
    atomic_uint_fast64_t submittedBytes, completedBytes;
    atomic_int failed;
#ifdef DM_METAL_IO_TEST
    int injectFailure;
#endif
}
@end
@implementation DMRomReadAhead
@end

void dm_io_get_stats(void *opaque, dm_io_stats *stats) {
    if (!stats) return;
    *stats = (dm_io_stats){0};
    if (!opaque) return;
    DMRomReadAhead *cache = (__bridge DMRomReadAhead *)opaque;
    *stats = (dm_io_stats){
        .attempts = atomic_load(&cache->attempts),
        .hits = atomic_load(&cache->hits),
        .fallbacks = atomic_load(&cache->fallbacks),
        .hit_bytes = atomic_load(&cache->hitBytes),
        .submissions = atomic_load(&cache->submissions),
        .completions = atomic_load(&cache->completions),
        .failures = atomic_load(&cache->failures),
        .submitted_bytes = atomic_load(&cache->submittedBytes),
        .completed_bytes = atomic_load(&cache->completedBytes),
        .sequential_reads = atomic_load(&cache->sequentialReads),
        .random_reads = atomic_load(&cache->randomReads),
        .repeated_reads = atomic_load(&cache->repeatedReads),
        .lock_misses = atomic_load(&cache->lockMisses),
        .unique_hit_bytes = atomic_load(&cache->uniqueHitBytes),
        .evictions = atomic_load(&cache->evictions),
        .evicted_unused_bytes = atomic_load(&cache->evictedUnusedBytes),
        .shutdown_unused_bytes = atomic_load(&cache->shutdownUnusedBytes)
    };
}

static void dm_io_report(DMRomReadAhead *cache, const char *phase) {
    dm_io_stats stats;
    dm_io_get_stats((__bridge void *)cache, &stats);
    fprintf(stderr,
        "[Metal IO] %s: attempts=%llu hits=%llu fallback=%llu hit_bytes=%llu "
        "submitted=%llu completed=%llu failed=%llu submitted_bytes=%llu completed_bytes=%llu "
        "sequential=%llu random=%llu repeated=%llu lock_misses=%llu unique_hit_bytes=%llu "
        "evictions=%llu evicted_unused_bytes=%llu shutdown_unused_bytes=%llu\n",
        phase, (unsigned long long)stats.attempts, (unsigned long long)stats.hits,
        (unsigned long long)stats.fallbacks, (unsigned long long)stats.hit_bytes,
        (unsigned long long)stats.submissions, (unsigned long long)stats.completions,
        (unsigned long long)stats.failures, (unsigned long long)stats.submitted_bytes,
        (unsigned long long)stats.completed_bytes, (unsigned long long)stats.sequential_reads,
        (unsigned long long)stats.random_reads, (unsigned long long)stats.repeated_reads,
        (unsigned long long)stats.lock_misses, (unsigned long long)stats.unique_hit_bytes,
        (unsigned long long)stats.evictions, (unsigned long long)stats.evicted_unused_bytes,
        (unsigned long long)stats.shutdown_unused_bytes);
}

// Count each covered byte once within a resident window, including partial and
// overlapping reads. The bitmap is accessed only while the cache lock is held.
static uint64_t dm_io_cover(IOBlock *block, uint64_t offset, size_t size) {
    uint64_t first = offset / 64, last = (offset + size - 1) / 64;
    uint64_t added = 0;
    for (uint64_t word = first; word <= last; word++) {
        unsigned lo = word == first ? (unsigned)(offset % 64) : 0;
        unsigned hi = word == last ? (unsigned)((offset + size - 1) % 64) + 1 : 64;
        uint64_t upper = hi == 64 ? UINT64_MAX : (1ull << hi) - 1;
        uint64_t mask = upper & (UINT64_MAX << lo);
        added += (uint64_t)__builtin_popcountll(mask & ~block->coverage[word]);
        block->coverage[word] |= mask;
    }
    block->coveredBytes += added;
    return added;
}

// Retain independent positions for interleaved files. Evict the least recently
// observed stream when the bounded table is full.
static IOStream *dm_io_stream(DMRomReadAhead *cache, uint64_t base, uint64_t length) {
    IOStream *oldest = &cache->streams[0];
    for (int i = 0; i < Streams; i++) {
        IOStream *stream = &cache->streams[i];
        if (stream->valid && stream->base == base && stream->length == length) return stream;
        if (!stream->valid) return stream;
        if (stream->lastUse < oldest->lastUse) oldest = stream;
    }
    return oldest;
}

void *dm_io_open(const char *path, int fd) {
    @autoreleasepool {
        const char *enabled = getenv("DM_METAL_IO");
        if (enabled ? strcmp(enabled, "1") : !dm_mcsm_direct_auto_enable()) return NULL;
        struct stat st, disk;
        if (fstat(fd, &st) || !S_ISREG(st.st_mode) || st.st_size <= 0) return NULL;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device) return NULL;
        DMRomReadAhead *cache = [DMRomReadAhead new];
        cache->lock = [NSLock new];
        cache->pending = dispatch_group_create();
        cache->fileSize = (uint64_t)st.st_size;
        atomic_init(&cache->attempts, 0);
        atomic_init(&cache->hits, 0);
        atomic_init(&cache->fallbacks, 0);
        atomic_init(&cache->hitBytes, 0);
        atomic_init(&cache->sequentialReads, 0);
        atomic_init(&cache->randomReads, 0);
        atomic_init(&cache->repeatedReads, 0);
        atomic_init(&cache->lockMisses, 0);
        atomic_init(&cache->uniqueHitBytes, 0);
        atomic_init(&cache->evictions, 0);
        atomic_init(&cache->evictedUnusedBytes, 0);
        atomic_init(&cache->shutdownUnusedBytes, 0);
        atomic_init(&cache->submissions, 0);
        atomic_init(&cache->completions, 0);
        atomic_init(&cache->failures, 0);
        atomic_init(&cache->submittedBytes, 0);
        atomic_init(&cache->completedBytes, 0);
        atomic_init(&cache->failed, 0);
        for (int i = 0; i < Slots; i++) atomic_init(&cache->blocks[i].state, Empty);
        NSError *error = nil;
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        cache->file = [device newIOFileHandleWithURL:url error:&error];
        if (!cache->file || stat(path, &disk) || disk.st_dev != st.st_dev || disk.st_ino != st.st_ino) {
            fprintf(stderr, "[Metal IO] unavailable or image changed; using pread\n");
            return NULL;
        }
        MTLIOCommandQueueDescriptor *desc = [MTLIOCommandQueueDescriptor new];
        desc.type = MTLIOCommandQueueTypeConcurrent;
        desc.priority = MTLIOPriorityLow;
        cache->queue = [device newIOCommandQueueWithDescriptor:desc error:&error];
        if (!cache->queue) {
            fprintf(stderr, "[Metal IO] no queue; using pread\n");
            return NULL;
        }
        for (int i = 0; i < Slots; i++) {
            cache->blocks[i].buffer = [device newBufferWithLength:Window options:MTLResourceStorageModeShared];
            if (!cache->blocks[i].buffer) return NULL;
        }
        fprintf(stderr, "[Metal IO] RomFS asynchronous read-ahead enabled, %d x %d KiB\n", Slots, Window / 1024);
        return (__bridge_retained void *)cache;
    }
}

int dm_io_read(void *opaque, uint64_t base, uint64_t length, uint64_t off, void *dst, size_t size) {
    if (!opaque) return 0;
    DMRomReadAhead *cache = (__bridge DMRomReadAhead *)opaque;
    atomic_fetch_add(&cache->attempts, 1);
    if (!size || !dst || off > length || size > length - off || atomic_load(&cache->failed) ||
        base > cache->fileSize || length > cache->fileSize - base) {
        atomic_fetch_add(&cache->fallbacks, 1);
        return 0;
    }
    if (![cache->lock tryLock]) {
        atomic_fetch_add(&cache->lockMisses, 1);
        atomic_fetch_add(&cache->fallbacks, 1);
        return 0;
    }
    @autoreleasepool {
        uint64_t pos = base + off, end = pos + size, limit = base + length;
        uint64_t now = ++cache->sequence;
        IOStream *stream = dm_io_stream(cache, base, length);
        int same = stream->valid && stream->base == base && stream->length == length;
        int repeated = same && pos == stream->lastStart && end == stream->lastEnd;
        int sequential = same && !repeated && pos == stream->lastEnd;
        if (repeated) atomic_fetch_add(&cache->repeatedReads, 1);
        else if (sequential) atomic_fetch_add(&cache->sequentialReads, 1);
        else atomic_fetch_add(&cache->randomReads, 1);
        *stream = (IOStream){.base = base, .length = length, .lastStart = pos,
                            .lastEnd = end, .lastUse = now, .valid = 1};

        int hit = 0;
        uint64_t ahead = end;
        for (int i = 0; i < Slots; i++) {
            IOBlock *block = &cache->blocks[i];
            int state = atomic_load(&block->state);
            if (state == Empty || block->entryBase != base || block->entryLength != length ||
                pos < block->start || pos >= block->start + block->length) continue;
            ahead = block->start + block->length;
            if (state == Ready && end <= ahead) {
                memcpy(dst, (char *)block->buffer.contents + (pos - block->start), size);
                hit = 1;
                block->lastUse = now;
                atomic_fetch_add(&cache->hits, 1);
                atomic_fetch_add(&cache->hitBytes, size);
                atomic_fetch_add(&cache->uniqueHitBytes, dm_io_cover(block, pos - block->start, size));
            }
            if (end <= ahead && ahead - end > Window / 2) ahead = limit;
            else if (end > ahead) ahead = end;
            break;
        }

        // A discontinuous or repeated read never starts speculative I/O. A
        // stream must show two consecutive reads before it gets a lookahead.
        if (sequential && size >= 4096 && ahead < limit && !atomic_load(&cache->failed)) {
            unsigned owned = 0;
            int slot = -1;
            uint64_t prefetchEnd = ahead + MIN(limit - ahead, (uint64_t)Window);
            for (int i = 0; i < Slots; i++) {
                IOBlock *block = &cache->blocks[i];
                int state = atomic_load(&block->state);
                if (state == Empty || block->entryBase != base || block->entryLength != length) continue;
                owned++;
                if (ahead >= block->start && ahead < block->start + block->length) {
                    ahead = limit;
                    break;
                }
                if (block->start > ahead && block->start < prefetchEnd)
                    prefetchEnd = block->start;
            }
            for (int i = 0; i < Slots && ahead < limit && prefetchEnd - ahead >= 4096; i++) {
                IOBlock *block = &cache->blocks[i];
                int state = atomic_load(&block->state);
                if (state == Loading || (state != Empty && block->start <= pos && pos < block->start + block->length)) continue;
                if (owned >= EntrySlots && (state == Empty || block->entryBase != base || block->entryLength != length)) continue;
                if (slot < 0 || state == Empty ||
                    (atomic_load(&cache->blocks[slot].state) != Empty && block->lastUse < cache->blocks[slot].lastUse)) {
                    slot = i;
                    if (state == Empty) break;
                }
            }
            if (slot >= 0 && ahead < limit && prefetchEnd - ahead >= 4096) {
                IOBlock *block = &cache->blocks[slot];
                id<MTLIOCommandBuffer> command = [cache->queue commandBuffer];
                if (command) {
                    if (atomic_load(&block->state) == Ready) {
                        atomic_fetch_add(&cache->evictions, 1);
                        atomic_fetch_add(&cache->evictedUnusedBytes, block->length - block->coveredBytes);
                    }
                    memset(block->coverage, 0, sizeof block->coverage);
                    block->start = ahead;
                    block->length = prefetchEnd - ahead;
                    block->entryBase = base;
                    block->entryLength = length;
                    block->lastUse = now;
                    block->coveredBytes = 0;
                    uint64_t submitted = block->length;
                    atomic_store(&block->state, Loading);
                    [command loadBuffer:block->buffer offset:0 size:submitted sourceHandle:cache->file sourceHandleOffset:ahead];
                    dispatch_group_enter(cache->pending);
                    [command addCompletedHandler:^(id<MTLIOCommandBuffer> done) {
                        BOOL success = done.status == MTLIOStatusComplete;
#ifdef DM_METAL_IO_TEST
                        if (cache->injectFailure) success = NO;
#endif
                        atomic_fetch_add(&cache->completions, 1);
                        if (success) {
                            atomic_fetch_add(&cache->completedBytes, submitted);
                            atomic_store(&cache->blocks[slot].state, Ready);
                        } else {
                            atomic_fetch_add(&cache->failures, 1);
                            atomic_store(&cache->failed, 1);
                            const char *reason = done.error.localizedDescription.UTF8String ?: "cancelled";
#ifdef DM_METAL_IO_TEST
                            if (cache->injectFailure) reason = "injected test failure";
#endif
                            fprintf(stderr, "[Metal IO] read failed; falling back to pread: %s\n", reason);
                        }
                        dispatch_group_leave(cache->pending);
                    }];
                    atomic_fetch_add(&cache->submissions, 1);
                    atomic_fetch_add(&cache->submittedBytes, submitted);
                    [command commit];
                }
            }
        }
        if (!hit) atomic_fetch_add(&cache->fallbacks, 1);
        uint64_t attempts = atomic_load(&cache->attempts);
        if (!(attempts % 4096)) dm_io_report(cache, "running");
        [cache->lock unlock];
        return hit;
    }
}

#ifdef DM_METAL_IO_TEST
void dm_io_test_fail(void *opaque) {
    DMRomReadAhead *cache = (__bridge DMRomReadAhead *)opaque;
    cache->injectFailure = 1;
}

void dm_io_test_wait(void *opaque) {
    DMRomReadAhead *cache = (__bridge DMRomReadAhead *)opaque;
    dispatch_group_wait(cache->pending, DISPATCH_TIME_FOREVER);
}

unsigned dm_io_test_entry_slots(void *opaque, uint64_t base, uint64_t length) {
    DMRomReadAhead *cache = (__bridge DMRomReadAhead *)opaque;
    unsigned count = 0;
    [cache->lock lock];
    for (int i = 0; i < Slots; i++) {
        IOBlock *block = &cache->blocks[i];
        if (atomic_load(&block->state) != Empty && block->entryBase == base && block->entryLength == length) count++;
    }
    [cache->lock unlock];
    return count;
}
#endif

void dm_io_close(void *opaque) {
    if (!opaque) return;
    DMRomReadAhead *cache = (__bridge_transfer DMRomReadAhead *)opaque;
    // The owner has stopped new reads. Completion handlers retain the cache.
    dispatch_group_wait(cache->pending, DISPATCH_TIME_FOREVER);
    for (int i = 0; i < Slots; i++) {
        IOBlock *block = &cache->blocks[i];
        if (atomic_load(&block->state) == Ready)
            atomic_fetch_add(&cache->shutdownUnusedBytes, block->length - block->coveredBytes);
    }
    dm_io_report(cache, "closed");
}

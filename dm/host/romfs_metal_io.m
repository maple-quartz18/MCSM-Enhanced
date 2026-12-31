// Opportunistic lookahead for immutable RomFS entries. The I/O queue never
// writes to guest pages. Only completed shared buffers may satisfy a read.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "romfs_metal_io.h"

enum { Slots = 4, Window = 1024 * 1024 };
enum { Empty, Loading, Ready };
typedef struct {
    id<MTLBuffer> buffer;
    uint64_t start, length;
    atomic_int state;
} IOBlock;

@interface DMRomReadAhead : NSObject {
@public
    NSLock *lock;
    id<MTLIOCommandQueue> queue;
    id<MTLIOFileHandle> file;
    dispatch_group_t pending;
    IOBlock blocks[Slots];
    uint64_t fileSize, next, entry;
    atomic_uint_fast64_t attempts, hits, fallbacks, hitBytes;
    atomic_uint_fast64_t submissions, completions, failures;
    atomic_uint_fast64_t submittedBytes, completedBytes;
    atomic_int failed;
    unsigned cursor;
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
        .completed_bytes = atomic_load(&cache->completedBytes)
    };
}

static void dm_io_report(DMRomReadAhead *cache, const char *phase) {
    fprintf(stderr,
        "[Metal IO] %s: attempts=%llu hits=%llu fallback=%llu hit_bytes=%llu "
        "submitted=%llu completed=%llu failed=%llu submitted_bytes=%llu completed_bytes=%llu\n",
        phase, (unsigned long long)atomic_load(&cache->attempts),
        (unsigned long long)atomic_load(&cache->hits),
        (unsigned long long)atomic_load(&cache->fallbacks),
        (unsigned long long)atomic_load(&cache->hitBytes),
        (unsigned long long)atomic_load(&cache->submissions),
        (unsigned long long)atomic_load(&cache->completions),
        (unsigned long long)atomic_load(&cache->failures),
        (unsigned long long)atomic_load(&cache->submittedBytes),
        (unsigned long long)atomic_load(&cache->completedBytes));
}

void *dm_io_open(const char *path, int fd) {
    @autoreleasepool {
        const char *enabled = getenv("DM_METAL_IO");
        if (!enabled || strcmp(enabled, "1")) return NULL;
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
        base > cache->fileSize || length > cache->fileSize - base || ![cache->lock tryLock]) {
        atomic_fetch_add(&cache->fallbacks, 1);
        return 0;
    }
    @autoreleasepool {
        uint64_t pos = base + off, end = pos + size, limit = base + length;
        int hit = 0, sequential = cache->entry == base && pos == cache->next;
        cache->entry = base;
        cache->next = end;
        uint64_t ahead = end;
        for (int i = 0; i < Slots; i++) {
            IOBlock *block = &cache->blocks[i];
            int state = atomic_load(&block->state);
            if (state == Empty || pos < block->start || pos >= block->start + block->length) continue;
            ahead = block->start + block->length;
            if (state == Ready && end <= ahead) {
                memcpy(dst, (char *)block->buffer.contents + (pos - block->start), size);
                hit = 1;
                atomic_fetch_add(&cache->hits, 1);
                atomic_fetch_add(&cache->hitBytes, size);
            }
            if (end <= ahead && ahead - end > Window / 2) ahead = limit;
            else if (end > ahead) ahead = end;
            break;
        }
        if ((size >= 65536 || (sequential && size >= 4096)) && ahead < limit) {
            for (int i = 0; i < Slots; i++) {
                IOBlock *block = &cache->blocks[i];
                if (atomic_load(&block->state) != Empty && ahead >= block->start && ahead < block->start + block->length) {
                    ahead = limit;
                    break;
                }
            }
            for (int i = 0; i < Slots && ahead < limit; i++) {
                unsigned slot = (cache->cursor + i) % Slots;
                IOBlock *block = &cache->blocks[slot];
                if (atomic_load(&block->state) == Loading || (block->start <= pos && pos < block->start + block->length)) continue;
                id<MTLIOCommandBuffer> command = [cache->queue commandBuffer];
                if (!command) break;
                block->start = ahead;
                block->length = MIN(limit - ahead, (uint64_t)Window);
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
                cache->cursor = (slot + 1) % Slots;
                atomic_fetch_add(&cache->submissions, 1);
                atomic_fetch_add(&cache->submittedBytes, submitted);
                [command commit];
                break;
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
#endif

void dm_io_close(void *opaque) {
    if (!opaque) return;
    DMRomReadAhead *cache = (__bridge_transfer DMRomReadAhead *)opaque;
    // The owner has stopped new reads. Completion handlers retain the cache.
    dispatch_group_wait(cache->pending, DISPATCH_TIME_FOREVER);
    dm_io_report(cache, "closed");
}

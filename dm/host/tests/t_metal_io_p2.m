#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include "../romfs_metal_io.h"
#include <assert.h>
#include <fcntl.h>
#include <stdlib.h>
#include <stdatomic.h>
#include <string.h>
#include <unistd.h>

enum { FileSize = 16 * 1024 * 1024, EntrySize = 4 * 1024 * 1024,
       Block = 256 * 1024, Chunk = 65536 };

static void checked_read(void *cache, int fd, const unsigned char *source,
                         uint64_t base, uint64_t off, size_t size, unsigned char *out) {
    if (!dm_io_read(cache, base, EntrySize, off, out, size))
        assert(pread(fd, out, size, (off_t)(base + off)) == (ssize_t)size);
    assert(!memcmp(out, source + base + off, size));
}

int main(void) {
    @autoreleasepool {
        char path[] = "/tmp/mcsm-metal-io-p2.XXXXXX";
        int fd = mkstemp(path);
        assert(fd >= 0);
        unsigned char *source = malloc(FileSize), *output = malloc(Block);
        assert(source && output);
        for (size_t i = 0; i < FileSize; i++) source[i] = (unsigned char)((i * 31) ^ (i >> 7));
        size_t written = 0;
        while (written < FileSize) {
            ssize_t n = write(fd, source + written, FileSize - written);
            assert(n > 0);
            written += (size_t)n;
        }

        setenv("DM_METAL_IO", "1", 1);
        void *cache = dm_io_open(path, fd);
        assert(cache);
        for (int i = 0; i < 32; i++)
            checked_read(cache, fd, source, 0, (uint64_t)((i * 3) % 63) * Chunk, Chunk, output);
        uint64_t last = (uint64_t)((31 * 3) % 63) * Chunk;
        checked_read(cache, fd, source, 0, last, Chunk, output);
        dm_io_stats stats;
        dm_io_get_stats(cache, &stats);
        assert(stats.submissions == 0 && stats.random_reads == 32 && stats.repeated_reads == 1);
        dm_io_close(cache);

        cache = dm_io_open(path, fd);
        assert(cache);
        // A later cached window clips a new lookahead so ranges never overlap.
        checked_read(cache, fd, source, 0, 8 * Chunk, Chunk, output);
        checked_read(cache, fd, source, 0, 9 * Chunk, Chunk, output);
        dm_io_test_wait(cache);
        checked_read(cache, fd, source, 0, 5 * Chunk, Chunk, output);
        checked_read(cache, fd, source, 0, 6 * Chunk, Chunk, output);
        dm_io_test_wait(cache);
        dm_io_get_stats(cache, &stats);
        assert(stats.submissions == 2 && stats.submitted_bytes == Block + 3 * Chunk);
        assert(dm_io_test_entry_slots(cache, 0, EntrySize) == 2);
        dm_io_close(cache);

        cache = dm_io_open(path, fd);
        assert(cache);
        // Interleaving the entries must preserve each stream's sequence.
        checked_read(cache, fd, source, 0, 0, Chunk, output);
        checked_read(cache, fd, source, EntrySize, 0, Chunk, output);
        checked_read(cache, fd, source, 0, Chunk, Chunk, output);
        checked_read(cache, fd, source, EntrySize, Chunk, Chunk, output);
        dm_io_test_wait(cache);
        assert(dm_io_test_entry_slots(cache, 0, EntrySize) == 1);
        assert(dm_io_test_entry_slots(cache, EntrySize, EntrySize) == 1);

        // The second entry remains cached while the first advances.
        checked_read(cache, fd, source, EntrySize, 2 * Chunk, Chunk, output);
        dm_io_stats before, after;
        dm_io_get_stats(cache, &before);
        checked_read(cache, fd, source, EntrySize, 2 * Chunk, Chunk, output);
        checked_read(cache, fd, source, EntrySize, 2 * Chunk + 100, 100, output);
        dm_io_get_stats(cache, &after);
        assert(after.hits == before.hits + 2);
        assert(after.hit_bytes == before.hit_bytes + Chunk + 100);
        assert(after.unique_hit_bytes == before.unique_hit_bytes);

        checked_read(cache, fd, source, 0, 2 * Chunk, 3 * Block / 4, output);
        dm_io_test_wait(cache);
        assert(dm_io_test_entry_slots(cache, 0, EntrySize) == 2);
        assert(dm_io_test_entry_slots(cache, EntrySize, EntrySize) == 1);
        checked_read(cache, fd, source, 0, 2 * Chunk + 3 * Block / 4, Block / 4, output);
        checked_read(cache, fd, source, 0, 2 * Chunk + Block, 3 * Block / 4, output);
        dm_io_test_wait(cache);
        assert(dm_io_test_entry_slots(cache, 0, EntrySize) == 2);
        assert(dm_io_test_entry_slots(cache, EntrySize, EntrySize) == 1);

        // Fill the last slot and introduce a fourth entry. LRU evicts the older
        // second entry and accounts for its exact unconsumed bytes.
        checked_read(cache, fd, source, 2 * EntrySize, 0, Chunk, output);
        checked_read(cache, fd, source, 2 * EntrySize, Chunk, Chunk, output);
        dm_io_test_wait(cache);
        checked_read(cache, fd, source, 3 * EntrySize, 0, Chunk, output);
        checked_read(cache, fd, source, 3 * EntrySize, Chunk, Chunk, output);
        dm_io_test_wait(cache);
        assert(dm_io_test_entry_slots(cache, EntrySize, EntrySize) == 0);
        assert(dm_io_test_entry_slots(cache, 2 * EntrySize, EntrySize) == 1);
        assert(dm_io_test_entry_slots(cache, 3 * EntrySize, EntrySize) == 1);
        dm_io_get_stats(cache, &stats);
        assert(stats.evictions >= 2);
        assert(stats.evicted_unused_bytes == Block - Chunk);
        assert(stats.attempts == stats.hits + stats.fallbacks);
        assert(stats.completions == stats.submissions && stats.failures == 0);
        dm_io_close(cache);

        // Concurrent reads from four entries must preserve bytes even when
        // tryLock falls back or another entry replaces an idle window.
        cache = dm_io_open(path, fd);
        assert(cache);
        __block atomic_int errors;
        atomic_init(&errors, 0);
        dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t worker) {
            unsigned char *buf = malloc(Chunk);
            if (!buf) { atomic_fetch_add(&errors, 1); return; }
            uint64_t base = (worker % 4) * EntrySize;
            for (size_t i = 0; i < 160; i++) {
                uint64_t off = ((i * 7 + worker * 3) % 60) * Chunk;
                if (!dm_io_read(cache, base, EntrySize, off, buf, Chunk) &&
                    pread(fd, buf, Chunk, (off_t)(base + off)) != Chunk) {
                    atomic_fetch_add(&errors, 1);
                    break;
                }
                if (memcmp(buf, source + base + off, Chunk)) {
                    atomic_fetch_add(&errors, 1);
                    break;
                }
            }
            free(buf);
        });
        assert(!atomic_load(&errors));
        dm_io_test_wait(cache);
        for (int i = 0; i < 4; i++)
            assert(dm_io_test_entry_slots(cache, (uint64_t)i * EntrySize, EntrySize) <= 2);
        dm_io_get_stats(cache, &stats);
        assert(stats.attempts == 8 * 160 && stats.hits + stats.fallbacks == stats.attempts);
        assert(stats.submissions == stats.completions);
        dm_io_close(cache);

        free(output);
        free(source);
        close(fd);
        unlink(path);
        puts("Metal I/O P2: random, interleaved streams, fairness and exact coverage passed");
    }
    return 0;
}

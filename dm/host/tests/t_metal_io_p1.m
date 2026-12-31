#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include "../romfs_metal_io.h"
#include <assert.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { FileSize = 8 * 1024 * 1024, ReadSize = 65536 };

int main(void) {
    @autoreleasepool {
        char path[] = "/tmp/mcsm-metal-io.XXXXXX";
        int fd = mkstemp(path);
        assert(fd >= 0);
        unsigned char *source = malloc(FileSize);
        assert(source);
        for (size_t i = 0; i < FileSize; i++) source[i] = (unsigned char)((i * 31) ^ (i >> 7));
        assert(write(fd, source, FileSize) == FileSize);

        setenv("DM_METAL_IO", "0", 1);
        assert(!dm_io_open(path, fd));
        setenv("DM_METAL_IO", "1", 1);
        assert(!dm_io_open(path, -1));
        char otherPath[] = "/tmp/mcsm-metal-io-other.XXXXXX";
        int otherFD = mkstemp(otherPath);
        assert(otherFD >= 0);
        assert(!dm_io_open(otherPath, fd));
        close(otherFD);
        unlink(otherPath);
        assert(!dm_io_read(NULL, 0, FileSize, 0, source, ReadSize));
        void *cache = dm_io_open(path, fd);
        assert(cache);
        unsigned char small[16];
        assert(!dm_io_read(cache, 0, FileSize, FileSize - 1, small, sizeof small));
        assert(!dm_io_read(cache, UINT64_MAX, 100, 0, small, sizeof small));
        assert(!dm_io_read(cache, 0, FileSize, 0, small, 0));

        // Prime and then read the prefetched block. Every fallback is checked too.
        unsigned char *block = malloc(ReadSize);
        assert(block);
        assert(!dm_io_read(cache, 0, FileSize, 0, block, ReadSize));
        assert(!dm_io_read(cache, 0, FileSize, ReadSize, block, ReadSize));
        int hit = 0;
        for (int i = 0; i < 3000 && !hit; i++) {
            usleep(1000);
            hit = dm_io_read(cache, 0, FileSize, 2 * ReadSize, block, ReadSize);
        }
        assert(hit && !memcmp(block, source + 2 * ReadSize, ReadSize));

        __block atomic_int errors;
        atomic_init(&errors, 0);
        dispatch_apply(8, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t worker) {
            unsigned char *dst = malloc(ReadSize);
            if (!dst) { atomic_fetch_add(&errors, 1); return; }
            for (size_t i = 0; i < 120; i++) {
                size_t off = ((i * 17 + worker * 13) % 112) * ReadSize;
                if (!dm_io_read(cache, 0, FileSize, off, dst, ReadSize) &&
                    pread(fd, dst, ReadSize, (off_t)off) != ReadSize) {
                    atomic_fetch_add(&errors, 1);
                    break;
                }
                if (memcmp(dst, source + off, ReadSize)) {
                    atomic_fetch_add(&errors, 1);
                    break;
                }
            }
            free(dst);
        });
        assert(!atomic_load(&errors));
        dm_io_stats stats;
        dm_io_get_stats(cache, &stats);
        assert(stats.attempts >= 964 && stats.hits && stats.fallbacks && stats.submissions);
        assert(stats.hits + stats.fallbacks == stats.attempts);
        // Ensure close is safe immediately after potentially scheduling read-ahead.
        dm_io_read(cache, 0, FileSize, 5 * 1024 * 1024, block, ReadSize);
        dm_io_close(cache);

        cache = dm_io_open(path, fd);
        assert(cache);
        dm_io_test_fail(cache);
        assert(!dm_io_read(cache, 0, FileSize, 0, block, ReadSize));
        assert(!dm_io_read(cache, 0, FileSize, ReadSize, block, ReadSize));
        for (int i = 0; i < 3000; i++) {
            dm_io_get_stats(cache, &stats);
            if (stats.failures) break;
            usleep(1000);
        }
        assert(stats.failures == 1 && stats.completions == 1);
        uint64_t submitted = stats.submissions;
        assert(!dm_io_read(cache, 0, FileSize, ReadSize, block, ReadSize));
        assert(pread(fd, block, ReadSize, ReadSize) == ReadSize);
        assert(!memcmp(block, source + ReadSize, ReadSize));
        dm_io_get_stats(cache, &stats);
        assert(stats.submissions == submitted);
        dm_io_close(cache);

        free(block);
        free(source);
        close(fd);
        unlink(path);
        puts("Metal I/O P1: concurrent data, bounds, fallback, failure and in-flight close passed");
    }
    return 0;
}

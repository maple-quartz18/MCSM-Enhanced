// Synthetic reproduction of the observed MCSM path: compressed archive reads
// through the production cache, raw-deflate decode, then NVN BC3 tiling.
#import <Foundation/Foundation.h>
#include "../romfs_metal_io.h"
#include "../../gfx/nvn/include/nvn.h"
#include "../../gfx/nvn/nvn_tex.h"
#include "../../gfx/tex/nvn_deswizzle.h"
#include <assert.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <zlib.h>

enum { Chunk = 65536, Chunks = 17, Prefix = 313, Texture = 1048576, Base = 4096 };

static void write_all(int fd, const void *data, size_t len) {
    const unsigned char *p = data;
    while (len) { ssize_t n = write(fd, p, len); assert(n > 0); p += n; len -= (size_t)n; }
}

int main(void) {
    @autoreleasepool {
        size_t total = Chunks * Chunk;
        unsigned char *original = malloc(total), *decoded = malloc(total);
        unsigned char *compressed = malloc(compressBound(Chunk)), *input = malloc(compressBound(Chunk));
        assert(original && decoded && compressed && input);
        uint32_t state = 0x8426f81u;
        for (size_t i = 0; i < total; i++) {
            state ^= state << 13; state ^= state >> 17; state ^= state << 5;
            // Partly compressible while keeping chunks large enough to trigger prefetch.
            original[i] = (i % 4) ? (unsigned char)state : (unsigned char)(i >> 8);
        }
        char path[] = "/tmp/mcsm-bc3-archive.XXXXXX";
        int fd = mkstemp(path); assert(fd >= 0);
        unsigned char prefix[Base] = {0}; write_all(fd, prefix, sizeof prefix);
        size_t sizes[Chunks], archive = 0;
        for (int i = 0; i < Chunks; i++) {
            z_stream z = {0};
            assert(deflateInit2(&z, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY) == Z_OK);
            z.next_in = original + (size_t)i * Chunk; z.avail_in = Chunk;
            z.next_out = compressed; z.avail_out = (uInt)compressBound(Chunk);
            assert(deflate(&z, Z_FINISH) == Z_STREAM_END);
            sizes[i] = z.total_out; assert(sizes[i] >= 4096);
            assert(deflateEnd(&z) == Z_OK);
            write_all(fd, compressed, sizes[i]); archive += sizes[i];
        }
        assert(fsync(fd) == 0);
        setenv("DM_METAL_IO", "1", 1);
        void *cache = dm_io_open(path, fd); assert(cache);
        size_t offset = 0;
        for (int i = 0; i < Chunks; i++) {
            if (!dm_io_read(cache, Base, archive, offset, input, sizes[i]))
                assert(pread(fd, input, sizes[i], (off_t)(Base + offset)) == (ssize_t)sizes[i]);
            dm_io_test_wait(cache);
            z_stream z = {0}; assert(inflateInit2(&z, -MAX_WBITS) == Z_OK);
            z.next_in = input; z.avail_in = (uInt)sizes[i];
            z.next_out = decoded + (size_t)i * Chunk; z.avail_out = Chunk;
            assert(inflate(&z, Z_FINISH) == Z_STREAM_END);
            assert(z.total_out == Chunk && z.total_in == sizes[i]);
            assert(inflateEnd(&z) == Z_OK);
            offset += sizes[i];
        }
        dm_io_stats stats; dm_io_get_stats(cache, &stats);
        assert(stats.hits > 0 && stats.fallbacks > 0 && !stats.failures);
        assert(stats.attempts == Chunks && stats.completions == stats.submissions);
        assert(!memcmp(original, decoded, total));
        nvn_texdesc desc = {1, NVN_FORMAT_RGBA_DXT5, 0, 0, 1024, 1024, 1, 1, 0};
        nvn_texlayout layout; nvn_tex_layout(&desc, &layout);
        assert(layout.size == Texture);
        unsigned char *pool = calloc(1, layout.size), *linear = malloc(Texture); assert(pool && linear);
        assert(!nvn_swizzle(&desc, 0, 0, decoded + Prefix, 4096, pool));
        assert(!nvn_deswizzle(&desc, 0, 0, pool, linear, 4096));
        assert(!memcmp(linear, original + Prefix, Texture));
        printf("compressed archive: %llu cache hits, %llu fallbacks; BC3 pool round trip %d bytes passed\n",
               (unsigned long long)stats.hits, (unsigned long long)stats.fallbacks, Texture);
        dm_io_close(cache); close(fd); unlink(path);
        free(pool); free(linear); free(input); free(compressed); free(decoded); free(original);
    }
    return 0;
}

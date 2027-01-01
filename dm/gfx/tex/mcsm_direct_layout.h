// Offsets in the first page of each BC3 payload. The verified page lengths
// and compressed/decoded hashes are in mcsm_deflate_allowlist.h.
#pragma once
#include <stdint.h>
#include <stddef.h>
unsigned dm_mcsm_texture_range_matches(unsigned block, unsigned offset, unsigned bytes,
                                       unsigned *width, unsigned *height);
enum { MCSM_TEXTURE_BYTES = 1048576, MCSM_TEXTURE_PAGES = 17 };

// A reservation follows the game's container job. Its destructor drops the
// reservation even if the texture callback was never run.
int dm_mcsm_transfer_begin(const void *job, const void *texture, uint64_t serial,
                           uint8_t *destination, unsigned block, unsigned offset,
                           const uint64_t *physical, uint32_t *compressed_length);
int dm_mcsm_transfer_complete(const void *job, const uint8_t *compressed, size_t length);
void dm_mcsm_transfer_end(const void *job);

// A successful take transfers a retained MTLBuffer to the caller. The
// linear source is valid for the lifetime of that buffer.
typedef struct {
    void *buffer;
    const uint8_t *linear;
    size_t offset;
} dm_mcsm_payload;
dm_mcsm_payload dm_mcsm_transfer_take(const void *texture, uint64_t serial,
                                      const void *destination);

// NVN's current linear snapshots for the chapter mip upload. A successful
// match returns a retained buffer with one 256-byte pitched plane per mip.
enum { MCSM_CHAPTER_MIPS = 5, MCSM_CHAPTER_MIP_STRIDE = 4096, MCSM_CHAPTER_ROW = 256 };
void *dm_mcsm_chapter_mips(const uint8_t *const pixels[MCSM_CHAPTER_MIPS]);

int dm_mcsm_chapter_offer(const void *texture, uint64_t serial, unsigned mip,
                          uint8_t *destination, const uint8_t *source, size_t bytes);
dm_mcsm_payload dm_mcsm_chapter_take(const void *texture, uint64_t serial, unsigned mip,
                                    const void *destination);

int dm_mcsm_chapter_range(unsigned block, unsigned offset, unsigned *archive_size, unsigned *archive_pages, const char **archive);
const uint8_t *dm_mcsm_chapter_read_output(const void *job);

// Optional single-level BC1 timing. Nanoseconds on the host clock except
// gather_gpu_ns, which is the command buffer's GPU execution duration.
typedef struct {
    const char *result, *backend;
    unsigned pages_needed, pages_reused;
    uint64_t match_ns, cache_ns, encode_ns, wait_ns, gather_gpu_ns, verify_ns;
} dm_mcsm_texture_timing;
int dm_mcsm_single_bc1_candidate(unsigned width, unsigned height);
const char *dm_mcsm_gather_disabled_reason(void);
void *dm_mcsm_single_bc1_gather_timed(const uint8_t *expected, size_t len, unsigned width, unsigned height,
                                     dm_mcsm_texture_timing *timing);
void *dm_mcsm_single_bc1_gather(const uint8_t *expected, size_t len, unsigned width, unsigned height);

// Both Metal objects are returned retained. The consumer must wait for
// ready_event value 1 before reading the staging buffer.
typedef struct { void *buffer, *ready_event; } dm_mcsm_async_upload;
dm_mcsm_async_upload dm_mcsm_torch_gather_async(const uint8_t *expected, size_t len, unsigned width,
                                                unsigned height, uint64_t serial);

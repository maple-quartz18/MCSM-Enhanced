// Offsets in the first page of each BC3 payload. The verified page lengths
// and compressed/decoded hashes are in mcsm_deflate_allowlist.h.
#pragma once
#include <stdint.h>
#include <stddef.h>
#define MCSM_DIRECT_PAGE_OFFSET 64218u
#define MCSM_TITLE_PAGE_OFFSET 32394u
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

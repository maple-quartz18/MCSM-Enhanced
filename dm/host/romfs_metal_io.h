#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t attempts, hits, fallbacks, hit_bytes;
    uint64_t submissions, completions, failures, submitted_bytes, completed_bytes;
    uint64_t sequential_reads, random_reads, repeated_reads, lock_misses;
    // Unique within each loaded window. Reloading an evicted window counts it again.
    uint64_t unique_hit_bytes, evictions, evicted_unused_bytes, shutdown_unused_bytes;
} dm_io_stats;

void *dm_io_open(const char *path, int fd);
int dm_io_read(void *cache, uint64_t base, uint64_t length, uint64_t off, void *dst, size_t size);
// The owner keeps cache alive while reading its counters.
void dm_io_get_stats(void *cache, dm_io_stats *stats);
#ifdef DM_METAL_IO_TEST
void dm_io_test_fail(void *cache);
void dm_io_test_wait(void *cache);
unsigned dm_io_test_entry_slots(void *cache, uint64_t base, uint64_t length);
#endif
// The owner must prevent new or concurrent dm_io_read calls before closing.
void dm_io_close(void *cache);

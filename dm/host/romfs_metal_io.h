#pragma once
#include <stddef.h>
#include <stdint.h>
void *dm_io_open(const char *path, int fd);
int dm_io_read(void *cache, uint64_t base, uint64_t length, uint64_t off, void *dst, size_t size);
void dm_io_close(void *cache);

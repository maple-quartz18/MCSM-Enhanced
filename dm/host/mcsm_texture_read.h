#pragma once
#include "dm.h"

enum { MCSM_READ_HELPER = 0x13ca10, MCSM_ASYNC_READ_RETURN = 0x13c5e4 };
int dm_mcsm_texture_install(const module_t *main_module);
void dm_mcsm_texture_read_entry(void);

enum { MCSM_CHAPTER_COPY = 0xf3690 };
void dm_mcsm_chapter_copy_entry(void);

int dm_mcsm_trace_begin(const void *parent, const void *destination, uint64_t serial);
void dm_mcsm_trace_submitted(void);
uint64_t dm_mcsm_trace_serial(const void *parent);
void dm_mcsm_trace_end(const void *parent);

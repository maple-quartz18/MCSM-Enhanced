#pragma once
#include <stddef.h>
#include <stdint.h>
typedef unsigned char mz_uint8;
typedef signed short mz_int16;
typedef unsigned short mz_uint16;
typedef unsigned int mz_uint32;
typedef unsigned int mz_uint;
typedef unsigned long long mz_uint64;
typedef enum { TINFL_STATUS_BAD_PARAM=-3, TINFL_STATUS_ADLER32_MISMATCH=-2, TINFL_STATUS_FAILED=-1, TINFL_STATUS_DONE=0, TINFL_STATUS_NEEDS_MORE_INPUT=1, TINFL_STATUS_HAS_MORE_OUTPUT=2 } tinfl_status;
enum { TINFL_FLAG_PARSE_ZLIB_HEADER=1, TINFL_FLAG_HAS_MORE_INPUT=2, TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF=4, TINFL_FLAG_COMPUTE_ADLER32=8 };
enum { TINFL_MAX_HUFF_TABLES=3, TINFL_MAX_HUFF_SYMBOLS_0=288, TINFL_MAX_HUFF_SYMBOLS_1=32, TINFL_MAX_HUFF_SYMBOLS_2=19, TINFL_FAST_LOOKUP_BITS=10, TINFL_FAST_LOOKUP_SIZE=1<<10 };
typedef struct { mz_uint8 m_code_size[288]; mz_int16 m_look_up[1024],m_tree[576]; } tinfl_huff_table;
typedef mz_uint64 tinfl_bit_buf_t;
#define TINFL_BITBUF_SIZE 64
#define TINFL_USE_64BIT_BITBUF 1
typedef struct tinfl_decompressor_tag {
 mz_uint32 m_state,m_num_bits,m_zhdr0,m_zhdr1,m_z_adler32,m_final,m_type,m_check_adler32,m_dist,m_counter,m_num_extra,m_table_sizes[3];
 tinfl_bit_buf_t m_bit_buf; size_t m_dist_from_out_buf_start; tinfl_huff_table m_tables[3];
 mz_uint8 m_raw_header[4],m_len_codes[288+32+137];
} tinfl_decompressor;
tinfl_status dm_miniz115_tinfl(tinfl_decompressor *,const mz_uint8 *,size_t *,mz_uint8 *,mz_uint8 *,size_t *,mz_uint32);

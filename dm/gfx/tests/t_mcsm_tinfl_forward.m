// Verify the takeover forwards coroutine state, sizes and return codes unchanged.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <stdint.h>
#include <string.h>
#include "../nvn/host_msl.h"
#include "../../host/dm.h"
#include "../tex/mcsm_tinfl115.h"
#include <zlib.h>
module_t *module_of(const void *p) { (void)p; return NULL; }

void dm_mcsm_tinfl_set_original(void *);
void dm_mcsm_tinfl_set_host_enabled(int);
uint64_t dm_mcsm_tinfl_count(void);
int dm_mcsm_tinfl_call(void *,const uint8_t *,size_t *,uint8_t *,uint8_t *,size_t *,uint32_t);
uint64_t g_t0_ns; uint64_t now_ns(void) { return 0; } uint32_t thr_cur_handle(void) { return 0; }
void dm_thread_native_wait(int entering) { (void)entering; }
void dm_guest_write_prepare(void *p,size_t n) { (void)p;(void)n; }
void dm_resource_track_range(const void *p,size_t n) { (void)p;(void)n; }
id<MTLLibrary> host_msl_lib(id<MTLDevice> d,id<MTL4Compiler> c,const char *n,NSError **e) { (void)d;(void)c;(void)n;(void)e;return nil; }
__asm__(".text\n.globl _dm_bigstack_enter\n_dm_bigstack_enter:\nret\n");
static int response;
static int reference(void *state,const uint8_t *src,size_t *ni,uint8_t *start,uint8_t *out,size_t *no,uint32_t flags) {
    assert(state && src && ni && start && out && no);
    ((uint32_t *)state)[0] += flags+1;
    size_t in=*ni<3?*ni:3, n=*no<2?*no:2;
    *ni=in; *no=n;
    for (size_t i=0;i<n;i++) out[i]=(uint8_t)(src[i]^flags);
    return response;
}
int main(void) {
    uint8_t in[16],out1[16],out2[16]; for(int i=0;i<16;i++) in[i]=(uint8_t)i;
    const int statuses[]={-3,-2,-1,0,1,2};
    dm_mcsm_tinfl_set_original((void *)reference);
    for(unsigned flags=0;flags<16;flags++) for(unsigned i=0;i<6;i++) {
        uint32_t a[4]={4,5,6,7},b[4]={4,5,6,7}; size_t ai=i,bi=i,ao=6-i,bo=6-i;
        memset(out1,0x77,sizeof out1); memset(out2,0x77,sizeof out2); response=statuses[i];
        int want=reference(a,in,&ai,out1,out1+2,&ao,flags);
        int got=dm_mcsm_tinfl_call(b,in,&bi,out2,out2+2,&bo,flags);
        assert(got==want && ai==bi && ao==bo && !memcmp(a,b,sizeof a) && !memcmp(out1,out2,sizeof out1));
    }
    assert(dm_mcsm_tinfl_count()==96);
    puts("tinfl forwarding: 96 combinations preserve coroutine state, counts, output and status");
    uint8_t raw[4096],packed[8192],decoded[4096];
    for(size_t i=0;i<sizeof raw;i++) raw[i]=(uint8_t)(i*31u+(i>>5));
    uLongf packed_size=sizeof packed; assert(compress2(packed,&packed_size,raw,sizeof raw,6)==Z_OK);
    tinfl_decompressor state={0}; size_t pos=0,written=0,offered=7; int result=1;
    dm_mcsm_tinfl_set_host_enabled(1);
    for(unsigned i=0;i<10000 && result>0;i++) {
        size_t ni=offered-pos, no=sizeof decoded-written; if(no>17) no=17;
        uint32_t flags=TINFL_FLAG_PARSE_ZLIB_HEADER | TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF |
            (offered<packed_size?TINFL_FLAG_HAS_MORE_INPUT:0);
        result=dm_mcsm_tinfl_call(&state,packed+pos,&ni,decoded,decoded+written,&no,flags);
        pos+=ni; written+=no;
        if((result==TINFL_STATUS_NEEDS_MORE_INPUT || pos==offered) && offered<packed_size) {
            size_t add=packed_size-offered; if(add>7) add=7; offered+=add;
        }
    }
    assert(result==TINFL_STATUS_DONE && written==sizeof raw && !memcmp(raw,decoded,sizeof raw));
    dm_mcsm_tinfl_set_host_enabled(0);
    puts("tinfl host: fragmented zlib input/output and checksum passed");
}

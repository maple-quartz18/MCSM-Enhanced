// MCSM 1.0.0 independent-page GPU path and build-verified tinfl takeover.
// Unsupported pages and builds retain the selected CPU implementation.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../../host/dm.h"
#include "../../host/hle.h"
#include "../nvn/host_msl.h"
#include <stdatomic.h>
#include <CommonCrypto/CommonDigest.h>
#include "mcsm_deflate_allowlist.h"
#include "mcsm_tinfl115.h"
#include "mcsm_direct_layout.h"
#include <pthread.h>

struct McsmGpuJob { uint32_t src, src_size, dst, dst_cap; };
static id<MTLDevice> gpu_device;
static id<MTLComputePipelineState> gpu_pipeline;
static id<MTLCommandQueue> gpu_queue;
static id<MTLComputePipelineState> gpu_gather;
// Each verified GPU-decoded page is immutable and bounded. Chunk identity and
// every selected byte are checked again before the GPU texture upload.
enum { MCSM_PAGE_CACHE=64, MCSM_PAGE_BYTES=65536 };
typedef struct { void *buffer; uint64_t order; unsigned chunk; } mcsm_gpu_page;
static mcsm_gpu_page page_cache[MCSM_PAGE_CACHE];
static uint64_t page_order;
static pthread_mutex_t page_lock=PTHREAD_MUTEX_INITIALIZER;
#if defined(DM_MCSM_PAGE_CACHE_TEST)
static dispatch_semaphore_t test_gather_captured, test_gather_continue;
void dm_mcsm_test_gather_gate_install(void) { test_gather_captured=dispatch_semaphore_create(0); test_gather_continue=dispatch_semaphore_create(0); }
int dm_mcsm_test_gather_gate_wait(void) { return test_gather_captured && !dispatch_semaphore_wait(test_gather_captured,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)); }
void dm_mcsm_test_gather_gate_continue(void) { if(test_gather_continue) dispatch_semaphore_signal(test_gather_continue); }
void dm_mcsm_test_gather_gate_reset(void) { test_gather_captured=nil; test_gather_continue=nil; }
#endif
static void mcsm_page_publish(id<MTLBuffer> buffer,unsigned chunk) {
    pthread_mutex_lock(&page_lock);
    unsigned slot=0;
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) {
        if (page_cache[i].buffer && page_cache[i].chunk==chunk) {slot=i;break;}
        if (!page_cache[i].buffer) {slot=i;break;}
        if (page_cache[i].order<page_cache[slot].order) slot=i;
    }
    if (page_cache[slot].buffer) CFRelease(page_cache[slot].buffer);
    page_cache[slot]=(mcsm_gpu_page){(void *)CFBridgingRetain(buffer),++page_order,chunk};
    pthread_mutex_unlock(&page_lock);
}
static dispatch_once_t gpu_once;
static _Atomic unsigned gpu_hits, gpu_fallbacks;
typedef int (*guest_page_fn)(uint8_t *, const uint32_t *, const uint8_t *, uint32_t);
static guest_page_fn guest_page;
typedef int (*guest_tinfl_fn)(void *, const uint8_t *, size_t *, uint8_t *, uint8_t *, size_t *, uint32_t);
static guest_tinfl_fn guest_tinfl;
static _Atomic uint64_t tinfl_calls;
static _Atomic int tinfl_host_enabled;
void dm_mcsm_tinfl_set_host_enabled(int enabled) { atomic_store(&tinfl_host_enabled,enabled); }
void dm_mcsm_tinfl_set_original(void *p) { guest_tinfl=(guest_tinfl_fn)p; }
uint64_t dm_mcsm_tinfl_count(void) { return atomic_load(&tinfl_calls); }
int dm_mcsm_tinfl_call(void *state, const uint8_t *in, size_t *in_size, uint8_t *out_start, uint8_t *out_next, size_t *out_size, uint32_t flags) {
    // The selected backend stays fixed for the entire process: never hand a
    // partially decoded coroutine state across implementations at runtime.
    uint64_t n=atomic_fetch_add_explicit(&tinfl_calls,1,memory_order_relaxed)+1;
    if (atomic_load(&tinfl_host_enabled)) {
        int result=dm_miniz115_tinfl((tinfl_decompressor *)state,in,in_size,out_start,out_next,out_size,flags);
        if (getenv("DM_MCSM_TINFL_TRACE") && (n<=4 || n%256==0))
            LOG("MCSM tinfl host: call=%llu status=%d flags=%u",(unsigned long long)n,result,flags);
        return result;
    }
    // Read-only differential run for the known full-page caller. The guest
    // state/output is untouched until its original implementation runs.
    tinfl_decompressor *shadow=NULL; uint8_t *tmp=NULL; size_t si=0,so=0; int candidate=-99;
    uintptr_t caller=(uintptr_t)dm_bigstack_caller(__builtin_return_address(0));
    module_t *m=module_of((void *)caller);
    if (getenv("DM_MCSM_TINFL_SHADOW") && m && !strcmp(m->name,"main") && caller-(uintptr_t)m->base==0x8de214 &&
        state && in && in_size && out_start && out_start==out_next && out_size && flags==4 &&
        *(uint32_t *)state==0 && *in_size && *in_size<=262144 && *out_size==65536 &&
        (uintptr_t)in<=UINTPTR_MAX-*in_size && (uintptr_t)out_start<=UINTPTR_MAX-*out_size &&
        !((uintptr_t)in<(uintptr_t)out_start+*out_size && (uintptr_t)out_start<(uintptr_t)in+*in_size)) {
        shadow=malloc(sizeof *shadow); tmp=malloc(*out_size);
        if (shadow && tmp) {
            memcpy(shadow,state,sizeof *shadow); memcpy(tmp,out_start,*out_size);
            si=*in_size; so=*out_size;
            candidate=dm_miniz115_tinfl(shadow,in,&si,tmp,tmp,&so,flags);
        } else { free(shadow); free(tmp); shadow=NULL; tmp=NULL; }
    }
    int result=guest_tinfl(state,in,in_size,out_start,out_next,out_size,flags);
    if (shadow) {
        static _Atomic unsigned checked, failed; unsigned t=atomic_fetch_add(&checked,1)+1;
        int ok=candidate==result && si==*in_size && so==*out_size && !memcmp(tmp,out_next,so) && !memcmp(shadow,state,sizeof *shadow);
        if (!ok) atomic_fetch_add(&failed,1);
        if (t<=6 || !ok || t%256==0) LOG("MCSM tinfl shadow: call=%u %s host=%d guest=%d in=%zu/%zu out=%zu/%zu differences=%u",t,ok?"match":"MISMATCH",candidate,result,si,*in_size,so,*out_size,atomic_load(&failed));
        free(shadow); free(tmp);
    }
    if (getenv("DM_MCSM_TINFL_TRACE") && (n<=4 || n%256==0))
        LOG("MCSM tinfl forwarding: call=%llu status=%d flags=%u",(unsigned long long)n,result,flags);
    return result;
}
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_tinfl_entry\n_dm_mcsm_tinfl_entry:\n"
        "adrp x16, _dm_mcsm_tinfl_call@PAGE\nadd x16, x16, _dm_mcsm_tinfl_call@PAGEOFF\n"
        "b _dm_bigstack_enter\n");

int dm_mcsm_deflate_prepare(void) {
    dispatch_once(&gpu_once, ^{
        gpu_device=MTLCreateSystemDefaultDevice(); NSError *error=nil;
        id<MTLLibrary> lib=gpu_device ? host_msl_lib(gpu_device,nil,"mcsm_deflate",&error) : nil;
        id<MTLFunction> fn=[lib newFunctionWithName:@"raw_deflate"];
        gpu_pipeline=fn ? [gpu_device newComputePipelineStateWithFunction:fn error:&error] : nil;
        gpu_queue=gpu_pipeline ? [gpu_device newCommandQueue] : nil;
        id<MTLFunction> gather=[lib newFunctionWithName:@"mcsm_gather_texture"];
        gpu_gather=gather ? [gpu_device newComputePipelineStateWithFunction:gather error:&error] : nil;
        if (!gpu_queue) LOG("MCSM GPU inflate unavailable; retaining guest decompressor");
    });
    return gpu_queue != nil;
}
void dm_mcsm_deflate_set_original(void *p) { guest_page=(guest_page_fn)p; }
static id<MTLBuffer> gpu_decode(const uint8_t *src, uint32_t src_len, uint32_t out_len) {
    @autoreleasepool {
        if (getenv("DM_MCSM_GPU_INFLATE_TEST_FAIL")) return nil;
        struct McsmGpuJob job={0,src_len,0,out_len}; uint32_t count=1;
        // The game already read these compressed bytes. Upload that same read;
        // do not issue another filesystem or Metal I/O request.
        id<MTLBuffer> in=[gpu_device newBufferWithBytes:src length:src_len options:MTLResourceStorageModeShared];
        id<MTLBuffer> out=[gpu_device newBufferWithLength:out_len options:MTLResourceStorageModeShared];
        id<MTLBuffer> jobs=[gpu_device newBufferWithBytes:&job length:sizeof job options:MTLResourceStorageModeShared];
        id<MTLBuffer> status=[gpu_device newBufferWithLength:sizeof(int32_t) options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb=[gpu_queue commandBuffer]; id<MTLComputeCommandEncoder> enc=[cb computeCommandEncoder];
        if (!in || !out || !jobs || !status || !enc) return nil;
        *(int32_t *)status.contents=-1;
        [enc setComputePipelineState:gpu_pipeline]; [enc setBuffer:in offset:0 atIndex:0]; [enc setBuffer:out offset:0 atIndex:1];
        [enc setBuffer:jobs offset:0 atIndex:2]; [enc setBuffer:status offset:0 atIndex:3]; [enc setBytes:&count length:sizeof count atIndex:4];
        [enc dispatchThreads:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        [enc endEncoding]; [cb commit]; dm_thread_native_wait(1); [cb waitUntilCompleted]; dm_thread_native_wait(0);
        if (cb.status!=MTLCommandBufferStatusCompleted || *(int32_t *)status.contents!=(int32_t)out_len) return nil;
        return out;
    }
}
// Return a GPU-generated staging buffer by gathering the SAME decoded page
// buffers that supplied the guest. Verified archive chunk IDs and every byte
// must match the snapshot, so stale buffers or missing pages fail shut.
void *dm_mcsm_direct_texture(const uint8_t *guest,const uint8_t *expected,size_t len) {
    static const uint8_t want[32]={0x07,0x55,0xb6,0xb4,0x4b,0xbd,0x5f,0xf0,0x7a,0xe9,0x2d,0xd9,0x14,0x58,0x2b,0x64,0x46,0x23,0xf5,0x5b,0x8d,0x01,0x32,0xa1,0xaa,0x3c,0x8a,0x24,0x9e,0xb0,0x55,0x45};
    const char *enabled=getenv("DM_MCSM_DIRECT_GPU");
    if ((enabled && !strcmp(enabled,"0")) || getenv("DM_MCSM_DIRECT_GPU_TEST_FAIL") || !guest || !expected || len!=1048576 ||
        (uintptr_t)guest>UINTPTR_MAX-len || !dm_mcsm_deflate_prepare() || !gpu_gather) return NULL;
    unsigned char hash[32]; CC_SHA256(expected,(CC_LONG)len,hash); if(memcmp(hash,want,32)) return NULL;
    @autoreleasepool {
        NSMutableArray<id<MTLBuffer>> *buffers=[NSMutableArray array];
        struct {uint32_t src,dst,len;} parts[MCSM_PAGE_CACHE]; unsigned count=0; size_t pos=0;
        pthread_mutex_lock(&page_lock);
        // The game's first and last archive pages are decoded into temporary
        // pages before the resource copy. Map by verified archive chunk and
        // compare every selected byte to the game's linear texture snapshot.
        while (pos<len && count<17) {
            unsigned chunk=count; size_t off=chunk==0 ? MCSM_DIRECT_PAGE_OFFSET : 0;
            size_t n=MIN(len-pos,(size_t)MCSM_PAGE_BYTES-off); int best=-1;
            for(unsigned i=0;i<MCSM_PAGE_CACHE;i++) {
                mcsm_gpu_page *p=&page_cache[i]; if(!p->buffer || p->chunk!=chunk) continue;
                id<MTLBuffer> b=(__bridge id<MTLBuffer>)p->buffer;
                if(!memcmp((const uint8_t *)b.contents+off,expected+pos,n)) {best=(int)i; break;}
            }
            if(best<0) break;
            [buffers addObject:(__bridge id<MTLBuffer>)page_cache[best].buffer];
            parts[count++]=(typeof(parts[0])){(uint32_t)off,(uint32_t)pos,(uint32_t)n};
            pos+=n;
        }
        pthread_mutex_unlock(&page_lock);
        if(pos!=len) { LOG("MCSM shared GPU pages: unavailable coverage %zu/%zu; CPU staging",pos,len); return NULL; }
#if defined(DM_MCSM_PAGE_CACHE_TEST)
        // Deterministically simulate cache invalidation after the gather takes
        // strong references but before its command buffer is submitted.
        if (test_gather_captured && test_gather_continue) {
            dispatch_semaphore_signal(test_gather_captured);
            dispatch_semaphore_wait(test_gather_continue,DISPATCH_TIME_FOREVER);
        }
#endif
        id<MTLBuffer> result=[gpu_device newBufferWithLength:len options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb=[gpu_queue commandBuffer]; if(!result || !cb) return NULL;
        for(unsigned k=0;k<count;k++) {
            id<MTLComputeCommandEncoder> gather=[cb computeCommandEncoder]; if(!gather) return NULL;
            uint32_t src=parts[k].src, bytes=parts[k].len, dst=parts[k].dst;
            [gather setComputePipelineState:gpu_gather]; [gather setBuffer:buffers[k] offset:0 atIndex:0]; [gather setBuffer:result offset:0 atIndex:1];
            [gather setBytes:&src length:4 atIndex:2]; [gather setBytes:&bytes length:4 atIndex:3]; [gather setBytes:&dst length:4 atIndex:4];
            [gather dispatchThreads:MTLSizeMake(bytes,1,1) threadsPerThreadgroup:MTLSizeMake(256,1,1)]; [gather endEncoding];
        }
        [cb commit]; dm_thread_native_wait(1); [cb waitUntilCompleted]; dm_thread_native_wait(0);
        if(cb.status!=MTLCommandBufferStatusCompleted) return NULL;
        CC_SHA256(result.contents,(CC_LONG)len,hash);
        if(memcmp(hash,want,32) || memcmp(result.contents,expected,len)) return NULL;
        // The completed gather no longer needs the cached pages. Retire only
        // entries still pointing at the selected buffers; a concurrent reload
        // may already have published a newer buffer for the same chunk.
        pthread_mutex_lock(&page_lock);
        for(unsigned k=0;k<count;k++) for(unsigned i=0;i<MCSM_PAGE_CACHE;i++) {
            if(page_cache[i].buffer==(__bridge void *)buffers[k] && page_cache[i].chunk==k) {
                CFRelease(page_cache[i].buffer); page_cache[i]=(mcsm_gpu_page){0}; break;
            }
        }
        pthread_mutex_unlock(&page_lock);
        LOG("MCSM shared GPU pages: reused %u decoded buffers, no extra archive read or inflate",count);
        return (void *)CFBridgingRetain(result);
    }
}
#if defined(DM_MCSM_PAGE_CACHE_TEST)
int dm_mcsm_test_page_publish(unsigned chunk,const uint8_t *bytes) {
    if (!bytes || chunk>=17 || !dm_mcsm_deflate_prepare()) return 0;
    id<MTLBuffer> buffer=[gpu_device newBufferWithBytes:bytes length:MCSM_PAGE_BYTES options:MTLResourceStorageModeShared];
    if (!buffer) return 0; mcsm_page_publish(buffer,chunk); return 1;
}
unsigned dm_mcsm_test_page_count(void) {
    unsigned n=0; pthread_mutex_lock(&page_lock);
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) n+=page_cache[i].buffer!=NULL;
    pthread_mutex_unlock(&page_lock); return n;
}
void dm_mcsm_test_page_clear(void) {
    pthread_mutex_lock(&page_lock);
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) { if(page_cache[i].buffer) CFRelease(page_cache[i].buffer); page_cache[i]=(mcsm_gpu_page){0}; }
    pthread_mutex_unlock(&page_lock);
}
#endif
// Addressed by an assembly shim that switches away from the guest thread stack.
int dm_mcsm_deflate_page(uint8_t *dst, const uint32_t *out_size, const uint8_t *src, uint32_t src_len) {
    if (!guest_page) return 0;
    if (!dst || !out_size || !src || *out_size != 65536 || !src_len || src_len>262144 ||
        (uintptr_t)src > UINTPTR_MAX-src_len || (uintptr_t)dst > UINTPTR_MAX-*out_size ||
        ((uintptr_t)src < (uintptr_t)dst+*out_size && (uintptr_t)dst < (uintptr_t)src+src_len))
        return guest_page(dst,out_size,src,src_len);
    if (getenv("DM_MCSM_GPU_PAGE_DISABLE")) return guest_page(dst,out_size,src,src_len);
    // Only streams whose compressed and decoded content were independently
    // verified for this exact game build take the GPU path. Everything else,
    // including any other tinfl API mode, remains in the unmodified game.
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(src,src_len,digest);
    const mcsm_deflate_known *known=NULL;
    for (size_t i=0;i<sizeof mcsm_deflate_pages/sizeof mcsm_deflate_pages[0];i++)
        if (src_len==mcsm_deflate_pages[i].len && !memcmp(digest,mcsm_deflate_pages[i].compressed,sizeof digest)) { known=&mcsm_deflate_pages[i]; break; }
    if (!known) return guest_page(dst,out_size,src,src_len);
#if defined(DM_MCSM_RESOURCE_RESULT_TEST)
    // Test-only fault injection for isolated-save experiments.
    static _Atomic int injected_failure;
    if (known==&mcsm_deflate_pages[0] && getenv("DM_MCSM_RESOURCE_RESULT_FAIL_TEST") && !atomic_exchange(&injected_failure,1)) {
        extern uint64_t g_t0_ns; extern uint64_t now_ns(void); extern uint32_t thr_cur_handle(void);
        LOG("MCSM injected page failure: [%.4fs] T=%x chunk=44 out=%p",(now_ns()-g_t0_ns)/1e9,thr_cur_handle(),dst);
        return 0;
    }
#endif
    id<MTLBuffer> gpu=gpu_decode(src,src_len,*out_size);
    int valid=gpu!=nil;
    if (valid) { CC_SHA256(gpu.contents,*out_size,digest); valid=!memcmp(digest,known->decoded,sizeof digest); }
    if (!valid) {
        unsigned n=atomic_fetch_add(&gpu_fallbacks,1)+1;
        if (n<=4 || n%256==0) LOG("MCSM GPU inflate: CPU fallback %u, %u bytes",n,src_len);
        return guest_page(dst,out_size,src,src_len);
    }
    dm_guest_write_prepare(dst,*out_size); memcpy(dst,gpu.contents,*out_size);
    mcsm_page_publish(gpu,(unsigned)(known-mcsm_deflate_pages));
    { extern void dm_resource_track_range(const void *,size_t); dm_resource_track_range(dst,*out_size); }
    if (getenv("DM_MCSM_GPU_INFLATE_TRACE")) {
        extern uint64_t g_t0_ns; extern uint64_t now_ns(void); extern uint32_t thr_cur_handle(void);
        LOG("MCSM GPU inflate trace: [%.4fs] T=%x chunk=%u out=%p bytes=%u in=%p in_bytes=%u",
            (now_ns()-g_t0_ns)/1e9,thr_cur_handle(),(unsigned)(known-mcsm_deflate_pages)+44,dst,*out_size,src,src_len);
    }
    unsigned n=atomic_fetch_add(&gpu_hits,1)+1;
    if (n<=20 || n%256==0) LOG("MCSM GPU inflate: verified GPU page %u, %u → %u bytes",n,src_len,*out_size);
    return 1;
}
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_deflate_entry\n_dm_mcsm_deflate_entry:\n"
        "adrp x16, _dm_mcsm_deflate_page@PAGE\nadd x16, x16, _dm_mcsm_deflate_page@PAGEOFF\n"
        "b _dm_bigstack_enter\n");

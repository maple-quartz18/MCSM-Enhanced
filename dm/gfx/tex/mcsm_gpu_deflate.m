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
static dispatch_semaphore_t gather_slots;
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
    unsigned slot=MCSM_PAGE_CACHE, empty=MCSM_PAGE_CACHE, oldest=0;
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) {
        if (page_cache[i].buffer && page_cache[i].chunk==chunk) {slot=i;break;}
        if (!page_cache[i].buffer) { if (empty==MCSM_PAGE_CACHE) empty=i; continue; }
        if (!page_cache[oldest].buffer || page_cache[i].order<page_cache[oldest].order) oldest=i;
    }
    if (slot==MCSM_PAGE_CACHE) slot=empty<MCSM_PAGE_CACHE ? empty : oldest;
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
        if (gpu_gather) gather_slots=dispatch_semaphore_create(4);
        if (!gpu_queue) LOG("MCSM GPU inflate unavailable; retaining guest decompressor");
    });
    return gpu_queue != nil;
}
void dm_mcsm_deflate_set_original(void *p) { guest_page=(guest_page_fn)p; }
static uint64_t command_gpu_ns(id<MTLCommandBuffer> command) {
    double duration = command.GPUEndTime - command.GPUStartTime;
    return command.GPUStartTime > 0 && duration > 0 ? (uint64_t)(duration * 1e9) : 0;
}

static BOOL decode4_run(id<MTLBuffer> input, id<MTLBuffer> output, id<MTLBuffer> status,
                         const struct McsmGpuJob *jobs, uint32_t count, uint64_t *gpu_ns);

static BOOL decode4_selected(void) {
    const char *backend = getenv("DM_MCSM_DEFLATE_BACKEND");
    return backend && !strcmp(backend, "metal4");
}

static id<MTLBuffer> gpu_decode(const uint8_t *src, uint32_t src_len, uint32_t out_len, uint64_t *gpu_ns) {
    @autoreleasepool {
        if (getenv("DM_MCSM_GPU_INFLATE_TEST_FAIL")) return nil;
        struct McsmGpuJob job={0,src_len,0,out_len}; uint32_t count=1;
        // The game already read these compressed bytes. Upload that same read;
        // do not issue another filesystem or Metal I/O request.
        id<MTLBuffer> in=[gpu_device newBufferWithBytes:src length:src_len options:MTLResourceStorageModeShared];
        id<MTLBuffer> out=[gpu_device newBufferWithLength:out_len options:MTLResourceStorageModeShared];
        id<MTLBuffer> status=[gpu_device newBufferWithLength:sizeof(int32_t) options:MTLResourceStorageModeShared];
        if (!in || !out || !status) return nil;
        *(int32_t *)status.contents = -1;
        if (decode4_selected()) {
            if (!decode4_run(in, out, status, &job, count, gpu_ns) ||
                *(int32_t *)status.contents != (int32_t)out_len) return nil;
            return out;
        }
        id<MTLBuffer> jobs=[gpu_device newBufferWithBytes:&job length:sizeof job options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb=[gpu_queue commandBuffer]; id<MTLComputeCommandEncoder> enc=[cb computeCommandEncoder];
        if (!jobs || !enc) return nil;
        [enc setComputePipelineState:gpu_pipeline]; [enc setBuffer:in offset:0 atIndex:0]; [enc setBuffer:out offset:0 atIndex:1];
        [enc setBuffer:jobs offset:0 atIndex:2]; [enc setBuffer:status offset:0 atIndex:3]; [enc setBytes:&count length:sizeof count atIndex:4];
        [enc dispatchThreads:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        [enc endEncoding]; [cb commit]; dm_thread_native_wait(1); [cb waitUntilCompleted]; dm_thread_native_wait(0);
        if (gpu_ns) *gpu_ns = command_gpu_ns(cb);
        if (cb.status!=MTLCommandBufferStatusCompleted || *(int32_t *)status.contents!=(int32_t)out_len) return nil;
        return out;
    }
}
// The boot path accepts validated single-level BC3 locks. The manifest
// generator also describes observed chapter ranges and subresources.
static int boot_texture_layout(unsigned i) {
    return !strcmp(texture_layouts[i].archive, "MCSM_nx_Boot_txmesh.ttarch2") &&
           texture_layouts[i].format == 0x44 && texture_layouts[i].levels == 1 &&
           !texture_layouts[i].mip && !texture_layouts[i].layer;
}

int dm_mcsm_chapter_range(unsigned block, unsigned offset, unsigned *archive_size,
                          unsigned *archive_pages, const char **archive) {
    const typeof(texture_layouts[0]) *match = NULL;
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i) {
        const typeof(texture_layouts[0]) *r = &texture_layouts[i];
        if (r->mip != 255 || r->archive_block != block || r->first_offset != offset) continue;
        if (match) return 0;
        match = r;
    }
    if (!match) return 0;
    if (archive_size) *archive_size = match->archive_size;
    if (archive_pages) *archive_pages = match->archive_pages;
    if (archive) *archive = match->archive;
    return 1;
}

unsigned dm_mcsm_texture_range_matches(unsigned block, unsigned offset, unsigned bytes, unsigned *width, unsigned *height) {
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i)
        if (boot_texture_layout(i) && texture_layouts[i].archive_block == block && texture_layouts[i].first_offset == offset &&
            texture_layouts[i].bytes == bytes) {
            if (width) *width = texture_layouts[i].width;
            if (height) *height = texture_layouts[i].height;
            return texture_layouts[i].pages;
        }
    return 0;
}

static unsigned find_texture_layout(const uint8_t digest[32]) {
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; i++)
        if (boot_texture_layout(i) && !memcmp(digest, texture_layouts[i].digest, 32)) return i;
    return sizeof texture_layouts / sizeof texture_layouts[0];
}

// One compressed ReadJob feeds the original async container task. Only its
// worker waits for the batch. No Metal work or allocation occurs in a trap.
enum { MCSM_MAX_TRANSFERS = 4 };
typedef struct {
    const void *job, *texture;
    uint64_t serial, generation, submitted_ns;
    uint8_t *destination;
    const typeof(texture_layouts[0]) *layout;
    uint32_t compressed_length;
    int verify, started;
    uint8_t before[CC_SHA256_DIGEST_LENGTH];
    dm_mcsm_payload payload;
} mcsm_transfer;

static mcsm_transfer transfers[MCSM_MAX_TRANSFERS];
static pthread_mutex_t transfer_lock = PTHREAD_MUTEX_INITIALIZER;
static uint64_t next_generation;
static _Atomic unsigned ready_count;

static mcsm_transfer *find_transfer(const void *job) {
    for (unsigned i = 0; i < MCSM_MAX_TRANSFERS; ++i)
        if (transfers[i].job == job) return &transfers[i];
    return NULL;
}

int dm_mcsm_transfer_begin(const void *job, const void *texture, uint64_t serial,
                           uint8_t *destination, unsigned block, unsigned offset,
                           const uint64_t *physical, uint32_t *compressed_length) {
    if (!job || !texture || !serial || !destination || !physical || !compressed_length) return 0;
    const typeof(texture_layouts[0]) *layout = NULL;
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i) {
        if ((boot_texture_layout(i) || texture_layouts[i].mip == 255) &&
            texture_layouts[i].archive_block == block && texture_layouts[i].first_offset == offset)
            layout = &texture_layouts[i];
    }
    if (!layout || physical[0] != layout->physical_start) return 0;
    for (unsigned i = 0; i < layout->pages; ++i) {
        if (physical[i + 1] != physical[i] + mcsm_deflate_pages[layout->first_page+i].len) return 0;
    }
    mcsm_transfer request = {
        .job = job, .texture = texture, .serial = serial, .destination = destination, .layout = layout,
        .compressed_length = (uint32_t)(physical[layout->pages] - physical[0]),
        .verify = getenv("DM_MCSM_TEXTURE_TRACE") != NULL
    };
    if (request.verify) {
        CC_SHA256(destination, layout->bytes, request.before);
        request.submitted_ns = now_ns();
    }
    pthread_mutex_lock(&transfer_lock);
    mcsm_transfer *slot = find_transfer(NULL);
    for (unsigned i = 0; i < MCSM_MAX_TRANSFERS; ++i) {
        if (transfers[i].job == job || transfers[i].texture == texture ||
            transfers[i].destination == destination) slot = NULL;
    }
    if (slot) {
        request.generation = ++next_generation;
        *slot = request;
    }
    pthread_mutex_unlock(&transfer_lock);
    if (!slot) return 0;
    *compressed_length = request.compressed_length;
    if (request.verify)
        LOG("MCSM transfer: %s ser=%llu single read offset=%u length=%u",
            layout->name, (unsigned long long)serial, layout->physical_start, request.compressed_length);
    return 1;
}

// Offset the first decoded page so the BC3 payload itself starts on a Metal
// blit boundary. Overlapping DEFLATE copies remain local to each 64 KiB page.
static id<MTLBuffer> decode_texture_batch(const mcsm_transfer *request, const uint8_t *compressed,
                                         size_t *source_offset) {
    if (getenv("DM_MCSM_GPU_INFLATE_TEST_FAIL") || !dm_mcsm_deflate_prepare()) return nil;
    const typeof(texture_layouts[0]) *layout = request->layout;
    const unsigned padding = layout->mip == 255 ? 0 : (256u - (layout->first_offset & 255u)) & 255u;
    struct McsmGpuJob jobs[MCSM_TEXTURE_PAGES];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    unsigned cursor = 0;
    for (unsigned i = 0; i < layout->pages; ++i) {
        const mcsm_deflate_known *page = &mcsm_deflate_pages[layout->first_page + i];
        CC_SHA256(compressed + cursor, page->len, digest);
        if (memcmp(digest, page->compressed, sizeof digest)) return nil;
        jobs[i] = (struct McsmGpuJob){cursor, page->len, padding + i*MCSM_PAGE_BYTES, MCSM_PAGE_BYTES};
        cursor += page->len;
    }
    id<MTLBuffer> input = [gpu_device newBufferWithBytes:compressed length:cursor options:MTLResourceStorageModeShared];
    id<MTLBuffer> output = [gpu_device newBufferWithLength:padding + layout->pages*MCSM_PAGE_BYTES
                                              options:MTLResourceStorageModeShared];
    id<MTLBuffer> status = [gpu_device newBufferWithLength:layout->pages*sizeof(int32_t)
                                              options:MTLResourceStorageModeShared];
    if (!input || !output || !status) return nil;
    memset(status.contents, 0xff, status.length);
    const uint32_t count = layout->pages;
    if (decode4_selected()) {
        if (!decode4_run(input, output, status, jobs, count, NULL)) return nil;
        const char *timing = getenv("DM_MCSM_TEXTURE_TIMING");
        if (timing && !strcmp(timing, "1")) LOG("MCSM Metal 4 DEFLATE batch: pages=%u", count);
    } else {
        id<MTLCommandBuffer> command = [gpu_queue commandBuffer];
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return nil;
        [encoder setComputePipelineState:gpu_pipeline];
        [encoder setBuffer:input offset:0 atIndex:0];
        [encoder setBuffer:output offset:0 atIndex:1];
        [encoder setBytes:jobs length:sizeof jobs atIndex:2];
        [encoder setBuffer:status offset:0 atIndex:3];
        [encoder setBytes:&count length:sizeof count atIndex:4];
        [encoder dispatchThreads:MTLSizeMake(count,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        [encoder endEncoding];
        [command commit];
        dm_thread_native_wait(1);
        [command waitUntilCompleted];
        dm_thread_native_wait(0);
        if (command.status != MTLCommandBufferStatusCompleted) return nil;
    }
    if (getenv("DM_MCSM_DIRECT_GPU_TEST_FAIL")) return nil;
    const uint8_t *bytes = output.contents;
    for (unsigned i = 0; i < count; ++i) {
        if (((const int32_t *)status.contents)[i] != MCSM_PAGE_BYTES) return nil;
        CC_SHA256(bytes + jobs[i].dst, MCSM_PAGE_BYTES, digest);
        if (memcmp(digest, mcsm_deflate_pages[layout->first_page+i].decoded, sizeof digest)) return nil;
    }
    *source_offset = padding + layout->first_offset;
    CC_SHA256(bytes + *source_offset, layout->bytes, digest);
    return memcmp(digest, layout->digest, sizeof digest) ? nil : output;
}

// Reuse the same compressed read on failure. Run the original page wrapper
// into scratch first so a failed block cannot leave a partially filled lock.
static uint8_t *recover_texture(const mcsm_transfer *request, const uint8_t *compressed) {
    if (!guest_page) return NULL;
    uint8_t *scratch = malloc(request->layout->pages * MCSM_PAGE_BYTES);
    if (!scratch) return NULL;
    const uint32_t size = MCSM_PAGE_BYTES;
    for (unsigned i = 0; i < request->layout->pages; ++i) {
        const mcsm_deflate_known *page = &mcsm_deflate_pages[request->layout->first_page+i];
        if (!guest_page(scratch + i*size, &size, compressed, page->len)) {
            free(scratch);
            return NULL;
        }
        compressed += page->len;
    }
    return scratch;
}

int dm_mcsm_transfer_complete(const void *job, const uint8_t *compressed, size_t length) {
    if (!job || !compressed) return 0;
    pthread_mutex_lock(&transfer_lock);
    mcsm_transfer *slot = find_transfer(job);
    if (!slot || slot->started || length != slot->compressed_length) {
        pthread_mutex_unlock(&transfer_lock);
        return 0;
    }
    slot->started = 1;
    mcsm_transfer request = *slot;
    pthread_mutex_unlock(&transfer_lock);
    @autoreleasepool {
        size_t offset = 0;
        uint64_t decode_start = request.verify ? now_ns() : 0;
        id<MTLBuffer> buffer = decode_texture_batch(&request, compressed, &offset);
        uint8_t *scratch = buffer ? NULL : recover_texture(&request, compressed);
        if (request.verify)
            LOG("MCSM transfer timing: %s ser=%llu queued-read=%.3fms decode-validate=%.3fms backend=%s",
                request.layout->name, (unsigned long long)request.serial,
                (decode_start-request.submitted_ns)/1e6, (now_ns()-decode_start)/1e6, buffer ? "GPU" : "CPU recovery");
        // An old completion cannot write into a reused lock or supersede a
        // new request, even if all guest addresses have been recycled.
        pthread_mutex_lock(&transfer_lock);
        if (slot->job != job || slot->generation != request.generation) {
            pthread_mutex_unlock(&transfer_lock);
            free(scratch);
            return 0;
        }
        if (buffer) {
            slot->payload = (dm_mcsm_payload){(void *)CFBridgingRetain(buffer),
                (const uint8_t *)buffer.contents + offset, offset};
            atomic_fetch_add(&ready_count, 1);
            if (request.layout->mip == 255) {
                for (unsigned i = 0; i < sizeof mcsm_deflate_pages / sizeof mcsm_deflate_pages[0]; ++i) {
                    if (mcsm_deflate_pages[i].block != request.layout->archive_block ||
                        memcmp(mcsm_deflate_pages[i].decoded, mcsm_deflate_pages[request.layout->first_page].decoded, 32)) continue;
                    mcsm_page_publish(buffer, i);
                }
            }
        } else if (scratch) {
            dm_guest_write_prepare(request.destination, request.layout->bytes);
            memcpy(request.destination, scratch + request.layout->first_offset, request.layout->bytes);
        }
        pthread_mutex_unlock(&transfer_lock);
        if (!buffer) {
            int ok = scratch != NULL;
            free(scratch);
            LOG("MCSM transfer: %s ser=%llu CPU fallback %s", request.layout->name,
                (unsigned long long)request.serial, ok ? "complete" : "failed");
            return ok;
        }
        LOG("MCSM transfer: %s ser=%llu GPU batch verified pages=%u bytes=%u",
            request.layout->name, (unsigned long long)request.serial, request.layout->pages, request.layout->bytes);
        return 1;
    }
}

const uint8_t *dm_mcsm_chapter_read_output(const void *job) {
    pthread_mutex_lock(&transfer_lock);
    mcsm_transfer *slot = find_transfer(job);
    mcsm_transfer request = slot && slot->layout->mip == 255 ? *slot : (mcsm_transfer){0};
    pthread_mutex_unlock(&transfer_lock);
    if (request.payload.linear && request.verify) {
        uint8_t after[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(request.destination, request.layout->bytes, after);
        LOG("MCSM chapter read: %s ser=%llu original aggregate %s",
            request.layout->name, (unsigned long long)request.serial,
            memcmp(after, request.before, sizeof after) ? "changed" : "unchanged");
    }
    return request.payload.linear;
}

dm_mcsm_payload dm_mcsm_transfer_take(const void *texture, uint64_t serial, const void *destination) {
    if (!atomic_load(&ready_count)) return (dm_mcsm_payload){0};
    mcsm_transfer matched = {0};
    pthread_mutex_lock(&transfer_lock);
    for (unsigned i = 0; i < MCSM_MAX_TRANSFERS; ++i) {
        mcsm_transfer *slot = &transfers[i];
        if (slot->texture != texture || slot->serial != serial || slot->destination != destination ||
            !slot->payload.buffer) continue;
        matched = *slot;
        *slot = (mcsm_transfer){0};
        atomic_fetch_sub(&ready_count, 1);
        break;
    }
    pthread_mutex_unlock(&transfer_lock);
    if (matched.verify) {
        uint8_t after[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256(destination, matched.layout->bytes, after);
        LOG("MCSM transfer: %s ser=%llu NVN take, guest lock %s", matched.layout->name,
            (unsigned long long)serial, memcmp(after, matched.before, sizeof after) ? "changed" : "unchanged");
    }
    return matched.payload;
}

void dm_mcsm_transfer_end(const void *job) {
    if (!job) return;
    void *buffer = NULL;
    pthread_mutex_lock(&transfer_lock);
    mcsm_transfer *slot = find_transfer(job);
    if (slot) {
        buffer = slot->payload.buffer;
        if (buffer) atomic_fetch_sub(&ready_count, 1);
        *slot = (mcsm_transfer){0};
    }
    pthread_mutex_unlock(&transfer_lock);
    if (buffer) CFRelease(buffer);
}

static _Thread_local struct {
    const void *texture, *destination;
    uint64_t serial;
    unsigned mip;
    dm_mcsm_payload payload;
} chapter_offer;

int dm_mcsm_chapter_offer(const void *texture, uint64_t serial, unsigned mip,
                          uint8_t *destination, const uint8_t *source, size_t bytes) {
    if (chapter_offer.payload.buffer || !source || !destination ||
        mip >= MCSM_CHAPTER_MIPS || getenv("DM_MCSM_DIRECT_GPU_TEST_FAIL")) return 0;
    unsigned width = 64u >> mip;
    if (bytes != width*width/2) return 0;
    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(source, (CC_LONG)bytes, hash);
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i) {
        const typeof(texture_layouts[0]) *r = &texture_layouts[i];
        if (r->format != 0x42 || r->levels != MCSM_CHAPTER_MIPS || r->mip != mip ||
            r->layer || r->pages != 1 || r->bytes != bytes || memcmp(hash,r->digest,sizeof hash)) continue;
        pthread_mutex_lock(&page_lock);
        for (unsigned k = 0; k < MCSM_PAGE_CACHE; ++k) {
            if (!page_cache[k].buffer || page_cache[k].chunk != r->first_page) continue;
            id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)page_cache[k].buffer;
            const uint8_t *linear = (const uint8_t *)buffer.contents + r->first_offset;
            if (!memcmp(linear, source, bytes)) {
                chapter_offer = (typeof(chapter_offer)){texture, destination, serial, mip,
                    {(void *)CFBridgingRetain(buffer), linear, r->first_offset}};
            }
            break;
        }
        pthread_mutex_unlock(&page_lock);
        if (chapter_offer.payload.buffer) return 1;
    }
    return 0;
}

dm_mcsm_payload dm_mcsm_chapter_take(const void *texture, uint64_t serial, unsigned mip,
                                    const void *destination) {
    if (!chapter_offer.payload.buffer || chapter_offer.texture != texture ||
        chapter_offer.serial != serial || chapter_offer.mip != mip ||
        chapter_offer.destination != destination) return (dm_mcsm_payload){0};
    dm_mcsm_payload result = chapter_offer.payload;
    chapter_offer = (typeof(chapter_offer)){0};
    if (getenv("DM_MCSM_TEXTURE_TRACE"))
        LOG("MCSM chapter scratch copy bypass: ser=%llu mip=%u", (unsigned long long)serial, mip);
    return result;
}

void *dm_mcsm_chapter_mips(const uint8_t *const pixels[MCSM_CHAPTER_MIPS]) {
    const char *enabled = getenv("DM_MCSM_DIRECT_GPU");
    if ((enabled && !strcmp(enabled, "0")) || getenv("DM_MCSM_DIRECT_GPU_TEST_FAIL") ||
        !gpu_gather || !gpu_queue) return NULL;
    @autoreleasepool {
        id<MTLBuffer> sources[MCSM_CHAPTER_MIPS] = {nil};
        uint32_t offsets[MCSM_CHAPTER_MIPS] = {0};
        for (unsigned mip = 0; mip < MCSM_CHAPTER_MIPS; ++mip) {
            unsigned width = 64u >> mip;
            unsigned bytes = width * width / 2;
            uint8_t digest[CC_SHA256_DIGEST_LENGTH];
            CC_SHA256(pixels[mip], bytes, digest);
            for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i) {
                const typeof(texture_layouts[0]) *layout = &texture_layouts[i];
                if (layout->format != 0x42 || layout->levels != MCSM_CHAPTER_MIPS ||
                    layout->mip != mip || layout->layer || layout->width != width || layout->height != width ||
                    layout->bytes != bytes || layout->pages != 1 || memcmp(digest, layout->digest, sizeof digest)) continue;
                pthread_mutex_lock(&page_lock);
                for (unsigned k = 0; k < MCSM_PAGE_CACHE; ++k) {
                    if (!page_cache[k].buffer || page_cache[k].chunk != layout->first_page) continue;
                    id<MTLBuffer> buffer = (__bridge id<MTLBuffer>)page_cache[k].buffer;
                    if (!memcmp((const uint8_t *)buffer.contents + layout->first_offset, pixels[mip], bytes)) {
                        sources[mip] = buffer;
                        offsets[mip] = layout->first_offset;
                    }
                    break;
                }
                pthread_mutex_unlock(&page_lock);
                if (sources[mip]) break;
            }
            if (!sources[mip]) return NULL;
        }
        id<MTLBuffer> result = [gpu_device newBufferWithLength:MCSM_CHAPTER_MIPS*MCSM_CHAPTER_MIP_STRIDE
                                                      options:MTLResourceStorageModePrivate];
        id<MTLCommandBuffer> command = [gpu_queue commandBuffer];
        if (!result || !command) return NULL;
        id<MTLComputeCommandEncoder> encoder = [command computeCommandEncoder];
        if (!encoder) return NULL;
        [encoder setComputePipelineState:gpu_gather];
        [encoder setBuffer:result offset:0 atIndex:1];
        for (unsigned mip = 0; mip < MCSM_CHAPTER_MIPS; ++mip) {
            uint32_t width = 64u >> mip;
            uint32_t bytes = width*2;
            [encoder setBuffer:sources[mip] offset:0 atIndex:0];
            [encoder setBytes:&bytes length:4 atIndex:3];
            for (unsigned y = 0; y < width/4; ++y) {
                uint32_t src = offsets[mip] + y*bytes;
                uint32_t dst = mip*MCSM_CHAPTER_MIP_STRIDE + y*MCSM_CHAPTER_ROW;
                [encoder setBytes:&src length:4 atIndex:2];
                [encoder setBytes:&dst length:4 atIndex:4];
                [encoder dispatchThreads:MTLSizeMake(bytes,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
            }
        }
        [encoder endEncoding];
        uint64_t submitted = getenv("DM_MCSM_TEXTURE_TRACE") ? now_ns() : 0;
        [command commit];
        dm_thread_native_wait(1);
        [command waitUntilCompleted];
        dm_thread_native_wait(0);
        if (submitted)
            LOG("MCSM chapter timing: gather-wait=%.3fms GPU=%.3fms",
                (now_ns()-submitted)/1e6, (command.GPUEndTime-command.GPUStartTime)*1000);
        return command.status == MTLCommandBufferStatusCompleted ? (void *)CFBridgingRetain(result) : NULL;
    }
}

// Return a GPU-generated staging buffer by gathering the SAME decoded page
// buffers that supplied the guest. Verified archive chunk IDs and every byte
// must match the snapshot, so stale buffers or missing pages fail shut.
const char *dm_mcsm_gather_disabled_reason(void) {
    const char *enabled = getenv("DM_MCSM_DIRECT_GPU");
    if (enabled && !strcmp(enabled, "0")) return "disabled";
    return getenv("DM_MCSM_DIRECT_GPU_TEST_FAIL") ? "forced_failure" : NULL;
}

static int single_bc1_layout(unsigned i, unsigned width, unsigned height) {
    return texture_layouts[i].format == 0x42 && texture_layouts[i].levels == 1 &&
           !texture_layouts[i].mip && !texture_layouts[i].layer &&
           texture_layouts[i].width == width && texture_layouts[i].height == height;
}

int dm_mcsm_single_bc1_candidate(unsigned width, unsigned height) {
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i)
        if (single_bc1_layout(i, width, height)) return 1;
    return 0;
}

typedef struct { uint32_t src, dst, len; } mcsm_gather_part;

static NSArray<id<MTLBuffer>> *gather_collect(unsigned layout, const uint8_t *expected, size_t len,
                                               mcsm_gather_part parts[MCSM_PAGE_CACHE],
                                               dm_mcsm_texture_timing *timing) {
    if (timing) {
        timing->result = "gather_unavailable";
        timing->pages_needed = texture_layouts[layout].pages;
    }
    if (!dm_mcsm_deflate_prepare() || !gpu_gather) return nil;
    unsigned first_page = texture_layouts[layout].first_page;
    NSMutableArray<id<MTLBuffer>> *buffers = [NSMutableArray array];
    unsigned count = 0;
    size_t pos = 0;
    uint64_t started = timing ? now_ns() : 0;
    int mismatched = 0;
    pthread_mutex_lock(&page_lock);
    // The game's first and last archive pages are decoded into temporary
    // pages before the resource copy. Map by verified archive chunk and
    // compare every selected byte to the game's linear texture snapshot.
    while (pos<len && count<texture_layouts[layout].pages) {
        unsigned chunk=first_page+count; size_t off=count==0 ? texture_layouts[layout].first_offset : 0;
        size_t n=MIN(len-pos,(size_t)MCSM_PAGE_BYTES-off); int best=-1;
        for(unsigned i=0;i<MCSM_PAGE_CACHE;i++) {
            mcsm_gpu_page *p=&page_cache[i]; if(!p->buffer || p->chunk != chunk) continue;
            id<MTLBuffer> b=(__bridge id<MTLBuffer>)p->buffer;
            if(!memcmp((const uint8_t *)b.contents+off,expected+pos,n)) {best=(int)i; break;}
            mismatched = 1;
        }
        if(best<0) break;
        [buffers addObject:(__bridge id<MTLBuffer>)page_cache[best].buffer];
        parts[count++]=(mcsm_gather_part){(uint32_t)off,(uint32_t)pos,(uint32_t)n};
        pos+=n;
    }
    pthread_mutex_unlock(&page_lock);
    if (timing) {
        timing->cache_ns = now_ns() - started;
        timing->pages_reused = count;
        timing->result = mismatched ? "cache_bytes_mismatch" : "cache_miss";
    }
    if(pos!=len) { LOG("MCSM shared GPU pages: unavailable coverage %zu/%zu; CPU staging",pos,len); return nil; }
    return buffers;
}

static void *gather_submit_layout(unsigned layout, const uint8_t *expected, size_t len,
                                  dm_mcsm_texture_timing *timing) {
    @autoreleasepool {
        mcsm_gather_part parts[MCSM_PAGE_CACHE];
        NSArray<id<MTLBuffer>> *buffers = gather_collect(layout, expected, len, parts, timing);
        if (!buffers) return NULL;
        unsigned count = (unsigned)buffers.count;
        uint64_t started = 0;
#if defined(DM_MCSM_PAGE_CACHE_TEST)
        // Deterministically simulate cache invalidation after the gather takes
        // strong references but before its command buffer is submitted.
        if (test_gather_captured && test_gather_continue) {
            dispatch_semaphore_signal(test_gather_captured);
            dispatch_semaphore_wait(test_gather_continue,DISPATCH_TIME_FOREVER);
        }
#endif
        if (timing) {
            started = now_ns();
            timing->result = "gather_encode_failed";
        }
        id<MTLBuffer> result=[gpu_device newBufferWithLength:len options:MTLResourceStorageModeShared];
        id<MTLCommandBuffer> cb=[gpu_queue commandBuffer]; if(!result || !cb) return NULL;
        id<MTLComputeCommandEncoder> gather=[cb computeCommandEncoder];
        if(!gather) return NULL;
        [gather setComputePipelineState:gpu_gather];
        [gather setBuffer:result offset:0 atIndex:1];
        for(unsigned k=0;k<count;k++) {
            uint32_t src=parts[k].src, bytes=parts[k].len, dst=parts[k].dst;
            [gather setBuffer:buffers[k] offset:0 atIndex:0];
            [gather setBytes:&src length:4 atIndex:2];
            [gather setBytes:&bytes length:4 atIndex:3];
            [gather setBytes:&dst length:4 atIndex:4];
            [gather dispatchThreads:MTLSizeMake(bytes,1,1) threadsPerThreadgroup:MTLSizeMake(256,1,1)];
        }
        [gather endEncoding];
        if (dispatch_semaphore_wait(gather_slots, DISPATCH_TIME_NOW)) {
            if (timing) {
                timing->encode_ns = now_ns() - started;
                timing->result = "gather_queue_busy";
            }
            return NULL;
        }
        [cb addCompletedHandler:^(id<MTLCommandBuffer> finished) {
            (void)finished;
            dispatch_semaphore_signal(gather_slots);
        }];
        [cb commit];
        if (timing) timing->encode_ns = now_ns() - started;
        return (void *)CFBridgingRetain(@[cb,result,buffers,@(layout)]);
    }
}

void *dm_mcsm_gather_submit(const uint8_t *guest, const uint8_t *expected, size_t len) {
    if (dm_mcsm_gather_disabled_reason() || !guest || !expected || !len || len > MCSM_TEXTURE_BYTES ||
        (uintptr_t)guest > UINTPTR_MAX - len) return NULL;
    unsigned char hash[32];
    CC_SHA256(expected, (CC_LONG)len, hash);
    unsigned layout = find_texture_layout(hash);
    if (layout == sizeof texture_layouts / sizeof texture_layouts[0] ||
        texture_layouts[layout].bytes != len) return NULL;
    return gather_submit_layout(layout, expected, len, NULL);
}

static void *gather_finish(id<MTLBuffer> result, NSArray<id<MTLBuffer>> *buffers,
                           unsigned layout, const uint8_t *expected, size_t len) {
    if (!expected || len != result.length || memcmp(result.contents, expected, len)) return NULL;
    // Retire only the selected entries. A concurrent reload may have
    // published newer buffers for the same manifest pages.
    unsigned first_page = texture_layouts[layout].first_page;
    unsigned count = (unsigned)buffers.count;
    pthread_mutex_lock(&page_lock);
    for (unsigned k = 0; k < count; ++k) for (unsigned i = 0; i < MCSM_PAGE_CACHE; ++i) {
        if (page_cache[i].buffer == (__bridge void *)buffers[k] && page_cache[i].chunk == first_page+k) {
            CFRelease(page_cache[i].buffer); page_cache[i] = (mcsm_gpu_page){0}; break;
        }
    }
    pthread_mutex_unlock(&page_lock);
    LOG("MCSM shared GPU pages: reused %u decoded buffers, no extra archive read or inflate (%s)",count,texture_layouts[layout].name);
    return (void *)CFBridgingRetain(result);
}

// Consumes the ticket. An unfinished or failed gather leaves the original
// snapshot available for CPU staging without blocking the submission thread.
void *dm_mcsm_gather_take(void *ticket,const uint8_t *expected,size_t len) {
    if (!ticket) return NULL;
    @autoreleasepool {
        NSArray *work = CFBridgingRelease(ticket);
        id<MTLCommandBuffer> cb = work[0];
        if (cb.status != MTLCommandBufferStatusCompleted) return NULL;
        return gather_finish(work[1], work[2], [work[3] unsignedIntValue], expected, len);
    }
}

// Bounded Metal 4 slots reserve gather capacity separately from DEFLATE. Plain C
// dispatch records carry GPU addresses and grid dimensions to the encoder.
enum { MCSM_M4_PARAM_STRIDE = 256, MCSM_M4_GATHER_SLOT = 0,
       MCSM_M4_ASYNC_SLOT = 4, MCSM_M4_SLOTS = 5 };
typedef struct {
    MTLGPUAddress addresses[5];
    unsigned threads, group;
} mcsm_m4_dispatch;
static pthread_mutex_t m4_locks[MCSM_M4_ASYNC_SLOT] = {
    PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER,
    PTHREAD_MUTEX_INITIALIZER, PTHREAD_MUTEX_INITIALIZER,
};
static id<MTL4CommandQueue> m4_queue;
static dispatch_semaphore_t m4_async_slot;
static id<MTL4CommandAllocator> m4_allocator[MCSM_M4_SLOTS];
static id<MTL4CommandBuffer> m4_cb[MCSM_M4_SLOTS];
static id<MTL4ArgumentTable> m4_args[MCSM_M4_SLOTS];
static id<MTLBuffer> m4_parameters[MCSM_M4_SLOTS];

static BOOL m4_prepare(unsigned slot) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MTL4CommandQueueDescriptor *queue_desc = [MTL4CommandQueueDescriptor new];
        queue_desc.label = @"MCSM resource compute";
        m4_queue = [gpu_device newMTL4CommandQueueWithDescriptor:queue_desc error:nil];
        m4_async_slot = dispatch_semaphore_create(1);
        MTL4ArgumentTableDescriptor *desc = [MTL4ArgumentTableDescriptor new];
        desc.maxBufferBindCount = 5;
        for (unsigned i = 0; i < MCSM_M4_SLOTS; ++i) {
            m4_allocator[i] = [gpu_device newCommandAllocator];
            m4_cb[i] = [gpu_device newCommandBuffer];
            m4_args[i] = [gpu_device newArgumentTableWithDescriptor:desc error:nil];
            size_t parameter_bytes = (i == MCSM_M4_GATHER_SLOT ? MCSM_PAGE_CACHE*3 : 3)*MCSM_M4_PARAM_STRIDE;
            m4_parameters[i] = [gpu_device newBufferWithLength:parameter_bytes options:MTLResourceStorageModeShared];
        }
    });
    return m4_queue && m4_allocator[slot] && m4_cb[slot] && m4_args[slot] && m4_parameters[slot];
}

// Each slot owns its allocator, argument table, and parameter buffer through
// completion. Keep every Metal allocation live until commit feedback.
static BOOL m4_dispatch_submit(unsigned slot, id<MTLComputePipelineState> pipeline, const mcsm_m4_dispatch *dispatches,
                               unsigned count, NSArray<id<MTLBuffer>> *resources,
                               void (^complete)(id<MTL4CommitFeedback>)) {
    MTLResidencySetDescriptor *desc = [MTLResidencySetDescriptor new];
    desc.initialCapacity = resources.count;
    id<MTLResidencySet> residency = [gpu_device newResidencySetWithDescriptor:desc error:nil];
    if (!residency) return NO;
    for (id<MTLBuffer> resource in resources) [residency addAllocation:resource];
    [residency commit];

    [m4_allocator[slot] reset];
    [m4_cb[slot] beginCommandBufferWithAllocator:m4_allocator[slot]];
    [m4_cb[slot] useResidencySet:residency];
    id<MTL4ComputeCommandEncoder> encoder = [m4_cb[slot] computeCommandEncoder];
    if (!encoder) {
        [m4_cb[slot] endCommandBuffer];
        return NO;
    }
    [encoder setComputePipelineState:pipeline];
    [encoder setArgumentTable:m4_args[slot]];
    for (unsigned i = 0; i < count; ++i) {
        const mcsm_m4_dispatch *job = &dispatches[i];
        for (unsigned j = 0; j < 5; ++j) [m4_args[slot] setAddress:job->addresses[j] atIndex:j];
        [encoder dispatchThreads:MTLSizeMake(job->threads,1,1) threadsPerThreadgroup:MTLSizeMake(job->group,1,1)];
    }
    [encoder endEncoding];
    [m4_cb[slot] endCommandBuffer];
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        // The command buffer does not retain these allocations for us.
        __attribute__((objc_precise_lifetime)) NSArray<id<MTLBuffer>> *keep = resources;
        __attribute__((objc_precise_lifetime)) id<MTLResidencySet> keep_set = residency;
        (void)keep;
        (void)keep_set;
        complete(feedback);
    }];
    id<MTL4CommandBuffer> command = m4_cb[slot];
    [m4_queue commit:&command count:1 options:options];
    return YES;
}

static BOOL m4_dispatch_sync(unsigned slot, id<MTLComputePipelineState> pipeline, const mcsm_m4_dispatch *dispatches,
                             unsigned count, NSArray<id<MTLBuffer>> *resources,
                             dm_mcsm_texture_timing *timing, uint64_t *gpu_time_ns) {
    uint64_t started = timing ? now_ns() : 0;
    dispatch_semaphore_t completed = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    __block uint64_t gpu_ns = 0;
    if (!m4_dispatch_submit(slot, pipeline, dispatches, count, resources, ^(id<MTL4CommitFeedback> feedback) {
        ok = feedback.error == nil;
        double duration = feedback.GPUEndTime - feedback.GPUStartTime;
        if (feedback.GPUStartTime > 0 && duration > 0) gpu_ns = (uint64_t)(duration * 1e9);
        dispatch_semaphore_signal(completed);
    })) return NO;
    if (timing) { timing->encode_ns = now_ns() - started; started = now_ns(); }
    dm_thread_native_wait(1);
    dispatch_semaphore_wait(completed, DISPATCH_TIME_FOREVER);
    dm_thread_native_wait(0);
    if (timing) {
        timing->wait_ns = now_ns() - started;
        timing->gather_gpu_ns = gpu_ns;
        timing->result = ok ? "gather_bytes_mismatch" : "gather_gpu_failed";
    }
    if (gpu_time_ns) *gpu_time_ns = gpu_ns;
    return ok;
}

static BOOL decode4_run(id<MTLBuffer> input, id<MTLBuffer> output, id<MTLBuffer> status,
                         const struct McsmGpuJob *jobs, uint32_t count, uint64_t *gpu_ns) {
    if (!count || count > MCSM_TEXTURE_PAGES) return NO;
    unsigned slot = MCSM_M4_GATHER_SLOT + 1;
    while (slot < MCSM_M4_ASYNC_SLOT && pthread_mutex_trylock(&m4_locks[slot])) ++slot;
    if (slot == MCSM_M4_ASYNC_SLOT) return NO;
    BOOL ok = NO;
    if (m4_prepare(slot)) {
        _Static_assert(MCSM_TEXTURE_PAGES * sizeof(struct McsmGpuJob) <= MCSM_M4_PARAM_STRIDE * 2,
                       "DEFLATE jobs must fit before the count argument");
        size_t count_offset = MCSM_M4_PARAM_STRIDE * 2;
        memcpy(m4_parameters[slot].contents, jobs, count * sizeof *jobs);
        memcpy((uint8_t *)m4_parameters[slot].contents + count_offset, &count, sizeof count);
        const mcsm_m4_dispatch dispatch = {
            {input.gpuAddress, output.gpuAddress, m4_parameters[slot].gpuAddress, status.gpuAddress,
             m4_parameters[slot].gpuAddress + count_offset}, count, 1,
        };
        ok = m4_dispatch_sync(slot, gpu_pipeline, &dispatch, 1, @[input, output, status, m4_parameters[slot]], NULL, gpu_ns);
    }
    pthread_mutex_unlock(&m4_locks[slot]);
    return ok;
}

static void gather4_describe(unsigned slot, NSArray<id<MTLBuffer>> *buffers, id<MTLBuffer> result,
                             const mcsm_gather_part *parts, mcsm_m4_dispatch *dispatches) {
    uint8_t *parameters = m4_parameters[slot].contents;
    for (unsigned k = 0; k < buffers.count; ++k) {
        const uint32_t values[] = {parts[k].src, parts[k].len, parts[k].dst};
        mcsm_m4_dispatch *job = &dispatches[k];
        *job = (mcsm_m4_dispatch){{buffers[k].gpuAddress, result.gpuAddress}, parts[k].len, 256};
        for (unsigned j = 0; j < 3; ++j) {
            size_t offset = (k*3 + j)*MCSM_M4_PARAM_STRIDE;
            memcpy(parameters + offset, &values[j], sizeof values[j]);
            job->addresses[2+j] = m4_parameters[slot].gpuAddress + offset;
        }
    }
}

static void *gather4_run(unsigned layout, const uint8_t *expected, size_t len, dm_mcsm_texture_timing *timing) {
    @autoreleasepool {
        mcsm_gather_part parts[MCSM_PAGE_CACHE];
        NSArray<id<MTLBuffer>> *buffers = gather_collect(layout, expected, len, parts, timing);
        if (!buffers) return NULL;
        const unsigned slot = MCSM_M4_GATHER_SLOT;
        if (timing) timing->result = "gather_queue_busy";
        if (pthread_mutex_trylock(&m4_locks[slot])) return NULL;
        if (timing) timing->result = "gather_unavailable";
        if (!m4_prepare(slot)) { pthread_mutex_unlock(&m4_locks[slot]); return NULL; }

        if (timing) timing->result = "gather_encode_failed";
        id<MTLBuffer> result = [gpu_device newBufferWithLength:len options:MTLResourceStorageModeShared];
        if (!result) { pthread_mutex_unlock(&m4_locks[slot]); return NULL; }
        mcsm_m4_dispatch dispatches[MCSM_PAGE_CACHE];
        gather4_describe(slot, buffers, result, parts, dispatches);
        BOOL ok = m4_dispatch_sync(slot, gpu_gather, dispatches, (unsigned)buffers.count,
                                   [buffers arrayByAddingObjectsFromArray:@[result,m4_parameters[slot]]], timing, NULL);
        pthread_mutex_unlock(&m4_locks[slot]);
        if (!ok) return NULL;
        uint64_t started = timing ? now_ns() : 0;
        void *output = gather_finish(result, buffers, layout, expected, len);
        if (timing) {
            timing->verify_ns = now_ns() - started;
            if (output) timing->result = "gpu_staging";
        }
        if (output && getenv("DM_MCSM_TEXTURE_TIMING"))
            LOG("MCSM Metal 4 gather: %s pages=%lu bytes=%zu", texture_layouts[layout].name,
                (unsigned long)buffers.count, len);
        return output;
    }
}

dm_mcsm_async_upload dm_mcsm_torch_gather_async(const uint8_t *expected, size_t len, unsigned width,
                                                  unsigned height, uint64_t serial) {
    dm_mcsm_async_upload empty = {0};
    const char *enabled = getenv("DM_MCSM_ASYNC_GATHER");
    const char *backend = getenv("DM_MCSM_GATHER_BACKEND");
    if (!enabled || strcmp(enabled, "1") || !backend || strcmp(backend, "metal4") ||
        width != 168 || height != 52 || len != 4368 || !expected || dm_mcsm_gather_disabled_reason()) return empty;

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(expected, (CC_LONG)len, digest);
    unsigned layout = 0;
    for (; layout < sizeof texture_layouts / sizeof texture_layouts[0]; ++layout) {
        if (single_bc1_layout(layout, width, height) && texture_layouts[layout].bytes == len &&
            texture_layouts[layout].pages == 1 &&
            !strcmp(texture_layouts[layout].name, "obj_torchesJungleFortressNight_000") &&
            !memcmp(digest, texture_layouts[layout].digest, sizeof digest)) break;
    }
    if (layout == sizeof texture_layouts / sizeof texture_layouts[0]) return empty;

    @autoreleasepool {
        mcsm_gather_part parts[MCSM_PAGE_CACHE];
        NSArray<id<MTLBuffer>> *buffers = gather_collect(layout, expected, len, parts, NULL);
        const unsigned slot = MCSM_M4_ASYNC_SLOT;
        if (!buffers || !m4_prepare(slot) || dispatch_semaphore_wait(m4_async_slot, DISPATCH_TIME_NOW)) return empty;
        id<MTLBuffer> output = [gpu_device newBufferWithLength:len options:MTLResourceStorageModeShared];
        id<MTLSharedEvent> ready = [gpu_device newSharedEvent];
        NSData *snapshot = [NSData dataWithBytes:expected length:len];
        if (!output || !ready || !snapshot) {
            dispatch_semaphore_signal(m4_async_slot);
            return empty;
        }
        bool force_failure = getenv("DM_MCSM_ASYNC_GATHER_TEST_FAIL") != NULL;
        mcsm_m4_dispatch dispatches[MCSM_PAGE_CACHE];
        gather4_describe(slot, buffers, output, parts, dispatches);
        BOOL submitted = m4_dispatch_submit(slot, gpu_gather, dispatches, (unsigned)buffers.count,
            [buffers arrayByAddingObjectsFromArray:@[output,m4_parameters[slot]]],
            ^(id<MTL4CommitFeedback> feedback) {
#if defined(DM_MCSM_PAGE_CACHE_TEST)
                if (force_failure) ((uint8_t *)output.contents)[0] ^= 1;
#endif
#if defined(DM_MCSM_PAGE_CACHE_TEST)
                if (test_gather_captured && test_gather_continue) {
                    dispatch_semaphore_signal(test_gather_captured);
                    dispatch_semaphore_wait(test_gather_continue, DISPATCH_TIME_FOREVER);
                }
#endif
                void *verified = !feedback.error && !force_failure
                    ? gather_finish(output, buffers, layout, snapshot.bytes, snapshot.length) : NULL;
                const char *result = verified ? "gpu_verified" : "cpu_snapshot";
                if (verified) CFRelease(verified);
                else memcpy(output.contents, snapshot.bytes, snapshot.length);
                dispatch_semaphore_signal(m4_async_slot);
                // The upload queue cannot read the staging buffer until
                // verification or CPU recovery has published all its bytes.
                ready.signaledValue = 1;
                LOG("MCSM async BC1 ready: ser=%llu bytes=%zu result=%s",
                    (unsigned long long)serial, len, result);
            });
        if (!submitted) { dispatch_semaphore_signal(m4_async_slot); return empty; }
        return (dm_mcsm_async_upload){(void *)CFBridgingRetain(output), (void *)CFBridgingRetain(ready)};
    }
}

void *dm_mcsm_single_bc1_gather_timed(const uint8_t *expected, size_t len, unsigned width, unsigned height,
                                     dm_mcsm_texture_timing *timing) {
    const char *disabled = dm_mcsm_gather_disabled_reason();
    if (timing) timing->result = disabled ? disabled : "invalid_snapshot";
    if (!expected || !len || len > MCSM_TEXTURE_BYTES || disabled) return NULL;
    uint64_t started = timing ? now_ns() : 0;
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(expected, (CC_LONG)len, digest);
    for (unsigned i = 0; i < sizeof texture_layouts / sizeof texture_layouts[0]; ++i) {
        if (!single_bc1_layout(i, width, height) || texture_layouts[i].bytes != len ||
            memcmp(digest, texture_layouts[i].digest, sizeof digest)) continue;
        if (timing) timing->match_ns = now_ns() - started;
        const char *backend = getenv("DM_MCSM_GATHER_BACKEND");
        if (backend && !strcmp(backend, "metal4")) {
            if (timing) timing->backend = "metal4";
            return gather4_run(i, expected, len, timing);
        }
        if (timing) timing->backend = "classic";
        @autoreleasepool {
            void *ticket = gather_submit_layout(i, expected, len, timing);
            if (!ticket) return NULL;
            NSArray *work = (__bridge NSArray *)ticket;
            id<MTLCommandBuffer> cb = work[0];
            if (timing) started = now_ns();
            dm_thread_native_wait(1);
            [cb waitUntilCompleted];
            dm_thread_native_wait(0);
            if (timing) {
                timing->wait_ns = now_ns() - started;
                timing->gather_gpu_ns = command_gpu_ns(cb);
                started = now_ns();
                timing->result = cb.status == MTLCommandBufferStatusCompleted ? "gather_bytes_mismatch" : "gather_gpu_failed";
            }
            void *result = dm_mcsm_gather_take(ticket, expected, len);
            if (timing) {
                timing->verify_ns = now_ns() - started;
                if (result) timing->result = "gpu_staging";
            }
            return result;
        }
    }
    if (timing) {
        timing->match_ns = now_ns() - started;
        timing->result = "manifest_mismatch";
    }
    return NULL;
}

void *dm_mcsm_single_bc1_gather(const uint8_t *expected, size_t len, unsigned width, unsigned height) {
    return dm_mcsm_single_bc1_gather_timed(expected, len, width, height, NULL);
}

#if defined(DM_MCSM_PAGE_CACHE_TEST)
void *dm_mcsm_direct_texture(const uint8_t *guest,const uint8_t *expected,size_t len) {
    void *ticket=dm_mcsm_gather_submit(guest,expected,len);
    if(!ticket) return NULL;
    NSArray *work=(__bridge NSArray *)ticket;
    id<MTLCommandBuffer> cb=work[0];
    [cb waitUntilCompleted];
    return dm_mcsm_gather_take(ticket,expected,len);
}
int dm_mcsm_test_page_publish(unsigned chunk,const uint8_t *bytes) {
    if (!bytes || chunk>=sizeof mcsm_deflate_pages / sizeof mcsm_deflate_pages[0] || !dm_mcsm_deflate_prepare()) return 0;
    id<MTLBuffer> buffer=[gpu_device newBufferWithBytes:bytes length:MCSM_PAGE_BYTES options:MTLResourceStorageModeShared];
    if (!buffer) return 0; mcsm_page_publish(buffer,chunk); return 1;
}
unsigned dm_mcsm_test_page_count(void) {
    unsigned n=0; pthread_mutex_lock(&page_lock);
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) n+=page_cache[i].buffer!=NULL;
    pthread_mutex_unlock(&page_lock); return n;
}
void dm_mcsm_test_page_remove(unsigned chunk) {
    pthread_mutex_lock(&page_lock);
    for (unsigned i=0;i<MCSM_PAGE_CACHE;i++) if(page_cache[i].buffer && page_cache[i].chunk==chunk) {
        CFRelease(page_cache[i].buffer); page_cache[i]=(mcsm_gpu_page){0};
    }
    pthread_mutex_unlock(&page_lock);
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
    // Known pages have an additional output check and can feed texture
    // staging. Other complete pages may decode on GPU without entering that cache.
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(src,src_len,digest);
    const mcsm_deflate_known *known=NULL;
    for (size_t i=0;i<sizeof mcsm_deflate_pages/sizeof mcsm_deflate_pages[0];i++)
        if (src_len==mcsm_deflate_pages[i].len && !memcmp(digest,mcsm_deflate_pages[i].compressed,sizeof digest)) { known=&mcsm_deflate_pages[i]; break; }
#if defined(DM_MCSM_RESOURCE_RESULT_TEST)
    // Test-only fault injection for isolated-save experiments.
    static _Atomic int injected_failure;
    if (known==&mcsm_deflate_pages[0] && getenv("DM_MCSM_RESOURCE_RESULT_FAIL_TEST") && !atomic_exchange(&injected_failure,1)) {
        extern uint64_t g_t0_ns; extern uint64_t now_ns(void); extern uint32_t thr_cur_handle(void);
        LOG("MCSM injected page failure: [%.4fs] T=%x chunk=44 out=%p",(now_ns()-g_t0_ns)/1e9,thr_cur_handle(),dst);
        return 0;
    }
#endif
    const char *timing_flag = known ? getenv("DM_MCSM_TEXTURE_TIMING") : NULL;
    int timed = timing_flag && !strcmp(timing_flag, "1");
    uint64_t start = timed ? now_ns() : 0, gpu_ns = 0;
    const char *backend = timed && decode4_selected() ? "metal4" : "classic";
    id<MTLBuffer> gpu = gpu_decode(src, src_len, *out_size, timed ? &gpu_ns : NULL);
    uint64_t decoded = timed ? now_ns() : 0;
    int valid=gpu!=nil;
    if (valid && known) { CC_SHA256(gpu.contents,*out_size,digest); valid=!memcmp(digest,known->decoded,sizeof digest); }
    uint64_t verified = timed ? now_ns() : 0;
    if (!valid) {
        unsigned n=atomic_fetch_add(&gpu_fallbacks,1)+1;
        if (n<=4 || n%256==0) LOG("MCSM GPU inflate: CPU fallback %u, %u bytes",n,src_len);
        int result = guest_page(dst,out_size,src,src_len);
        if (timed) LOG("MCSM page timing: ns=%llu page=%u manifest_index=%u in_bytes=%u result=%s backend=%s decode_ns=%llu gpu_ns=%llu verify_ns=%llu copy_ns=0 fallback_ns=%llu",
            (unsigned long long)(start-g_t0_ns), known->block, (unsigned)(known-mcsm_deflate_pages), src_len,
            gpu ? "decoded_bytes_mismatch" : "decode_failed", backend, (unsigned long long)(decoded-start), (unsigned long long)gpu_ns,
            (unsigned long long)(verified-decoded), (unsigned long long)(now_ns()-verified));
        return result;
    }
    dm_guest_write_prepare(dst,*out_size); memcpy(dst,gpu.contents,*out_size);
    if (timed) LOG("MCSM page timing: ns=%llu page=%u manifest_index=%u in_bytes=%u result=gpu_decode backend=%s decode_ns=%llu gpu_ns=%llu verify_ns=%llu copy_ns=%llu fallback_ns=0",
        (unsigned long long)(start-g_t0_ns), known->block, (unsigned)(known-mcsm_deflate_pages), src_len, backend,
        (unsigned long long)(decoded-start), (unsigned long long)gpu_ns,
        (unsigned long long)(verified-decoded), (unsigned long long)(now_ns()-verified));
    if (!known) {
        static _Atomic unsigned other_hits;
        unsigned n=atomic_fetch_add(&other_hits,1)+1;
        if (n<=4 || n%256==0) LOG("MCSM GPU inflate: complete page outside texture allowlist %u",n);
        return 1;
    }
    for (const mcsm_deflate_known *page = known; page < mcsm_deflate_pages + sizeof mcsm_deflate_pages / sizeof *page; ++page)
        if (page->len == src_len && !memcmp(page->compressed, known->compressed, sizeof page->compressed) &&
            !memcmp(page->decoded, known->decoded, sizeof page->decoded))
            mcsm_page_publish(gpu, (unsigned)(page - mcsm_deflate_pages));
    { extern void dm_resource_track_range(const void *,size_t); dm_resource_track_range(dst,*out_size); }
    if (getenv("DM_MCSM_GPU_INFLATE_TRACE")) {
        extern uint64_t g_t0_ns; extern uint64_t now_ns(void); extern uint32_t thr_cur_handle(void);
        LOG("MCSM GPU inflate trace: [%.4fs] T=%x chunk=%u out=%p bytes=%u in=%p in_bytes=%u",
            (now_ns()-g_t0_ns)/1e9,thr_cur_handle(),known->block,dst,*out_size,src,src_len);
    }
    unsigned n=atomic_fetch_add(&gpu_hits,1)+1;
    if (n<=20 || n%256==0) LOG("MCSM GPU inflate: verified GPU page %u, %u → %u bytes",n,src_len,*out_size);
    return 1;
}
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_deflate_entry\n_dm_mcsm_deflate_entry:\n"
        "adrp x16, _dm_mcsm_deflate_page@PAGE\nadd x16, x16, _dm_mcsm_deflate_page@PAGEOFF\n"
        "b _dm_bigstack_enter\n");

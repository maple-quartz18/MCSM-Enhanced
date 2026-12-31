// Verify GPU page ownership independently of the lifetime of guest memory.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../../host/dm.h"
#include "../nvn/host_msl.h"
#include <assert.h>
#include <sys/mman.h>
#include <zlib.h>
#include "../tex/mcsm_direct_layout.h"
#include <string.h>

static NSString *shader_source;
module_t *module_of(const void *p) { (void)p; return NULL; }
uint64_t g_t0_ns; uint64_t now_ns(void) { return 0; } uint32_t thr_cur_handle(void) { return 0; }
void dm_thread_native_wait(int entering) { (void)entering; }
void dm_guest_write_prepare(void *p,size_t n) { (void)p;(void)n; }
void dm_resource_track_range(const void *p,size_t n) { (void)p;(void)n; }
__asm__(".text\n.globl _dm_bigstack_enter\n_dm_bigstack_enter:\nret\n");
id<MTLLibrary> host_msl_lib(id<MTLDevice> d,id<MTL4Compiler> c,const char *n,NSError **e) {
    (void)c;(void)n; return [d newLibraryWithSource:shader_source options:nil error:e];
}
int dm_mcsm_test_page_publish(unsigned,const uint8_t *);
unsigned dm_mcsm_test_page_count(void);
void dm_mcsm_test_page_clear(void);
void dm_mcsm_test_page_remove(unsigned);
void dm_mcsm_test_gather_gate_install(void);
int dm_mcsm_test_gather_gate_wait(void);
void dm_mcsm_test_gather_gate_continue(void);
void dm_mcsm_test_gather_gate_reset(void);
void *dm_mcsm_direct_texture(const uint8_t *,const uint8_t *,size_t);

void dm_mcsm_deflate_set_original(void *);
static unsigned cpu_calls;
static dispatch_semaphore_t fallback_started, resume_fallback;

// Stand in for the original guest page wrapper, using an independent decoder.
static int cpu_page(uint8_t *dst, const uint32_t *capacity, const uint8_t *src, uint32_t size) {
    if (++cpu_calls == 1 && fallback_started) {
        dispatch_semaphore_signal(fallback_started);
        assert(!dispatch_semaphore_wait(resume_fallback, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));
    }
    z_stream stream = {.next_in = (Bytef *)src, .avail_in = size,
                       .next_out = dst, .avail_out = *capacity};
    assert(inflateInit2(&stream, -15) == Z_OK);
    int status = inflate(&stream, Z_FINISH);
    inflateEnd(&stream);
    return status == Z_STREAM_END && stream.total_out == *capacity;
}

static void check_transfer(NSData *batch, NSData *texture, unsigned block, unsigned offset) {
    unsigned pages = ((unsigned)texture.length + offset + 65535) / 65536;
    uint64_t physical[pages+1];
    assert(batch.length > sizeof physical);
    memcpy(physical, batch.bytes, sizeof physical);
    const uint8_t *input = (const uint8_t *)batch.bytes + sizeof physical;
    size_t bytes = batch.length - sizeof physical;
    unsigned job = 0, other = 0;
    uint32_t size;
    unsetenv("DM_MCSM_TEXTURE_TRACE");
    unsetenv("DM_MCSM_GPU_INFLATE_TEST_FAIL");
    unsetenv("DM_MCSM_DIRECT_GPU_TEST_FAIL");
    dm_mcsm_deflate_set_original((void *)cpu_page);
    // Any access to the original guest pixels on the successful path faults.
    uint8_t *lock = mmap(NULL, texture.length, PROT_NONE, MAP_PRIVATE|MAP_ANON, -1, 0);
    assert(lock != MAP_FAILED);
    physical[1]++;
    assert(!dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    physical[1]--;
    assert(!dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset+1, physical, &size));
    assert(dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    assert(!dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    assert(size == bytes && !dm_mcsm_transfer_complete(&job, input, bytes-1));
    assert(!dm_mcsm_transfer_take(&other, 10, lock).buffer);
    assert(dm_mcsm_transfer_complete(&job, input, bytes));
    assert(!cpu_calls && !dm_mcsm_transfer_complete(&job, input, bytes));
    assert(!dm_mcsm_transfer_take(&job, 10, lock).buffer);
    assert(!dm_mcsm_transfer_take(&other, 11, lock).buffer);
    assert(!dm_mcsm_transfer_take(&other, 10, lock+1).buffer);
    dm_mcsm_payload taken = dm_mcsm_transfer_take(&other, 10, lock);
    assert(taken.buffer && !(taken.offset % 256));
    assert(!dm_mcsm_transfer_take(&other, 10, lock).buffer);
    dm_mcsm_transfer_end(&job);
    id<MTLBuffer> gpu = CFBridgingRelease(taken.buffer);
    assert(taken.offset + texture.length <= gpu.length);
    assert(taken.linear == (const uint8_t *)gpu.contents + taken.offset);
    assert(!memcmp(taken.linear, texture.bytes, texture.length));

    // A discarded completed job must leave no matching ticket behind.
    assert(dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    assert(dm_mcsm_transfer_complete(&job, input, bytes));
    dm_mcsm_transfer_end(&job);
    assert(!dm_mcsm_transfer_take(&other, 10, lock).buffer);

    // Reuse every guest identity while the preceding fallback is running.
    // The older completion must leave the new protected destination alone.
    setenv("DM_MCSM_DIRECT_GPU_TEST_FAIL", "1", 1);
    fallback_started = dispatch_semaphore_create(0);
    resume_fallback = dispatch_semaphore_create(0);
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    assert(dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    const void *old_job = &job;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        assert(!dm_mcsm_transfer_complete(old_job, input, bytes));
        dispatch_semaphore_signal(done);
    });
    assert(!dispatch_semaphore_wait(fallback_started, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));
    dm_mcsm_transfer_end(&job);
    assert(dm_mcsm_transfer_begin(&job, &other, 10, lock, block, offset, physical, &size));
    dispatch_semaphore_signal(resume_fallback);
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5*NSEC_PER_SEC)));
    fallback_started = resume_fallback = nil;

    assert(!mprotect(lock, texture.length, PROT_READ|PROT_WRITE));
    cpu_calls = 0;
    assert(dm_mcsm_transfer_complete(&job, input, bytes));
    assert(cpu_calls == pages && !memcmp(lock, texture.bytes, texture.length));
    assert(!dm_mcsm_transfer_take(&other, 10, lock).buffer);
    dm_mcsm_transfer_end(&job);
    unsetenv("DM_MCSM_DIRECT_GPU_TEST_FAIL");

    // Failure in the last compressed page must not publish a partial result.
    NSMutableData *bad = [batch mutableCopy];
    uint8_t *broken = (uint8_t *)bad.mutableBytes + sizeof physical;
    broken[physical[pages-1] - physical[0]] = 7;
    memset(lock, 0xa5, texture.length);
    assert(dm_mcsm_transfer_begin(&job, &other, 11, lock, block, offset, physical, &size));
    assert(!dm_mcsm_transfer_complete(&job, broken, bytes));
    assert(!dm_mcsm_transfer_take(&other, 11, lock).buffer);
    for (size_t i=0; i<texture.length; ++i) assert(lock[i] == 0xa5);
    dm_mcsm_transfer_end(&job);
    assert(!munmap(lock, texture.length));
    puts("Container transfer: protected lock, exact identity, retirement, reuse, CPU recovery and bad input passed");
}

int main(int argc,const char **argv) {
    @autoreleasepool {
        assert(argc==8);
        unsigned first_page=(unsigned)strtoul(argv[4],NULL,10);
        shader_source=[NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        NSData *raw=[NSData dataWithContentsOfFile:@(argv[2])], *texture=[NSData dataWithContentsOfFile:@(argv[3])];
        assert(shader_source && raw.length && texture.length);
        check_transfer([NSData dataWithContentsOfFile:@(argv[5])], texture,
                       (unsigned)strtoul(argv[6],NULL,10), (unsigned)strtoul(argv[7],NULL,10));
        if (texture.length != 1048576) return 0;
        // Replacing a chunk must find its existing slot even if an earlier
        // slot was vacated; otherwise the cache retains duplicate generations.
        assert(dm_mcsm_test_page_publish(first_page,raw.bytes));
        assert(dm_mcsm_test_page_publish(first_page+1,(const uint8_t *)raw.bytes+65536));
        dm_mcsm_test_page_remove(first_page);
        assert(dm_mcsm_test_page_publish(first_page+1,(const uint8_t *)raw.bytes+65536));
        assert(dm_mcsm_test_page_count()==1);
        dm_mcsm_test_page_clear();
        uint8_t *borrowed=malloc(raw.length), *guest=malloc(texture.length); assert(borrowed && guest);
        memcpy(borrowed,raw.bytes,raw.length); memcpy(guest,texture.bytes,texture.length);
        for(unsigned i=0;i<17;i++) assert(dm_mcsm_test_page_publish(first_page+i,borrowed+i*65536));
        assert(dm_mcsm_test_page_count()==17);
        // The GPU buffers must not borrow the source allocation. The pointer
        // passed below is only a guest address identity and is not dereferenced.
        memset(borrowed,0,raw.length); free(borrowed); uintptr_t dead=(uintptr_t)guest; free(guest);
        void *ptr=dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length); assert(ptr);
        id<MTLBuffer> result=CFBridgingRelease(ptr);
        assert(result.length==texture.length && !memcmp(result.contents,texture.bytes,texture.length));
        assert(dm_mcsm_test_page_count()==0);
        for(unsigned i=0;i<17;i++) assert(dm_mcsm_test_page_publish(first_page+i,(const uint8_t *)raw.bytes+i*65536));
        dm_mcsm_test_gather_gate_install();
        dispatch_semaphore_t done=dispatch_semaphore_create(0); __block id<MTLBuffer> concurrent=nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool { void *p=dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length); if(p) concurrent=CFBridgingRelease(p); }
            dispatch_semaphore_signal(done);
        });
        assert(dm_mcsm_test_gather_gate_wait());
        dm_mcsm_test_page_clear(); assert(dm_mcsm_test_page_count()==0);
        dm_mcsm_test_gather_gate_continue();
        assert(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
        dm_mcsm_test_gather_gate_reset();
        assert(concurrent && concurrent.length==texture.length && !memcmp(concurrent.contents,texture.bytes,texture.length));
        // A newer publication for the same chunk must survive completion of a
        // gather that captured an older generation of that chunk.
        for(unsigned i=0;i<17;i++) assert(dm_mcsm_test_page_publish(first_page+i,(const uint8_t *)raw.bytes+i*65536));
        dm_mcsm_test_gather_gate_install();
        dispatch_semaphore_t reloadDone=dispatch_semaphore_create(0); __block id<MTLBuffer> oldGather=nil;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
            @autoreleasepool { void *p=dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length); if(p) oldGather=CFBridgingRelease(p); }
            dispatch_semaphore_signal(reloadDone);
        });
        assert(dm_mcsm_test_gather_gate_wait());
        assert(dm_mcsm_test_page_publish(first_page,raw.bytes));
        dm_mcsm_test_gather_gate_continue();
        assert(!dispatch_semaphore_wait(reloadDone,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
        dm_mcsm_test_gather_gate_reset();
        assert(oldGather && !memcmp(oldGather.contents,texture.bytes,texture.length));
        assert(dm_mcsm_test_page_count()==1);
        dm_mcsm_test_page_clear();
        // The GPU upload batch must own and keep the staging source resident
        // even after the page cache and guest source are gone.
        id<MTLDevice> dev=MTLCreateSystemDefaultDevice(); NSError *error=nil;
        assert(dev && [dev supportsFamily:MTLGPUFamilyMetal4]);
        MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC3_RGBA width:1024 height:1024 mipmapped:NO];
        td.storageMode=MTLStorageModePrivate; td.usage=MTLTextureUsageShaderRead;
        id<MTLTexture> gpuTexture=[dev newTextureWithDescriptor:td];
        id<MTLBuffer> readback=[dev newBufferWithLength:texture.length options:MTLResourceStorageModeShared];
        MTLResidencySetDescriptor *rd=[MTLResidencySetDescriptor new]; rd.initialCapacity=3;
        id<MTLResidencySet> resident=[dev newResidencySetWithDescriptor:rd error:&error];
        id<MTL4CommandQueue> queue=[dev newMTL4CommandQueue]; id<MTL4CommandAllocator> allocator=[dev newCommandAllocator];
        id<MTL4CommandBuffer> cb=[dev newCommandBuffer]; id<MTLSharedEvent> doneGPU=[dev newSharedEvent];
        assert(gpuTexture && readback && resident && queue && allocator && cb && doneGPU);
        __attribute__((objc_precise_lifetime)) NSArray *lease=@[concurrent,gpuTexture,readback];
        for(id<MTLAllocation> allocation in lease) [resident addAllocation:allocation];
        [resident commit]; [resident requestResidency];
        [cb beginCommandBufferWithAllocator:allocator]; [cb useResidencySet:resident];
        id<MTL4ComputeCommandEncoder> encoder=[cb computeCommandEncoder]; assert(encoder);
        [encoder copyFromBuffer:concurrent sourceOffset:0 sourceBytesPerRow:4096 sourceBytesPerImage:texture.length
                   sourceSize:MTLSizeMake(1024,1024,1) toTexture:gpuTexture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        [encoder barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
        [encoder copyFromTexture:gpuTexture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(1024,1024,1)
                       toBuffer:readback destinationOffset:0 destinationBytesPerRow:4096 destinationBytesPerImage:texture.length];
        [encoder endEncoding]; [cb endCommandBuffer];
        id<MTL4CommandBuffer> commands[]={cb}; [queue commit:commands count:1]; [queue signalEvent:doneGPU value:1];
        concurrent=nil; assert([doneGPU waitUntilSignaledValue:1 timeoutMS:10000]);
        assert(!memcmp(readback.contents,texture.bytes,texture.length)); [resident endResidency]; (void)lease;
        for(unsigned i=0;i<16;i++) assert(dm_mcsm_test_page_publish(first_page+i,(const uint8_t *)raw.bytes+i*65536));
        assert(!dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length));
        dm_mcsm_test_page_clear();
        uint8_t *changed=malloc(65536); assert(changed);
        for(unsigned i=0;i<17;i++) {
            const uint8_t *page=(const uint8_t *)raw.bytes+i*65536;
            if(i==0) {memcpy(changed,page,65536);changed[65535]^=1;page=changed;}
            assert(dm_mcsm_test_page_publish(first_page+i,page));
        }
        assert(!dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length));
        dm_mcsm_test_page_clear(); free(changed);
        puts("GPU page ownership: source freed, concurrent cache clear, Metal 4 upload/readback, missing/stale pages and retirement passed");
    }
}

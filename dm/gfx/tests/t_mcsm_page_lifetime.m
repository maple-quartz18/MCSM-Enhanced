// Verify GPU page ownership independently of the lifetime of guest memory.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include "../../host/dm.h"
#include "../nvn/host_msl.h"
#include <assert.h>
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
void dm_mcsm_test_gather_gate_install(void);
int dm_mcsm_test_gather_gate_wait(void);
void dm_mcsm_test_gather_gate_continue(void);
void dm_mcsm_test_gather_gate_reset(void);
void *dm_mcsm_direct_texture(const uint8_t *,const uint8_t *,size_t);

int main(int argc,const char **argv) {
    @autoreleasepool {
        assert(argc==4);
        shader_source=[NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        NSData *raw=[NSData dataWithContentsOfFile:@(argv[2])], *texture=[NSData dataWithContentsOfFile:@(argv[3])];
        assert(shader_source && raw.length==17*65536 && texture.length==1048576);
        uint8_t *borrowed=malloc(raw.length), *guest=malloc(texture.length); assert(borrowed && guest);
        memcpy(borrowed,raw.bytes,raw.length); memcpy(guest,texture.bytes,texture.length);
        for(unsigned i=0;i<17;i++) assert(dm_mcsm_test_page_publish(i,borrowed+i*65536));
        assert(dm_mcsm_test_page_count()==17);
        // The GPU buffers must not borrow the source allocation. The pointer
        // passed below is only a guest address identity and is not dereferenced.
        memset(borrowed,0,raw.length); free(borrowed); uintptr_t dead=(uintptr_t)guest; free(guest);
        void *ptr=dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length); assert(ptr);
        id<MTLBuffer> result=CFBridgingRelease(ptr);
        assert(result.length==texture.length && !memcmp(result.contents,texture.bytes,texture.length));
        assert(dm_mcsm_test_page_count()==0);
        for(unsigned i=0;i<17;i++) assert(dm_mcsm_test_page_publish(i,(const uint8_t *)raw.bytes+i*65536));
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
        for(unsigned i=0;i<16;i++) assert(dm_mcsm_test_page_publish(i,(const uint8_t *)raw.bytes+i*65536));
        assert(!dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length));
        dm_mcsm_test_page_clear();
        uint8_t *changed=malloc(65536); assert(changed);
        for(unsigned i=0;i<17;i++) {
            const uint8_t *page=(const uint8_t *)raw.bytes+i*65536;
            if(i==0) {memcpy(changed,page,65536);changed[64218]^=1;page=changed;}
            assert(dm_mcsm_test_page_publish(i,page));
        }
        assert(!dm_mcsm_direct_texture((const uint8_t *)dead,texture.bytes,texture.length));
        dm_mcsm_test_page_clear(); free(changed);
        puts("GPU page ownership: source freed, concurrent cache clear, Metal 4 upload/readback, missing/stale pages and retirement passed");
    }
}

// Decode a locally supplied DEFLATE page and blit verified BC1 subresources.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include "../../host/dm.h"
#include "../nvn/host_msl.h"
#include "../tex/mcsm_direct_layout.h"

static NSString *shader_source;
module_t *module_of(const void *p) { (void)p; return NULL; }
uint64_t g_t0_ns;
uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC); }
uint32_t thr_cur_handle(void) { return 0; }
void dm_thread_native_wait(int entering) { (void)entering; }
void dm_guest_write_prepare(void *p, size_t n) { (void)p; (void)n; }
void dm_resource_track_range(const void *p, size_t n) { (void)p; (void)n; }
__asm__(".text\n.globl _dm_bigstack_enter\n_dm_bigstack_enter:\nret\n");
id<MTLLibrary> host_msl_lib(id<MTLDevice> device, id<MTL4Compiler> compiler, const char *name, NSError **error) {
    (void)compiler; (void)name;
    return [device newLibraryWithSource:shader_source options:nil error:error];
}
int dm_mcsm_deflate_prepare(void);
void dm_mcsm_deflate_set_original(void *);
int dm_mcsm_deflate_page(uint8_t *, const uint32_t *, const uint8_t *, uint32_t);
static int unexpected_cpu(uint8_t *dst, const uint32_t *size, const uint8_t *src, uint32_t bytes) {
    (void)dst; (void)size; (void)src; (void)bytes;
    return 0;
}
int dm_mcsm_single_bc1_candidate(unsigned, unsigned);
void *dm_mcsm_single_bc1_gather(const uint8_t *, size_t, unsigned, unsigned);

static void verify_bc1_blit(id<MTLDevice> device, id<MTLBuffer> upload,
                            NSData *expected, unsigned width, unsigned height) {
    size_t pitch = ((size_t)width + 3) / 4 * 8;
    size_t bytes = pitch * (((size_t)height + 3) / 4);
    assert(expected.length == bytes && upload.length == bytes);
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC1_RGBA
        width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [device newTextureWithDescriptor:desc];
    id<MTLBuffer> readback = [device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    id<MTLCommandQueue> queue = [device newCommandQueue];
    id<MTLCommandBuffer> cb = [queue commandBuffer];
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    assert(texture && readback && blit);
    MTLSize size = MTLSizeMake(width, height, 1);
    MTLOrigin origin = MTLOriginMake(0, 0, 0);
    [blit copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:bytes
               sourceSize:size toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                 toBuffer:readback destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:bytes];
    [blit endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    assert(cb.status == MTLCommandBufferStatusCompleted && !memcmp(expected.bytes, readback.contents, bytes));
}

static void verify_single(id<MTLDevice> device, NSData *packed, NSData *expected,
                          uint32_t offset, unsigned width, unsigned height) {
    const uint32_t page_size = 65536;
    size_t pitch = ((size_t)width + 3) / 4 * 8;
    size_t rows = ((size_t)height + 3) / 4;
    size_t bytes = pitch * rows;
    assert(expected.length == bytes && offset <= page_size && bytes <= page_size - offset);
    uint8_t *page = malloc(page_size);
    assert(page && dm_mcsm_single_bc1_candidate(width, height));
    assert(!dm_mcsm_single_bc1_gather(expected.bytes, bytes, width, height));
    assert(dm_mcsm_deflate_page(page, &page_size, packed.bytes, (uint32_t)packed.length));
    assert(!memcmp(page + offset, expected.bytes, bytes));
    page[offset] ^= 1;
    assert(!dm_mcsm_single_bc1_gather(page + offset, bytes, width, height));
    page[offset] ^= 1;
    assert(!dm_mcsm_single_bc1_gather(page + offset, bytes, width + 4, height));
    setenv("DM_MCSM_DIRECT_GPU_TEST_FAIL", "1", 1);
    assert(!dm_mcsm_single_bc1_gather(page + offset, bytes, width, height));
    unsetenv("DM_MCSM_DIRECT_GPU_TEST_FAIL");
    id<MTLBuffer> upload = CFBridgingRelease(dm_mcsm_single_bc1_gather(page + offset, bytes, width, height));
    assert(upload);
    assert(!dm_mcsm_single_bc1_gather(page + offset, bytes, width, height));
    free(page);
    verify_bc1_blit(device, upload, expected, width, height);
    printf("Single-level BC1 GPU decode and Metal upload: %ux%u, %zu bytes match\n", width, height, bytes);
}

#if defined(DM_MCSM_PAGE_CACHE_TEST)
#include <mcsm_deflate_allowlist.h>
int dm_mcsm_test_page_publish(unsigned, const uint8_t *);
unsigned dm_mcsm_test_page_count(void);
void dm_mcsm_test_page_clear(void);

void dm_mcsm_test_gather_gate_install(void);
int dm_mcsm_test_gather_gate_wait(void);
void dm_mcsm_test_gather_gate_continue(void);
void dm_mcsm_test_gather_gate_reset(void);

static void verify_torch_event(id<MTLDevice> dev, NSData *packed, NSData *expected, BOOL forced) {
    const uint32_t page_size = 65536;
    const unsigned width = 168, height = 52;
    const size_t pitch = width / 4 * 8, len = pitch * (height / 4);
    uint8_t *page = malloc(page_size);
    assert(page && expected.length == len);
    dm_mcsm_test_page_clear();
    assert(dm_mcsm_deflate_page(page, &page_size, packed.bytes, (uint32_t)packed.length));
    free(page);
    if (forced) setenv("DM_MCSM_ASYNC_GATHER_TEST_FAIL", "1", 1);
    dm_mcsm_test_gather_gate_install();
    dm_mcsm_async_upload upload = dm_mcsm_torch_gather_async(expected.bytes, len, width, height, forced ? 2 : 1);
    id<MTLBuffer> source = CFBridgingRelease(upload.buffer);
    id<MTLSharedEvent> ready = CFBridgingRelease(upload.ready_event);
    assert(source && ready && dm_mcsm_test_gather_gate_wait());
    assert(ready.signaledValue == 0);
    dm_mcsm_async_upload busy = dm_mcsm_torch_gather_async(expected.bytes, len, width, height, 3);
    assert(!busy.buffer && !busy.ready_event);

    id<MTL4CommandQueue> queue = [dev newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [dev newCommandAllocator];
    id<MTL4CommandBuffer> command = [dev newCommandBuffer];
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC1_RGBA
        width:width height:height mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    id<MTLTexture> texture = [dev newTextureWithDescriptor:desc];
    id<MTLBuffer> readback = [dev newBufferWithLength:len options:MTLResourceStorageModeShared];
    MTLResidencySetDescriptor *res_desc = [MTLResidencySetDescriptor new];
    id<MTLResidencySet> residency = [dev newResidencySetWithDescriptor:res_desc error:nil];
    assert(queue && allocator && command && texture && readback && residency);
    [residency addAllocation:source];
    [residency addAllocation:texture];
    [residency addAllocation:readback];
    [residency commit];
    [command beginCommandBufferWithAllocator:allocator];
    [command useResidencySet:residency];
    id<MTL4ComputeCommandEncoder> blit = [command computeCommandEncoder];
    assert(blit);
    MTLSize size = MTLSizeMake(width,height,1);
    MTLOrigin origin = MTLOriginMake(0,0,0);
    [blit copyFromBuffer:source sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:len
               sourceSize:size toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
    [blit barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit visibilityOptions:MTL4VisibilityOptionDevice];
    [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                 toBuffer:readback destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:len];
    [blit endEncoding];
    [command endCommandBuffer];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block BOOL ok = NO;
    MTL4CommitOptions *options = [MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        ok = feedback.error == nil;
        dispatch_semaphore_signal(done);
    }];
    [queue waitForEvent:ready value:1];
    [queue commit:&command count:1 options:options];
    assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_MSEC * 10)) != 0);
    dm_mcsm_test_gather_gate_continue();
    assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC * 5)));
    assert(ok && !memcmp(expected.bytes, readback.contents, len));
    dm_mcsm_test_gather_gate_reset();
    unsetenv("DM_MCSM_ASYNC_GATHER_TEST_FAIL");
    printf("Async Metal 4 torch: %s held until event and matched %zu bytes\n", forced ? "CPU recovery" : "GPU gather", len);
}

static void decode_candidate_page(NSString *path) {
    const uint32_t size = 65536;
    NSData *packed = [NSData dataWithContentsOfFile:path];
    uint8_t *guest = malloc(size);
    assert(guest && packed.length && dm_mcsm_deflate_page(guest, &size, packed.bytes, (uint32_t)packed.length));
    free(guest);
}

static id<MTLBuffer> gather_candidate_timed(NSDictionary *row, NSData *expected, dm_mcsm_texture_timing *timing) {
    return CFBridgingRelease(dm_mcsm_single_bc1_gather_timed(expected.bytes, expected.length,
        [row[@"width"] unsignedIntValue], [row[@"height"] unsignedIntValue], timing));
}

static id<MTLBuffer> gather_candidate(NSDictionary *row, NSData *expected) {
    return gather_candidate_timed(row, expected, NULL);
}

static void blit_candidate(id<MTLDevice> dev, NSDictionary *row, id<MTLBuffer> upload, NSData *expected) {
    verify_bc1_blit(dev, upload, expected, [row[@"width"] unsignedIntValue], [row[@"height"] unsignedIntValue]);
}

static void verify_candidate_suite(id<MTLDevice> dev, NSString *path) {
    NSArray<NSDictionary *> *rows = [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:path]
                                                                      options:0 error:nil];
    assert(rows.count == 6);
    NSMutableOrderedSet<NSString *> *uniquePages = [NSMutableOrderedSet orderedSet];
    for (NSDictionary *row in rows) {
        NSArray<NSString *> *pages = row[@"pages"];
        NSData *expected = [NSData dataWithContentsOfFile:row[@"expected"]];
        assert(expected.length && pages.count);
        [uniquePages addObjectsFromArray:pages];
        // Leave out each required page in turn, including an interior page.
        for (NSUInteger missing = 0; missing < pages.count; ++missing) {
            dm_mcsm_test_page_clear();
            for (NSUInteger i = 0; i < pages.count; ++i)
                if (i != missing) decode_candidate_page(pages[i]);
            unsigned cached = dm_mcsm_test_page_count();
            dm_mcsm_texture_timing probe = {0};
            assert(!gather_candidate_timed(row, expected, &probe));
            assert(!strcmp(probe.result, "cache_miss") && probe.pages_needed == pages.count &&
                   probe.pages_reused == missing);
            assert(dm_mcsm_test_page_count() == cached);
            id<MTLBuffer> fallback = [dev newBufferWithBytes:expected.bytes length:expected.length
                                                    options:MTLResourceStorageModeShared];
            blit_candidate(dev, row, fallback, expected);
        }
        dm_mcsm_test_page_clear();
        for (NSString *page in pages) decode_candidate_page(page);
        unsigned cached = dm_mcsm_test_page_count();
        const char *name = [row[@"name"] UTF8String];
        unsigned layout = 0;
        while (layout < sizeof texture_layouts / sizeof texture_layouts[0] &&
               strcmp(texture_layouts[layout].name, name)) ++layout;
        assert(layout < sizeof texture_layouts / sizeof texture_layouts[0]);
        uint8_t *stale = calloc(65536, 1);
        assert(stale && dm_mcsm_test_page_publish(texture_layouts[layout].first_page, stale));
        free(stale);
        dm_mcsm_texture_timing probe = {0};
        assert(!gather_candidate_timed(row, expected, &probe));
        assert(!strcmp(probe.result, "cache_bytes_mismatch"));
        assert(dm_mcsm_test_page_count() == cached);
        decode_candidate_page(pages.firstObject);
        assert(dm_mcsm_test_page_count() == cached);

        NSMutableData *changed = [expected mutableCopy];
        ((uint8_t *)changed.mutableBytes)[changed.length - 1] ^= 1;
        probe = (dm_mcsm_texture_timing){0};
        assert(!gather_candidate_timed(row, changed, &probe));
        assert(!strcmp(probe.result, "manifest_mismatch"));
        setenv("DM_MCSM_DIRECT_GPU_TEST_FAIL", "1", 1);
        probe = (dm_mcsm_texture_timing){0};
        assert(!gather_candidate_timed(row, expected, &probe));
        assert(!strcmp(probe.result, "forced_failure"));
        unsetenv("DM_MCSM_DIRECT_GPU_TEST_FAIL");
        assert(dm_mcsm_test_page_count() == cached);
        probe = (dm_mcsm_texture_timing){0};
        blit_candidate(dev, row, gather_candidate_timed(row, expected, &probe), expected);
        assert(!strcmp(probe.result, "gpu_staging") && probe.pages_needed == pages.count &&
               probe.pages_reused == pages.count && probe.encode_ns > 0 && probe.wait_ns > 0);
        assert(!gather_candidate(row, expected));
        // Republish after retirement and check that the new entry works.
        for (NSString *page in pages) decode_candidate_page(page);
        blit_candidate(dev, row, gather_candidate(row, expected), expected);
        printf("%s: %lu pages, %lu bytes; missing-page fallback, replacement, and retry passed\n",
               [row[@"name"] UTF8String], (unsigned long)pages.count, (unsigned long)expected.length);
    }
    dm_mcsm_test_page_clear();
    for (NSString *page in uniquePages) decode_candidate_page(page);
    // The suite visits tree G before tree H. Page 4030 is decoded just
    // once and is still available for H after G retires its cache entry.
    for (NSDictionary *row in rows) {
        NSData *expected = [NSData dataWithContentsOfFile:row[@"expected"]];
        blit_candidate(dev, row, gather_candidate(row, expected), expected);
    }
    assert(dm_mcsm_test_page_count() == 0);
    printf("Shared-page batch: %lu physical pages decoded once for %lu uploads\n",
           (unsigned long)uniquePages.count, (unsigned long)rows.count);
}
#endif

int main(int argc, const char **argv) {
    @autoreleasepool {
#if defined(DM_MCSM_PAGE_CACHE_TEST)
        if (argc == 4 && !strcmp(argv[2], "--candidate-suite")) {
            shader_source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
            assert(shader_source && dm_mcsm_deflate_prepare());
            dm_mcsm_deflate_set_original((void *)unexpected_cpu);
            verify_candidate_suite(MTLCreateSystemDefaultDevice(), @(argv[3]));
            return 0;
        }
#endif
        if (argc != 7 && argc != 9) return 2;
        shader_source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        NSData *packed = [NSData dataWithContentsOfFile:@(argv[2])];
        NSData *expected = [NSData dataWithContentsOfFile:@(argv[3])];
        uint32_t offset = (uint32_t)strtoul(argv[4], NULL, 10);
        assert(shader_source && packed.length && expected.length && expected.length <= 65536 && offset <= 65536 - expected.length);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        assert(dm_mcsm_deflate_prepare());
        dm_mcsm_deflate_set_original((void *)unexpected_cpu);
        if (argc == 9) {
#if defined(DM_MCSM_PAGE_CACHE_TEST)
            if (getenv("DM_MCSM_ASYNC_GATHER")) {
                verify_torch_event(dev, packed, expected, NO);
                verify_torch_event(dev, packed, expected, YES);
                return 0;
            }
#endif
            verify_single(dev, packed, expected, offset, (unsigned)strtoul(argv[7], NULL, 10), (unsigned)strtoul(argv[8], NULL, 10));
            return 0;
        }
        assert(expected.length == 2728);
        const unsigned block = (unsigned)strtoul(argv[5], NULL, 10);
        const uint64_t physical = strtoull(argv[6], NULL, 10);
        const uint64_t bounds[] = {physical, physical + packed.length};
        unsigned job = 0, tex_id = 0;
        uint32_t length = 0;
        uint8_t *guest_output = mmap(NULL, 4096, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0);
        assert(guest_output != MAP_FAILED && dm_mcsm_chapter_range(block, offset, NULL, NULL, NULL));
        assert(dm_mcsm_transfer_begin(&job, &tex_id, 1, guest_output, block, offset, bounds, &length));
        assert(length == packed.length && !dm_mcsm_chapter_read_output(&job));
        assert(dm_mcsm_transfer_complete(&job, packed.bytes, length));
        assert(!memcmp(dm_mcsm_chapter_read_output(&job), expected.bytes, expected.length));
        dm_mcsm_transfer_end(&job);
        assert(!dm_mcsm_chapter_read_output(&job) && !munmap(guest_output, 4096));
        const uint32_t page_size = 65536;
        uint8_t *page = malloc(page_size);
        assert(page && dm_mcsm_deflate_page(page, &page_size, packed.bytes, (uint32_t)packed.length));
        const uint8_t *pixels[MCSM_CHAPTER_MIPS];
        for (int mip = MCSM_CHAPTER_MIPS-1; mip >= 0; --mip) {
            unsigned width = 64u >> mip;
            pixels[mip] = page + offset;
            offset += width*width/2;
        }
        unsigned texture_id = 0;
        uint8_t scratch[2048];
        memset(scratch, 0xa5, sizeof scratch);
        for (unsigned mip = 0; mip < MCSM_CHAPTER_MIPS; ++mip) {
            unsigned width = 64u >> mip;
            size_t bytes = width*width/2;
            assert(dm_mcsm_chapter_offer(&texture_id, 1, mip, scratch, pixels[mip], bytes));
            assert(!dm_mcsm_chapter_take(&texture_id, 2, mip, scratch).buffer);
            assert(!dm_mcsm_chapter_take(&texture_id, 1, (mip+1)%MCSM_CHAPTER_MIPS, scratch).buffer);
            dm_mcsm_payload offer = dm_mcsm_chapter_take(&texture_id, 1, mip, scratch);
            assert(offer.buffer && !memcmp(offer.linear, pixels[mip], bytes));
            for (size_t j=0; j<bytes; ++j) assert(scratch[j] == 0xa5);
            CFRelease(offer.buffer);
            assert(!dm_mcsm_chapter_take(&texture_id, 1, mip, scratch).buffer);
        }
        // A newly initialized texture may reuse both the object address and
        // the scratch lock. Only the new initialization serial can claim it.
        assert(dm_mcsm_deflate_page(page, &page_size, packed.bytes, (uint32_t)packed.length));
        assert(dm_mcsm_chapter_offer(&texture_id, 2, 0, scratch, pixels[0], 2048));
        assert(!dm_mcsm_chapter_take(&texture_id, 1, 0, scratch).buffer);
        dm_mcsm_payload reloaded = dm_mcsm_chapter_take(&texture_id, 2, 0, scratch);
        assert(reloaded.buffer && !memcmp(reloaded.linear, pixels[0], 2048));
        CFRelease(reloaded.buffer);
        id<MTLBuffer> upload = CFBridgingRelease(dm_mcsm_chapter_mips(pixels));
        assert(upload);
        ((uint8_t *)pixels[2])[0] ^= 1;
        assert(!dm_mcsm_chapter_mips(pixels));
        ((uint8_t *)pixels[2])[0] ^= 1;
        setenv("DM_MCSM_DIRECT_GPU_TEST_FAIL","1",1);
        assert(!dm_mcsm_chapter_mips(pixels));
        unsetenv("DM_MCSM_DIRECT_GPU_TEST_FAIL");
        free(page);
        id<MTLBuffer> readback = [dev newBufferWithLength:5*4096 options:MTLResourceStorageModeShared];
        MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC1_RGBA width:64 height:64 mipmapped:YES];
        desc.mipmapLevelCount = 5;
        desc.storageMode = MTLStorageModePrivate;
        id<MTLTexture> tex = [dev newTextureWithDescriptor:desc];
        id<MTLCommandQueue> queue = [dev newCommandQueue];
        assert(tex && readback && queue);
        id<MTLCommandBuffer> cb = [queue commandBuffer];
        id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
        for (unsigned mip = 0; mip < 5; ++mip) {
            unsigned w = 64u >> mip;
            [blit copyFromBuffer:upload sourceOffset:mip*4096 sourceBytesPerRow:256 sourceBytesPerImage:256*(w/4)
                      sourceSize:MTLSizeMake(w,w,1) toTexture:tex destinationSlice:0 destinationLevel:mip destinationOrigin:MTLOriginMake(0,0,0)];
            [blit copyFromTexture:tex sourceSlice:0 sourceLevel:mip sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(w,w,1) toBuffer:readback destinationOffset:mip*4096
           destinationBytesPerRow:256 destinationBytesPerImage:256*(w/4)];
        }
        [blit endEncoding]; [cb commit]; [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        const uint8_t *want = expected.bytes, *got = readback.contents;
        for (int mip = 4; mip >= 0; --mip) {
            unsigned w = 64u >> mip;
            for (unsigned y = 0; y < w/4; ++y) {
                assert(!memcmp(want, got + mip*4096 + y*256, w*2));
                want += w*2;
            }
        }
        puts("Chapter BC1 GPU decode and Metal upload: five mip levels match");
    }
}

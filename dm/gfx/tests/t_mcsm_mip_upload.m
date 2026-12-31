// Decode a locally supplied DEFLATE page and blit verified BC1 subresources.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <assert.h>
#include <string.h>
#include <sys/mman.h>
#include "../../host/dm.h"
#include "../nvn/host_msl.h"
#include "../tex/mcsm_direct_layout.h"

static NSString *shader_source;
module_t *module_of(const void *p) { (void)p; return NULL; }
uint64_t g_t0_ns;
uint64_t now_ns(void) { return 0; }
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
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 7) return 2;
        shader_source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:nil];
        NSData *packed = [NSData dataWithContentsOfFile:@(argv[2])];
        NSData *expected = [NSData dataWithContentsOfFile:@(argv[3])];
        uint32_t offset = (uint32_t)strtoul(argv[4], NULL, 10);
        assert(shader_source && packed.length && expected.length == 2728 && offset <= 65536-expected.length);
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        assert(dm_mcsm_deflate_prepare());
        dm_mcsm_deflate_set_original((void *)unexpected_cpu);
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

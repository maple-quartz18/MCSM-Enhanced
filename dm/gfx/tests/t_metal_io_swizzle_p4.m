// Synthetic NVN block-linear bytes loaded by Metal I/O into a private buffer.
// A Metal 4 queue waits for I/O, deswizzles on the GPU, and reads back the result.
#import <Metal/Metal.h>
#include <assert.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include "../nvn/include/nvn.h"
#include "../nvn/nvn_tex.h"
#include "../tex/nvn_deswizzle.h"
#include "../tex/nvn_deswizzle_gpu.h"

static void run_case(id<MTLDevice> device, uint32_t format, const char *name) {
    nvn_texdesc desc = {1, format, 0, 0, 64, 64, 1, 1, 0};
    nvn_texlayout layout;
    nvn_tex_layout(&desc, &layout);
    uint32_t rowBytes, rows, slices, bpb;
    uint64_t base;
    unsigned tileHeight, tileDepth;
    assert(!nvn_deswizzle_geom(&desc, 0, 0, &rowBytes, &rows, &slices, &base, &tileHeight, &tileDepth, &bpb));
    assert(slices == 1 && layout.size > 0);
    size_t linearSize = (size_t)rowBytes * rows;
    unsigned char *linear = malloc(linearSize);
    unsigned char *swizzled = calloc(1, layout.size);
    assert(linear && swizzled);
    for (size_t i = 0; i < linearSize; i++) linear[i] = (unsigned char)((i * 37) ^ (i >> 4) ^ 0xa5);
    assert(!nvn_swizzle(&desc, 0, 0, linear, rowBytes, swizzled));
    // The synthetic input must exercise a real layout transform.
    assert(layout.size >= linearSize && memcmp(swizzled, linear, linearSize) != 0);

    char path[] = "/tmp/mcsm-io-p4-swizzle.XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    size_t written = 0;
    while (written < layout.size) {
        ssize_t n = pwrite(fd, swizzled + written, layout.size - written, 4096 + (off_t)written);
        assert(n > 0);
        written += (size_t)n;
    }
    assert(fsync(fd) == 0);
    NSError *error = nil;
    NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
    id<MTLIOFileHandle> file = [device newIOFileHandleWithURL:url error:&error];
    MTLIOCommandQueueDescriptor *ioDesc = [MTLIOCommandQueueDescriptor new];
    ioDesc.type = MTLIOCommandQueueTypeConcurrent;
    id<MTLIOCommandQueue> ioQueue = [device newIOCommandQueueWithDescriptor:ioDesc error:&error];
    id<MTLIOCommandBuffer> io = [ioQueue commandBuffer];
    id<MTLBuffer> src = [device newBufferWithLength:layout.size options:MTLResourceStorageModePrivate];
    id<MTLBuffer> dst = [device newBufferWithLength:linearSize options:MTLResourceStorageModeShared];
    id<MTLBuffer> params = [device newBufferWithLength:128 options:MTLResourceStorageModeShared];
    MTL4ArgumentTableDescriptor *tableDesc = [MTL4ArgumentTableDescriptor new];
    tableDesc.maxBufferBindCount = 8;
    id<MTL4ArgumentTable> table = [device newArgumentTableWithDescriptor:tableDesc error:&error];
    id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
    id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
    id<MTL4CommandBuffer> gpu = [device newCommandBuffer];
    id<MTLSharedEvent> ready = [device newSharedEvent], done = [device newSharedEvent];
    MTLResidencySetDescriptor *resDesc = [MTLResidencySetDescriptor new];
    resDesc.initialCapacity = 3;
    id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:resDesc error:&error];
    assert(file && ioQueue && io && src && dst && params && table && queue && allocator && gpu && ready && done && residency);
    [residency addAllocation:src];
    [residency addAllocation:dst];
    [residency addAllocation:params];
    [residency commit];
    [residency requestResidency];

    __block atomic_int ioFailed;
    atomic_init(&ioFailed, 0);
    [io loadBuffer:src offset:0 size:layout.size sourceHandle:file sourceHandleOffset:4096];
    [io addBarrier];
    [io signalEvent:ready value:1];
    [io addCompletedHandler:^(id<MTLIOCommandBuffer> result) {
        if (result.status != MTLIOStatusComplete) {
            atomic_store(&ioFailed, 1);
            ready.signaledValue = 1;
        }
    }];

    [gpu beginCommandBufferWithAllocator:allocator];
    [gpu useResidencySet:residency];
    id<MTL4ComputeCommandEncoder> encoder = [gpu computeCommandEncoder];
    assert(encoder);
    assert(!nvn_deswz_gpu_encode_m4(encoder, table, params, 0, src, 0, 0, 0, &desc, 0, 0, dst, 0, rowBytes));
    [encoder endEncoding];
    [gpu endCommandBuffer];
    [queue waitForEvent:ready value:1];
    id<MTL4CommandBuffer> commands[] = {gpu};
    [queue commit:commands count:1];
    [queue signalEvent:done value:1];
    [io commit];

    assert([done waitUntilSignaledValue:1 timeoutMS:10000]);
    [io waitUntilCompleted];
    assert(!atomic_load(&ioFailed) && io.status == MTLIOStatusComplete);
    assert(!memcmp(dst.contents, linear, linearSize));
    printf("%s: %zu block-linear bytes → %zu linear bytes, byte-identical\n", name, (size_t)layout.size, linearSize);
    [residency endResidency];
    close(fd);
    unlink(path);
    free(swizzled);
    free(linear);
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device && [device supportsFamily:MTLGPUFamilyMetal4]);
        assert(!nvn_deswz_gpu_init(device));
        run_case(device, NVN_FORMAT_RGBA8, "RGBA8");
        run_case(device, NVN_FORMAT_RGBA_DXT5, "BC3");
        puts("Metal I/O to Metal 4 GPU deswizzle passed");
    }
    return 0;
}

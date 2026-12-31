// A synthetic linear asset loaded into a private texture and buffer by Metal I/O,
// then consumed on a Metal 4 queue after a GPU-side shared-event wait.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <assert.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { Width = 64, Height = 64, RowBytes = Width * 4,
       AssetBytes = RowBytes * Height, TextureOffset = 4096,
       BufferOffset = TextureOffset + AssetBytes + 4096 };

static int write_all(int fd, const unsigned char *bytes, size_t size, off_t offset) {
    size_t n = 0;
    while (n < size) {
        ssize_t count = pwrite(fd, bytes + n, size - n, offset + (off_t)n);
        if (count <= 0) return 0;
        n += (size_t)count;
    }
    return 1;
}

int main(void) {
    @autoreleasepool {
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        assert(device && [device supportsFamily:MTLGPUFamilyMetal4]);
        char path[] = "/tmp/mcsm-io-p4.XXXXXX";
        int fd = mkstemp(path);
        assert(fd >= 0);
        unsigned char textureBytes[AssetBytes], bufferBytes[AssetBytes];
        for (size_t i = 0; i < AssetBytes; i++) {
            textureBytes[i] = (unsigned char)((i * 31) ^ (i >> 5));
            bufferBytes[i] = (unsigned char)((i * 17 + 97) ^ (i >> 7));
        }
        assert(write_all(fd, textureBytes, sizeof textureBytes, TextureOffset));
        assert(write_all(fd, bufferBytes, sizeof bufferBytes, BufferOffset));
        assert(fsync(fd) == 0);

        NSError *error = nil;
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        id<MTLIOFileHandle> file = [device newIOFileHandleWithURL:url error:&error];
        assert(file);
        MTLIOCommandQueueDescriptor *ioDesc = [MTLIOCommandQueueDescriptor new];
        ioDesc.type = MTLIOCommandQueueTypeConcurrent;
        id<MTLIOCommandQueue> ioQueue = [device newIOCommandQueueWithDescriptor:ioDesc error:&error];
        assert(ioQueue);

        MTLTextureDescriptor *textureDesc =
            [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                               width:Width height:Height mipmapped:NO];
        textureDesc.storageMode = MTLStorageModePrivate;
        textureDesc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        id<MTLTexture> texture = [device newTextureWithDescriptor:textureDesc];
        id<MTLBuffer> privateBuffer = [device newBufferWithLength:AssetBytes options:MTLResourceStorageModePrivate];
        id<MTLBuffer> readback = [device newBufferWithLength:2 * AssetBytes options:MTLResourceStorageModeShared];
        assert(texture && privateBuffer && readback);

        MTLResidencySetDescriptor *resDesc = [MTLResidencySetDescriptor new];
        resDesc.initialCapacity = 3;
        id<MTLResidencySet> residency = [device newResidencySetWithDescriptor:resDesc error:&error];
        assert(residency);
        [residency addAllocation:texture];
        [residency addAllocation:privateBuffer];
        [residency addAllocation:readback];
        [residency commit];
        [residency requestResidency];

        id<MTLSharedEvent> ioReady = [device newSharedEvent];
        id<MTLSharedEvent> gpuDone = [device newSharedEvent];
        id<MTL4CommandQueue> queue = [device newMTL4CommandQueue];
        id<MTL4CommandAllocator> allocator = [device newCommandAllocator];
        id<MTL4CommandBuffer> gpu = [device newCommandBuffer];
        id<MTLIOCommandBuffer> io = [ioQueue commandBuffer];
        assert(ioReady && gpuDone && queue && allocator && gpu && io);

        __block atomic_int ioFailed;
        atomic_init(&ioFailed, 0);
        [io loadTexture:texture slice:0 level:0 size:MTLSizeMake(Width, Height, 1)
      sourceBytesPerRow:RowBytes sourceBytesPerImage:AssetBytes
      destinationOrigin:MTLOriginMake(0, 0, 0) sourceHandle:file sourceHandleOffset:TextureOffset];
        [io loadBuffer:privateBuffer offset:0 size:AssetBytes sourceHandle:file sourceHandleOffset:BufferOffset];
        [io addBarrier];
        [io signalEvent:ioReady value:1];
        [io addCompletedHandler:^(id<MTLIOCommandBuffer> done) {
            if (done.status != MTLIOStatusComplete) {
                atomic_store(&ioFailed, 1);
                // Unblock the test's queue on failure, then report failure on the CPU.
                ioReady.signaledValue = 1;
            }
        }];

        [gpu beginCommandBufferWithAllocator:allocator];
        [gpu useResidencySet:residency];
        id<MTL4ComputeCommandEncoder> encoder = [gpu computeCommandEncoder];
        assert(encoder);
        [encoder copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
                     sourceSize:MTLSizeMake(Width, Height, 1) toBuffer:readback destinationOffset:0
        destinationBytesPerRow:RowBytes destinationBytesPerImage:AssetBytes];
        [encoder copyFromBuffer:privateBuffer sourceOffset:0 toBuffer:readback destinationOffset:AssetBytes size:AssetBytes];
        [encoder endEncoding];
        [gpu endCommandBuffer];
        [queue waitForEvent:ioReady value:1];
        id<MTL4CommandBuffer> commands[] = {gpu};
        [queue commit:commands count:1];
        [queue signalEvent:gpuDone value:1];
        [io commit];

        assert([gpuDone waitUntilSignaledValue:1 timeoutMS:10000]);
        [io waitUntilCompleted];
        assert(!atomic_load(&ioFailed) && io.status == MTLIOStatusComplete);
        assert(!memcmp(readback.contents, textureBytes, AssetBytes));
        assert(!memcmp((unsigned char *)readback.contents + AssetBytes, bufferBytes, AssetBytes));
        [residency endResidency];
        close(fd);
        unlink(path);
        puts("Metal I/O to private texture and buffer: Metal 4 event and readback passed");
    }
    return 0;
}

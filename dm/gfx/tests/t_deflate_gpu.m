// Test harness for raw DEFLATE on the GPU. Input files are generated locally;
// no game assets are checked into the repository.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdio.h>
#include <stdlib.h>
#include <stdatomic.h>

typedef struct { uint32_t src, src_size, dst, dst_cap; } Job;
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 6 && argc != 12) { fprintf(stderr, "usage: %s shader input jobs expected status [texture_offset romfs start offsets page_offset width]\n", argv[0]); return 2; }
        NSError *error = nil;
        NSString *source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
        NSData *input=[NSData dataWithContentsOfFile:@(argv[2])], *jobs=[NSData dataWithContentsOfFile:@(argv[3])];
        NSData *expect=[NSData dataWithContentsOfFile:@(argv[4])], *expectedStatus=[NSData dataWithContentsOfFile:@(argv[5])];
        if (!source || !input || !jobs || !expect || !expectedStatus || jobs.length % sizeof(Job) || expectedStatus.length != jobs.length / sizeof(Job) * 4) return 2;
        uint32_t n=(uint32_t)(jobs.length/sizeof(Job)); if(!n) return 2;
        id<MTLDevice> dev=MTLCreateSystemDefaultDevice();
        id<MTLLibrary> lib=[dev newLibraryWithSource:source options:nil error:&error];
        if(!lib){fprintf(stderr,"shader compile: %s\n",error.localizedDescription.UTF8String);return 1;}
        id<MTLFunction> fn=[lib newFunctionWithName:@"raw_deflate"];
        id<MTLComputePipelineState> pso=[dev newComputePipelineStateWithFunction:fn error:&error];
        if(!pso){fprintf(stderr,"pipeline: %s\n",error.localizedDescription.UTF8String);return 1;}
        id<MTLBuffer> in=[dev newBufferWithLength:input.length options:MTLResourceStorageModePrivate];
        NSURL *url=[NSURL fileURLWithPath:@(argv[2])];
        id<MTLIOFileHandle> file=[dev newIOFileHandleWithURL:url error:&error];
        MTLIOCommandQueueDescriptor *desc=[MTLIOCommandQueueDescriptor new]; desc.type=MTLIOCommandQueueTypeConcurrent;
        id<MTLIOCommandQueue> ioqueue=[dev newIOCommandQueueWithDescriptor:desc error:&error];
        id<MTLIOCommandBuffer> io=[ioqueue commandBuffer]; id<MTLSharedEvent> ready=[dev newSharedEvent];
        if(!file || !ioqueue || !io || !ready || !in) return 1;
        __block atomic_int failed; atomic_init(&failed,0);
        if (argc == 12) {
            id<MTLIOFileHandle> game=[dev newIOFileHandleWithURL:[NSURL fileURLWithPath:@(argv[7])] error:&error];
            if (!game) return 1;
            NSUInteger start=(NSUInteger)strtoull(argv[8],NULL,10); const Job *j=jobs.bytes;
            NSArray<NSString *> *offsets=[@(argv[9]) componentsSeparatedByString:@","];
            if (start > n || offsets.count != n-start) return 2;
            for (NSUInteger i=0;i<n;i++) {
                BOOL real=i>=start;
                uint64_t fileOff=real ? strtoull(offsets[i-start].UTF8String,NULL,10) : j[i].src;
                [io loadBuffer:in offset:j[i].src size:j[i].src_size sourceHandle:real ? game : file sourceHandleOffset:fileOff];
            }
        } else [io loadBuffer:in offset:0 size:input.length sourceHandle:file sourceHandleOffset:0];
        [io addBarrier]; [io signalEvent:ready value:1];
        [io addCompletedHandler:^(id<MTLIOCommandBuffer> done) { if(done.status != MTLIOStatusComplete) { atomic_store(&failed,1); ready.signaledValue=1; } }];
        id<MTLBuffer> jb=[dev newBufferWithBytes:jobs.bytes length:jobs.length options:MTLResourceStorageModeShared];
        id<MTLBuffer> out=[dev newBufferWithLength:expect.length options:MTLResourceStorageModeShared];
        id<MTLBuffer> status=[dev newBufferWithLength:expectedStatus.length options:MTLResourceStorageModeShared];
        id<MTLCommandQueue> queue=[dev newCommandQueue]; id<MTLCommandBuffer> cb=[queue commandBuffer];
        [cb encodeWaitForEvent:ready value:1];
        id<MTLComputeCommandEncoder> enc=[cb computeCommandEncoder];
        if(!in || !jb || !out || !status || !enc) return 1;
        [enc setComputePipelineState:pso]; [enc setBuffer:in offset:0 atIndex:0]; [enc setBuffer:out offset:0 atIndex:1];
        [enc setBuffer:jb offset:0 atIndex:2]; [enc setBuffer:status offset:0 atIndex:3]; [enc setBytes:&n length:4 atIndex:4];
        [enc dispatchThreads:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(MIN(n,32),1,1)];
        [enc endEncoding]; [cb commit]; [io commit]; [cb waitUntilCompleted]; [io waitUntilCompleted];
        if(atomic_load(&failed) || io.status!=MTLIOStatusComplete) { fprintf(stderr,"Metal I/O failed\n"); return 1; }
        if(cb.status!=MTLCommandBufferStatusCompleted){fprintf(stderr,"GPU command: %s\n",cb.error.localizedDescription.UTF8String);return 1;}
        const int32_t *actual=status.contents, *want=expectedStatus.bytes; const Job *j=jobs.bytes;
        for(uint32_t i=0;i<n;i++) {
            if(actual[i]!=want[i] || (want[i]>=0 && memcmp((const char*)out.contents+j[i].dst,(const char*)expect.bytes+j[i].dst,(size_t)want[i]))) {
                fprintf(stderr,"case %u status %d expected %d or bytes differ\n",i,actual[i],want[i]); return 1;
            }
        }
        if (argc == 12) {
            size_t width=strtoul(argv[11],NULL,10), row=width*4, bytes=width*width;
            size_t texoff=(size_t)strtoull(argv[6],NULL,10);
            if (texoff % 256 || texoff > expect.length || bytes > expect.length-texoff) return 2;
            MTLTextureDescriptor *td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBC3_RGBA width:width height:width mipmapped:NO];
            td.storageMode=MTLStorageModePrivate; td.usage=MTLTextureUsageShaderRead;
            id<MTLTexture> tex=[dev newTextureWithDescriptor:td];
            id<MTLBuffer> readback=[dev newBufferWithLength:bytes options:MTLResourceStorageModeShared];
            id<MTLBuffer> assembled=[dev newBufferWithLength:bytes options:MTLResourceStorageModePrivate];
            id<MTLFunction> gatherFn=[lib newFunctionWithName:@"mcsm_gather_texture"];
            id<MTLComputePipelineState> gatherPso=[dev newComputePipelineStateWithFunction:gatherFn error:&error];
            id<MTLCommandBuffer> copy=[queue commandBuffer];
            if (!tex || !readback || !assembled || !gatherPso || !copy) return 1;
            // Exercise the same unaligned first/last-page GPU gather used by the game.
            uint32_t offset=(uint32_t)texoff, dest=0, remaining=(uint32_t)bytes;
            unsigned long page_offset = strtoul(argv[10],NULL,10);
            if (!page_offset || page_offset >= 65536) return 2;
            uint32_t part=65536-(uint32_t)page_offset, pieces=0;
            while (remaining) {
                uint32_t n=MIN(part,remaining); id<MTLComputeCommandEncoder> gather=[copy computeCommandEncoder]; if(!gather) return 1;
                [gather setComputePipelineState:gatherPso]; [gather setBuffer:out offset:0 atIndex:0]; [gather setBuffer:assembled offset:0 atIndex:1];
                [gather setBytes:&offset length:4 atIndex:2]; [gather setBytes:&n length:4 atIndex:3]; [gather setBytes:&dest length:4 atIndex:4];
                [gather dispatchThreads:MTLSizeMake(n,1,1) threadsPerThreadgroup:MTLSizeMake(256,1,1)]; [gather endEncoding];
                offset+=n; dest+=n; remaining-=n; part=65536; pieces++;
            }
            if(pieces!=n-(unsigned)strtoul(argv[8],NULL,10)) return 1;
            id<MTLBlitCommandEncoder> blit=[copy blitCommandEncoder]; if(!blit) return 1;
            [blit copyFromBuffer:assembled sourceOffset:0 sourceBytesPerRow:row sourceBytesPerImage:bytes sourceSize:MTLSizeMake(width,width,1)
                        toTexture:tex destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
            [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(width,width,1)
                         toBuffer:readback destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:bytes];
            [blit endEncoding]; [copy commit]; [copy waitUntilCompleted];
            if (copy.status!=MTLCommandBufferStatusCompleted || memcmp(readback.contents,(const char*)expect.bytes+texoff,bytes)) {
                fprintf(stderr,"GPU-decoded BC3 texture readback mismatch\n"); return 1;
            }
            puts("GPU-decoded game pages → GPU gather → private Metal texture → readback matches");
        }
        printf("Metal I/O → GPU raw-DEFLATE: %u cases passed\n",n); return 0;
    }
}

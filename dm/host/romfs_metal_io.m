// Opportunistic lookahead for immutable RomFS entries. The I/O queue never
// writes to guest pages. Only completed shared buffers may satisfy a read.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <stdatomic.h>
#include <sys/stat.h>
#include "romfs_metal_io.h"

enum { Slots = 4, Window = 1024*1024 };
enum { Empty, Loading, Ready };
typedef struct {
    id<MTLBuffer> buffer;
    uint64_t start, length;
    atomic_int state;
} IOBlock;

@interface DMRomReadAhead : NSObject {
@public
    NSLock *lock;
    id<MTLIOCommandQueue> queue;
    id<MTLIOFileHandle> file;
    IOBlock blocks[Slots];
    uint64_t fileSize, next, entry, hits, bytes, submissions;
    atomic_int failed;
    unsigned cursor;
}
@end
@implementation DMRomReadAhead
@end

void *dm_io_open(const char *path, int fd) {
    @autoreleasepool {
        const char *v = getenv("DM_METAL_IO");
        if (!v || strcmp(v,"1")) return NULL;
        struct stat st, disk;
        if (fstat(fd,&st) || !S_ISREG(st.st_mode) || st.st_size<=0) return NULL;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        DMRomReadAhead *c = [DMRomReadAhead new];
        c->lock = [NSLock new];
        c->fileSize = st.st_size;
        NSError *err = nil;
        NSURL *url = [NSURL fileURLWithFileSystemRepresentation:path isDirectory:NO relativeToURL:nil];
        c->file = [device newIOFileHandleWithURL:url error:&err];
        if (!c->file || stat(path,&disk) || disk.st_dev!=st.st_dev || disk.st_ino!=st.st_ino) {
            fprintf(stderr,"[Metal IO] unavailable or image changed; using pread\n"); return NULL;
        }
        MTLIOCommandQueueDescriptor *desc = [MTLIOCommandQueueDescriptor new];
        desc.type = MTLIOCommandQueueTypeConcurrent;
        desc.priority = MTLIOPriorityLow;
        c->queue = [device newIOCommandQueueWithDescriptor:desc error:&err];
        if (!c->queue) { fprintf(stderr,"[Metal IO] no queue; using pread\n"); return NULL; }
        for (int i=0;i<Slots;i++) {
            c->blocks[i].buffer = [device newBufferWithLength:Window options:MTLResourceStorageModeShared];
            if (!c->blocks[i].buffer) return NULL;
        }
        fprintf(stderr,"[Metal IO] RomFS asynchronous read-ahead enabled, %d x %d KiB\n",Slots,Window/1024);
        return (__bridge_retained void *)c;
    }
}

int dm_io_read(void *cache, uint64_t base, uint64_t length, uint64_t off, void *dst, size_t size) {
    if (!cache || !size || !dst || off>length || size>length-off) return 0;
    DMRomReadAhead *c = (__bridge DMRomReadAhead *)cache;
    if (atomic_load(&c->failed) || base>c->fileSize || length>c->fileSize-base || ![c->lock tryLock]) return 0;
    @autoreleasepool {
        uint64_t pos=base+off, end=pos+size, limit=base+length;
        int hit=0, sequential=c->entry==base && pos==c->next;
        c->entry=base; c->next=end;
        uint64_t ahead=end;
        for (int i=0;i<Slots;i++) {
            IOBlock *b=&c->blocks[i];
            int state=atomic_load(&b->state);
            if (state==Empty || pos<b->start || pos>=b->start+b->length) continue;
            ahead=b->start+b->length;
            if (state==Ready && end<=ahead) {
                memcpy(dst,(char *)b->buffer.contents+(pos-b->start),size);
                hit=1; c->bytes+=size;
                if (++c->hits==1 || !(c->hits%1024))
                    fprintf(stderr,"[Metal IO] %llu hits, %.2f MiB served, %llu submissions\n",c->hits,c->bytes/1048576.,c->submissions);
            }
            if (end<=ahead && ahead-end>Window/2) ahead=limit;
            else if (end>ahead) ahead=end;
            break;
        }
        if ((size>=65536 || (sequential && size>=4096)) && ahead<limit) {
            for (int i=0;i<Slots;i++) {
                IOBlock *b=&c->blocks[i];
                if (atomic_load(&b->state)!=Empty && ahead>=b->start && ahead<b->start+b->length) { ahead=limit; break; }
            }
            for (int i=0;i<Slots && ahead<limit;i++) {
                unsigned k=(c->cursor+i)%Slots;
                IOBlock *b=&c->blocks[k];
                if (atomic_load(&b->state)==Loading || (b->start<=pos && pos<b->start+b->length)) continue;
                id<MTLIOCommandBuffer> cmd=[c->queue commandBuffer];
                if (!cmd) break;
                b->start=ahead; b->length=MIN(limit-ahead,(uint64_t)Window);
                atomic_store(&b->state,Loading);
                [cmd loadBuffer:b->buffer offset:0 size:b->length sourceHandle:c->file sourceHandleOffset:ahead];
                // The block retains the image owner, queue and destination through completion.
                [cmd addCompletedHandler:^(id<MTLIOCommandBuffer> done) {
                    if (done.status==MTLIOStatusComplete) atomic_store(&c->blocks[k].state,Ready);
                    else {
                        atomic_store(&c->failed,1);
                        fprintf(stderr,"[Metal IO] read failed; falling back to pread: %s\n",done.error.localizedDescription.UTF8String ?: "cancelled");
                    }
                }];
                c->cursor=(k+1)%Slots; c->submissions++;
                [cmd commit];
                break;
            }
        }
        [c->lock unlock];
        return hit;
    }
}

void dm_io_close(void *cache) {
    if (!cache) return;
    DMRomReadAhead *c = (__bridge_transfer DMRomReadAhead *)cache;
    fprintf(stderr,"[Metal IO] closed: %llu hits, %llu bytes, %llu submissions\n",c->hits,c->bytes,c->submissions);
}

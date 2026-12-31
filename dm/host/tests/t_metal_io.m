#import <Foundation/Foundation.h>
#include "../romfs_image.h"
#include "../romfs_metal_io.h"
#include <assert.h>
int main(int argc,char **argv) { @autoreleasepool {
    assert(argc==2);
    romfs_img *m=romfs_image_open(argv[1]); assert(m);
    setenv("DM_METAL_IO","0",1); assert(!dm_io_open(argv[1],m->fd));
    setenv("DM_METAL_IO","1",1);
    void *c=dm_io_open(argv[1],m->fd); assert(c);
    unsigned char *a=malloc(1048576), *b=malloc(1048576);
    int hits=0,high=0;
    for (uint64_t i=1;i<m->n;i++) {
        img_ent e=m->e[i]; if (!e.type || e.b<262144) continue;
        uint64_t off=e.b-196625;
        assert(!dm_io_read(c,e.a,e.b,e.b-1,a,2));
        assert(!dm_io_read(c,e.a,e.b,off,a,65536));
        assert(!dm_io_read(c,e.a,e.b,off+65536,a,65536));
        int hit=0;
        for (int j=0;j<1000 && !hit;j++) {
            usleep(1000);
            hit=dm_io_read(c,e.a,e.b,off+131072,a,65553);
        }
        assert(hit);
        assert(pread(m->fd,b,65553,e.a+off+131072)==65553);
        assert(!memcmp(a,b,65553)); hits++;
        if(e.a+off>UINT32_MAX) high++;
    }
    assert(hits && high);
    printf("verified %d entry tails, %d above 4 GiB\n",hits,high);
    dm_io_read(c,0,2097152,0,a,1048576);
    dm_io_close(c); romfs_image_close(m);
    free(a);free(b);
    return 0;
} }

// Differential compatibility tests: run the loaded game's exact tinfl and the
// bundled public-domain miniz candidate on the same streaming inputs.
#include "mcsm_tinfl115.h"
#include <zlib.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

typedef int (*tinfl_fn)(tinfl_decompressor *,const uint8_t *,size_t *,uint8_t *,uint8_t *,size_t *,uint32_t);
static int compress_sample(const uint8_t *raw,size_t n,int wrapped,int strategy,uint8_t *dst,size_t *len) {
    z_stream z={0}; if(deflateInit2(&z,6,Z_DEFLATED,wrapped?15:-15,8,strategy)!=Z_OK) return 0;
    z.next_in=(Bytef *)raw; z.avail_in=(uInt)n; z.next_out=dst; z.avail_out=(uInt)*len;
    int r=deflate(&z,Z_FINISH); *len=z.total_out; deflateEnd(&z); return r==Z_STREAM_END;
}
static int test_stream(tinfl_fn guest,const uint8_t *src,size_t len,uint32_t baseflags,size_t in_chunk,size_t out_chunk,int wrap,unsigned limit,int exhaustive,unsigned *steps) {
    tinfl_decompressor a={0},b={0}; uint8_t aout[32768]={0},bout[32768]={0};
    size_t pos=0,write=0, offered=in_chunk<len?in_chunk:len; int result=1;
    for(unsigned iteration=0;iteration<limit;iteration++) {
        size_t ni=offered-pos;
        size_t no=wrap ? sizeof aout-write : sizeof aout-write < out_chunk ? sizeof aout-write : out_chunk;
        if (!no) { if(wrap) {write=0; no=sizeof aout;} else break; }
        uint32_t flags=baseflags | ((pos+ni<len)?TINFL_FLAG_HAS_MORE_INPUT:0);
        size_t gi=ni,hi=ni,go=no,ho=no;
        int r1=guest(&a,src+pos,&gi,aout,aout+write,&go,flags);
        int r2=dm_miniz115_tinfl(&b,src+pos,&hi,bout,bout+write,&ho,flags);
        (*steps)++;
        if(r1!=r2 || gi!=hi || go!=ho || gi>ni || go>no ||
           (exhaustive ? memcmp(aout,bout,sizeof aout) : memcmp(aout+write,bout+write,go)) || memcmp(&a,&b,sizeof a)) {
            size_t sd=0,od=0; while(sd<sizeof a && ((uint8_t *)&a)[sd]==((uint8_t *)&b)[sd]) sd++;
            while(od<sizeof aout && aout[od]==bout[od]) od++;
            fprintf(stderr,"MCSM tinfl differential mismatch flags=%u iteration=%u guest=%d host=%d input=%zu/%zu output=%zu/%zu state=%u/%u state_diff=%zu output_diff=%zu byte=%02x/%02x\n",flags,iteration,r1,r2,gi,hi,go,ho,a.m_state,b.m_state,sd,od,sd<sizeof a?((uint8_t*)&a)[sd]:0,sd<sizeof b?((uint8_t*)&b)[sd]:0);
            return 0;
        }
        if(gi>ni || go>no) {fprintf(stderr,"MCSM tinfl test out-of-range flags=%u status=%d gi=%zu ni=%zu go=%zu no=%zu\n",flags,r1,gi,ni,go,no); return 0;}
        pos+=gi; write+=go;
        if(r1<=0) {result=1;break;}
        if ((r1==TINFL_STATUS_NEEDS_MORE_INPUT || pos==offered) && offered<len) {
            size_t add=in_chunk<len-offered?in_chunk:len-offered; offered+=add;
        } else if(!gi && !go) { fprintf(stderr,"MCSM tinfl test no progress flags=%u status=%d pos=%zu len=%zu write=%zu\n",flags,r1,pos,len,write); return 0; }
        // Malformed streams can continue emitting padded bytes forever; a
        // bounded prefix is still compared, without treating it as DONE.
    }
    return result;
}
int dm_mcsm_tinfl_differential(void *guest_fn, int exhaustive) {
    tinfl_fn guest=(tinfl_fn)guest_fn; uint8_t raw[4096],compressed[8192]; unsigned cases=0,steps=0;
    for(size_t i=0;i<sizeof raw;i++) raw[i]=(i%5) ? (uint8_t)(i*37u+(i>>4)) : 0;
    for(int wrapped=0;wrapped<2;wrapped++) for(int strategy=0;strategy<2;strategy++) {
        size_t n=sizeof compressed;
        if(!compress_sample(raw,sizeof raw,wrapped,strategy?Z_FIXED:Z_DEFAULT_STRATEGY,compressed,&n)) return 0;
        for(int kind=0;kind<3;kind++) {
            uint8_t input[8192]; memcpy(input,compressed,n); size_t len=n;
            if(kind==1 && len>3) len-=2;
            if(kind==2 && len>4) input[wrapped?1:len/2]^=0x80;
            for(int chunk=0;chunk<3;chunk++) for(int outmode=0;outmode<3;outmode++) for(int ring=0;ring<2;ring++) {
                if (!exhaustive && (chunk==0 || outmode==0)) continue;
                size_t ci=chunk==0?1:chunk==1?7:len;
                size_t co=outmode==0?1:outmode==1?17:8192;
                uint32_t flags=(wrapped?TINFL_FLAG_PARSE_ZLIB_HEADER:0) | (ring?0:TINFL_FLAG_USING_NON_WRAPPING_OUTPUT_BUF) | (outmode==1?TINFL_FLAG_COMPUTE_ADLER32:0);
                if(!test_stream(guest,input,len,flags,ci,co,ring,exhaustive?10000:512,exhaustive,&steps)) return 0;
                cases++;
            }
        }
    }
    fprintf(stderr,"[dm] MCSM tinfl differential %s: %u streaming cases, %u calls matched guest state/status/count/output (bounded prefixes for malformed streams)\n",exhaustive?"full":"startup",cases,steps);
    return 1;
}

#include <metal_stdlib>
using namespace metal;
// Each independent raw-DEFLATE stream has its own output and scratch state.
struct DeflateJob { uint src, src_size, dst, dst_cap; };
struct Bits { device const uchar *p; uint size, pos, bits, count; bool bad; };
static uint take(thread Bits &b, uint n) {
    while (b.count < n) { if (b.pos >= b.size) { b.bad = true; return 0; } b.bits |= uint(b.p[b.pos++]) << b.count; b.count += 8; }
    uint value = b.bits & ((1u << n) - 1u); b.bits >>= n; b.count -= n; return value;
}
struct Huff { ushort count[16], sym[288]; };
static bool build(thread Huff &h, thread const uchar *lens, uint n) {
    for (uint i=0;i<16;i++) h.count[i]=0;
    for (uint i=0;i<n;i++) { if (lens[i]>15) return false; h.count[lens[i]]++; }
    int left=1; for (uint i=1;i<=15;i++) { left=(left<<1)-h.count[i]; if (left<0) return false; }
    ushort offs[16]; offs[1]=0; for(uint i=1;i<15;i++) offs[i+1]=offs[i]+h.count[i];
    for(uint i=0;i<n;i++) if(lens[i]) h.sym[offs[lens[i]]++]=ushort(i);
    return true;
}
static int symbol(thread Bits &b, thread const Huff &h) {
    uint code=0, first=0, index=0;
    for(uint len=1;len<=15;len++) {
        code |= take(b,1); if(b.bad) return -1;
        uint count=h.count[len]; if(code>=first && code-first<count) return h.sym[index+code-first];
        index+=count; first=(first+count)<<1; code<<=1;
    }
    return -1;
}
kernel void raw_deflate(device const uchar *src [[buffer(0)]], device uchar *dst [[buffer(1)]],
                        device const DeflateJob *jobs [[buffer(2)]], device int *status [[buffer(3)]],
                        constant uint &num [[buffer(4)]], uint id [[thread_position_in_grid]]) {
    if (id>=num) return;
    DeflateJob j=jobs[id]; Bits b={src+j.src,j.src_size,0,0,0,false};
    device uchar *out=dst+j.dst; uint written=0; bool last=false, ok=true;
    const ushort lenbase[29]={3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258};
    const uchar lenext[29]={0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0};
    const ushort distbase[30]={1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577};
    const uchar distext[30]={0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13};
    while(!last && ok && !b.bad) {
        last=take(b,1); uint type=take(b,2); if(b.bad) break;
        if(type==0) {
            uint skip=b.count%8; if(skip) take(b,skip);
            uint n=take(b,16), complement=take(b,16);
            if(b.bad || (n ^ 0xffffu)!=complement || n>j.dst_cap-written) { ok=false; break; }
            for(uint k=0;k<n;k++) { uchar v=uchar(take(b,8)); if(b.bad){ok=false;break;} out[written++]=v; }
            continue;
        }
        if(type==3) { ok=false; break; }
        Huff lit,dist; uchar lengths[320]; for(uint k=0;k<320;k++) lengths[k]=0;
        if(type==1) {
            for(uint k=0;k<=143;k++) lengths[k]=8; for(uint k=144;k<=255;k++) lengths[k]=9;
            for(uint k=256;k<=279;k++) lengths[k]=7; for(uint k=280;k<288;k++) lengths[k]=8;
            ok=build(lit,lengths,288); for(uint k=0;k<32;k++) lengths[k]=5; ok=ok && build(dist,lengths,32);
        } else {
            uint nl=take(b,5)+257, nd=take(b,5)+1, nc=take(b,4)+4;
            // RFC 1951 code-length order, kept separate to avoid indexing the literal table.
            const uchar perm[19]={16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15};
            uchar cl[19]; for(uint k=0;k<19;k++) cl[k]=0;
            for(uint k=0;k<nc;k++) cl[perm[k]]=uchar(take(b,3));
            Huff ch; ok=nl<=286 && nd<=32 && !b.bad && build(ch,cl,19);
            uint n=nl+nd,k=0;
            while(ok && k<n) {
                int v=symbol(b,ch); if(v<0) {ok=false;break;}
                if(v<=15) lengths[k++]=uchar(v);
                else { uint rep=0; uchar x=0;
                    if(v==16) { if(!k){ok=false;break;} x=lengths[k-1]; rep=take(b,2)+3; }
                    else if(v==17) rep=take(b,3)+3;
                    else if(v==18) rep=take(b,7)+11;
                    else {ok=false;break;}
                    if(b.bad || rep>n-k){ok=false;break;} for(uint z=0;z<rep;z++) lengths[k++]=x;
                }
            }
            if(ok) ok=lengths[256]!=0 && build(lit,lengths,nl) && build(dist,lengths+nl,nd);
        }
        while(ok && !b.bad) {
            int s=symbol(b,lit); if(s<0){ok=false;break;}
            if(s<256) { if(written>=j.dst_cap){ok=false;break;} out[written++]=uchar(s); continue; }
            if(s==256) break;
            if(s>285){ok=false;break;} uint i=uint(s-257), n=lenbase[i]+take(b,lenext[i]);
            int d=symbol(b,dist); if(d<0 || d>=30){ok=false;break;}
            uint back=distbase[d]+take(b,distext[d]);
            if(b.bad || back>written || n>j.dst_cap-written){ok=false;break;}
            for(uint k=0;k<n;k++){out[written]=out[written-back]; written++;}
        }
    }
    status[id]=(ok && !b.bad && last) ? int(written) : -1;
}

// The game's BC3 payload begins at an unaligned byte within the decoded pages.
// Pack it on GPU into a Metal-aligned buffer for the texture upload.
kernel void mcsm_gather_texture(device const uchar *pages [[buffer(0)]], device uchar *dst [[buffer(1)]],
                                constant uint &offset [[buffer(2)]], constant uint &length [[buffer(3)]],
                                constant uint &destination [[buffer(4)]], uint i [[thread_position_in_grid]]) {
    if (i < length) dst[destination + i] = pages[offset + i];
}

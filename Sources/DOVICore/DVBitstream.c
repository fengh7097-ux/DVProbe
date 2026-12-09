#include "DVBitstream.h"
#include <stdlib.h>
#include <string.h>
#include <limits.h>
#define DV_MAX_ACCESS_UNIT (64u * 1024u * 1024u)

int dv_config_write(const DVIsoConfig *c, uint8_t out[24]) {
    if (!c || !out || !c->profile || c->profile>127 || !c->level || c->level>63 ||
        c->rpu>1 || c->el>1 || c->bl>1 || c->compatibility>15 || c->compression>3) return 0;
    memset(out,0,24);
    out[0]=c->major;out[1]=c->minor;
    out[2]=(uint8_t)((c->profile<<1)|(c->level>>5));
    out[3]=(uint8_t)((c->level<<3)|(c->rpu<<2)|(c->el<<1)|c->bl);
    out[4]=(uint8_t)((c->compatibility<<4)|(c->compression<<2));
    return 1;
}

static size_t start_code(const uint8_t *p,size_t n,size_t from,size_t *prefix) {
    for (size_t i=from; i<n && n-i>=3; ++i) {
        if (p[i] || p[i+1]) continue;
        if (n-i>=4 && p[i+2]==0 && p[i+3]==1) { *prefix=4;return i; }
        if (p[i+2]==1) { *prefix=3;return i; }
    }
    *prefix=0;return n;
}

static int append_nal(DVPacket *o,const uint8_t *p,size_t n) {
    if (!p || n<2 || n>UINT32_MAX || n>DV_MAX_ACCESS_UNIT-4 || o->size>DV_MAX_ACCESS_UNIT-n-4) return 0;
    size_t end=o->size+4+n;
    uint8_t *data=realloc(o->data,end);
    if (!data) return 0;
    o->data=data;
    size_t i=o->size;
    data[i]=(uint8_t)(n>>24);data[i+1]=(uint8_t)(n>>16);data[i+2]=(uint8_t)(n>>8);data[i+3]=(uint8_t)n;
    memcpy(data+i+4,p,n);o->size=end;return 1;
}

int dv_rewrite_hevc(const uint8_t *p,size_t n,int length_size,int convert_p7,
                    DVRPUConverter convert,void *context,DVPacket *out) {
    if (!out) return 0;
    memset(out,0,sizeof *out);
    if (!p || !n || n>DV_MAX_ACCESS_UNIT || length_size<0 || length_size>4 || (convert_p7 && !convert)) return 0;
    size_t pos=0,prefix=0;
    if (!length_size) {
        size_t first=start_code(p,n,0,&prefix);
        for (size_t i=0;i<first;++i) if (p[i]) return 0;
        if (first==n) return 0;
        pos=first+prefix;
    }
    while (pos<n) {
        size_t size=0,begin=pos;
        if (length_size) {
            if (n-pos<(size_t)length_size) goto fail;
            for (int i=0;i<length_size;++i) size=(size<<8)|p[pos++];
            begin=pos;
            if (size>n-pos) goto fail;
            pos+=size;
        } else {
            size_t next=start_code(p,n,pos,&prefix);
            size=next-pos;
            /* Annex B trailing_zero_8bits are not part of the NAL unit. */
            while (size && p[begin+size-1]==0) --size;
            pos=next==n ? n : next+prefix;
        }
        if (size<2 || (p[begin]&0x80) || !(p[begin+1]&7)) goto fail;
        unsigned type=(p[begin]>>1)&63;
        if (type==63 && convert_p7) { ++out->dropped_el_count;continue; }
        if (type==62) {
            ++out->rpu_count;
            if (convert_p7) {
                uint8_t *rewritten=NULL;size_t rewritten_size=0;
                int ok=convert(p+begin,size,&rewritten,&rewritten_size,context);
                if (!ok || !rewritten || rewritten_size<2 || ((rewritten[0]>>1)&63)!=62) {
                    free(rewritten);goto fail;
                }
                ok=append_nal(out,rewritten,rewritten_size);
                free(rewritten);
                if (!ok) goto fail;
                continue;
            }
        }
        if (!append_nal(out,p+begin,size)) goto fail;
    }
    if (!out->size) goto fail;
    return 1;
fail:
    dv_packet_free(out);return 0;
}

void dv_packet_free(DVPacket *p) {
    if (p) { free(p->data);memset(p,0,sizeof *p); }
}

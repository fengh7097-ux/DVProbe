#include "DVBitstream.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x); return 1; } } while (0)
static int rewrite(const uint8_t *p, size_t n, uint8_t **out, size_t *sz, void *ctx) {
    (void)ctx;
    if (n != 3 || p[0] != 0x7c || p[1] != 1 || p[2] != 0x19) return 0;
    *sz = 4; *out = malloc(4);
    const uint8_t r[] = {0x7c,1,0x19,0x81}; memcpy(*out,r,4); return 1;
}
static int reject(const uint8_t *p, size_t n, uint8_t **o, size_t *z, void *x) {
    (void)p;(void)n;(void)o;(void)z;(void)x;return 0;
}
int main(void) {
    DVIsoConfig cfg={1,0,5,6,1,0,1,0,0}; uint8_t record[24];
    const uint8_t expected[24]={1,0,0x0a,0x35,0};
    CHECK(dv_config_write(&cfg,record)==1); CHECK(memcmp(record,expected,24)==0);
    cfg.profile=8;cfg.compatibility=1;
    CHECK(dv_config_write(&cfg,record)==1);CHECK(record[2]==0x10 && record[3]==0x35 && record[4]==0x10);
    cfg.profile=128; CHECK(dv_config_write(&cfg,record)==0);
    const uint8_t au[]={0,0,0,3,0x26,1,0xaa, 0,0,0,3,0x7c,1,0x19, 0,0,0,4,0x7e,1,0x22,0xbb};
    DVPacket out={0};
    CHECK(dv_rewrite_hevc(au,sizeof au,4,0,NULL,NULL,&out)==1);
    CHECK(out.size==sizeof au && memcmp(out.data,au,sizeof au)==0 && out.rpu_count==1);dv_packet_free(&out);
    const uint8_t want[]={0,0,0,3,0x26,1,0xaa,0,0,0,4,0x7c,1,0x19,0x81};
    CHECK(dv_rewrite_hevc(au,sizeof au,4,1,rewrite,NULL,&out)==1);
    CHECK(out.size==sizeof want && memcmp(out.data,want,sizeof want)==0);
    CHECK(out.rpu_count==1 && out.dropped_el_count==1);dv_packet_free(&out);
    CHECK(dv_rewrite_hevc(au,sizeof au,4,1,reject,NULL,&out)==0 && out.data==NULL);
    const uint8_t truncated[]={0,0,0,9,0x26,1};
    CHECK(dv_rewrite_hevc(truncated,sizeof truncated,4,0,NULL,NULL,&out)==0 && out.data==NULL);
    const uint8_t shortprefix[]={3,0x26,1,0xaa};
    CHECK(dv_rewrite_hevc(shortprefix,sizeof shortprefix,1,0,NULL,NULL,&out)==1);
    CHECK(out.size==7 && memcmp(out.data,want,7)==0);dv_packet_free(&out);
    const uint8_t annex[]={0,0,0,1,0x26,1,0xaa,0,0,1,0x7c,1,0x19,0,0,0,1,0x7e,1,0x22,0xbb};
    CHECK(dv_rewrite_hevc(annex,sizeof annex,0,1,rewrite,NULL,&out)==1);
    CHECK(out.size==sizeof want && memcmp(out.data,want,sizeof want)==0);dv_packet_free(&out);
    CHECK(dv_rewrite_hevc(NULL,0,4,0,NULL,NULL,&out)==0);
    CHECK(dv_rewrite_hevc(au,sizeof au,5,0,NULL,NULL,&out)==0);
    puts("PASS: DV config, BL preservation, P7 EL removal/RPU rewrite, Annex B, framing and failure atomicity");
    return 0;
}

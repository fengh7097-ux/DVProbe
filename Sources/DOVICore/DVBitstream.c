#include "DVBitstream.h"
#include <stdlib.h>
/* RED baseline: boundary tests must fail before the parser is implemented. */
int dv_config_write(const DVIsoConfig *c, uint8_t out[24]) { (void)c; (void)out; return 0; }
int dv_rewrite_hevc(const uint8_t *p, size_t n, int l, int c, DVRPUConverter f, void *x, DVPacket *o) {
    (void)p; (void)n; (void)l; (void)c; (void)f; (void)x; (void)o; return 0;
}
void dv_packet_free(DVPacket *p) { if (p) { free(p->data); p->data = NULL; p->size = 0; } }

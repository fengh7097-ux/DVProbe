#ifndef DV_BITSTREAM_H
#define DV_BITSTREAM_H
#include <stddef.h>
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct {
    uint8_t major, minor, profile, level, rpu, el, bl, compatibility, compression;
} DVIsoConfig;
typedef struct {
    uint8_t *data;
    size_t size;
    size_t rpu_count;
    size_t dropped_el_count;
} DVPacket;
typedef int (*DVRPUConverter)(const uint8_t *, size_t, uint8_t **, size_t *, void *);
int dv_config_write(const DVIsoConfig *, uint8_t output[24]);
/* length_size=0 is Annex B; 1..4 are big-endian lengths. Output always uses 4-byte lengths. */
int dv_rewrite_hevc(const uint8_t *, size_t, int length_size, int convert_p7,
                    DVRPUConverter, void *, DVPacket *);
void dv_packet_free(DVPacket *);
#ifdef __cplusplus
}
#endif
#endif

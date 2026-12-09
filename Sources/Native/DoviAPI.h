/* ABI subset of quietvoid/dovi_tool @ 41dae646, dolby_vision/src/capi.rs.
   Data is repr(C): const u8 * followed by size_t. Opaque objects stay in Rust. */
#include <stddef.h>
#include <stdint.h>
typedef struct DoviRpuOpaque DoviRpuOpaque;
typedef struct { const uint8_t *data; size_t len; } DoviData;
DoviRpuOpaque *dovi_parse_unspec62_nalu(const uint8_t *, size_t);
const char *dovi_rpu_get_error(const DoviRpuOpaque *);
int32_t dovi_convert_rpu_with_mode(DoviRpuOpaque *, uint8_t);
const DoviData *dovi_write_unspec62_nalu(DoviRpuOpaque *);
void dovi_rpu_free(DoviRpuOpaque *);
void dovi_data_free(const DoviData *);

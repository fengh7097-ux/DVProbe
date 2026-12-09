/* ABI subset of quietvoid/dovi_tool @ 41dae646, dolby_vision/src/capi.rs.
   Data is repr(C): const u8 * followed by size_t. Opaque objects stay in Rust. */
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
typedef struct DoviRpuOpaque DoviRpuOpaque;
typedef struct { const uint8_t *data; size_t len; } DoviData;
DoviRpuOpaque *dovi_parse_unspec62_nalu(const uint8_t *, size_t);
const char *dovi_rpu_get_error(const DoviRpuOpaque *);
int32_t dovi_convert_rpu_with_mode(DoviRpuOpaque *, uint8_t);
const DoviData *dovi_write_unspec62_nalu(DoviRpuOpaque *);
void dovi_rpu_free(DoviRpuOpaque *);
void dovi_data_free(const DoviData *);
/* repr(C), pinned dolby_vision/src/c_structs/rpu_data_header.rs.
   Returned allocation belongs to Rust; never allocate/copy using sizeof here. */
typedef struct {
    uint8_t guessed_profile;
    const char *el_type;
    uint8_t rpu_nal_prefix,rpu_type;
    uint16_t rpu_format;
    uint8_t vdr_rpu_profile,vdr_rpu_level;
    bool vdr_seq_info_present_flag,chroma_resampling_explicit_filter_flag;
    uint8_t coefficient_data_type;
    uint64_t coefficient_log2_denom;
    uint8_t vdr_rpu_normalized_idc;
    bool bl_video_full_range_flag;
    uint64_t bl_bit_depth_minus8,el_bit_depth_minus8,vdr_bit_depth_minus8;
    bool spatial_resampling_filter_flag;
    uint8_t reserved_zero_3bits;
    bool el_spatial_resampling_filter_flag,disable_residual_flag;
    bool vdr_dm_metadata_present_flag,use_prev_vdr_rpu_flag;
    uint64_t prev_vdr_rpu_id;
} DoviRpuDataHeader;
const DoviRpuDataHeader *dovi_rpu_get_header(const DoviRpuOpaque *);
void dovi_rpu_free_header(const DoviRpuDataHeader *);

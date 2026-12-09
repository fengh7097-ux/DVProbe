#ifndef DV_PROBE_POLICY_H
#define DV_PROBE_POLICY_H
#include <stdbool.h>
#include <stdint.h>
typedef struct {
    bool valid;
    bool require_hardware;
    bool request_x420;
    bool require_hardware_readback;
} DVDecoderCandidate;
typedef struct {
    bool attempted;
    bool requested;
    int32_t set_status;
    int32_t get_status;
    int actual; /* -1: unavailable/non-CFBoolean; 0: false; 1: true */
} DVPropagationState;
DVDecoderCandidate dv_decoder_candidate(unsigned profile,unsigned index);
bool dv_propagation_matches(DVPropagationState state);
bool dv_conversion_verified(uint64_t converted,uint64_t verified,uint64_t rpus,unsigned profile,unsigned compatibility,bool el,uint64_t failures);
unsigned dv_known_pixel_depth(uint32_t format);
typedef enum {DV_FRAME_KEEP,DV_FRAME_DISCARD,DV_FRAME_RESTART_CLOCK} DVFrameTransition;
DVFrameTransition dv_frame_transition(uint64_t frame_epoch,uint64_t setting_epoch,bool clock_started);
#endif

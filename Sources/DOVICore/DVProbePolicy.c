#include "DVProbePolicy.h"
DVFrameTransition dv_frame_transition(uint64_t frame_epoch,uint64_t setting_epoch,bool clock_started) {
    if (frame_epoch!=setting_epoch) return DV_FRAME_DISCARD;
    return clock_started ? DV_FRAME_KEEP : DV_FRAME_RESTART_CLOCK;
}
DVDecoderCandidate dv_decoder_candidate(unsigned profile,unsigned index) {
    if (profile==5) return (DVDecoderCandidate){index<2,false,index==0,true};
    return (DVDecoderCandidate){index==0,true,true,false};
}
bool dv_propagation_matches(DVPropagationState state) {
    return state.attempted && state.set_status==0 && state.get_status==0 &&
        (state.actual==0 || state.actual==1) && state.actual==(state.requested ? 1 : 0);
}
bool dv_conversion_verified(uint64_t converted,uint64_t verified,uint64_t rpus,unsigned profile,unsigned compatibility,bool el,uint64_t failures) {
    return failures==0 && rpus>0 && converted==rpus && verified==rpus && profile==8 && compatibility==1 && !el;
}
unsigned dv_known_pixel_depth(uint32_t format) {
    /* Apple TN3121; raw FourCCs keep this policy portable across SDKs. */
    switch (format) {
        case 0x78343230: case 0x78663230: /* x420 / xf20 */
        case 0x78343232: /* x422 */
        case 0x26787630: case 0x2d787630: /* &xv0 / -xv0 */
        case 0x26787632: case 0x2d787632: /* &xv2 / -xv2 */
            return 10;
        case 0x34323076: case 0x34323066: case 0x42475241: /* 420v / 420f / BGRA */
        case 0x26387630: case 0x2d387630: case 0x26386630: case 0x2d386630:
        case 0x26424741: case 0x2d424741:
            return 8;
        default:return 0;
    }
}

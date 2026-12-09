#include "DVProbePolicy.h"
DVDecoderCandidate dv_decoder_candidate(unsigned profile,unsigned index) {
    if (profile==5) return (DVDecoderCandidate){index<2,false,index==0,true};
    return (DVDecoderCandidate){index==0,true,true,false};
}
bool dv_propagation_matches(DVPropagationState state) {
    return state.attempted && state.set_status==0 && state.get_status==0 &&
        (state.actual==0 || state.actual==1) && state.actual==(state.requested ? 1 : 0);
}
bool dv_conversion_verified(uint64_t converted,uint64_t verified,uint64_t rpus,unsigned profile,unsigned compatibility,bool el) {
    return rpus>0 && converted==rpus && verified==rpus && profile==8 && compatibility==1 && !el;
}

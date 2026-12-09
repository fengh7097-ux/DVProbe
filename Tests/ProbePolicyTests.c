#include "DVProbePolicy.h"
#include <stdio.h>
#include <stdlib.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x);exit(1); } } while (0)
int main(void) {
    DVDecoderCandidate a=dv_decoder_candidate(5,0), b=dv_decoder_candidate(5,1);
    CHECK(a.valid && !a.require_hardware && a.request_x420 && a.require_hardware_readback);
    CHECK(!b.valid); /* Round 4: one new VLC-style manual session, then another API if rejected. */
    CHECK(!dv_decoder_candidate(5,2).valid);
    unsigned profiles[]={0,7,8};
    for (unsigned i=0;i<3;i++) {
        DVDecoderCandidate c=dv_decoder_candidate(profiles[i],0);
        CHECK(c.valid && c.require_hardware && c.request_x420 && !c.require_hardware_readback);
        CHECK(!dv_decoder_candidate(profiles[i],1).valid);
    }
    DVPropagationState s={true,true,0,0,1};
    CHECK(dv_propagation_matches(s));
    s.actual=0;CHECK(!dv_propagation_matches(s)); /* noErr does not mean true */
    s.requested=false;CHECK(dv_propagation_matches(s)); /* false can be successfully applied */
    s.actual=-1;CHECK(!dv_propagation_matches(s));
    s.actual=0;s.get_status=-12900;CHECK(!dv_propagation_matches(s));
    s.get_status=0;s.set_status=-12900;CHECK(!dv_propagation_matches(s));
    s.set_status=0;s.attempted=false;CHECK(!dv_propagation_matches(s));
    CHECK(!dv_conversion_verified(0,0,0,8,1,false,0));
    CHECK(dv_conversion_verified(99,99,99,8,1,false,0));
    CHECK(!dv_conversion_verified(99,98,99,8,1,false,0));
    CHECK(!dv_conversion_verified(98,98,99,8,1,false,0));
    CHECK(!dv_conversion_verified(99,99,99,7,6,false,0));
    CHECK(!dv_conversion_verified(99,99,99,8,4,false,0));
    CHECK(!dv_conversion_verified(99,99,99,8,1,true,0));
    CHECK(!dv_conversion_verified(99,99,99,8,1,false,1)); /* later failure overrides historical 99/99 */
    CHECK(dv_known_pixel_depth(0x26787630)==10); /* &xv0, Apple TN3121 */
    CHECK(dv_known_pixel_depth(0x2d787630)==10); /* -xv0 */
    CHECK(dv_known_pixel_depth(0x78343230)==10);
    CHECK(dv_known_pixel_depth(0x42475241)==8);
    CHECK(dv_known_pixel_depth(0x12345678)==0);
    CHECK(dv_frame_transition(3,3,true)==DV_FRAME_KEEP);
    CHECK(dv_frame_transition(3,4,true)==DV_FRAME_DISCARD);
    CHECK(dv_frame_transition(3,4,false)==DV_FRAME_DISCARD);
    CHECK(dv_frame_transition(3,3,false)==DV_FRAME_RESTART_CLOCK); /* A/B resume keeps the held frame */
    puts("Probe policy: single P5 attempt, unchanged P8/P7 policy and propagation evidence passed");
    return 0;
}

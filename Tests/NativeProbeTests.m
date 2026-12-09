#import "DVProbeSupport.h"
#include <stdio.h>
#include <stdlib.h>
#define CHECK(value,label) do {if (!(value)) {fprintf(stderr,"FAIL %s\n",label);exit(1);}} while(0)
int main(void) {
    @autoreleasepool {
        CVPixelBufferRef pixel=NULL;
        CHECK(CVPixelBufferCreate(kCFAllocatorDefault,64,64,kCVPixelFormatType_32BGRA,NULL,&pixel)==kCVReturnSuccess,"create synthetic pixel");
        DVProbeFrame *frame=[[DVProbeFrame alloc] initWithPixel:pixel pts:CMTimeMake(1,24) duration:CMTimeMake(1,24)];
        CVPixelBufferRelease(pixel);
        CHECK(CVPixelBufferGetWidth(frame.pixel)==64 && !frame.hasRPU && DVPixelDepth(frame.pixel)<10,"retain original pixel without fabricating HDR");
        NSData *data=[NSData dataWithBytes:"x" length:1];CMTime duration=CMTimeMake(1,24);
        DVProbeCache *duplicates=[DVProbeCache new];
        [duplicates append:data pts:kCMTimeZero duration:duration keyframe:YES];
        [duplicates append:data pts:duration duration:duration keyframe:NO];
        [duplicates append:data pts:kCMTimeZero duration:duration keyframe:NO];
        CHECK(![duplicates hasReplayWindowForTarget:kCMTimeZero],"duplicate PTS must be rejected");
        DVProbeCache *cache=[DVProbeCache new];
        [cache append:data pts:kCMTimeZero duration:duration keyframe:YES];
        [cache append:data pts:duration duration:duration timestampSource:@"DTS 替代" keyframe:NO];
        [cache append:data pts:CMTimeMake(2,24) duration:duration keyframe:NO];
        CMVideoFormatDescriptionRef format=NULL;
        CHECK(CMVideoFormatDescriptionCreate(kCFAllocatorDefault,kCMVideoCodecType_HEVC,64,64,NULL,&format)==noErr,"create format only, no decoder");
        DVABResult *result=[cache compareFormat:format specification:nil attributes:@{} target:duration stopped:^BOOL{return YES;}];
        CFRelease(format);
        CHECK([result.report containsString:@"同一转换后输入 2 包"],"stop replay at target AU rather than unrelated future packets");
        CHECK([result.report containsString:@"DTS 替代"],"report timestamp provenance");
        CHECK(!result.onFrame && !result.offFrame,"stopped probe must not pretend to have decoded");
        for (int i=3;i<270;i++) [cache append:data pts:CMTimeMake(i,24) duration:duration keyframe:i%20==0];
        CHECK(![cache hasReplayWindowForTarget:kCMTimeZero],"evict old GOP at packet limit");
        CHECK([cache hasReplayWindowForTarget:CMTimeMake(269,24)],"retain a valid bounded GOP");
        [cache append:[NSMutableData dataWithLength:64*1024*1024+1] pts:CMTimeMake(270,24) duration:duration keyframe:YES];
        CHECK(![cache hasReplayWindowForTarget:CMTimeMake(270,24)],"reject oversized cache entry");
        puts("Native probe support passed: duplicate timestamps, bounded target replay, provenance, stop, memory bounds, original pixel lifetime");
    }
    return 0;
}

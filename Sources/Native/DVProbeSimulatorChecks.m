/* Synthetic lifetime/cache checks only. This entire translation unit is absent on device. */
#import <TargetConditionals.h>
#if TARGET_OS_SIMULATOR
#import "DVProbeSupport.h"
@interface DVProbeSimulatorChecks : NSObject
@end
@implementation DVProbeSimulatorChecks
+ (void)load {
    dispatch_async(dispatch_get_main_queue(),^{
        if (![NSProcessInfo.processInfo.arguments containsObject:@"--probe-smoke-check"]) return;
        NSMutableDictionary *report=[@{@"scope":@"合成缓存边界与原像素生命周期；不验证杜比映射或硬解"} mutableCopy];
        @try {
#define PROBE_CHECK(value) do {if (!(value)) @throw [NSException exceptionWithName:@"ProbeCheck" reason:@#value userInfo:nil];} while(0)
            DVProbeCache *cache=[DVProbeCache new];NSData *data=[NSData dataWithBytes:"x" length:1];
            PROBE_CHECK(![cache hasReplayWindowForTarget:kCMTimeZero]);
            [cache append:data pts:kCMTimeZero duration:CMTimeMake(1,24) keyframe:NO];
            PROBE_CHECK(![cache hasReplayWindowForTarget:kCMTimeZero]);
            for (int i=1;i<=260;i++) [cache append:data pts:CMTimeMake(i,24) duration:CMTimeMake(1,24) keyframe:i%20==0];
            PROBE_CHECK(![cache hasReplayWindowForTarget:kCMTimeZero]);
            PROBE_CHECK([cache hasReplayWindowForTarget:CMTimeMake(259,24)]);
            PROBE_CHECK(![cache hasReplayWindowForTarget:kCMTimeInvalid]);
            @autoreleasepool {
                [cache append:[NSMutableData dataWithLength:64*1024*1024+1] pts:CMTimeMake(261,24) duration:CMTimeMake(1,24) keyframe:YES];
                PROBE_CHECK(![cache hasReplayWindowForTarget:CMTimeMake(261,24)]);
            }
            CVPixelBufferRef pixel=NULL;
            PROBE_CHECK(CVPixelBufferCreate(kCFAllocatorDefault,64,64,kCVPixelFormatType_32BGRA,NULL,&pixel)==kCVReturnSuccess);
            DVProbeFrame *frame=[[DVProbeFrame alloc] initWithPixel:pixel pts:CMTimeMake(1,24) duration:CMTimeMake(1,24)];
            CVPixelBufferRelease(pixel);
            PROBE_CHECK(CVPixelBufferGetWidth(frame.pixel)==64 && !frame.hasRPU && DVPixelDepth(frame.pixel)==0);
            PROBE_CHECK(CMTimeCompare(frame.pts,CMTimeMake(1,24))==0);
            report[@"probe_support"]=@"passed";
            report[@"checks"]=@[@"缺关键帧拒绝",@"256 包淘汰",@"64 MiB 上限",@"无效 PTS 拒绝",@"原像素 retain/release",@"8bit 不冒充 HDR"];
#undef PROBE_CHECK
        } @catch (NSException *error) {report[@"probe_support"]=@"failed";report[@"reason"]=error.reason ?: @"unknown";}
        NSURL *documents=[[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
        NSData *json=[NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:nil];
        [json writeToURL:[documents URLByAppendingPathComponent:@"dvprobe-probe-check.json"] atomically:YES];
    });
}
@end
#endif

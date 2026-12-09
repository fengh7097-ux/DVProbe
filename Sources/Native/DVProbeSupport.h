#import <AVFoundation/AVFoundation.h>
#import <VideoToolbox/VideoToolbox.h>
#import "DVProbePolicy.h"

NS_ASSUME_NONNULL_BEGIN
NSString *DVStatus(OSStatus status);
DVPropagationState DVSetPropagation(VTDecompressionSessionRef session,BOOL enabled);
NSString *DVPropagationDescription(DVPropagationState state);
int DVHardwareReadback(VTDecompressionSessionRef session,OSStatus *status);
unsigned DVPixelDepth(CVPixelBufferRef pixel);

@interface DVProbeFrame : NSObject
@property(nonatomic,readonly) CVPixelBufferRef pixel;
@property(nonatomic,readonly) CMTime pts;
@property(nonatomic,readonly) CMTime duration;
@property(nonatomic) NSUInteger epoch;
@property(nonatomic,readonly) BOOL hasRPU;
@property(nonatomic,readonly) NSString *rpuDescription;
@property(nonatomic,readonly) NSString *attachmentKeys;
- (instancetype)initWithPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration;
@end

@interface DVABResult : NSObject
@property(nonatomic,strong,nullable) DVProbeFrame *onFrame;
@property(nonatomic,strong,nullable) DVProbeFrame *offFrame;
@property(nonatomic,copy) NSString *report;
@end

/* Only converted compressed bytes, never addresses/headers. Bounded to 64 MiB / 256 AUs. */
@interface DVProbeCache : NSObject
- (void)append:(NSData *)data pts:(CMTime)pts duration:(CMTime)duration keyframe:(BOOL)keyframe;
- (void)append:(NSData *)data pts:(CMTime)pts duration:(CMTime)duration timestampSource:(NSString *)source keyframe:(BOOL)keyframe;
- (BOOL)hasReplayWindowForTarget:(CMTime)target;
- (DVABResult *)compareFormat:(CMVideoFormatDescriptionRef)format
               specification:(nullable NSDictionary *)specification attributes:(NSDictionary *)attributes
                      target:(CMTime)target stopped:(BOOL (^)(void))stopped;
@end
NS_ASSUME_NONNULL_END

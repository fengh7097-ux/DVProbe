#import <AVFoundation/AVFoundation.h>
NS_ASSUME_NONNULL_BEGIN
@interface DVNativePlayer : NSObject
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer
                  diagnostics:(void (^)(NSString *))diagnostics NS_SWIFT_NAME(init(layer:diagnostics:));
- (void)playURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers NS_SWIFT_NAME(play(url:headers:));
- (void)stop;
- (void)setMetadataPropagationEnabled:(BOOL)enabled NS_SWIFT_NAME(setMetadataPropagation(enabled:));
- (void)requestSameFrameProbe;
- (void)resumePlayback;
@end
NS_ASSUME_NONNULL_END

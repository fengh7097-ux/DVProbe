#import <AVFoundation/AVFoundation.h>
NS_ASSUME_NONNULL_BEGIN
typedef NS_ENUM(NSInteger, DVWrongRPUAction) {
    DVWrongRPUActionMarkDark, DVWrongRPUActionFreezeBright, DVWrongRPUActionOriginal,
    DVWrongRPUActionWrongDark, DVWrongRPUActionRemove
};
typedef NS_ENUM(NSInteger,DVNativeDiagnosticKind) {
    DVNativeDiagnosticKindSnapshot,
    DVNativeDiagnosticKindForcedSnapshot,
    DVNativeDiagnosticKindFormat,
    DVNativeDiagnosticKindEvent,
    DVNativeDiagnosticKindFinished
};
@interface DVNativePlayer : NSObject
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer
                  diagnostics:(void (^)(NSString *))diagnostics NS_SWIFT_NAME(init(layer:diagnostics:));
// History can arrive on the native worker after stop; overlay updates are main-queue only.
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer
                  diagnostics:(void (^)(NSString *))diagnostics
                      history:(void (^ _Nullable)(NSString *,DVNativeDiagnosticKind))history NS_SWIFT_NAME(init(layer:diagnostics:history:));
- (void)playURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers NS_SWIFT_NAME(play(url:headers:));
- (void)stop;
- (void)setMetadataPropagationEnabled:(BOOL)enabled NS_SWIFT_NAME(setMetadataPropagation(enabled:));
- (void)requestSameFrameProbe;
- (void)requestWrongRPUAction:(DVWrongRPUAction)action NS_SWIFT_NAME(requestRPUAction(_:));
- (void)resumePlayback;
@end
NS_ASSUME_NONNULL_END

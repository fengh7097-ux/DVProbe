#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const DVWrongRPUErrorDomain;

typedef NS_ERROR_ENUM(DVWrongRPUErrorDomain, DVWrongRPUErrorCode) {
    DVWrongRPUErrorNoDarkFrame = 1,
    DVWrongRPUErrorTimestamp,
    DVWrongRPUErrorMissingRPU,
    DVWrongRPUErrorIdenticalRPU,
    DVWrongRPUErrorUnsupportedFrame,
    DVWrongRPUErrorLuma,
    DVWrongRPUErrorAttachments,
    DVWrongRPUErrorPixelChanged,
    DVWrongRPUErrorVariant
};

typedef NS_ENUM(NSInteger, DVWrongRPUVariant) {
    DVWrongRPUVariantOriginal,
    DVWrongRPUVariantWrongDark,
    DVWrongRPUVariantNoRPU
};

@interface DVWrongRPUResult : NSObject
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

@property(nonatomic, readonly) CMTime pts;
@property(nonatomic, readonly) DVWrongRPUVariant currentVariant;
@property(nonatomic, readonly, copy) NSString *report;

// On the player worker only, after the renderer has flushed and removed its displayed image.
// The result retains the original bright frame. The returned pixel is borrowed.
- (nullable CVPixelBufferRef)selectVariant:(DVWrongRPUVariant)variant
                                    error:(NSError * _Nullable * _Nullable)error CF_RETURNS_NOT_RETAINED;
// Flush before restoring. Call before resuming playback or releasing any mutated result.
- (BOOL)restoreOriginal:(NSError * _Nullable * _Nullable)error;
@end

@interface DVWrongRPUProbe : NSObject
// The caller restricts captures to the same P7 → P8.1 source and serializes access.
- (BOOL)rememberDarkPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts error:(NSError * _Nullable * _Nullable)error;
// Construction takes a read-only snapshot. Editing starts with selectVariant:error:.
- (nullable DVWrongRPUResult *)freezeBrightPixel:(CVPixelBufferRef)pixel
                                            pts:(CMTime)pts
                                          error:(NSError * _Nullable * _Nullable)error;
- (void)reset;
@end

NS_ASSUME_NONNULL_END

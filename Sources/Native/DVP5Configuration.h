#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
@interface DVP5Configuration : NSObject
@property(nonatomic,readonly) BOOL complete;
@property(nonatomic,readonly) NSUInteger inputLengthSize;
@property(nonatomic,readonly) BOOL hasMeasuredFraming;
@property(nonatomic,readonly) NSString *summary;
- (nullable instancetype)initWithHVCC:(NSData *)record error:(NSString * _Nullable * _Nullable)error;
- (BOOL)inspectSample:(const uint8_t *)bytes length:(size_t)length error:(NSString * _Nullable * _Nullable)error;
- (nullable NSData *)canonicalHVCC;
@end
NSString *DVDescribeFormat(CMVideoFormatDescriptionRef format);
NS_ASSUME_NONNULL_END

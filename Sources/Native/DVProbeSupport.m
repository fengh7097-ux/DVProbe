#import "DVProbeSupport.h"
#import <CommonCrypto/CommonDigest.h>

NSString *DVStatus(OSStatus status) {
    return [NSString stringWithFormat:@"%d / 0x%08X",(int)status,(unsigned)status];
}
static int read_bool(VTDecompressionSessionRef session,CFStringRef key,OSStatus *status) {
    CFTypeRef value=NULL;
    *status=VTSessionCopyProperty(session,key,kCFAllocatorDefault,&value);
    int actual=-1;
    if (!*status && value && CFGetTypeID(value)==CFBooleanGetTypeID()) actual=CFBooleanGetValue(value) ? 1 : 0;
    if (value) CFRelease(value);
    return actual;
}
DVPropagationState DVSetPropagation(VTDecompressionSessionRef session,BOOL enabled) {
    DVPropagationState state={true,enabled,0,0,-1};
    state.set_status=VTSessionSetProperty(session,kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,enabled ? kCFBooleanTrue : kCFBooleanFalse);
    state.actual=read_bool(session,kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,&state.get_status);
    return state;
}
NSString *DVPropagationDescription(DVPropagationState state) {
    if (!state.attempted) return @"未设置 / 未读回";
    return [NSString stringWithFormat:@"请求=%@；Set %@；Get %@；实际=%@；%@",
        state.requested ? @"true" : @"false",DVStatus(state.set_status),DVStatus(state.get_status),
        state.actual<0 ? @"未知（非布尔或无法读取）" : (state.actual ? @"true" : @"false"),
        dv_propagation_matches(state) ? @"设置与读回一致" : @"未确认生效"];
}
int DVHardwareReadback(VTDecompressionSessionRef session,OSStatus *status) {
    return read_bool(session,kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,status);
}
unsigned DVPixelDepth(CVPixelBufferRef pixel) {
    OSType type=CVPixelBufferGetPixelFormatType(pixel);
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 180000 || __MAC_OS_X_VERSION_MAX_ALLOWED >= 150000
    if (@available(iOS 18.0,macOS 15.0,*)) {
        CFDictionaryRef description=CVPixelFormatDescriptionCreateWithPixelFormatType(kCFAllocatorDefault,type);
        unsigned depth=0;
        if (description) {
            CFTypeRef bits=CFDictionaryGetValue(description,kCVPixelFormatBitsPerComponent);
            int32_t value=0;
            if (bits && CFGetTypeID(bits)==CFNumberGetTypeID() && CFNumberGetValue(bits,kCFNumberSInt32Type,&value) && value>0) depth=(unsigned)value;
            CFRelease(description);
        }
        if (depth) return depth;
    }
#endif
    if (type==kCVPixelFormatType_64RGBAHalf) return 16;
    if (type==kCVPixelFormatType_128RGBAFloat) return 32;
    return dv_known_pixel_depth(type); /* Unknown is not proof of >=10 bits. */
}
static NSString *digest_data(NSData *data) {
    if (!data) return @"无 CFData";
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes,(CC_LONG)data.length,hash);
    NSMutableString *s=[NSMutableString string];
    for (unsigned i=0;i<sizeof(hash);i++) [s appendFormat:@"%02x",hash[i]];
    return s;
}
@implementation DVProbeFrame
- (instancetype)initWithPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration {
    if ((self=[super init])) {
        _pixel=CVPixelBufferRetain(pixel);_pts=pts;_duration=duration;
        NSMutableSet *keys=[NSMutableSet set];NSMutableArray *rpu=[NSMutableArray array];
        CVAttachmentMode modes[]={kCVAttachmentMode_ShouldPropagate,kCVAttachmentMode_ShouldNotPropagate};
        for (unsigned i=0;i<2;i++) {
            CFDictionaryRef raw=CVBufferCopyAttachments(pixel,modes[i]);
            if (!raw) continue;
            NSDictionary *attachments=(__bridge NSDictionary *)raw;
            for (id key in attachments) {
                NSString *name=[key description];[keys addObject:name];
                if ([name rangeOfString:@"DolbyVisionRPUData" options:NSCaseInsensitiveSearch].location!=NSNotFound) {
                    _hasRPU=YES;
                    id value=attachments[key];
                    if ([value isKindOfClass:NSData.class]) [rpu addObject:[NSString stringWithFormat:@"%@ %lu字节 SHA256=%@",i ? @"不传播附件" : @"传播附件",(unsigned long)[value length],digest_data(value)]];
                    else [rpu addObject:[NSString stringWithFormat:@"%@（类型 %@，不是 CFData）",name,NSStringFromClass([value class])]];
                }
            }
            CFRelease(raw);
        }
        _attachmentKeys=[[[keys allObjects] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "];
        if (!_attachmentKeys.length) _attachmentKeys=@"无";
        _rpuDescription=rpu.count ? [rpu componentsJoinedByString:@"；"] : @"无 DolbyVisionRPUData 附件";
    } return self;
}
- (void)dealloc { CVPixelBufferRelease(_pixel); }
@end

@interface DVCompressedAU : NSObject
@property(nonatomic,strong) NSData *data;
@property(nonatomic) CMTime pts;
@property(nonatomic) CMTime duration;
@property(nonatomic) BOOL keyframe;
@property(nonatomic,copy) NSString *timestampSource;
@end
@implementation DVCompressedAU
@end
@implementation DVABResult
- (instancetype)init { if ((self=[super init])) _report=@"同帧探针尚未运行";return self; }
@end
@interface DVCapture : NSObject
@property(nonatomic) CMTime target;
@property(nonatomic,strong) DVProbeFrame *frame;
@property(nonatomic) OSStatus error;
@end
@implementation DVCapture
@end
static void capture_output(void *context,void *source,OSStatus status,VTDecodeInfoFlags flags,CVImageBufferRef pixel,CMTime pts,CMTime duration) {
    (void)source;(void)flags;
    DVCapture *capture=(__bridge DVCapture *)context;
    @synchronized (capture) {
        if (status) capture.error=status;
        if (pixel && !capture.frame && CMTIME_IS_NUMERIC(pts) && CMTimeCompare(pts,capture.target)==0)
            capture.frame=[[DVProbeFrame alloc] initWithPixel:pixel pts:pts duration:duration];
    }
}
static NSString *pixel_digest(CVPixelBufferRef pixel) {
    if (CVPixelBufferLockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly)!=kCVReturnSuccess) return @"不可读取";
    CC_SHA256_CTX hash;CC_SHA256_Init(&hash);BOOL supported=YES;
    OSType format=CVPixelBufferGetPixelFormatType(pixel);
    size_t planes=CVPixelBufferGetPlaneCount(pixel);
    if (planes==2 && (format==kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange || format==0x78663230)) {
        for (size_t p=0;p<2;p++) {
            const uint8_t *base=CVPixelBufferGetBaseAddressOfPlane(pixel,p);
            size_t rowBytes=CVPixelBufferGetBytesPerRowOfPlane(pixel,p);
            size_t visible=CVPixelBufferGetWidthOfPlane(pixel,p)*(p==0 ? 2 : 4);
            size_t rows=CVPixelBufferGetHeightOfPlane(pixel,p);
            if (!base || visible>rowBytes) {supported=NO;break;}
            for (size_t y=0;y<rows;y++) CC_SHA256_Update(&hash,base+y*rowBytes,(CC_LONG)visible);
        }
    } else if (!planes && (format==kCVPixelFormatType_64RGBAHalf || format==kCVPixelFormatType_128RGBAFloat)) {
        const uint8_t *base=CVPixelBufferGetBaseAddress(pixel);
        size_t visible=CVPixelBufferGetWidth(pixel)*(format==kCVPixelFormatType_64RGBAHalf ? 8 : 16);
        size_t stride=CVPixelBufferGetBytesPerRow(pixel);
        if (!base || visible>stride) supported=NO;
        else for (size_t y=0;y<CVPixelBufferGetHeight(pixel);y++) CC_SHA256_Update(&hash,base+y*stride,(CC_LONG)visible);
    } else supported=NO;
    unsigned char result[CC_SHA256_DIGEST_LENGTH];CC_SHA256_Final(result,&hash);
    CVPixelBufferUnlockBaseAddress(pixel,kCVPixelBufferLock_ReadOnly);
    if (!supported) return @"未支持此像素格式的摘要（不作相同/不同判断）";
    NSMutableString *text=[NSMutableString string];
    for (unsigned i=0;i<sizeof(result);i++) [text appendFormat:@"%02x",result[i]];
    return text;
}
@implementation DVProbeCache {
    NSMutableArray<DVCompressedAU *> *_units;
    NSUInteger _bytes;
}
- (instancetype)init { if ((self=[super init])) _units=[NSMutableArray array];return self; }
- (void)append:(NSData *)data pts:(CMTime)pts duration:(CMTime)duration keyframe:(BOOL)keyframe {
    [self append:data pts:pts duration:duration timestampSource:@"未提供" keyframe:keyframe];
}
- (void)append:(NSData *)data pts:(CMTime)pts duration:(CMTime)duration timestampSource:(NSString *)source keyframe:(BOOL)keyframe {
    DVCompressedAU *unit=[DVCompressedAU new];unit.data=data;unit.pts=pts;unit.duration=duration;unit.keyframe=keyframe;unit.timestampSource=source;
    [_units addObject:unit];_bytes+=data.length;
    while (_bytes>64*1024*1024 || _units.count>256) {_bytes-=_units.firstObject.data.length;[_units removeObjectAtIndex:0];}
}
- (NSRange)replayRangeForTarget:(CMTime)target reason:(NSString **)reason {
    if (reason) *reason=@"缓存内没有目标帧及其前置关键帧（上限 64 MiB / 256 包）";
    if (!CMTIME_IS_NUMERIC(target)) return NSMakeRange(NSNotFound,0);
    NSInteger targetIndex=-1,start=-1;
    for (NSUInteger i=0;i<_units.count;i++) if (CMTIME_IS_NUMERIC(_units[i].pts) && CMTimeCompare(_units[i].pts,target)==0) {
        if (targetIndex>=0) {if (reason) *reason=@"目标时间戳重复，无法证明同一 AU；拒绝含糊的同帧对照";return NSMakeRange(NSNotFound,0);}
        targetIndex=(NSInteger)i;
    }
    if (targetIndex>=0) for (NSInteger i=0;i<=targetIndex;i++) if (_units[(NSUInteger)i].keyframe) start=i;
    if (start<0) return NSMakeRange(NSNotFound,0);
    for (NSInteger i=start;i<=targetIndex;i++) for (NSInteger j=start;j<i;j++) if (CMTimeCompare(_units[(NSUInteger)i].pts,_units[(NSUInteger)j].pts)==0) {
        if (reason) *reason=@"回放 GOP 有重复时间戳，无法保证帧身份，已拒绝";return NSMakeRange(NSNotFound,0);
    }
    /* Input is in decoding order. FinishDelayedFrames releases the target without decoding later AUs. */
    return NSMakeRange((NSUInteger)start,(NSUInteger)(targetIndex-start+1));
}
- (BOOL)hasReplayWindowForTarget:(CMTime)target {return [self replayRangeForTarget:target reason:NULL].location!=NSNotFound;}
- (DVABResult *)compareFormat:(CMVideoFormatDescriptionRef)format specification:(NSDictionary *)specification attributes:(NSDictionary *)attributes target:(CMTime)target stopped:(BOOL (^)(void))stopped {
    DVABResult *result=[DVABResult new];
    NSString *reason=nil;NSRange range=[self replayRangeForTarget:target reason:&reason];
    if (range.location==NSNotFound) {result.report=[@"同帧探针未完成：" stringByAppendingString:reason];return result;}
    NSArray<DVCompressedAU *> *units=[_units subarrayWithRange:range];
    CC_SHA256_CTX inputHash;CC_SHA256_Init(&inputHash);
    for (DVCompressedAU *unit in units) CC_SHA256_Update(&inputHash,unit.data.bytes,(CC_LONG)unit.data.length);
    unsigned char bytes[CC_SHA256_DIGEST_LENGTH];CC_SHA256_Final(bytes,&inputHash);
    NSMutableString *inputDigest=[NSMutableString string];for (unsigned i=0;i<sizeof(bytes);i++) [inputDigest appendFormat:@"%02x",bytes[i]];
    NSMutableString *report=[NSMutableString stringWithFormat:@"同帧探针：目标时间=%.6fs（%@）；同一转换后输入 %lu 包\n输入 SHA256=%@",CMTimeGetSeconds(target),units.lastObject.timestampSource,(unsigned long)units.count,inputDigest];
    NSMutableArray<NSString *> *pixelDigests=[NSMutableArray array];
    for (unsigned mode=0;mode<2 && !stopped();mode++) {
        BOOL enabled=mode==0;VTDecompressionSessionRef session=NULL;
        DVCapture *capture=[DVCapture new];capture.target=target;
        VTDecompressionOutputCallbackRecord callback={capture_output,(__bridge void *)capture};
        OSStatus status=VTDecompressionSessionCreate(kCFAllocatorDefault,format,(__bridge CFDictionaryRef)specification,(__bridge CFDictionaryRef)attributes,&callback,&session);
        [report appendFormat:@"\n%@档 Create OSStatus=%@",enabled ? @"开" : @"关",DVStatus(status)];
        if (status || !session) {if (session) {VTDecompressionSessionInvalidate(session);CFRelease(session);}break;}
        DVPropagationState propagation=DVSetPropagation(session,enabled);
        [report appendFormat:@"\n%@",DVPropagationDescription(propagation)];
        if (dv_propagation_matches(propagation)) {
            for (DVCompressedAU *unit in units) {
                if (stopped()) break;
                @autoreleasepool {
                    CMBlockBufferRef block=NULL;CMSampleBufferRef sample=NULL;
                    status=CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,NULL,unit.data.length,kCFAllocatorDefault,NULL,0,unit.data.length,0,&block);
                    if (!status) status=CMBlockBufferReplaceDataBytes(unit.data.bytes,block,0,unit.data.length);
                    CMSampleTimingInfo timing={unit.duration,unit.pts,kCMTimeInvalid};size_t size=unit.data.length;
                    if (!status) status=CMSampleBufferCreateReady(kCFAllocatorDefault,block,format,1,1,&timing,1,&size,&sample);
                    if (!status) status=VTDecompressionSessionDecodeFrame(session,sample,0,NULL,NULL);
                    if (sample) CFRelease(sample);if (block) CFRelease(block);
                }
                if (status || capture.error) break;
            }
            if (!status) status=VTDecompressionSessionFinishDelayedFrames(session);
            OSStatus wait=VTDecompressionSessionWaitForAsynchronousFrames(session);if (!status) status=wait;
            if (!status) status=capture.error;
            OSStatus hardwareStatus=0;int hardware=DVHardwareReadback(session,&hardwareStatus);
            unsigned depth=capture.frame ? DVPixelDepth(capture.frame.pixel) : 0;
            [report appendFormat:@"\nDecode/Finish/Wait OSStatus=%@；硬解实际=%@（Get %@）；位深=%u",DVStatus(status),hardware<0 ? @"未知" : (hardware ? @"true" : @"false"),DVStatus(hardwareStatus),depth];
            if (!status && hardware==1 && depth>=10 && capture.frame && !stopped()) {
                if (enabled) result.onFrame=capture.frame;else result.offFrame=capture.frame;
                NSString *digest=pixel_digest(capture.frame.pixel);[pixelDigests addObject:digest];
                [report appendFormat:@"\n像素 SHA256=%@\nRPU：%@",digest,capture.frame.rpuDescription];
            } else [report appendString:@"\n此档无合格的同 PTS 硬解帧，不计为成功。"];
        }
        VTDecompressionSessionInvalidate(session);CFRelease(session);
        if (!result.onFrame && enabled) break;
    }
    if (result.onFrame && result.offFrame) {
        [report appendFormat:@"\n软件对照：两档属性 true/false 均已读回；RPU 附件：开=%@ / 关=%@。",result.onFrame.hasRPU ? @"有" : @"无",result.offFrame.hasRPU ? @"有" : @"无"];
        if (pixelDigests.count==2 && pixelDigests[0].length==64 && pixelDigests[1].length==64)
            [report appendFormat:@"原始解码像素%@。",[pixelDigests[0] isEqualToString:pixelDigests[1]] ? @"相同" : @"不同"];
        else [report appendString:@"此格式无法比较原始像素摘要。"];
        if (result.onFrame.hasRPU!=result.offFrame.hasRPU) [report appendString:@"已检测到 VT 输出端的逐帧杜比元数据传播差异。"];
        [report appendString:@"\n同帧 A/B 已准备；开关切换原系统像素缓冲及附件。像素/附件差异只证明此边界的差异；相同不能判杜比关闭。"];
    } else [report appendString:@"\n同帧 A/B 不完整，不进行伪切换。"];
    [report appendString:@"\n最终屏幕是否应用杜比映射：无公开消费回执，仍未直接验证。"];
    result.report=report;return result;
}
@end

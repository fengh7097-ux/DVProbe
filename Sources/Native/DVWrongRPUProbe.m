#import "DVWrongRPUProbe.h"
#import <CommonCrypto/CommonDigest.h>
#import <IOSurface/IOSurfaceRef.h>
#include <string.h>

NSErrorDomain const DVWrongRPUErrorDomain = @"DVWrongRPUErrorDomain";

static NSString *const DVWrongRPUKey = @"DolbyVisionRPUData";
static const CVAttachmentMode DVAttachmentModes[] = {
    kCVAttachmentMode_ShouldPropagate, kCVAttachmentMode_ShouldNotPropagate
};
static const double DVLumaMeanGap = 0.03;
static const double DVLumaP90Gap = 0.05;

static void DVWrongRPUSetError(NSError **error, DVWrongRPUErrorCode code, NSString *detail) {
    if (error) {
        *error = [NSError errorWithDomain:DVWrongRPUErrorDomain code:code
                                userInfo:@{NSLocalizedDescriptionKey: detail}];
    }
}

static NSString *DVWrongRPUHex(const unsigned char hash[CC_SHA256_DIGEST_LENGTH]) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (unsigned i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", (unsigned)hash[i]];
    return hex;
}

static NSString *DVWrongRPUSHA(const void *bytes, size_t length) {
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes, (CC_LONG)length, hash);
    return DVWrongRPUHex(hash);
}

static NSArray<NSDictionary *> *DVWrongRPUCopyAttachments(CVPixelBufferRef pixel) {
    NSDictionary *propagating = CFBridgingRelease(CVBufferCopyAttachments(pixel, DVAttachmentModes[0]));
    NSDictionary *local = CFBridgingRelease(CVBufferCopyAttachments(pixel, DVAttachmentModes[1]));
    return @[propagating ?: @{}, local ?: @{}];
}

static NSDictionary *DVWrongRPUCopySurfaceValues(IOSurfaceRef surface) {
    NSDictionary *values = CFBridgingRelease(IOSurfaceCopyAllValues(surface));
    return values ?: @{};
}

static BOOL DVWrongRPUEqual(id lhs, id rhs) {
    return lhs == rhs || [lhs isEqual:rhs];
}

static NSDictionary *DVWrongRPUReplacing(NSDictionary *original, NSData *rpu) {
    NSMutableDictionary *remaining = [original mutableCopy];
    remaining[DVWrongRPUKey] = rpu;
    return remaining;
}

@interface DVWrongRPUPixelEvidence : NSObject
@property(nonatomic, copy) NSString *allocationSHA;
@property(nonatomic, copy) NSString *visibleSHA;
@property(nonatomic) size_t allocationBytes;
@property(nonatomic) double meanY;
@property(nonatomic) double p90Y;
@property(nonatomic) size_t sampleCount;
@end

@implementation DVWrongRPUPixelEvidence
@end

static DVWrongRPUPixelEvidence *DVWrongRPUSnapshot(CVPixelBufferRef pixel, IOSurfaceRef surface,
                                                  BOOL sampleLuma, NSError **error) {
    OSType format = CVPixelBufferGetPixelFormatType(pixel);
    BOOL fullRange = format == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange;
    size_t allocationSize = IOSurfaceGetAllocSize(surface);
    if ((!fullRange && format != kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        || CVPixelBufferGetPlaneCount(pixel) != 2 || IOSurfaceGetPlaneCount(surface) != 2
        || !allocationSize || allocationSize > 128 * 1024 * 1024) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame, @"此帧没有可核验的 x420／xf20 双平面布局，或 IOSurface 分配超出探针范围。");
        return nil;
    }

    CVReturn cvStatus = CVPixelBufferLockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    if (cvStatus != kCVReturnSuccess) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame,
                           [NSString stringWithFormat:@"无法只读锁定亮度与像素平面，CVReturn=%d。", cvStatus]);
        return nil;
    }
    uint32_t initialSeed = IOSurfaceGetSeed(surface);
    const uintptr_t allocationStart = (uintptr_t)IOSurfaceGetBaseAddress(surface);
    CC_SHA256_CTX visibleContext;
    CC_SHA256_Init(&visibleContext);
    BOOL validLayout = allocationStart != 0;
    size_t samples = 0;
    unsigned histogram[1024] = {0};
    uint64_t codeSum = 0;

    for (size_t plane = 0; validLayout && plane < 2; plane++) {
        const uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
        size_t width = CVPixelBufferGetWidthOfPlane(pixel, plane);
        size_t height = CVPixelBufferGetHeightOfPlane(pixel, plane);
        size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
        size_t elementBytes = plane == 0 ? 2 : 4;
        uintptr_t address = (uintptr_t)base;
        if (!width || !height || !stride || width > stride / elementBytes || address < allocationStart
            || address - allocationStart >= allocationSize
            || height > (allocationSize - (address - allocationStart)) / stride) {
            validLayout = NO;
            break;
        }
        size_t visibleBytes = width * elementBytes;
        for (size_t y = 0; y < height; y++) {
            CC_SHA256_Update(&visibleContext, base + y * stride, (CC_LONG)visibleBytes);
        }
        if (plane != 0 || !sampleLuma) continue;

        size_t columns = MIN(width, (size_t)64);
        size_t rows = MIN(height, (size_t)64);
        for (size_t y = 0; y < rows; y++) {
            const uint8_t *row = base + ((2 * y + 1) * height / (2 * rows)) * stride;
            for (size_t x = 0; x < columns; x++) {
                uint16_t word;
                memcpy(&word, row + ((2 * x + 1) * width / (2 * columns)) * 2, sizeof(word));
                unsigned code = CFSwapInt16LittleToHost(word) >> 6;
                if (!fullRange) code = MIN(MAX(code, 64u), 940u);
                histogram[code]++;
                codeSum += code;
                samples++;
            }
        }
    }
    unsigned char visibleHash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(visibleHash, &visibleContext);
    cvStatus = CVPixelBufferUnlockBaseAddress(pixel, kCVPixelBufferLock_ReadOnly);
    if (!validLayout || cvStatus != kCVReturnSuccess) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame,
                           [NSString stringWithFormat:@"像素平面不在可核验的 IOSurface 分配范围内，或解锁失败，CVReturn=%d。", cvStatus]);
        return nil;
    }

    uint32_t startSeed = 0, endSeed = 0;
    kern_return_t surfaceStatus = IOSurfaceLock(surface, kIOSurfaceLockReadOnly, &startSeed);
    if (surfaceStatus != KERN_SUCCESS) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame,
                           [NSString stringWithFormat:@"无法只读锁定 IOSurface 完整分配，状态=%d。", surfaceStatus]);
        return nil;
    }
    const void *allocationBase = IOSurfaceGetBaseAddress(surface);
    NSString *allocationSHA = allocationBase ? DVWrongRPUSHA(allocationBase, allocationSize) : nil;
    surfaceStatus = IOSurfaceUnlock(surface, kIOSurfaceLockReadOnly, &endSeed);
    if (!allocationSHA || surfaceStatus != KERN_SUCCESS) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame,
                           [NSString stringWithFormat:@"无法读完 IOSurface 完整分配，状态=%d。", surfaceStatus]);
        return nil;
    }
    if (initialSeed != startSeed || startSeed != endSeed) {
        DVWrongRPUSetError(error, DVWrongRPUErrorPixelChanged, @"两次像素只读采样期间 IOSurface 发生变化。");
        return nil;
    }

    DVWrongRPUPixelEvidence *evidence = [DVWrongRPUPixelEvidence new];
    evidence.allocationSHA = allocationSHA;
    evidence.visibleSHA = DVWrongRPUHex(visibleHash);
    evidence.allocationBytes = allocationSize;
    evidence.sampleCount = samples;
    if (samples) {
        const double minimum = fullRange ? 0 : 64;
        const double range = fullRange ? 1023 : 876;
        evidence.meanY = ((double)codeSum / samples - minimum) / range;
        size_t rank = (samples * 9 + 9) / 10;
        size_t seen = 0;
        for (size_t code = 0; code < 1024; code++) {
            seen += histogram[code];
            if (seen >= rank) {
                evidence.p90Y = (code - minimum) / range;
                break;
            }
        }
    }
    return evidence;
}

@interface DVWrongRPUCapture : NSObject
@property(nonatomic, copy) NSData *rpu;
@property(nonatomic) CMTime pts;
@property(nonatomic) OSType format;
@property(nonatomic) size_t width;
@property(nonatomic) size_t height;
@property(nonatomic) NSUInteger attachmentIndex;
@property(nonatomic) BOOL hasSurfaceRPU;
@property(nonatomic, strong) DVWrongRPUPixelEvidence *pixels;
@end

@implementation DVWrongRPUCapture
@end

static DVWrongRPUCapture *DVWrongRPUReadCapture(CVPixelBufferRef pixel, CMTime pts,
                                                NSArray<NSDictionary *> *attachments,
                                                NSDictionary *surfaceValues, NSError **error) {
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixel);
    if (!surface) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame, @"系统输出帧没有 IOSurface，无法核验同帧像素及底层 RPU。");
        return nil;
    }
    if (!CMTIME_IS_NUMERIC(pts) || pts.timescale <= 0) {
        DVWrongRPUSetError(error, DVWrongRPUErrorTimestamp, @"系统输出帧没有可核验的原始 PTS。");
        return nil;
    }

    BOOL inPropagating = attachments[0][DVWrongRPUKey] != nil;
    BOOL inLocal = attachments[1][DVWrongRPUKey] != nil;
    CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
    CFTypeRef raw = CVBufferCopyAttachment(pixel, (__bridge CFStringRef)DVWrongRPUKey, &mode);
    id value = CFBridgingRelease(raw);
    BOOL boundedRPU = value && CFGetTypeID((__bridge CFTypeRef)value) == CFDataGetTypeID()
        && [(NSData *)value length] > 0 && [(NSData *)value length] <= 1024 * 1024;
    if (!boundedRPU) {
        DVWrongRPUSetError(error, DVWrongRPUErrorMissingRPU, @"系统输出帧没有可用的非空 DolbyVisionRPUData（CFData）。");
        return nil;
    }
    NSUInteger index = inPropagating ? 0 : 1;
    if (inPropagating == inLocal || mode != DVAttachmentModes[index]
        || !DVWrongRPUEqual(value, attachments[index][DVWrongRPUKey])) {
        DVWrongRPUSetError(error, DVWrongRPUErrorAttachments, @"系统 RPU 的附件字典与独立读回不一致，无法确认原附件模式。");
        return nil;
    }
    id surfaceRPU = CFBridgingRelease(IOSurfaceCopyValue(surface, (__bridge CFStringRef)DVWrongRPUKey));
    if (!DVWrongRPUEqual(surfaceRPU, surfaceValues[DVWrongRPUKey])
        || (surfaceRPU && !DVWrongRPUEqual(surfaceRPU, value))) {
        DVWrongRPUSetError(error, DVWrongRPUErrorAttachments, @"系统输出的 IOSurface 与 CVBuffer RPU 读回不一致，已停止对照。");
        return nil;
    }

    CFTypeRef transfer = CVBufferCopyAttachment(pixel, kCVImageBufferTransferFunctionKey, NULL);
    BOOL isPQ = transfer && CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ);
    if (transfer) CFRelease(transfer);
    if (!isPQ) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame, @"输出帧未读回 SMPTE ST 2084（PQ）传递函数，无法比较 PQ Y′ 码值。");
        return nil;
    }

    DVWrongRPUPixelEvidence *pixels = DVWrongRPUSnapshot(pixel, surface, YES, error);
    if (!pixels) return nil;
    DVWrongRPUCapture *capture = [DVWrongRPUCapture new];
    capture.rpu = [NSData dataWithBytes:[(NSData *)value bytes] length:[(NSData *)value length]];
    capture.pts = pts;
    capture.format = CVPixelBufferGetPixelFormatType(pixel);
    capture.width = CVPixelBufferGetWidth(pixel);
    capture.height = CVPixelBufferGetHeight(pixel);
    capture.attachmentIndex = index;
    capture.hasSurfaceRPU = surfaceRPU != nil;
    capture.pixels = pixels;
    return capture;
}

static NSString *DVWrongRPUDescribeCapture(DVWrongRPUCapture *capture) {
    DVWrongRPUPixelEvidence *pixels = capture.pixels;
    return [NSString stringWithFormat:
            @"PTS=%lld/%d（%.3f 秒，epoch %lld），PQ Y′ 归一化均值=%.4f，P90=%.4f（%zu 点）\n"
             "RPU=%lu 字节 SHA-256=%@（%@，IOSurface 同名值%@）\n"
             "可见平面 SHA-256=%@\n全分配（%zu 字节，含填充）SHA-256=%@",
            (long long)capture.pts.value, capture.pts.timescale, CMTimeGetSeconds(capture.pts),
            (long long)capture.pts.epoch, pixels.meanY, pixels.p90Y, pixels.sampleCount,
            (unsigned long)capture.rpu.length, DVWrongRPUSHA(capture.rpu.bytes, capture.rpu.length),
            capture.attachmentIndex ? @"不传播" : @"传播", capture.hasSurfaceRPU ? @"存在" : @"未见",
            pixels.visibleSHA, pixels.allocationBytes, pixels.allocationSHA];
}

@interface DVWrongRPUResult ()
- (instancetype)initWithBrightPixel:(CVPixelBufferRef)brightPixel
                              dark:(DVWrongRPUCapture *)dark
                            bright:(DVWrongRPUCapture *)bright
                       attachments:(NSArray<NSDictionary *> *)attachments
                     surfaceValues:(NSDictionary *)surfaceValues;
@end

@implementation DVWrongRPUResult {
    CVPixelBufferRef _pixel;
    IOSurfaceRef _surface; // Borrowed from the retained original pixel.
    DVWrongRPUCapture *_dark;
    DVWrongRPUCapture *_bright;
    NSArray<NSDictionary *> *_originalAttachments;
    NSDictionary *_originalSurfaceValues;
    NSString *_evidenceReport;
    BOOL _verified;
}

- (instancetype)initWithBrightPixel:(CVPixelBufferRef)brightPixel
                              dark:(DVWrongRPUCapture *)dark
                            bright:(DVWrongRPUCapture *)bright
                       attachments:(NSArray<NSDictionary *> *)attachments
                     surfaceValues:(NSDictionary *)surfaceValues {
    self = [super init];
    if (self) {
        _pixel = CVPixelBufferRetain(brightPixel);
        _surface = CVPixelBufferGetIOSurface(_pixel);
        _dark = dark;
        _bright = bright;
        _pts = bright.pts;
        _originalAttachments = [attachments copy];
        _originalSurfaceValues = [surfaceValues copy];
        _currentVariant = DVWrongRPUVariantOriginal;
        _verified = YES;
        _evidenceReport = [NSString stringWithFormat:
                           @"记暗场\n%@\n定格亮场\n%@\n"
                            "亮场筛选要求均值差 ≥%.2f、P90 差 ≥%.2f。PQ Y′ 为非线性视频码值。"
                            "\n三档共用亮场 PTS、原解码缓冲与同一 IOSurface（ID %u）。",
                           DVWrongRPUDescribeCapture(dark), DVWrongRPUDescribeCapture(bright),
                           DVLumaMeanGap, DVLumaP90Gap, IOSurfaceGetID(_surface)];
    }
    return self;
}

- (void)dealloc {
    CVPixelBufferRelease(_pixel);
}

- (NSString *)report {
    if (!_verified) {
        return [_evidenceReport stringByAppendingString:@"\n当前档位校验失败，已停止对照。"];
    }
    NSString *state = @"原亮 RPU";
    if (_currentVariant == DVWrongRPUVariantWrongDark) state = @"错暗 RPU";
    if (_currentVariant == DVWrongRPUVariantNoRPU) state = @"无 RPU（仅移除 RPU 键）";
    return [NSString stringWithFormat:
            @"%@\n当前已核验档位：%@。附件模式、其他附件和亮场像素均已读回核对。"
             "\n若在原亮 RPU 与错暗 RPU 间来回切换时，亮帧可重复改变，说明本次显示对 RPU 内容有响应。"
             "\n若三档看起来一致，结果与只显示 HDR10 基底相符，也可能受样本或输出路径限制。",
            _evidenceReport, state];
}

- (NSData *)rpuForVariant:(DVWrongRPUVariant)variant {
    switch (variant) {
        case DVWrongRPUVariantOriginal: return _bright.rpu;
        case DVWrongRPUVariantWrongDark: return _dark.rpu;
        case DVWrongRPUVariantNoRPU: return nil;
    }
    return nil;
}

- (BOOL)verifyVariant:(DVWrongRPUVariant)variant error:(NSError **)error {
    if (CVPixelBufferGetIOSurface(_pixel) != _surface) {
        DVWrongRPUSetError(error, DVWrongRPUErrorPixelChanged, @"原亮帧的 IOSurface 已变化，已停止对照。");
        return NO;
    }
    NSData *rpu = [self rpuForVariant:variant];
    NSArray<NSDictionary *> *actual = DVWrongRPUCopyAttachments(_pixel);
    NSUInteger index = _bright.attachmentIndex;
    NSDictionary *expected = DVWrongRPUReplacing(_originalAttachments[index], rpu);
    CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
    id actualRPU = CFBridgingRelease(CVBufferCopyAttachment(_pixel, (__bridge CFStringRef)DVWrongRPUKey, &mode));
    NSData *surfaceRPU = _bright.hasSurfaceRPU ? rpu : nil;
    NSDictionary *expectedSurface = DVWrongRPUReplacing(_originalSurfaceValues, surfaceRPU);
    id actualSurfaceRPU = CFBridgingRelease(IOSurfaceCopyValue(_surface, (__bridge CFStringRef)DVWrongRPUKey));
    if (!DVWrongRPUEqual(actualRPU, rpu) || (rpu && mode != DVAttachmentModes[index])
        || ![actual[index] isEqualToDictionary:expected]
        || ![actual[1 - index] isEqualToDictionary:_originalAttachments[1 - index]]
        || !DVWrongRPUEqual(actualSurfaceRPU, surfaceRPU)
        || ![DVWrongRPUCopySurfaceValues(_surface) isEqualToDictionary:expectedSurface]) {
        DVWrongRPUSetError(error, DVWrongRPUErrorAttachments,
                           @"RPU 双通道、附件模式或其他附件的读回偏离预期，已停止对照。");
        return NO;
    }
    DVWrongRPUPixelEvidence *actualPixels = DVWrongRPUSnapshot(_pixel, _surface, NO, error);
    if (!actualPixels) return NO;
    DVWrongRPUPixelEvidence *original = _bright.pixels;
    if (actualPixels.allocationBytes != original.allocationBytes
        || ![actualPixels.allocationSHA isEqualToString:original.allocationSHA]
        || ![actualPixels.visibleSHA isEqualToString:original.visibleSHA]) {
        DVWrongRPUSetError(error, DVWrongRPUErrorPixelChanged,
                           @"亮帧可见平面或含填充的完整 IOSurface 摘要已变化，已停止对照。");
        return NO;
    }
    return YES;
}

- (void)writeRPUForVariant:(DVWrongRPUVariant)variant {
    CFStringRef key = (__bridge CFStringRef)DVWrongRPUKey;
    NSData *rpu = [self rpuForVariant:variant];
    CVAttachmentMode expectedMode = DVAttachmentModes[_bright.attachmentIndex];
    CVAttachmentMode mode = kCVAttachmentMode_ShouldNotPropagate;
    id actual = CFBridgingRelease(CVBufferCopyAttachment(_pixel, key, &mode));
    if (rpu && (!DVWrongRPUEqual(actual, rpu) || mode != expectedMode)) {
        CVBufferSetAttachment(_pixel, key, (__bridge CFDataRef)rpu, expectedMode);
    } else if (!rpu && actual) {
        CVBufferRemoveAttachment(_pixel, key);
    }

    // Match the original storage. Some CoreVideo implementations mirror a write to the surface.
    NSData *surfaceRPU = _bright.hasSurfaceRPU ? rpu : nil;
    id actualSurface = CFBridgingRelease(IOSurfaceCopyValue(_surface, key));
    if (DVWrongRPUEqual(actualSurface, surfaceRPU)) return;
    if (surfaceRPU) {
        IOSurfaceSetValue(_surface, key, (__bridge CFDataRef)surfaceRPU);
    } else {
        IOSurfaceRemoveValue(_surface, key);
    }
}

- (CVPixelBufferRef)selectVariant:(DVWrongRPUVariant)variant error:(NSError **)error {
    if (variant < DVWrongRPUVariantOriginal || variant > DVWrongRPUVariantNoRPU) {
        DVWrongRPUSetError(error, DVWrongRPUErrorVariant, @"无法识别所选的 RPU 对照档位。");
        return NULL;
    }
    NSError *problem = nil;
    if ([self verifyVariant:_currentVariant error:&problem]) {
        if (_currentVariant == variant) {
            _verified = YES;
            return _pixel;
        }
        [self writeRPUForVariant:variant];
        if ([self verifyVariant:variant error:&problem]) {
            _currentVariant = variant;
            _verified = YES;
            return _pixel;
        }
    }
    NSError *restoreProblem = nil;
    if (![self restoreOriginal:&restoreProblem]) {
        DVWrongRPUSetError(error, (DVWrongRPUErrorCode)problem.code,
                           [NSString stringWithFormat:@"%@ 恢复原亮 RPU 后仍无法通过完整校验。%@",
                            problem.localizedDescription, restoreProblem.localizedDescription]);
    } else if (error) {
        *error = problem;
    }
    return NULL;
}

- (BOOL)restoreOriginal:(NSError **)error {
    _verified = NO;
    if (CVPixelBufferGetIOSurface(_pixel) != _surface) {
        DVWrongRPUSetError(error, DVWrongRPUErrorPixelChanged, @"原亮帧的 IOSurface 已变化，无法安全恢复原 RPU。");
        return NO;
    }
    [self writeRPUForVariant:DVWrongRPUVariantOriginal];
    if (![self verifyVariant:DVWrongRPUVariantOriginal error:error]) return NO;
    _currentVariant = DVWrongRPUVariantOriginal;
    _verified = YES;
    return YES;
}
@end

@implementation DVWrongRPUProbe {
    DVWrongRPUCapture *_dark;
}

- (BOOL)rememberDarkPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts error:(NSError **)error {
    _dark = nil;
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixel);
    _dark = DVWrongRPUReadCapture(pixel, pts, DVWrongRPUCopyAttachments(pixel),
                                 surface ? DVWrongRPUCopySurfaceValues(surface) : @{}, error);
    return _dark != nil;
}

- (DVWrongRPUResult *)freezeBrightPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts error:(NSError **)error {
    if (!_dark) {
        DVWrongRPUSetError(error, DVWrongRPUErrorNoDarkFrame, @"请先记录含系统 RPU 的暗场帧。");
        return nil;
    }
    if (!CMTIME_IS_NUMERIC(pts) || pts.timescale <= 0 || _dark.pts.epoch != pts.epoch
        || CMTimeCompare(_dark.pts, pts) == 0) {
        DVWrongRPUSetError(error, DVWrongRPUErrorTimestamp, @"暗场和亮场需要两个不同的有效源 PTS。");
        return nil;
    }
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixel);
    NSArray<NSDictionary *> *attachments = DVWrongRPUCopyAttachments(pixel);
    NSDictionary *surfaceValues = surface ? DVWrongRPUCopySurfaceValues(surface) : @{};
    DVWrongRPUCapture *bright = DVWrongRPUReadCapture(pixel, pts, attachments, surfaceValues, error);
    if (!bright) return nil;
    if ([_dark.rpu isEqualToData:bright.rpu]) {
        DVWrongRPUSetError(error, DVWrongRPUErrorIdenticalRPU, @"两帧的系统 RPU 内容相同，请选元数据不同的场景。");
        return nil;
    }
    if (bright.format != _dark.format || bright.width != _dark.width || bright.height != _dark.height) {
        DVWrongRPUSetError(error, DVWrongRPUErrorUnsupportedFrame, @"暗场与亮场需要同尺寸、同像素格式的 PQ 帧。");
        return nil;
    }
    if (bright.pixels.meanY - _dark.pixels.meanY < DVLumaMeanGap
        || bright.pixels.p90Y - _dark.pixels.p90Y < DVLumaP90Gap) {
        DVWrongRPUSetError(error, DVWrongRPUErrorLuma,
                           [NSString stringWithFormat:@"亮场 PQ Y′ 均值和 P90 与暗场差值为 %.4f／%.4f，需要至少 %.2f／%.2f。请重新选暗场或更亮的画面。",
                            bright.pixels.meanY - _dark.pixels.meanY, bright.pixels.p90Y - _dark.pixels.p90Y,
                            DVLumaMeanGap, DVLumaP90Gap]);
        return nil;
    }
    return [[DVWrongRPUResult alloc] initWithBrightPixel:pixel dark:_dark bright:bright
                                            attachments:attachments surfaceValues:surfaceValues];
}

- (void)reset {
    _dark = nil;
}
@end

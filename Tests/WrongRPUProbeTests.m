#import "DVWrongRPUProbe.h"
#import <IOSurface/IOSurfaceRef.h>
#include <stdio.h>
#include <stdlib.h>

#define CHECK(value, label) do { if (!(value)) { fprintf(stderr, "FAIL %s\n", label); exit(1); } } while (0)

static const CFStringRef TestRPUKey = CFSTR("DolbyVisionRPUData");
static const CFStringRef TestOtherKey = CFSTR("DVProbeTestOtherAttachment");
static const CFStringRef TestSurfaceKey = CFSTR("DVProbeTestSurfaceAttachment");

static void write_luma(CVPixelBufferRef pixel, uint16_t code) {
    CHECK(CVPixelBufferLockBaseAddress(pixel, 0) == kCVReturnSuccess, "lock fixture");
    uint8_t *base = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
    size_t stride = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
    CHECK(base, "fixture luma address");
    for (size_t y = 0; y < CVPixelBufferGetHeightOfPlane(pixel, 0); y++) {
        uint16_t *row = (uint16_t *)(base + y * stride);
        for (size_t x = 0; x < CVPixelBufferGetWidthOfPlane(pixel, 0); x++) {
            row[x] = CFSwapInt16HostToLittle((uint16_t)(code << 6));
        }
    }
    CHECK(CVPixelBufferUnlockBaseAddress(pixel, 0) == kCVReturnSuccess, "unlock fixture");
}

static CVPixelBufferRef fixture(uint16_t luma, NSData *rpu, CVAttachmentMode mode, BOOL sharedRPU) {
    CVPixelBufferRef pixel = NULL;
    NSDictionary *attributes = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{}};
    CHECK(CVPixelBufferCreate(kCFAllocatorDefault, 68, 64, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                              (__bridge CFDictionaryRef)attributes, &pixel) == kCVReturnSuccess,
          "create 10-bit fixture");
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixel);
    CHECK(surface, "fixture has IOSurface");
    write_luma(pixel, luma);
    CVBufferSetAttachment(pixel, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixel, CFSTR("DolbyCompatibilityID"), CFSTR("1"), kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pixel, TestOtherKey, CFSTR("preserve me"), kCVAttachmentMode_ShouldNotPropagate);
    IOSurfaceSetValue(surface, TestSurfaceKey, CFSTR("preserve surface value"));

    // These bytes exist only in test inputs. They are never submitted to a renderer.
    if (rpu) {
        CVBufferSetAttachment(pixel, TestRPUKey, (__bridge CFDataRef)rpu, mode);
        if (sharedRPU) IOSurfaceSetValue(surface, TestRPUKey, (__bridge CFDataRef)rpu);
    }
    return pixel;
}

typedef struct {
    BOOL inSurface;
    CVAttachmentMode rpu, compatibility, other;
} AttachmentBaseline;

static AttachmentBaseline observed_baseline(CVPixelBufferRef pixel) {
    AttachmentBaseline expected={0};
    CFTypeRef surfaceRPU=IOSurfaceCopyValue(CVPixelBufferGetIOSurface(pixel),TestRPUKey);
    expected.inSurface=surfaceRPU!=NULL;
    if (surfaceRPU) CFRelease(surfaceRPU);
    CFTypeRef rpu=CVBufferCopyAttachment(pixel,TestRPUKey,&expected.rpu);
    CFTypeRef compatibility=CVBufferCopyAttachment(pixel,CFSTR("DolbyCompatibilityID"),&expected.compatibility);
    CFTypeRef other=CVBufferCopyAttachment(pixel,TestOtherKey,&expected.other);
    CHECK(rpu && compatibility && other,"fixture contains all original CVBuffer attachments");
    CFRelease(rpu);CFRelease(compatibility);CFRelease(other);
    fprintf(stderr,"fixture surface=%d original modes RPU=%u compat=%u other=%u\n",
            expected.inSurface,(unsigned)expected.rpu,(unsigned)expected.compatibility,(unsigned)expected.other);
    return expected;
}

static void check_state(CVPixelBufferRef pixel, NSData *payload, AttachmentBaseline original) {
    CVAttachmentMode mode = kCVAttachmentMode_ShouldPropagate;
    CFTypeRef raw = CVBufferCopyAttachment(pixel, TestRPUKey, &mode);
    if (payload) {
        CHECK(raw && CFEqual(raw, (__bridge CFDataRef)payload), "selected CVBuffer payload matches input bytes");
        CHECK(mode == original.rpu, "retain observed bright CVBuffer attachment mode");
        CFRelease(raw);
    } else {
        CHECK(!raw, "no-RPU variant removes exact CVBuffer key");
    }

    IOSurfaceRef surface = CVPixelBufferGetIOSurface(pixel);
    CFTypeRef surfacePayload = IOSurfaceCopyValue(surface, TestRPUKey);
    if (original.inSurface && payload) {
        CHECK(surfacePayload && CFEqual(surfacePayload, (__bridge CFDataRef)payload),
              "selected IOSurface payload matches input bytes");
        CFRelease(surfacePayload);
    } else {
        CHECK(!surfacePayload, "IOSurface has no RPU");
    }

    CFTypeRef compat = CVBufferCopyAttachment(pixel, CFSTR("DolbyCompatibilityID"), &mode);
    CHECK(compat && CFEqual(compat, CFSTR("1")) && mode == original.compatibility,
          "compatibility attachment stays in original mode");
    CFRelease(compat);
    CFTypeRef other = CVBufferCopyAttachment(pixel, TestOtherKey, &mode);
    CHECK(other && CFEqual(other, CFSTR("preserve me")) && mode == original.other,
          "non-propagating attachment stays in original mode");
    CFRelease(other);
    CFTypeRef surfaceOther = IOSurfaceCopyValue(surface, TestSurfaceKey);
    CHECK(surfaceOther && CFEqual(surfaceOther, CFSTR("preserve surface value")), "surface value unchanged");
    CFRelease(surfaceOther);
}

static void test_switch_and_restore(BOOL sharedRPU) {
    NSData *darkBytes = [@"fixture A" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *brightBytes = [@"fixture B" dataUsingEncoding:NSUTF8StringEncoding];
    CVPixelBufferRef dark = fixture(192, darkBytes, sharedRPU ? kCVAttachmentMode_ShouldPropagate : kCVAttachmentMode_ShouldNotPropagate, sharedRPU);
    CVPixelBufferRef bright = fixture(704, brightBytes, kCVAttachmentMode_ShouldNotPropagate, sharedRPU);
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(bright);
    AttachmentBaseline original=observed_baseline(bright);
    DVWrongRPUProbe *probe = [DVWrongRPUProbe new];
    NSError *error = nil;
    CHECK([probe rememberDarkPixel:dark pts:CMTimeMake(1, 24) error:&error], error.localizedDescription.UTF8String);
    CVPixelBufferRelease(dark);
    DVWrongRPUResult *result = [probe freezeBrightPixel:bright pts:CMTimeMake(2, 24) error:&error];
    CHECK(result, error.localizedDescription.UTF8String);
    check_state(bright, brightBytes, original);
    CVPixelBufferRelease(bright);

    CHECK([result selectVariant:DVWrongRPUVariantWrongDark error:&error] == bright,
          error.localizedDescription.UTF8String);
    CHECK(CVPixelBufferGetIOSurface(bright) == surface, "same decoded frame and IOSurface");
    check_state(bright, darkBytes, original);
    CHECK([result selectVariant:DVWrongRPUVariantNoRPU error:&error] == bright,
          error.localizedDescription.UTF8String);
    check_state(bright, nil, original);
    CHECK([result selectVariant:DVWrongRPUVariantOriginal error:&error] == bright,
          error.localizedDescription.UTF8String);
    check_state(bright, brightBytes, original);
    CHECK([result selectVariant:DVWrongRPUVariantWrongDark error:&error] == bright,
          error.localizedDescription.UTF8String);
    CHECK([result restoreOriginal:&error], error.localizedDescription.UTF8String);
    check_state(bright, brightBytes, original);
    CHECK(CMTimeCompare(result.pts, CMTimeMake(2, 24)) == 0, "variant always uses bright source PTS");

    CHECK(IOSurfaceLock(surface, 0, NULL) == 0, "lock allocation for deliberate fixture tampering");
    uint8_t *allocation = IOSurfaceGetBaseAddress(surface);
    size_t count = IOSurfaceGetAllocSize(surface);
    CHECK(allocation && count, "fixture allocation address");
    allocation[count - 1] ^= 1;
    CHECK(IOSurfaceUnlock(surface, 0, NULL) == 0, "unlock tampered fixture");
    CHECK(![result selectVariant:DVWrongRPUVariantWrongDark error:&error]
          && error.code == DVWrongRPUErrorPixelChanged, "rejects even one byte changed in the allocation");
    CHECK(![result.report containsString:@"当前已核验档位"], "failed verification invalidates the displayed report");
    check_state(bright, brightBytes, original);
}

static void test_reject_invalid_captures(void) {
    NSData *darkBytes = [@"fixture A" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *brightBytes = [@"fixture B" dataUsingEncoding:NSUTF8StringEncoding];
    CVPixelBufferRef dark = fixture(192, darkBytes, kCVAttachmentMode_ShouldPropagate, YES);
    CVPixelBufferRef missing = fixture(704, nil, kCVAttachmentMode_ShouldNotPropagate, NO);
    CVPixelBufferRef sameRPU = fixture(704, darkBytes, kCVAttachmentMode_ShouldNotPropagate, YES);
    CVPixelBufferRef barelyDifferent = fixture(194, brightBytes, kCVAttachmentMode_ShouldNotPropagate, YES);
    CVPixelBufferRef bright = fixture(704, brightBytes, kCVAttachmentMode_ShouldNotPropagate, YES);
    DVWrongRPUProbe *probe = [DVWrongRPUProbe new];
    NSError *error = nil;
    CMTime first = CMTimeMake(1, 24), second = CMTimeMake(2, 24);
    CHECK(![probe freezeBrightPixel:bright pts:second error:&error] && error.code == DVWrongRPUErrorNoDarkFrame,
          "requires a dark capture");
    CHECK(![probe rememberDarkPixel:missing pts:first error:&error] && error.code == DVWrongRPUErrorMissingRPU,
          "rejects missing dark metadata");
    CHECK([probe rememberDarkPixel:dark pts:first error:&error], error.localizedDescription.UTF8String);
    CHECK(![probe freezeBrightPixel:missing pts:second error:&error] && error.code == DVWrongRPUErrorMissingRPU,
          "rejects bright without metadata");
    CHECK(![probe freezeBrightPixel:bright pts:CMTimeMake(2, 48) error:&error]
          && error.code == DVWrongRPUErrorTimestamp, "rejects equivalent source PTS");
    CHECK(![probe freezeBrightPixel:sameRPU pts:second error:&error]
          && error.code == DVWrongRPUErrorIdenticalRPU, "rejects equal original and wrong RPU");
    CHECK(![probe freezeBrightPixel:barelyDifferent pts:second error:&error]
          && error.code == DVWrongRPUErrorLuma, "rejects insufficient PQ Y-prime separation");
    CHECK([probe rememberDarkPixel:bright pts:first error:&error], error.localizedDescription.UTF8String);
    CHECK(![probe freezeBrightPixel:dark pts:second error:&error]
          && error.code == DVWrongRPUErrorLuma, "rejects dark and bright in reverse order");

    IOSurfaceRef brightSurface = CVPixelBufferGetIOSurface(bright);
    IOSurfaceSetValue(brightSurface, TestRPUKey, (__bridge CFDataRef)darkBytes);
    CFTypeRef cv=CVBufferCopyAttachment(bright,TestRPUKey,NULL);
    CHECK(cv,"RPU visible after direct fixture surface write");
    BOOL mirrored=CFEqual(cv,(__bridge CFDataRef)darkBytes);
    CFRelease(cv);
    BOOL remembered=[probe rememberDarkPixel:bright pts:first error:&error];
    if (mirrored) {
        CHECK(remembered,"accepts a surface mutation genuinely mirrored by CoreVideo");
    } else {
        CHECK(!remembered && error.code==DVWrongRPUErrorAttachments,"rejects independently observed mismatched payloads");
    }
    CVBufferSetAttachment(missing, TestRPUKey, CFSTR("not CFData"), kCVAttachmentMode_ShouldPropagate);
    CHECK(![probe rememberDarkPixel:missing pts:first error:&error] && error.code == DVWrongRPUErrorMissingRPU,
          "rejects non-CFData metadata");

    uint8_t bytes[16 * 16 * 4] = {0};
    CVPixelBufferRef noSurface = NULL;
    CHECK(CVPixelBufferCreateWithBytes(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA, bytes,
                                       16 * 4, NULL, NULL, NULL, &noSurface) == kCVReturnSuccess,
          "create fixture that wraps an ordinary byte array");
    CHECK(!CVPixelBufferGetIOSurface(noSurface), "verify fixture has no IOSurface");
    CVBufferSetAttachment(noSurface, TestRPUKey, (__bridge CFDataRef)darkBytes, kCVAttachmentMode_ShouldPropagate);
    CHECK(![probe rememberDarkPixel:noSurface pts:first error:&error]
          && error.code == DVWrongRPUErrorUnsupportedFrame, "rejects buffer without IOSurface");

    CVPixelBufferRelease(noSurface);
    CVPixelBufferRelease(bright);
    CVPixelBufferRelease(barelyDifferent);
    CVPixelBufferRelease(sameRPU);
    CVPixelBufferRelease(missing);
    CVPixelBufferRelease(dark);
}

int main(void) {
    @autoreleasepool {
        test_switch_and_restore(YES);
        test_switch_and_restore(NO);
        test_reject_invalid_captures();
        puts("Wrong RPU probe synthetic checks passed (attachment and pixel invariants only)");
    }
    return 0;
}

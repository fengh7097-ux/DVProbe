#import "DVP5Configuration.h"
#import "DVBitstream.h"
#include <stdio.h>
#include <stdlib.h>

static void check(BOOL condition, const char *message) {
    if (!condition) {fprintf(stderr,"FAIL %s\n",message);exit(1);}
}

static NSMutableData *record(unsigned lengthWidth) {
    uint8_t header[23]={1,2,0,0,0,0,0,0,0,0,0,0,120,0xf0,0,0xfc,0xfd,0xfa,0xfa,0,0,0,0};
    header[21]=(uint8_t)(0xfc | (lengthWidth-1));
    return [NSMutableData dataWithBytes:header length:sizeof header];
}

int main(void) {
    @autoreleasepool {
        NSString *failure=nil;
        NSMutableData *source=record(2);
        DVP5Configuration *config=[[DVP5Configuration alloc] initWithHVCC:source error:&failure];
        check(config && !config.complete && !config.canonicalHVCC,"empty hvcC cannot start a session");
        const uint8_t au[]={0,3,0x40,1,0xa1,0,3,0x42,1,0xb2,0,3,0x44,1,0xc3,
                            0,3,0x7c,1,0xdc,0,3,0x26,1,0xe5};
        check([config inspectSample:au length:sizeof au error:&failure],"two-byte framed access unit");
        check(config.complete && config.inputLengthSize==2,"in-band VPS SPS PPS");
        NSData *canonical=config.canonicalHVCC;
        const uint8_t *p=canonical.bytes;
        check(canonical.length==47 && p[21]==255 && p[22]==3 && p[23]==0xa0 && p[31]==0xa1 && p[39]==0xa2,
              "all three complete arrays; output uses four-byte NAL prefixes");
        check(!memcmp(p,source.bytes,21),"21-byte hvcC prefix preserved byte for byte");
        DVPacket output={0};
        check(dv_rewrite_hevc(au,sizeof au,(int)config.inputLengthSize,0,NULL,NULL,&output),"packet reframed");
        check(output.rpu_count==1 && output.size==35 && !memcmp(output.data+25,au+17,3),
              "original P5 RPU survives four-byte length normalization");
        dv_packet_free(&output);

        NSMutableData *withSEI=[canonical mutableCopy];((uint8_t *)withSEI.mutableBytes)[22]=4;
        const uint8_t sei[]={0xa7,0,1,0,3,0x4e,1,0xf1};
        [withSEI appendBytes:sei length:sizeof sei];
        DVP5Configuration *clean=[[DVP5Configuration alloc] initWithHVCC:withSEI error:&failure];
        const uint8_t annex[]={0,0,0,1,0x26,1,0xe5,0,0,1,0x7c,1,0xdc};
        check(clean.complete && !clean.canonicalHVCC,"packet framing still needs measuring");
        check([clean inspectSample:annex length:sizeof annex error:&failure] && clean.inputLengthSize==0,
              "Annex B identified from actual access unit");
        check([clean.canonicalHVCC isEqualToData:canonical],"unrelated hvcC SEI array excluded");
        [withSEI setLength:withSEI.length-1];
        check(![[DVP5Configuration alloc] initWithHVCC:withSEI error:&failure],"truncated NAL rejected");
        const uint8_t broken[]={0,4,0x40,1};
        check(![config inspectSample:broken length:sizeof broken error:&failure],"malformed sample rejected");

        uint8_t data[24];DVIsoConfig profile={1,0,5,7,1,0,1,0,0};
        check(dv_config_write(&profile,data),"writes P5 CC0 level7 record");
        NSData *dvcC=[NSData dataWithBytes:data length:sizeof data];
        NSDictionary *extensions=@{(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
                                       @{@"hvcC":canonical,@"dvcC":dvcC}};
        CMVideoFormatDescriptionRef desc=NULL;
        OSStatus status=CMVideoFormatDescriptionCreate(kCFAllocatorDefault,kCMVideoCodecType_DolbyVisionHEVC,
                            3840,2160,(__bridge CFDictionaryRef)extensions,&desc);
        check(!status && desc,"CoreMedia description creation (no VT decoder invoked)");
        NSString *diagnosis=DVDescribeFormat(desc);
        puts(diagnosis.UTF8String);
        check([diagnosis containsString:@"codec='dvh1'"] && [diagnosis containsString:@"atoms=[dvcC, hvcC]"]
              && [diagnosis containsString:[canonical base64EncodedStringWithOptions:0]]
              && [diagnosis containsString:[dvcC base64EncodedStringWithOptions:0]],"actual lossless CM diagnostics");
        CFRelease(desc);
        puts("P5 configuration checks passed (parameter sets, framing, untouched RPU and actual CoreMedia atoms)");
    }
    return 0;
}

#import "DVP5Configuration.h"
#import "DVBitstream.h"

static const NSUInteger MaxRecord = 1024 * 1024;
static BOOL reject(NSString **error, NSString *reason) {
    if (error) *error=reason;
    return NO;
}
static unsigned read16(const uint8_t *bytes) { return ((unsigned)bytes[0]<<8) | bytes[1]; }
static void append16(NSMutableData *target,NSUInteger length) {
    uint8_t pair[]={(uint8_t)(length>>8),(uint8_t)length};
    [target appendBytes:pair length:2];
}

@implementation DVP5Configuration {
    NSData *_header;
    NSMutableArray<NSData *> *_sets[3];
    NSMutableArray<NSString *> *_sourceArrays;
    NSUInteger _sourceLengthSize, _sampleCount, _inBandSets, _setBytes;
}
- (instancetype)initWithHVCC:(NSData *)record error:(NSString **)error {
    self=[super init];
    if (!self) return nil;
    if (record.length<23 || record.length>MaxRecord || ((const uint8_t *)record.bytes)[0]!=1) {
        reject(error,@"缺少有效的版本 1 hvcC 记录或超过 1 MiB");return nil;
    }
    const uint8_t *p=record.bytes;
    _header=[record subdataWithRange:NSMakeRange(0,23)];
    _sourceLengthSize=_inputLengthSize=(p[21]&3)+1;
    _sourceArrays=[NSMutableArray array];
    for (NSUInteger i=0;i<3;i++) _sets[i]=[NSMutableArray array];
    NSUInteger pos=23;
    for (unsigned array=0;array<p[22];array++) {
        if (record.length-pos<3) {reject(error,@"hvcC array header 越界");return nil;}
        unsigned type=p[pos]&63, count=read16(p+pos+1);pos+=3;
        [_sourceArrays addObject:[NSString stringWithFormat:@"%u×%u",type,count]];
        for (unsigned i=0;i<count;i++) {
            if (record.length-pos<2) {reject(error,@"hvcC NAL 长度缺失");return nil;}
            unsigned len=read16(p+pos);pos+=2;
            if (len<2 || len>record.length-pos || (p[pos]&0x80) || !(p[pos+1]&7) || ((p[pos]>>1)&63)!=type) {
                reject(error,@"hvcC NAL 长度或类型与 array 不符");return nil;
            }
            if (type>=32 && type<=34 && ![self addSet:p+pos length:len type:type fromPacket:NO error:error]) return nil;
            pos+=len;
        }
    }
    if (pos!=record.length) {reject(error,@"hvcC array 结尾与盒长度不符");return nil;}
    return self;
}
- (BOOL)addSet:(const uint8_t *)bytes length:(NSUInteger)length type:(unsigned)type
    fromPacket:(BOOL)inBand error:(NSString **)error {
    if (length<3 || length>UINT16_MAX) return reject(error,@"参数集大小超出 hvcC 的 16 位长度范围");
    NSMutableArray *sets=_sets[type-32];
    NSData *value=[NSData dataWithBytes:bytes length:length];
    if (![sets containsObject:value]) {
        if (sets.count>=64 || _setBytes+length>MaxRecord) return reject(error,@"参数集数量或大小超限");
        [sets addObject:value];_setBytes+=length;
        if (inBand) _inBandSets++;
    }
    return YES;
}
- (BOOL)complete { return _sets[0].count && _sets[1].count && _sets[2].count; }
- (BOOL)inspectSample:(const uint8_t *)bytes length:(size_t)length error:(NSString **)error {
    if (!bytes || length<3) return reject(error,@"视频包为空或缺少完整 NAL");
    DVPacket normalized={0};
    int width=(int)_inputLengthSize;
    if (!dv_rewrite_hevc(bytes,length,width,0,NULL,NULL,&normalized)) {
        BOOL startCode=length>=4 && bytes[0]==0 && bytes[1]==0 &&
            (bytes[2]==1 || (bytes[2]==0 && bytes[3]==1));
        if (_hasMeasuredFraming || !startCode || !dv_rewrite_hevc(bytes,length,0,0,NULL,NULL,&normalized))
            return reject(error,@"样本无法按声明的长度前缀或已观察到的 Annex B 边界完整解析");
        width=0;
    }
    _inputLengthSize=(NSUInteger)width;_hasMeasuredFraming=YES;_sampleCount++;
    BOOL valid=YES;
    for (size_t pos=0;pos<normalized.size;) {
        const uint8_t *p=normalized.data+pos;
        uint32_t count=((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
        unsigned type=(p[4]>>1)&63;
        if (type>=32 && type<=34 && ![self addSet:p+4 length:count type:type fromPacket:YES error:error]) {valid=NO;break;}
        pos+=4+count;
    }
    dv_packet_free(&normalized);
    return valid;
}
- (NSData *)canonicalHVCC {
    if (!self.complete || !_hasMeasuredFraming) return nil;
    NSMutableData *out=[_header mutableCopy];
    uint8_t *head=out.mutableBytes;
    head[21]=(head[21]&0xfc)|3;head[22]=3;
    for (unsigned i=0;i<3;i++) {
        uint8_t header=(uint8_t)(0x80| (32+i)); /* Complete VPS, SPS, PPS, in configuration. */
        [out appendBytes:&header length:1];append16(out,_sets[i].count);
        for (NSData *set in _sets[i]) {append16(out,set.length);[out appendData:set];}
    }
    return out;
}
- (NSString *)summary {
    NSString *framing=!_hasMeasuredFraming ? @"未读取视频包" : (_inputLengthSize ?
        [NSString stringWithFormat:@"%lu 字节长度前缀",(unsigned long)_inputLengthSize] : @"Annex B");
    return [NSString stringWithFormat:@"源 hvcC arrays=%lu [%@]；声明前缀=%lu；实测=%@；检查视频包=%lu；带内新增=%lu；VPS/SPS/PPS=%lu/%lu/%lu",
            (unsigned long)_sourceArrays.count,[_sourceArrays componentsJoinedByString:@", "],(unsigned long)_sourceLengthSize,framing,
            (unsigned long)_sampleCount,(unsigned long)_inBandSets,(unsigned long)_sets[0].count,(unsigned long)_sets[1].count,(unsigned long)_sets[2].count];
}
@end

/* NSDictionary's default NSData description may truncate. Encode the actual CFData in full. */
static id readableValue(id value) {
    if ([value isKindOfClass:NSData.class]) {
        NSData *data=value;
        return [NSString stringWithFormat:@"CFData[%lu] base64=%@",(unsigned long)data.length,[data base64EncodedStringWithOptions:0]];
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *dictionary=[NSMutableDictionary dictionary];
        for (id key in value) dictionary[[key description]]=readableValue(value[key]);
        return dictionary;
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *array=[NSMutableArray array];
        for (id entry in value) [array addObject:readableValue(entry)];
        return array;
    }
    return [value isKindOfClass:NSNumber.class] || [value isKindOfClass:NSString.class] ? value : [value description];
}
NSString *DVDescribeFormat(CMVideoFormatDescriptionRef format) {
    if (!format) return @"未创建格式描述";
    FourCharCode codec=CMFormatDescriptionGetMediaSubType(format);
    CMVideoDimensions dim=CMVideoFormatDescriptionGetDimensions(format);
    NSDictionary *extensions=(__bridge NSDictionary *)CMFormatDescriptionGetExtensions(format);
    NSDictionary *atoms=extensions[(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms];
    NSData *json=[NSJSONSerialization dataWithJSONObject:readableValue(extensions ?: @{})
        options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes error:NULL];
    NSString *dump=json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : [extensions description];
    NSString *boxes=[[[atoms allKeys] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "];
    return [NSString stringWithFormat:@"codec='%c%c%c%c' (0x%08X) %d×%d；实际 atoms=[%@]\nCMFormatDescriptionGetExtensions=%@",
            (char)(codec>>24),(char)(codec>>16),(char)(codec>>8),(char)codec,(unsigned)codec,dim.width,dim.height,boxes ?: @"",dump];
}

#import "DVNativePlayer.h"
#import "DoviAPI.h"
#import "DVBitstream.h"
#import <VideoToolbox/VideoToolbox.h>
#import <UIKit/UIKit.h>
#include <stdatomic.h>
#include <unistd.h>
#include <libavformat/avformat.h>
#include <libavcodec/packet.h>
#include <libavutil/dovi_meta.h>

@interface DVFrame : NSObject
@property(nonatomic,readonly) CVPixelBufferRef pixel;
@property(nonatomic) CMTime pts;
@property(nonatomic) CMTime duration;
- (instancetype)initWithPixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration;
@end
@implementation DVFrame
- (instancetype)initWithPixel:(CVPixelBufferRef)p pts:(CMTime)t duration:(CMTime)d {
    if ((self=[super init])) { _pixel=CVPixelBufferRetain(p);_pts=t;_duration=d; } return self;
}
- (void)dealloc { CVPixelBufferRelease(_pixel); }
@end

@interface DVNativePlayer () {
    AVSampleBufferDisplayLayer *_layer;
    void (^_diagnostics)(NSString *);
    atomic_bool _stopped;
    atomic_int _decodeError;
    AVFormatContext *_input;
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _compressed;
    CMTimebaseRef _clock;
    NSMutableArray<DVFrame *> *_frames;
    BOOL _started, _clockStarted, _p7, _failed;
    int _lengthSize, _videoIndex;
    CMTime _origin, _fallbackDuration, _presentationEnd;
    uint64_t _rpus, _els, _decoded, _displayed;
    NSString *_spec, *_hardware, *_attachmentKeys, *_pixelName;
    OSStatus _propagation;
    CFTimeInterval _lastReport;
}
- (void)receivePixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration;
- (BOOL)isStopped;
- (void)decoderFailed:(OSStatus)status;
@end

static int interrupt_read(void *context) {
    DVNativePlayer *player=(__bridge DVNativePlayer *)context;
    return [player isStopped];
}
static void output_frame(void *context,void *source,OSStatus status,VTDecodeInfoFlags flags,
                         CVImageBufferRef pixel,CMTime pts,CMTime duration) {
    (void)source;(void)flags;
    DVNativePlayer *player=(__bridge DVNativePlayer *)context;
    if (status) { [player decoderFailed:status]; return; }
    if (pixel) [player receivePixel:pixel pts:pts duration:duration];
}
static int convert_rpu(const uint8_t *bytes,size_t size,uint8_t **out,size_t *outSize,void *context) {
    (void)context;
    DoviRpuOpaque *rpu=dovi_parse_unspec62_nalu(bytes,size);
    if (!rpu) return 0;
    int ok=0;
    if (!dovi_rpu_get_error(rpu) && dovi_convert_rpu_with_mode(rpu,2)==0) {
        const DoviData *data=dovi_write_unspec62_nalu(rpu);
        if (data && data->data && data->len>=2 && data->len<16*1024*1024) {
            *out=malloc(data->len);
            if (*out) { memcpy(*out,data->data,data->len);*outSize=data->len;ok=1; }
        }
        if (data) dovi_data_free(data);
    }
    dovi_rpu_free(rpu);return ok;
}

@implementation DVNativePlayer
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer diagnostics:(void (^)(NSString *))diagnostics {
    if ((self=[super init])) {
        _layer=layer;_diagnostics=[diagnostics copy];_frames=[NSMutableArray array];
        atomic_init(&_stopped,false);atomic_init(&_decodeError,0);
        _hardware=@"尚未创建";_attachmentKeys=@"尚无输出";_pixelName=@"—";_spec=@"读取文件规格…";
        _origin=kCMTimeInvalid;_fallbackDuration=CMTimeMake(1,24);
        _layer.videoGravity=AVLayerVideoGravityResizeAspect;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
        if (@available(iOS 26.0,*)) { _layer.preferredDynamicRange=CADynamicRangeHigh; }
        else { _layer.wantsExtendedDynamicRangeContent=YES; }
#else
        _layer.wantsExtendedDynamicRangeContent=YES;
#endif
        if (CMTimebaseCreateWithSourceClock(kCFAllocatorDefault,CMClockGetHostTimeClock(),&_clock)==noErr) {
            CMTimebaseSetTime(_clock,kCMTimeZero);CMTimebaseSetRate(_clock,0);_layer.controlTimebase=_clock;
        }
    } return self;
}
- (BOOL)isStopped { return atomic_load(&_stopped); }
- (void)decoderFailed:(OSStatus)status { atomic_store(&_decodeError,status); }
- (void)playURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers {
    if (_started) return;
    _started=YES;
    /* FFmpeg must never print signed URLs, cookies or tokens into public logs. */
    av_log_set_level(AV_LOG_QUIET);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        @autoreleasepool {
            @try { [self runURL:url headers:headers]; }
            @catch (NSException *exception) { [self report:@"播放管线异常，已停止（未记录地址或凭据）" force:YES]; }
            @finally {
                if (self->_decoder) {
                    VTDecompressionSessionWaitForAsynchronousFrames(self->_decoder);
                    VTDecompressionSessionInvalidate(self->_decoder);CFRelease(self->_decoder);self->_decoder=NULL;
                }
                if (self->_compressed) { CFRelease(self->_compressed);self->_compressed=NULL; }
                if (self->_input) avformat_close_input(&self->_input);
                @synchronized (self) { [self->_frames removeAllObjects]; }
            }
        }
    });
}
- (void)stop { atomic_store(&_stopped,true); }
- (void)dealloc { if (_clock) CFRelease(_clock); }

- (void)report:(NSString *)state force:(BOOL)force {
    CFTimeInterval now=CACurrentMediaTime();
    if (!force && now-_lastReport<0.5) return;
    _lastReport=now;
    NSString *text=[NSString stringWithFormat:@"%@\n路径：FFmpeg 拆包 → %@ → 系统 AVSampleBufferDisplayLayer\n逐帧 HDR 传播设置：%d；像素格式：%@\nRPU：%llu；去除 EL：%llu；解码：%llu；送显：%llu\n系统像素附件：%@\n%@\n杜比是否生效：待真机目视确认（计数不是点亮证明）",
        _spec,_hardware,(int)_propagation,_pixelName,(unsigned long long)_rpus,(unsigned long long)_els,
        (unsigned long long)_decoded,(unsigned long long)_displayed,_attachmentKeys,state];
    void (^callback)(NSString *)=_diagnostics;
    dispatch_async(dispatch_get_main_queue(),^{ callback(text); });
}
- (void)fail:(NSString *)message code:(int)code {
    _failed=YES;
    [self report:[NSString stringWithFormat:@"%@（错误码 %d）",message,code] force:YES];
}
- (void)runURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers {
    if (!_clock) { [self fail:@"无法创建显示时钟" code:-1];return; }
    [self report:@"连接光鸭原文件…" force:YES];
    _input=avformat_alloc_context();
    if (!_input) { [self fail:@"无法分配拆包上下文" code:-1];return; }
    _input->interrupt_callback=(AVIOInterruptCB){interrupt_read,(__bridge void *)self};
    AVDictionary *options=NULL;
    av_dict_set(&options,"rw_timeout","15000000",0);
    av_dict_set(&options,"protocol_whitelist","https,tls,tcp",0);
    av_dict_set(&options,"user_agent","DVProbe/0.1",0);
    NSMutableString *httpHeaders=[NSMutableString string];
    for (NSString *key in headers) {
        NSString *value=headers[key];
        if ([key rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location==NSNotFound &&
            [value rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location==NSNotFound &&
            [key caseInsensitiveCompare:@"Authorization"]!=NSOrderedSame &&
            [key caseInsensitiveCompare:@"Proxy-Authorization"]!=NSOrderedSame) {
            [httpHeaders appendFormat:@"%@: %@\r\n",key,value];
        }
    }
    av_dict_set(&options,"headers",httpHeaders.UTF8String,0);
    int result=avformat_open_input(&_input,url.absoluteString.UTF8String,NULL,&options);
    av_dict_free(&options);
    if ([self isStopped]) return;
    if (result<0) { [self fail:@"原文件连接失败，请返回重新选择获取新地址" code:result];return; }
    result=avformat_find_stream_info(_input,NULL);
    if ([self isStopped]) return;
    if (result<0) { [self fail:@"无法读取流信息" code:result];return; }
    _videoIndex=-1;int fallback=-1,best=-1;
    for (unsigned i=0;i<_input->nb_streams;i++) {
        AVStream *candidate=_input->streams[i];
        if (candidate->codecpar->codec_type!=AVMEDIA_TYPE_VIDEO || (candidate->disposition & AV_DISPOSITION_ATTACHED_PIC)) continue;
        if (fallback<0) fallback=(int)i;
        if (candidate->codecpar->codec_id!=AV_CODEC_ID_HEVC) continue;
        const AVPacketSideData *dv=av_packet_side_data_get(candidate->codecpar->coded_side_data,candidate->codecpar->nb_coded_side_data,AV_PKT_DATA_DOVI_CONF);
        int score=(candidate->disposition & AV_DISPOSITION_DEFAULT) ? 1 : 0;
        if (dv && dv->size>=sizeof(AVDOVIDecoderConfigurationRecord)) {
            const AVDOVIDecoderConfigurationRecord *d=(const void *)dv->data;
            if (d->dv_profile==5 || d->dv_profile==7 || (d->dv_profile==8 && d->dv_bl_signal_compatibility_id==1)) score+=2;
        }
        if (score>best) {best=score;_videoIndex=(int)i;}
    }
    if (_videoIndex<0) _videoIndex=fallback;
    if (_videoIndex<0) { [self fail:@"未找到视频流" code:-1];return; }
    AVStream *stream=_input->streams[_videoIndex];
    AVCodecParameters *par=stream->codecpar;
    if (par->codec_id!=AV_CODEC_ID_HEVC) {
        _spec=[NSString stringWithFormat:@"编码：%s；%d×%d",avcodec_get_name(par->codec_id),par->width,par->height];
        [self fail:@"本轮测试仅接 HEVC（H.265）视频" code:-1];return;
    }
    if (![self configureDecoder:par]) return;
    AVRational rate=av_guess_frame_rate(_input,stream,NULL);
    if (rate.num>0 && rate.den>0) _fallbackDuration=CMTimeMake(rate.den,rate.num);
    AVPacket *packet=av_packet_alloc();
    if (!packet) { [self fail:@"无法分配压缩包" code:-1];return; }
    int64_t synthetic=0;
    while (![self isStopped] && (result=av_read_frame(_input,packet))>=0) {
        @autoreleasepool {
            if (packet->stream_index==_videoIndex && packet->size>0) {
                int64_t stamp=packet->pts!=AV_NOPTS_VALUE ? packet->pts : packet->dts;
                CMTime pts=stamp!=AV_NOPTS_VALUE ? CMTimeMakeWithSeconds(stamp*av_q2d(stream->time_base),1000000)
                                               : CMTimeMultiply(_fallbackDuration,(int32_t)synthetic);
                CMTime duration=packet->duration>0 ? CMTimeMakeWithSeconds(packet->duration*av_q2d(stream->time_base),1000000) : _fallbackDuration;
                synthetic++;
                if (![self submit:packet pts:pts duration:duration]) { av_packet_unref(packet);break; }
                if (![self drainKeeping:16]) { av_packet_unref(packet);break; }
            }
            av_packet_unref(packet);
        }
    }
    av_packet_free(&packet);
    if (![self isStopped] && !_failed && !atomic_load(&_decodeError)) {
        OSStatus finish=VTDecompressionSessionFinishDelayedFrames(_decoder);
        OSStatus wait=VTDecompressionSessionWaitForAsynchronousFrames(_decoder);
        OSStatus callbackError=atomic_load(&_decodeError);
        if (finish || wait || callbackError) [self fail:@"清空解码队列失败" code:finish ? finish : (wait ? wait : callbackError)];
        else if (!_decoded) [self fail:@"解码结束但没有输出任何视频帧" code:-1];
        else if ([self drainKeeping:0] && [self waitForPresentationEnd]) {
            if (result==AVERROR_EOF) [self report:@"已到文件末尾；仅视频，本轮无音频" force:YES];
            else if (result<0) [self fail:@"原文件读取中断，请返回重选" code:result];
        }
    }
}

- (BOOL)configureDecoder:(AVCodecParameters *)par {
    const AVPacketSideData *side=av_packet_side_data_get(par->coded_side_data,par->nb_coded_side_data,AV_PKT_DATA_DOVI_CONF);
    DVIsoConfig config={0};
    if (side && side->size>=sizeof(AVDOVIDecoderConfigurationRecord)) {
        const AVDOVIDecoderConfigurationRecord *d=(const void *)side->data;
        config=(DVIsoConfig){d->dv_version_major,d->dv_version_minor,d->dv_profile,d->dv_level,d->rpu_present_flag,
            d->el_present_flag,d->bl_present_flag,d->dv_bl_signal_compatibility_id,d->dv_md_compression};
    }
    BOOL dovi=config.profile!=0;
    _p7=config.profile==7;
    NSString *profile=dovi ? [NSString stringWithFormat:@"P%d / compatibility %d / level %d",config.profile,config.compatibility,config.level] : @"未检出 DV 配置（普通 HEVC）";
    _spec=[NSString stringWithFormat:@"编码：HEVC；杜比：%@；%d×%d%@",profile,par->width,par->height,_p7 ? @"\n转换：P7 → P8.1；libdovi mode 2；丢弃 EL" : @""];
    if (dovi && !(config.profile==5 || _p7 || (config.profile==8 && config.compatibility==1))) {
        [self fail:@"本轮仅接 P5、P7 转 P8.1 和 P8.1" code:-1];return NO;
    }
    if (dovi && (!config.rpu || !config.bl)) { [self fail:@"DV 配置缺少 RPU 或基底层标记" code:-1];return NO; }
    if (par->width<=0 || par->height<=0 || par->width>16384 || par->height>16384 ||
        par->extradata_size<23 || !par->extradata || par->extradata[0]!=1) {
        [self fail:@"缺少有效 hvcC 或尺寸；本轮要求 MKV/MP4 内的完整 HEVC 配置" code:-1];return NO;
    }
    NSMutableData *hvcc=[NSMutableData dataWithBytes:par->extradata length:par->extradata_size];
    uint8_t *bytes=hvcc.mutableBytes;
    _lengthSize=(bytes[21]&3)+1;
    bytes[21]=(bytes[21]&0xfc)|3; /* all output access units use 4-byte NAL lengths */
    NSMutableDictionary *atoms=[@{@"hvcC":hvcc} mutableCopy];
    if (_p7) { config.profile=8;config.compatibility=1;config.el=0; }
    if (dovi) {
        uint8_t record[24];
        if (!dv_config_write(&config,record)) { [self fail:@"DV 配置记录无效" code:-1];return NO; }
        atoms[config.profile>7 ? @"dvvC" : @"dvcC"]=[NSData dataWithBytes:record length:24];
    }
    NSMutableDictionary *extensions=[@{(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:atoms} mutableCopy];
    if (dovi) {
        extensions[(__bridge NSString *)kCMFormatDescriptionExtension_ColorPrimaries]=(__bridge NSString *)kCVImageBufferColorPrimaries_ITU_R_2020;
        extensions[(__bridge NSString *)kCMFormatDescriptionExtension_TransferFunction]=(__bridge NSString *)kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ;
        extensions[(__bridge NSString *)kCMFormatDescriptionExtension_YCbCrMatrix]=(__bridge NSString *)kCVImageBufferYCbCrMatrix_ITU_R_2020;
    }
    CMVideoCodecType type=config.profile==5 ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC;
    OSStatus status=CMVideoFormatDescriptionCreate(kCFAllocatorDefault,type,par->width,par->height,
        (__bridge CFDictionaryRef)extensions,&_compressed);
    if (status) { [self fail:@"系统拒绝压缩视频格式" code:status];return NO; }
    NSDictionary *spec=@{(__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder:@YES};
    NSDictionary *attributes=@{(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    VTDecompressionOutputCallbackRecord callback={output_frame,(__bridge void *)self};
    status=VTDecompressionSessionCreate(kCFAllocatorDefault,_compressed,(__bridge CFDictionaryRef)spec,
        (__bridge CFDictionaryRef)attributes,&callback,&_decoder);
    if (status) { [self fail:@"无法创建要求硬解的 VideoToolbox 会话" code:status];return NO; }
    _propagation=VTSessionSetProperty(_decoder,kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,kCFBooleanTrue);
    _hardware=[NSString stringWithFormat:@"VideoToolbox（要求硬解；%@）",type==kCMVideoCodecType_DolbyVisionHEVC ? @"dvh1+dvcC" : (dovi ? @"hvc1+dvvC" : @"hvc1")];
    [self report:@"解码会话已创建；等待首帧" force:YES];return YES;
}

- (BOOL)submit:(AVPacket *)packet pts:(CMTime)pts duration:(CMTime)duration {
    DVPacket output={0};
    if (!dv_rewrite_hevc(packet->data,(size_t)packet->size,_lengthSize,_p7,convert_rpu,NULL,&output)) {
        [self fail:@"HEVC 包无效或 libdovi 转换失败，已停止" code:-1];return NO;
    }
    _rpus+=output.rpu_count;_els+=output.dropped_el_count;
    if (!output.size) { dv_packet_free(&output);return YES; }
    CMBlockBufferRef block=NULL;CMSampleBufferRef sample=NULL;
    OSStatus status=CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,NULL,output.size,kCFAllocatorDefault,NULL,0,output.size,0,&block);
    if (!status) status=CMBlockBufferReplaceDataBytes(output.data,block,0,output.size);
    CMSampleTimingInfo timing={duration,pts,kCMTimeInvalid};size_t size=output.size;
    if (!status) status=CMSampleBufferCreateReady(kCFAllocatorDefault,block,_compressed,1,1,&timing,1,&size,&sample);
    dv_packet_free(&output);
    if (block) CFRelease(block);
    if (!status) status=VTDecompressionSessionDecodeFrame(_decoder,sample,0,NULL,NULL);
    if (sample) CFRelease(sample);
    if (!status) status=atomic_load(&_decodeError);
    if (status) { atomic_store(&_decodeError,status);[self fail:@"VideoToolbox 解码失败" code:status];return NO; }
    if (_decoded && _displayed==0) {
        CFTypeRef value=NULL;
        OSStatus query=VTSessionCopyProperty(_decoder,kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,kCFAllocatorDefault,&value);
        if (!query && value && CFGetTypeID(value)==CFBooleanGetTypeID()) {
            BOOL hardware=CFBooleanGetValue(value);
            CFRelease(value);
            if (!hardware) { [self fail:@"系统未使用硬件解码，停止本轮测试" code:-1];return NO; }
            _hardware=[_hardware stringByReplacingOccurrencesOfString:@"要求硬解" withString:@"已确认硬解"];
        } else { if (value) CFRelease(value); }
    }
    [self report:@"播放中（本轮仅视频，无音频）" force:NO];return YES;
}
- (void)receivePixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration {
    if ([self isStopped]) return;
    @synchronized (self) {
        if (_frames.count>=64) { atomic_store(&_decodeError,-9001);return; }
        DVFrame *frame=[[DVFrame alloc] initWithPixel:pixel pts:pts duration:duration];
        [_frames addObject:frame];_decoded++;
        if (_decoded==1) {
            OSType format=CVPixelBufferGetPixelFormatType(pixel);
            _pixelName=[NSString stringWithFormat:@"%c%c%c%c (%zu×%zu)",(char)(format>>24),(char)(format>>16),(char)(format>>8),(char)format,CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel)];
            CFDictionaryRef attachments=CVBufferCopyAttachments(pixel,kCVAttachmentMode_ShouldPropagate);
            if (attachments) {
                NSArray *keys=[(__bridge NSDictionary *)attachments allKeys];
                _attachmentKeys=[[keys valueForKey:@"description"] componentsJoinedByString:@", "];
                CFRelease(attachments);
            } else _attachmentKeys=@"无";
        }
    }
}
- (BOOL)drainKeeping:(NSUInteger)keep {
    for (;;) {
        DVFrame *frame;
        @synchronized (self) {
            if (_frames.count<=keep) return YES;
            [_frames sortUsingComparator:^NSComparisonResult(DVFrame *a,DVFrame *b) {
                int compare=CMTimeCompare(a.pts,b.pts);return compare<0 ? NSOrderedAscending : (compare>0 ? NSOrderedDescending : NSOrderedSame);
            }];
            frame=_frames.firstObject;[_frames removeObjectAtIndex:0];
        }
        if (![self present:frame]) return NO;
    }
}
- (BOOL)present:(DVFrame *)frame {
    if (!CMTIME_IS_NUMERIC(frame.pts)) { [self fail:@"视频缺少有效时间戳" code:-1];return NO; }
    if (!_clockStarted) {
        _origin=frame.pts;CMTimebaseSetTime(_clock,kCMTimeZero);CMTimebaseSetRate(_clock,1);_clockStarted=YES;
    }
    CMTime pts=CMTimeAdd(CMTimeSubtract(frame.pts,_origin),CMTimeMake(1,4));
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    while (![self isStopped] && (!renderer.readyForMoreMediaData ||
           CMTimeGetSeconds(CMTimeSubtract(pts,CMTimebaseGetTime(_clock)))>1.5)) {
        if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) { [self fail:@"系统显示层拒绝画面" code:(int)renderer.error.code];return NO; }
        usleep(10000);
    }
    if ([self isStopped]) return NO;
    if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) { [self fail:@"系统显示层拒绝画面" code:(int)renderer.error.code];return NO; }
    CMVideoFormatDescriptionRef format=NULL;CMSampleBufferRef sample=NULL;
    OSStatus status=CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,frame.pixel,&format);
    CMSampleTimingInfo timing={CMTIME_IS_NUMERIC(frame.duration) ? frame.duration : _fallbackDuration,pts,kCMTimeInvalid};
    if (!status) status=CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,frame.pixel,format,&timing,&sample);
    if (!status) {
        [renderer enqueueSampleBuffer:sample];_displayed++;
        _presentationEnd=CMTimeAdd(pts,timing.duration);
    }
    if (sample) CFRelease(sample);
    if (format) CFRelease(format);
    if (status) { [self fail:@"无法封装系统像素缓冲送显" code:status];return NO; }
    [self report:@"播放中（本轮仅视频，无音频）" force:NO];return YES;
}
- (BOOL)waitForPresentationEnd {
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    CMTime end=CMTimeAdd(_presentationEnd,CMTimeMake(1,10));
    while (![self isStopped]) {
        if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {
            [self fail:@"系统显示层在收尾时拒绝画面" code:(int)renderer.error.code];return NO;
        }
        if (CMTimeCompare(CMTimebaseGetTime(_clock),end)>=0) return YES;
        usleep(10000);
    }
    return NO;
}
@end

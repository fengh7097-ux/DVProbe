#import "DVNativePlayer.h"
#import "DoviAPI.h"
#import "DVBitstream.h"
#import "DVProbeSupport.h"
#import "DVP5Configuration.h"
#import "DVWrongRPUProbe.h"
#import <VideoToolbox/VideoToolbox.h>
#import <UIKit/UIKit.h>
#include <math.h>
#include <stdatomic.h>
#include <unistd.h>
#include <libavformat/avformat.h>
#include <libavcodec/packet.h>
#include <libavutil/dovi_meta.h>

typedef struct { uint64_t converted,verified,failures; const char *failureStage; int32_t failureCode; } DVConversionStats;

@interface DVNativePlayer () {
    AVSampleBufferDisplayLayer *_layer;
    void (^_diagnostics)(NSString *);
    void (^_history)(NSString *,DVNativeDiagnosticKind);
    atomic_bool _stopped,_finished;
    atomic_int _decodeError;
    AVFormatContext *_input;
    AVPacket *_headPackets[16];
    NSUInteger _headCount, _headNext;
    BOOL _layerDecodesP5;
    uint64_t _compressedSubmitted;
    CFTimeInterval _lastMetricsRequest;
    atomic_bool _metricsPending;
    id _rendererFailureObserver;
    BOOL _reportedDecodeFailure;
    NSError *_rendererDecodeError;
    NSString *_p5FormatLog;
    VTDecompressionSessionRef _decoder;
    CMVideoFormatDescriptionRef _compressed;
    CMTimebaseRef _clock;
    OSStatus _clockStatus;
    NSMutableArray<DVProbeFrame *> *_frames;
    BOOL _started, _clockStarted, _p7, _failed;
    int _lengthSize, _videoIndex;
    CMTime _origin, _fallbackDuration, _presentationEnd;
    uint64_t _rpus, _els, _decoded, _displayed;
    NSString *_spec, *_hardware, *_attachmentKeys, *_pixelName;
    DVPropagationState _propagation;
    DVConversionStats _conversion;
    BOOL _p5,_hardwareQueried,_paused,_rewriteFailed;
    unsigned _profile,_outputProfile,_outputCompatibility;
    BOOL _outputEL;
    NSUInteger _epoch;
    int _hardwareActual;
    OSStatus _hardwareStatus;
    uint64_t _outputRPU,_displayRPU,_epochDecoded,_epochRPU;
    DVProbeCache *_probeCache;
    DVABResult *_probeResult;
    DVProbeFrame *_lastFrame;
    DVWrongRPUProbe *_wrongProbe;
    DVWrongRPUResult *_wrongResult;
    NSMutableArray<NSNumber *> *_wrongActions;
    NSString *_wrongLog;
    NSDictionary *_decoderSpecification,*_decoderAttributes;
    NSString *_creationLog,*_lastRawStatus,*_diagnosticBase,*_lastState,*_controlNotice;
    atomic_bool _requestedMetadata,_metadataDirty,_probeRequested,_resumeRequested;
    dispatch_source_t _edrTimer;
    CGFloat _edrBefore,_edrCurrent;
    long _lastRecordedEDR;
    BOOL _scheduledFirstDisplayEDR,_recordedFirstDisplayEDR;
    CFTimeInterval _lastReport;
}
@property(atomic,copy) NSString *rendererMetrics;
- (void)receivePixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration;
- (BOOL)isStopped;
- (void)decoderFailed:(OSStatus)status;
- (void)serviceControls;
- (void)failRenderer:(NSError *)error stage:(NSString *)stage;
- (BOOL)restoreWrongSurface;
- (BOOL)compressedDecoderFailed;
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
    DVConversionStats *stats=context;
    DoviRpuOpaque *rpu=dovi_parse_unspec62_nalu(bytes,size);
    if (!rpu || dovi_rpu_get_error(rpu)) {
        if (stats) {stats->failures++;stats->failureStage="parse input RPU";stats->failureCode=0;}
        if (rpu) dovi_rpu_free(rpu);return 0;
    }
    int ok=0;
    int32_t conversionStatus=dovi_convert_rpu_with_mode(rpu,2);
    if (conversionStatus==0) {
        if (stats) stats->converted++;
        const DoviData *data=dovi_write_unspec62_nalu(rpu);
        if (data && data->data && data->len>=2 && data->len<16*1024*1024) {
            *out=malloc(data->len);
            if (*out) { memcpy(*out,data->data,data->len);*outSize=data->len;ok=1; }
        }
        /* Probe the emitted bytes without altering the established conversion. */
        if (ok && stats) {
            DoviRpuOpaque *check=dovi_parse_unspec62_nalu(*out,*outSize);
            if (check && !dovi_rpu_get_error(check)) {
                const DoviRpuDataHeader *header=dovi_rpu_get_header(check);
                if (header && header->guessed_profile==8 && header->disable_residual_flag) stats->verified++;
                if (header) dovi_rpu_free_header(header);
            }
            if (check) dovi_rpu_free(check);
        }
        if (data) dovi_data_free(data);
    }
    if (!ok && stats) {
        stats->failures++;stats->failureStage=conversionStatus ? "convert mode 2" : "write/copy UNSPEC62";
        stats->failureCode=conversionStatus;
    }
    dovi_rpu_free(rpu);return ok;
}

@implementation DVNativePlayer
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer diagnostics:(void (^)(NSString *))diagnostics {
    return [self initWithLayer:layer diagnostics:diagnostics history:nil];
}
- (instancetype)initWithLayer:(AVSampleBufferDisplayLayer *)layer diagnostics:(void (^)(NSString *))diagnostics
                      history:(void (^)(NSString *,DVNativeDiagnosticKind))history {
    if ((self=[super init])) {
        _layer=layer;_diagnostics=[diagnostics copy];_history=[history copy];_frames=[NSMutableArray array];
        _wrongProbe=[DVWrongRPUProbe new];_wrongActions=[NSMutableArray array];
        atomic_init(&_stopped,false);atomic_init(&_finished,false);atomic_init(&_decodeError,0);
        atomic_init(&_metricsPending,false);
        atomic_init(&_requestedMetadata,true);atomic_init(&_metadataDirty,false);
        atomic_init(&_probeRequested,false);atomic_init(&_resumeRequested,false);
        _propagation.actual=-1;_hardwareActual=-1;_probeCache=[DVProbeCache new];
        _creationLog=@"尚未创建";_lastRawStatus=@"尚无 VT/CM 调用结果";
        _edrBefore=UIScreen.mainScreen.currentEDRHeadroom;_edrCurrent=_edrBefore;
        _lastRecordedEDR=lround(_edrBefore*1000);
        [self recordHistory:[NSString stringWithFormat:@"EDR headroom：播放前 %.3f",(double)_edrBefore] kind:DVNativeDiagnosticKindEvent];
        _edrTimer=dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER,0,0,dispatch_get_main_queue());
        dispatch_source_set_timer(_edrTimer,dispatch_time(DISPATCH_TIME_NOW,0),500*NSEC_PER_MSEC,50*NSEC_PER_MSEC);
        __weak DVNativePlayer *weakSelf=self;
        dispatch_source_set_event_handler(_edrTimer,^{ [weakSelf emitDiagnostics]; });
        dispatch_resume(_edrTimer);
        _hardware=@"尚未创建";_attachmentKeys=@"尚无输出";_pixelName=@"—";_spec=@"读取文件规格…";
        _origin=kCMTimeInvalid;_fallbackDuration=CMTimeMake(1,24);
        _layer.videoGravity=AVLayerVideoGravityResizeAspect;
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 260000
        if (@available(iOS 26.0,*)) { _layer.preferredDynamicRange=CADynamicRangeHigh; }
        else { _layer.wantsExtendedDynamicRangeContent=YES; }
#else
        _layer.wantsExtendedDynamicRangeContent=YES;
#endif
        _clockStatus=CMTimebaseCreateWithSourceClock(kCFAllocatorDefault,CMClockGetHostTimeClock(),&_clock);
        if (_clockStatus==noErr) {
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
            @catch (NSException *exception) {
                [self recordHistory:@"播放管线异常；原始 OSStatus=无；应用码=无独立应用码" kind:DVNativeDiagnosticKindEvent];
                [self report:@"播放管线异常，已停止（未记录地址或凭据）" force:YES];
            }
            @finally {
                if (self->_rendererFailureObserver) {
                    [NSNotificationCenter.defaultCenter removeObserver:self->_rendererFailureObserver];
                    self->_rendererFailureObserver=nil;
                    [self compressedDecoderFailed];
                }
                if (self->_wrongResult) [self restoreWrongSurface];
                if (self->_decoder) {
                    VTDecompressionSessionWaitForAsynchronousFrames(self->_decoder);
                    VTDecompressionSessionInvalidate(self->_decoder);CFRelease(self->_decoder);self->_decoder=NULL;
                }
                if (self->_compressed) { CFRelease(self->_compressed);self->_compressed=NULL; }
                if (self->_input) avformat_close_input(&self->_input);
                for (NSUInteger i=0;i<self->_headCount;i++) av_packet_free(&self->_headPackets[i]);
                @synchronized (self) { [self->_frames removeAllObjects]; }
                self->_lastFrame=nil;self->_probeCache=nil;
                self->_probeResult.onFrame=nil;self->_probeResult.offFrame=nil;
                atomic_store(&self->_finished,true);
                [self report:[NSString stringWithFormat:@"%@；播放会话已结束，测试控件不可用，请返回重播。",self->_lastState ?: @"已停止"] force:YES];
                [self recordHistory:@"播放会话记录结束" kind:DVNativeDiagnosticKindFinished];
            }
        }
    });
}
- (void)stop {
    if (!atomic_exchange(&_stopped,true)) {
        [self recordHistory:@"播放视图已关闭，请求停止播放" kind:DVNativeDiagnosticKindEvent];
    }
    if (_edrTimer) dispatch_source_cancel(_edrTimer);
}
- (void)dealloc { if (_edrTimer) dispatch_source_cancel(_edrTimer);if (_clock) CFRelease(_clock); }
- (void)noticeFinishedControls {
    NSString *notice=@"控制请求未执行：播放已结束或失败，请返回后重新选择文件播放。";
    [self recordHistory:notice kind:DVNativeDiagnosticKindEvent];
    dispatch_async(dispatch_get_main_queue(),^{
        self->_controlNotice=notice;
        [self emitDiagnostics];
    });
}
- (void)setMetadataPropagationEnabled:(BOOL)enabled {
    if (atomic_load(&_finished)) {
        if (atomic_load(&_requestedMetadata)!=enabled) [self noticeFinishedControls];
        return;
    }
    if (atomic_exchange(&_requestedMetadata,enabled)!=enabled) atomic_store(&_metadataDirty,true);
}
- (void)requestSameFrameProbe {
    if (atomic_load(&_finished)) {[self noticeFinishedControls];return;}
    atomic_store(&_probeRequested,true);
}
- (void)resumePlayback {
    if (atomic_load(&_finished)) {[self noticeFinishedControls];return;}
    atomic_store(&_resumeRequested,true);
}
- (void)requestWrongRPUAction:(DVWrongRPUAction)action {
    if (atomic_load(&_finished)) {[self noticeFinishedControls];return;}
    @synchronized (_wrongActions) { [_wrongActions addObject:@(action)]; }
}
- (void)recordHistory:(NSString *)text kind:(DVNativeDiagnosticKind)kind {
    if (_history) _history(text,kind);
}

- (void)recordEDR:(CGFloat)current firstDisplay:(BOOL)firstDisplay {
    long rounded=lround(current*1000);
    if (firstDisplay || rounded!=_lastRecordedEDR) {
        NSString *change=[NSString stringWithFormat:@"变化 %.3f → %.3f",(double)_lastRecordedEDR/1000,(double)current];
        NSString *phase=firstDisplay ? @"开始送显后" : (_recordedFirstDisplayEDR ? @"播放中" : @"准备中");
        [self recordHistory:[NSString stringWithFormat:@"EDR headroom：播放前 %.3f；%@ %.3f%@",(double)_edrBefore,
            phase,(double)current,rounded!=_lastRecordedEDR ? [@"；" stringByAppendingString:change] : @""]
            kind:DVNativeDiagnosticKindEvent];
        _lastRecordedEDR=rounded;
        if (firstDisplay) _recordedFirstDisplayEDR=YES;
    }
}

- (void)emitDiagnostics {
    /* Only this main-queue method reads UIKit/screen state. */
    UIView *view=[_layer.delegate isKindOfClass:UIView.class] ? (UIView *)_layer.delegate : nil;
    UIScreen *screen=view.window.screen ?: UIScreen.mainScreen;
    _edrCurrent=screen.currentEDRHeadroom;
    if (![self isStopped] && !atomic_load(&_finished)) [self recordEDR:_edrCurrent firstDisplay:NO];
    if (_diagnosticBase && ![self isStopped]) _diagnostics([NSString stringWithFormat:@"%@\nEDR headroom：播放前 %.3f；当前 %.3f（实际屏幕；不是杜比消费回执）%@",_diagnosticBase,(double)_edrBefore,(double)_edrCurrent,_controlNotice ? [@"\n" stringByAppendingString:_controlNotice] : @""]);
}

- (NSString *)compressedMetricsAt:(CFTimeInterval)now {
    if (@available(iOS 17.4,*)) {
        if (now-_lastMetricsRequest>=1 && !atomic_exchange(&_metricsPending,true)) {
            _lastMetricsRequest=now;
            [_layer.sampleBufferRenderer loadVideoPerformanceMetricsWithCompletionHandler:^(AVVideoPerformanceMetrics *metrics) {
                self.rendererMetrics=metrics ? [NSString stringWithFormat:@"总帧 %ld，丢帧 %ld，损坏帧 %ld",
                    (long)metrics.totalNumberOfFrames,(long)metrics.numberOfDroppedFrames,(long)metrics.numberOfCorruptedFrames] : @"系统暂未提供统计";
                atomic_store(&self->_metricsPending,false);
            }];
        }
        return [NSString stringWithFormat:@"readyForDisplay=%@，%@",_layer.readyForDisplay ? @"true" : @"false",
                self.rendererMetrics ?: @"等待读回"];
    }
    return @"当前系统版本没有此接口";
}
- (void)report:(NSString *)state force:(BOOL)force {
    if ((_displayed || _compressedSubmitted) && !_scheduledFirstDisplayEDR) {
        _scheduledFirstDisplayEDR=YES;
        dispatch_async(dispatch_get_main_queue(),^{
            UIView *view=[self->_layer.delegate isKindOfClass:UIView.class] ? (UIView *)self->_layer.delegate : nil;
            UIScreen *screen=view.window.screen ?: UIScreen.mainScreen;
            [self recordEDR:screen.currentEDRHeadroom firstDisplay:YES];
        });
    }
    CFTimeInterval now=CACurrentMediaTime();
    if (!force && now-_lastReport<0.5) return;
    _lastReport=now;_lastState=state;
    NSString *conversion=_p7 ? [NSString stringWithFormat:@"P7 转换探针：mode 2 成功 %llu；写回重解析 P8 + residual 禁用 %llu；RPU %llu；输出配置 P%u / CC%u / EL=%@；%@",
        (unsigned long long)_conversion.converted,(unsigned long long)_conversion.verified,(unsigned long long)_rpus,
        _outputProfile,_outputCompatibility,_outputEL ? @"有" : @"无",
        dv_conversion_verified(_conversion.converted,_conversion.verified,_rpus,_outputProfile,_outputCompatibility,_outputEL,_conversion.failures+(_rewriteFailed ? 1 : 0)) ? @"转换验证通过（非最终显示证明）" : @"尚无完整转换证据"] : @"转换探针：非 P7，原 RPU 直通";
    if (_p7 && (_rewriteFailed || _conversion.failures)) {
        NSString *code=_conversion.failureCode ? [NSString stringWithFormat:@"%d",(int)_conversion.failureCode] : @"无";
        conversion=[conversion stringByAppendingFormat:@"；当前存在失败，累计成功不代表全程通过：%s；原始 OSStatus=无；libdovi 错误码=%@",_conversion.failureStage ?: "HEVC packet rewrite",code];
    }
    NSString *text=[NSString stringWithFormat:@"%@\n路径：FFmpeg 拆包 → %@ → 系统 AVSampleBufferDisplayLayer\n会话尝试：%@\n逐帧 HDR 传播：%@\n实际硬解：%@（Get OSStatus %@）；像素格式：%@\nRPU：%llu；去除 EL：%llu；解码：%llu；送显：%llu\n输出带 RPU 附件：%llu；送显入口带附件：%llu\n当前设置代数 %lu：解码 %llu / 带 RPU %llu\n系统像素附件：%@\n%@\n最近原始状态：%@\n%@\n探针日志：%@\n软件判定：只报告转换、属性读回和输出/送显入口证据。最终显示端应用映射尚无直接回执。",
        _spec,_hardware,_creationLog,DVPropagationDescription(_propagation),
        _hardwareActual<0 ? @"未知" : (_hardwareActual ? @"true" : @"false"),_hardwareQueried ? DVStatus(_hardwareStatus) : @"未调用",_pixelName,
        (unsigned long long)_rpus,(unsigned long long)_els,(unsigned long long)_decoded,(unsigned long long)_displayed,
        (unsigned long long)_outputRPU,(unsigned long long)_displayRPU,(unsigned long)_epoch,
        (unsigned long long)_epochDecoded,(unsigned long long)_epochRPU,_attachmentKeys,conversion,_lastRawStatus,state,
        _probeResult.report ?: @"可点击‘同帧 A/B 探针’，冻结同一 PTS，用传播开关比较；‘继续播放’恢复。"];
    if (_p5FormatLog) text=[text stringByAppendingFormat:@"\n%@",_p5FormatLog];
    if (_wrongLog) text=[text stringByAppendingFormat:@"\n换错 RPU 探针：%@",_wrongLog];
    if (_layerDecodesP5) text=[text stringByAppendingFormat:@"\nP5 压缩送显入口：已提交 %llu 个 AU；renderer.status=%ld。系统呈现统计：%@。上方解码/附件/送显计数仅统计自建 VT 回调；本路内部硬解、逐帧解码与附件计数均不可观测。",(unsigned long long)_compressedSubmitted,(long)_layer.sampleBufferRenderer.status,[self compressedMetricsAt:now]];
    [self recordHistory:text kind:force ? DVNativeDiagnosticKindForcedSnapshot : DVNativeDiagnosticKindSnapshot];
    dispatch_async(dispatch_get_main_queue(),^{ self->_diagnosticBase=text;[self emitDiagnostics]; });
}
- (void)fail:(NSString *)message code:(int)code source:(NSString *)source rawStatus:(NSString *)rawStatus {
    _failed=YES;
    [self recordHistory:[NSString stringWithFormat:@"%@；原始 OSStatus=%@；%@=%d",message,rawStatus,source,code] kind:DVNativeDiagnosticKindEvent];
    [self report:[NSString stringWithFormat:@"%@（应用/FFmpeg 返回码 %d）",message,code] force:YES];
}
- (void)fail:(NSString *)message code:(int)code {
    [self fail:message code:code source:@"应用内部码" rawStatus:@"无"];
}
- (void)failFFmpeg:(NSString *)message code:(int)code {
    [self fail:message code:code source:@"FFmpeg 返回码" rawStatus:@"无"];
}
- (void)failStatus:(OSStatus)status stage:(NSString *)stage {
    _failed=YES;_lastRawStatus=[NSString stringWithFormat:@"%@ OSStatus=%@",stage,DVStatus(status)];
    [self recordHistory:[NSString stringWithFormat:@"%@；原始 OSStatus=%@；应用码=无独立应用码",stage,DVStatus(status)] kind:DVNativeDiagnosticKindEvent];
    [self report:_lastRawStatus force:YES];
}
- (void)failRenderer:(NSError *)error stage:(NSString *)stage {
    NSMutableArray *chain=[NSMutableArray array];
    NSString *rawStatus=@"无";
    for (NSUInteger i=0;i<5 && error;i++) {
        [chain addObject:[NSString stringWithFormat:@"%@ code=%ld%@",error.domain,(long)error.code,
                          [error.domain isEqualToString:NSOSStatusErrorDomain] ? [@" OSStatus=" stringByAppendingString:DVStatus((OSStatus)error.code)] : @""]];
        if ([error.domain isEqualToString:NSOSStatusErrorDomain]) rawStatus=DVStatus((OSStatus)error.code);
        id cause=error.userInfo[NSUnderlyingErrorKey];
        error=[cause isKindOfClass:NSError.class] ? cause : nil;
    }
    _failed=YES;
    _lastRawStatus=[NSString stringWithFormat:@"%@；原始 OSStatus=%@；无独立应用码；%@",stage,rawStatus,chain.count ? [chain componentsJoinedByString:@" → "] : @"系统未给 NSError"];
    [self recordHistory:_lastRawStatus kind:DVNativeDiagnosticKindEvent];
    [self report:_lastRawStatus force:YES];
}
- (int)nextPacket:(AVPacket *)packet {
    if (_headNext<_headCount) {
        AVPacket **saved=&_headPackets[_headNext++];
        av_packet_move_ref(packet,*saved);
        av_packet_free(saved);
        return 0;
    }
    return av_read_frame(_input,packet);
}

- (void)runURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers {
    if (!_clock) { [self fail:@"无法创建显示时钟" code:-1 source:@"应用内部码" rawStatus:DVStatus(_clockStatus)];return; }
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
    if (result<0) { [self failFFmpeg:@"原文件连接失败，请返回重新选择获取新地址" code:result];return; }
    result=avformat_find_stream_info(_input,NULL);
    if ([self isStopped]) return;
    if (result<0) { [self failFFmpeg:@"无法读取流信息" code:result];return; }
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
        _spec=[NSString stringWithFormat:@"编码：%s；杜比 P / CC / level：未探测；尺寸 %d×%d",avcodec_get_name(par->codec_id),par->width,par->height];
        [self recordHistory:_spec kind:DVNativeDiagnosticKindFormat];
        [self fail:@"本轮测试仅接 HEVC（H.265）视频" code:-1];return;
    }
    if (![self configureDecoder:par]) return;
    AVRational rate=av_guess_frame_rate(_input,stream,NULL);
    if (rate.num>0 && rate.den>0) _fallbackDuration=CMTimeMake(rate.den,rate.num);
    AVPacket *packet=av_packet_alloc();
    if (!packet) { [self fail:@"无法分配压缩包" code:-1];return; }
    int64_t synthetic=0;
    while (![self isStopped] && (result=[self nextPacket:packet])>=0) {
        @autoreleasepool {
            if (packet->stream_index==_videoIndex && packet->size>0) {
                int64_t stamp=packet->pts!=AV_NOPTS_VALUE ? packet->pts : packet->dts;
                CMTime pts=stamp!=AV_NOPTS_VALUE ? CMTimeMakeWithSeconds(stamp*av_q2d(stream->time_base),1000000)
                                               : CMTimeMultiply(_fallbackDuration,(int32_t)synthetic);
                CMTime duration=packet->duration>0 ? CMTimeMakeWithSeconds(packet->duration*av_q2d(stream->time_base),1000000) : _fallbackDuration;
                synthetic++;
                if (![self submit:packet pts:pts duration:duration timestampSource:(packet->pts!=AV_NOPTS_VALUE ? @"PTS" : (packet->dts!=AV_NOPTS_VALUE ? @"DTS 替代" : @"合成时间"))]) { av_packet_unref(packet);break; }
                if (![self drainKeeping:16]) { av_packet_unref(packet);break; }
            }
            av_packet_unref(packet);
        }
    }
    av_packet_free(&packet);
    if (_layerDecodesP5) {
        if (![self isStopped] && !_failed) {
            if (result!=AVERROR_EOF) [self failFFmpeg:@"P5 原文件读取中断" code:result];
            else if (!_compressedSubmitted) [self fail:@"没有可供显示层起播的 HEVC 随机访问样本" code:-1];
            else if ([self waitForPresentationEnd]) [self report:@"压缩样本提交至片尾；实际显示状态见 renderer" force:YES];
        }
        return;
    }
    if (![self isStopped] && !_failed && !atomic_load(&_decodeError)) {
        OSStatus finish=VTDecompressionSessionFinishDelayedFrames(_decoder);
        OSStatus wait=VTDecompressionSessionWaitForAsynchronousFrames(_decoder);
        OSStatus callbackError=atomic_load(&_decodeError);
        if (finish || wait || callbackError) [self failStatus:finish ? finish : (wait ? wait : callbackError) stage:@"VT FinishDelayedFrames / Wait / callback"];
        else if (!_decoded) [self fail:@"解码结束但没有输出任何视频帧" code:-1];
        else if ([self drainKeeping:0] && [self waitForPresentationEnd]) {
            if (result==AVERROR_EOF) [self report:@"已到文件末尾；仅视频，本轮无音频" force:YES];
            else if (result<0) [self failFFmpeg:@"原文件读取中断，请返回重选" code:result];
        }
    }
}

/* P5 only: bounded lookahead retains every selected AU, its timestamps and side data.
   The normal read loop replays these packets without seeking the cloud object. */
- (NSData *)prepareP5HVCC:(NSData *)original {
    NSString *error=nil;
    DVP5Configuration *config=[[DVP5Configuration alloc] initWithHVCC:original error:&error];
    if (!config) {[self fail:error code:-1];return nil;}
    uint64_t heldBytes=0;
    for (NSUInteger reads=0;reads<512 && _headCount<16 && ![self isStopped];reads++) {
        AVPacket *packet=av_packet_alloc();
        if (!packet) {[self failFFmpeg:@"分配 P5 预读包失败" code:AVERROR(ENOMEM)];return nil;}
        int code=av_read_frame(_input,packet);
        if (code<0) {
            av_packet_free(&packet);
            if (code!=AVERROR_EOF) {[self failFFmpeg:@"读取 P5 首包失败" code:code];return nil;}
            break;
        }
        if (packet->stream_index!=_videoIndex || packet->size<=0) {av_packet_free(&packet);continue;}
        _headPackets[_headCount++]=packet;heldBytes+=(uint64_t)packet->size;
        if (heldBytes>32*1024*1024) {[self fail:@"P5 参数集预读超过 32 MiB，已停止" code:-1];return nil;}
        if (![config inspectSample:packet->data length:(size_t)packet->size error:&error]) {
            _p5FormatLog=[_p5FormatLog stringByAppendingFormat:@"\n%@",config.summary];
            [self fail:error code:-1];return nil;
        }
        if (config.complete) break;
    }
    _p5FormatLog=[_p5FormatLog stringByAppendingFormat:@"\nP5 参数集核对：%@",config.summary];
    if ([self isStopped]) return nil;
    NSData *record=config.canonicalHVCC;
    if (!record) {[self fail:@"有界预读结束，无法提供完整 VPS、SPS、PPS 和实测包格式，未建会话" code:-1];return nil;}
    _lengthSize=(int)config.inputLengthSize;
    return record;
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
    _p7=config.profile==7;_p5=config.profile==5;_profile=config.profile;
    NSString *profile=dovi ? [NSString stringWithFormat:@"P%d / CC%d / level %d",config.profile,config.compatibility,config.level] : @"未检出 DV 配置（P / CC / level 无）";
    _spec=[NSString stringWithFormat:@"编码：HEVC；杜比：%@；%d×%d%@",profile,par->width,par->height,_p7 ? @"\n转换：P7 → P8.1；libdovi mode 2；丢弃 EL" : @""];
    [self recordHistory:_spec kind:DVNativeDiagnosticKindFormat];
    if (dovi && !(config.profile==5 || _p7 || (config.profile==8 && config.compatibility==1))) {
        [self fail:@"本轮仅接 P5、P7 转 P8.1 和 P8.1" code:-1];return NO;
    }
    if (dovi && (!config.rpu || !config.bl)) { [self fail:@"DV 配置缺少 RPU 或基底层标记" code:-1];return NO; }
    if (par->width<=0 || par->height<=0 || par->width>16384 || par->height>16384 ||
        par->extradata_size<23 || !par->extradata || par->extradata[0]!=1) {
        [self fail:@"缺少有效 hvcC 或尺寸；本轮要求 MKV/MP4 内的完整 HEVC 配置" code:-1];return NO;
    }
    if (_p5 && par->extradata_size>1024*1024) {[self fail:@"P5 hvcC 超过 1 MiB，未建会话" code:-1];return NO;}
    NSMutableData *hvcc=[NSMutableData dataWithBytes:par->extradata length:par->extradata_size];
    uint8_t *bytes=hvcc.mutableBytes;
    _lengthSize=(bytes[21]&3)+1;
    bytes[21]=(bytes[21]&0xfc)|3; /* all output access units use 4-byte NAL lengths */
    NSMutableDictionary *atoms=[@{@"hvcC":hvcc} mutableCopy];
    if (_p7) { config.profile=8;config.compatibility=1;config.el=0; }
    _outputProfile=config.profile;_outputCompatibility=config.compatibility;_outputEL=config.el;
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
    if (_p5) {
        CMVideoFormatDescriptionRef previous=NULL;
        OSStatus previousStatus=CMVideoFormatDescriptionCreate(kCFAllocatorDefault,type,par->width,par->height,(__bridge CFDictionaryRef)extensions,&previous);
        _p5FormatLog=[NSString stringWithFormat:@"P5 二轮原构造回读（仅格式描述） OSStatus=%@\n%@",DVStatus(previousStatus),DVDescribeFormat(previous)];
        if (previous) CFRelease(previous);
        NSData *canonical=[self prepareP5HVCC:[NSData dataWithBytes:par->extradata length:par->extradata_size]];
        if (!canonical) return NO;
        atoms[@"hvcC"]=canonical;
        extensions[(__bridge NSString *)kCVImageBufferChromaLocationTopFieldKey]=(__bridge NSString *)kCVImageBufferChromaLocation_Left;
        extensions[(__bridge NSString *)kCVImageBufferChromaLocationBottomFieldKey]=(__bridge NSString *)kCVImageBufferChromaLocation_Left;
        AVRational sar=par->sample_aspect_ratio;
        if (sar.num>0 && sar.den>0) extensions[(__bridge NSString *)kCVImageBufferPixelAspectRatioKey]=@{
            (__bridge NSString *)kCVImageBufferPixelAspectRatioHorizontalSpacingKey:@(sar.num),
            (__bridge NSString *)kCVImageBufferPixelAspectRatioVerticalSpacingKey:@(sar.den)};
        if (par->color_range==AVCOL_RANGE_JPEG || par->color_range==AVCOL_RANGE_MPEG)
            extensions[(__bridge NSString *)kCMFormatDescriptionExtension_FullRangeVideo]=@(par->color_range==AVCOL_RANGE_JPEG);
        _p5FormatLog=[_p5FormatLog stringByAppendingFormat:@"\nFFmpeg 输入颜色 primaries/trc/matrix/range=%d/%d/%d/%d；样本提交固定 4 字节长度前缀。",par->color_primaries,par->color_trc,par->color_space,par->color_range];
    }
    OSStatus status=CMVideoFormatDescriptionCreate(kCFAllocatorDefault,type,par->width,par->height,
        (__bridge CFDictionaryRef)extensions,&_compressed);
    _lastRawStatus=[NSString stringWithFormat:@"CMVideoFormatDescriptionCreate OSStatus=%@",DVStatus(status)];
    if (status) { [self failStatus:status stage:@"CMVideoFormatDescriptionCreate"];return NO; }
    if (_p5) {
        _p5FormatLog=[_p5FormatLog stringByAppendingFormat:@"\nP5 四轮实际送入系统的格式（CM Create=%@）\n%@",DVStatus(status),DVDescribeFormat(_compressed)];
        [self report:@"P5 格式描述已实际回读；开始一次显式 VT 会话创建" force:YES];
    }
    [self recordHistory:_lastRawStatus kind:DVNativeDiagnosticKindEvent];
    NSMutableArray *attempts=[NSMutableArray array];
    for (unsigned index=0;;index++) {
        DVDecoderCandidate candidate=dv_decoder_candidate(_profile,index);
        if (!candidate.valid) break;
        NSDictionary *spec=candidate.require_hardware ? @{(__bridge NSString *)kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder:@YES} : nil;
        NSMutableDictionary *attributes=[@{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}} mutableCopy];
        if (candidate.request_x420) attributes[(__bridge NSString *)kCVPixelBufferPixelFormatTypeKey]=@(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
        if (_p5) {
            /* VLC iOS passes this same complete dictionary to CM and VT. */
            spec=extensions;
            [attributes removeObjectForKey:(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey];
            attributes[(__bridge NSString *)kCVPixelBufferMetalCompatibilityKey]=@YES;
            attributes[(__bridge NSString *)kCVPixelBufferOpenGLESCompatibilityKey]=@YES;
            attributes[(__bridge NSString *)kCVPixelBufferWidthKey]=@(par->width);
            attributes[(__bridge NSString *)kCVPixelBufferHeightKey]=@(par->height);
            attributes[(__bridge NSString *)kCVPixelBufferBytesPerRowAlignmentKey]=@16;
        }
        VTDecompressionOutputCallbackRecord callback={output_frame,(__bridge void *)self};
        status=VTDecompressionSessionCreate(kCFAllocatorDefault,_compressed,(__bridge CFDictionaryRef)spec,(__bridge CFDictionaryRef)attributes,&callback,&_decoder);
        [attempts addObject:[NSString stringWithFormat:@"%u：spec=%@，像素=%@，Create OSStatus=%@",index+1,_p5 ? @"VLC iOS 完整格式字典" : @"RequireHW",candidate.request_x420 ? @"x420" : @"系统选择",DVStatus(status)]];
        _creationLog=[NSString stringWithFormat:@"HWSupport HEVC=%@ / dvh1=%@；%@",VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? @"true" : @"false",VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC) ? @"true" : @"false",[attempts componentsJoinedByString:@"；"]];
        _lastRawStatus=[NSString stringWithFormat:@"VTDecompressionSessionCreate OSStatus=%@；HW支持 HEVC=%@ / dvh1=%@",DVStatus(status),VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) ? @"true" : @"false",VTIsHardwareDecodeSupported(kCMVideoCodecType_DolbyVisionHEVC) ? @"true" : @"false"];
        [self recordHistory:[@"会话尝试 " stringByAppendingString:attempts.lastObject] kind:DVNativeDiagnosticKindEvent];
        if (!status && _decoder) {_decoderSpecification=spec;_decoderAttributes=attributes;break;}
        if (_decoder) {VTDecompressionSessionInvalidate(_decoder);CFRelease(_decoder);_decoder=NULL;}
        if (_p5) {
            _layerDecodesP5=YES;
            __weak DVNativePlayer *weakSelf=self;
            _rendererFailureObserver=[NSNotificationCenter.defaultCenter addObserverForName:AVSampleBufferVideoRendererDidFailToDecodeNotification
                object:_layer.sampleBufferRenderer queue:nil usingBlock:^(NSNotification *note) {
                    DVNativePlayer *player=weakSelf;
                    if (!player) return;
                    @synchronized (player) {
                        if (!player->_reportedDecodeFailure) {
                            player->_reportedDecodeFailure=YES;
                            id error=note.userInfo[AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey];
                            player->_rendererDecodeError=[error isKindOfClass:NSError.class] ? error : nil;
                        }
                    }
                }];
            _hardware=@"压缩 HEVC/RPU → AVSampleBufferDisplayLayer 内部解码（硬解读回不可用）";
            _creationLog=[_creationLog stringByAppendingString:@"；显式创建失败，改走一次压缩样本显示层入口"];
            [self report:@"P5 备选已选，等待首个随机访问包及系统 renderer 状态。" force:YES];return YES;
        }
    }
    if (!_decoder) { [self failStatus:status stage:@"VTDecompressionSessionCreate（有界候选均失败）"];return NO; }
    _propagation=DVSetPropagation(_decoder,atomic_load(&_requestedMetadata));
    _hardware=[NSString stringWithFormat:@"VideoToolbox（%@；%@）",_p5 ? @"等待实际硬解读回" : @"要求硬解",type==kCMVideoCodecType_DolbyVisionHEVC ? @"dvh1+dvcC" : (dovi ? @"hvc1+dvvC" : @"hvc1")];
    [self report:@"解码会话已创建；等待首帧" force:YES];return YES;
}

- (BOOL)submit:(AVPacket *)packet pts:(CMTime)pts duration:(CMTime)duration timestampSource:(NSString *)timestampSource {
    [self serviceControls];
    if ([self isStopped] || _failed) return NO;
    DVPacket output={0};
    if (!dv_rewrite_hevc(packet->data,(size_t)packet->size,_lengthSize,_p7,convert_rpu,&_conversion,&output)) {
        _rewriteFailed=YES;
        [self fail:@"HEVC 包无效或 libdovi 转换失败，已停止" code:-1];return NO;
    }
    _rpus+=output.rpu_count;_els+=output.dropped_el_count;
    if (!output.size) { dv_packet_free(&output);return YES; }
    if (_layerDecodesP5) {
        BOOL submitted=[self enqueueCompressedP5:&output packet:packet pts:pts duration:duration];
        dv_packet_free(&output);
        return submitted;
    }
    [_probeCache append:[NSData dataWithBytes:output.data length:output.size] pts:pts duration:duration timestampSource:timestampSource keyframe:(packet->flags & AV_PKT_FLAG_KEY)!=0];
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
    if (status) { atomic_store(&_decodeError,status);[self failStatus:status stage:@"VT DecodeFrame / callback"];return NO; }
    if (_decoded && (_displayed==0 || (_p5 && !_hardwareQueried))) {
        _hardwareActual=DVHardwareReadback(_decoder,&_hardwareStatus);_hardwareQueried=YES;
        if (_hardwareActual==0 || (_p5 && _hardwareActual<0)) {
            [self fail:@"实际硬解未确认为 true，停止本轮测试；查看硬解 Get 原始状态" code:-1 source:@"应用内部码" rawStatus:DVStatus(_hardwareStatus)];return NO;
        }
        if (_hardwareActual==1) _hardware=[_hardware stringByReplacingOccurrencesOfString:(_p5 ? @"等待实际硬解读回" : @"要求硬解") withString:@"已确认硬解"];
        if (_p5 && _frames.count && DVPixelDepth(_frames.firstObject.pixel)<10) {
            [self fail:@"P5 输出位深未确认为至少 10bit，停止送显；未降级成 8bit" code:-1];return NO;
        }
    }
    [self report:@"播放中（本轮仅视频，无音频）" force:NO];return YES;
}
- (BOOL)compressedDecoderFailed {
    if (_failed) return YES;
    NSError *error=nil;
    @synchronized (self) {
        if (!_reportedDecodeFailure) return NO;
        error=_rendererDecodeError;
    }
    [self failRenderer:error stage:@"P5 显示层 DidFailToDecode 通知"];
    return YES;
}
- (BOOL)enqueueCompressedP5:(const DVPacket *)accessUnit packet:(AVPacket *)packet pts:(CMTime)pts duration:(CMTime)duration {
    BOOL sync=(packet->flags&AV_PKT_FLAG_KEY)!=0;
    if (!sync) {
        for (size_t pos=0;pos<accessUnit->size;) {
            const uint8_t *p=accessUnit->data+pos;
            uint32_t size=((uint32_t)p[0]<<24)|((uint32_t)p[1]<<16)|((uint32_t)p[2]<<8)|p[3];
            unsigned type=(p[4]>>1)&63;
            if (type>=16 && type<=21) {sync=YES;break;}
            pos+=size+4;
        }
    }
    if (!_clockStarted && !sync) return YES;
    CMTime dts=kCMTimeInvalid;
    if (packet->dts!=AV_NOPTS_VALUE) dts=CMTimeMakeWithSeconds(packet->dts*av_q2d(_input->streams[_videoIndex]->time_base),1000000);
    if (!_clockStarted) {
        _origin=CMTIME_IS_NUMERIC(dts) ? CMTimeMinimum(pts,dts) : pts;
        CMTimebaseSetTime(_clock,kCMTimeZero);
        /* Set the clock running only after the first AU has actually been enqueued. */
    }
    CMTime padding=CMTimeMake(1,4);
    CMTime show=CMTimeAdd(CMTimeSubtract(pts,_origin),padding);
    CMTime decode=CMTIME_IS_NUMERIC(dts) ? CMTimeAdd(CMTimeSubtract(dts,_origin),padding) : kCMTimeInvalid;
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    CFTimeInterval backPressure=0;
    while (![self isStopped]) {
        if ([self compressedDecoderFailed]) return NO;
        if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {[self failRenderer:renderer.error stage:@"P5 压缩显示层"];return NO;}
        if (!renderer.readyForMoreMediaData) {
            if (!backPressure) backPressure=CACurrentMediaTime();
            if (CACurrentMediaTime()-backPressure>8) {[self fail:@"P5 压缩显示层 8 秒未接收新样本，已停止" code:-1];return NO;}
        } else {
            backPressure=0;
            if (!_clockStarted || CMTimeGetSeconds(CMTimeSubtract(show,CMTimebaseGetTime(_clock)))<=1.5) break;
        }
        usleep(10000);
    }
    if ([self isStopped]) return NO;
    size_t size=accessUnit->size;
    CMBlockBufferRef block=NULL;CMSampleBufferRef sample=NULL;
    OSStatus status=CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault,NULL,size,kCFAllocatorDefault,NULL,0,size,0,&block);
    NSString *stage=@"CMBlockBufferCreateWithMemoryBlock";
    if (!status) {stage=@"CMBlockBufferReplaceDataBytes";status=CMBlockBufferReplaceDataBytes(accessUnit->data,block,0,size);}
    CMSampleTimingInfo timing={duration,show,decode};
    if (!status) {stage=@"CMSampleBufferCreateReady（P5 压缩样本）";status=CMSampleBufferCreateReady(kCFAllocatorDefault,block,_compressed,1,1,&timing,1,&size,&sample);}
    if (block) CFRelease(block);
    if (status) {[self failStatus:status stage:stage];return NO;}
    CFArrayRef array=CMSampleBufferGetSampleAttachmentsArray(sample,true);
    if (array && CFArrayGetCount(array)) {
        CFMutableDictionaryRef flags=(CFMutableDictionaryRef)CFArrayGetValueAtIndex(array,0);
        CFDictionarySetValue(flags,kCMSampleAttachmentKey_NotSync,sync ? kCFBooleanFalse : kCFBooleanTrue);
    }
    [renderer enqueueSampleBuffer:sample];CFRelease(sample);_compressedSubmitted++;
    if (!_clockStarted) {CMTimebaseSetRate(_clock,1);_clockStarted=YES;}
    CMTime end=CMTimeAdd(show,duration);
    if (_compressedSubmitted==1 || CMTimeCompare(end,_presentationEnd)>0) _presentationEnd=end;
    if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {[self failRenderer:renderer.error stage:@"P5 压缩样本 enqueue 后"];return NO;}
    [self report:@"P5 压缩路径：按 DTS 顺序提交，保留 RPU 与 PTS；等待系统呈现。" force:_compressedSubmitted==1];
    return YES;
}
- (void)receivePixel:(CVPixelBufferRef)pixel pts:(CMTime)pts duration:(CMTime)duration {
    if ([self isStopped]) return;
    @synchronized (self) {
        if (_frames.count>=64) { atomic_store(&_decodeError,-9001);return; }
        DVProbeFrame *frame=[[DVProbeFrame alloc] initWithPixel:pixel pts:pts duration:duration];frame.epoch=_epoch;
        [_frames addObject:frame];_decoded++;_epochDecoded++;
        if (frame.hasRPU) {_outputRPU++;_epochRPU++;}
        _attachmentKeys=frame.attachmentKeys;
        if (_decoded==1) {
            OSType format=CVPixelBufferGetPixelFormatType(pixel);
            _pixelName=[NSString stringWithFormat:@"%c%c%c%c (%zu×%zu, 已识别 %u bit)",(char)(format>>24),(char)(format>>16),(char)(format>>8),(char)format,CVPixelBufferGetWidth(pixel),CVPixelBufferGetHeight(pixel),DVPixelDepth(pixel)];
        }
    }
}
- (BOOL)drainKeeping:(NSUInteger)keep {
    for (;;) {
        DVProbeFrame *frame;
        @synchronized (self) {
            if (_frames.count<=keep) return YES;
            [_frames sortUsingComparator:^NSComparisonResult(DVProbeFrame *a,DVProbeFrame *b) {
                int compare=CMTimeCompare(a.pts,b.pts);return compare<0 ? NSOrderedAscending : (compare>0 ? NSOrderedDescending : NSOrderedSame);
            }];
            frame=_frames.firstObject;[_frames removeObjectAtIndex:0];
        }
        if (![self present:frame]) return NO;
    }
}
- (BOOL)present:(DVProbeFrame *)frame {
    [self serviceControls];
    if ([self isStopped] || _failed) return NO;
    if (frame.epoch!=_epoch) return YES;
    if (_p5 && !_hardwareQueried) {
        // A short sequence may only return its first reordered frame while draining at EOF.
        _hardwareActual=DVHardwareReadback(_decoder,&_hardwareStatus);_hardwareQueried=YES;
        if (_hardwareActual==1) _hardware=[_hardware stringByReplacingOccurrencesOfString:@"等待实际硬解读回" withString:@"已确认硬解"];
    }
    if (_p5 && (_hardwareActual!=1 || DVPixelDepth(frame.pixel)<10)) {
        [self fail:@"P5 当前帧未满足实际硬解与至少 10bit 的送显条件" code:-1];return NO;
    }
    if (!CMTIME_IS_NUMERIC(frame.pts)) { [self fail:@"视频缺少有效时间戳" code:-1];return NO; }
    CMTime pts=kCMTimeInvalid;
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    for (;;) {
        if (!_clockStarted) {
            _origin=frame.pts;CMTimebaseSetTime(_clock,kCMTimeZero);CMTimebaseSetRate(_clock,1);_clockStarted=YES;
        }
        pts=CMTimeAdd(CMTimeSubtract(frame.pts,_origin),CMTimeMake(1,4));
        BOOL restartClock=NO;
        while (![self isStopped] && (!renderer.readyForMoreMediaData ||
               CMTimeGetSeconds(CMTimeSubtract(pts,CMTimebaseGetTime(_clock)))>1.5)) {
            if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) { [self failRenderer:renderer.error stage:@"系统显示层拒绝画面"];return NO; }
            [self serviceControls];
            DVFrameTransition transition=dv_frame_transition(frame.epoch,_epoch,_clockStarted);
            if (transition==DV_FRAME_DISCARD) return YES;
            if (transition==DV_FRAME_RESTART_CLOCK) {restartClock=YES;break;}
            usleep(10000);
        }
        if (!restartClock) break; /* Same-epoch A/B resume reuses this held frame. */
    }
    if ([self isStopped] || _failed) return NO;
    if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) { [self failRenderer:renderer.error stage:@"系统显示层拒绝画面"];return NO; }
    CMVideoFormatDescriptionRef format=NULL;CMSampleBufferRef sample=NULL;
    OSStatus status=CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,frame.pixel,&format);
    CMSampleTimingInfo timing={CMTIME_IS_NUMERIC(frame.duration) ? frame.duration : _fallbackDuration,pts,kCMTimeInvalid};
    if (!status) status=CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,frame.pixel,format,&timing,&sample);
    if (!status) {
        [renderer enqueueSampleBuffer:sample];_displayed++;_lastFrame=frame;
        if (frame.hasRPU) _displayRPU++;
        _presentationEnd=CMTimeAdd(pts,timing.duration);
    }
    if (sample) CFRelease(sample);
    if (format) CFRelease(format);
    if (status) { [self failStatus:status stage:@"CM image format / sample buffer for display"];return NO; }
    [self report:@"播放中（本轮仅视频，无音频）" force:NO];return YES;
}
- (void)showProbeFrame {
    if (!_paused || !_probeResult.onFrame || !_probeResult.offFrame) return;
    BOOL enabled=atomic_load(&_requestedMetadata);
    DVProbeFrame *frame=enabled ? _probeResult.onFrame : _probeResult.offFrame;
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    [renderer flush];
    CMVideoFormatDescriptionRef format=NULL;CMSampleBufferRef sample=NULL;
    OSStatus status=CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,frame.pixel,&format);
    CMSampleTimingInfo timing={frame.duration,CMTimebaseGetTime(_clock),kCMTimeInvalid};
    if (!status) status=CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,frame.pixel,format,&timing,&sample);
    if (!status) {
        CFArrayRef attachments=CMSampleBufferGetSampleAttachmentsArray(sample,true);
        if (attachments && CFArrayGetCount(attachments)) CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments,0),kCMSampleAttachmentKey_DisplayImmediately,kCFBooleanTrue);
        [renderer enqueueSampleBuffer:sample];
    }
    if (sample) CFRelease(sample);if (format) CFRelease(format);
    _lastRawStatus=[NSString stringWithFormat:@"同帧探针送显 CM OSStatus=%@；Renderer status=%ld",DVStatus(status),(long)renderer.status];
    if (status) {[self failStatus:status stage:@"同帧探针送显 CMSampleBuffer"];return;}
    if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {[self failRenderer:renderer.error stage:@"同帧探针被系统显示层拒绝"];return;}
    [self report:[NSString stringWithFormat:@"同帧探针已暂停：显示传播%@档（此档独立会话 Set/Get 已确认）；可切换或继续播放。",enabled ? @"开" : @"关"] force:YES];
}
- (void)wrongProbeMessage:(NSString *)message {
    _wrongLog=message;
    [self report:message force:YES];
}
- (void)wrongProbeError:(NSError *)error {
    [self wrongProbeMessage:[NSString stringWithFormat:@"对照未完成。%@ code=%ld，%@",
                             error.domain,(long)error.code,error.localizedDescription]];
}
// The renderer may still own the exact IOSurface that is about to be edited.
- (BOOL)removeDisplayedWrongFrame {
    dispatch_group_t removal=dispatch_group_create();
    dispatch_group_enter(removal);
    [_layer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:^{dispatch_group_leave(removal);}];
    if (dispatch_group_wait(removal,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC))==0) return YES;
    DVWrongRPUResult *retained=_wrongResult;
    _wrongResult=nil;
    // If AVFoundation releases the image late, restore then, on a different queue.
    dispatch_group_notify(removal,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[retained restoreOriginal:NULL];});
    [self fail:@"换错探针等待显示层移除图像超过 3 秒，停止播放。只有系统回调后才可恢复附件。" code:-1];
    return NO;
}
- (BOOL)restoreWrongSurface {
    if (!_wrongResult) return YES;
    if (![self removeDisplayedWrongFrame]) return NO;
    NSError *error=nil;
    BOOL restored=[_wrongResult restoreOriginal:&error];
    _wrongResult=nil;
    if (!restored) { [self wrongProbeError:error];[self fail:@"无法完整复原亮帧，已停止播放" code:-1]; }
    return restored;
}
- (void)showWrongVariant:(DVWrongRPUVariant)variant {
    if (![self removeDisplayedWrongFrame]) return;
    NSError *error=nil;
    CVPixelBufferRef pixel=[_wrongResult selectVariant:variant error:&error];
    if (!pixel) {
        // selectVariant already tried restoring after this successful flush.
        _wrongResult=nil;[self wrongProbeError:error];
        [self fail:@"亮帧或附件校验失败，已停止此对照与播放" code:-1];return;
    }
    CMVideoFormatDescriptionRef format=NULL;
    CMSampleBufferRef sample=NULL;
    OSStatus status=CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,pixel,&format);
    CMSampleTimingInfo timing={CMTIME_IS_NUMERIC(_lastFrame.duration) ? _lastFrame.duration : _fallbackDuration,
                               CMTimebaseGetTime(_clock),kCMTimeInvalid};
    if (!status) status=CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault,pixel,format,&timing,&sample);
    if (!status) {
        CFArrayRef attachments=CMSampleBufferGetSampleAttachmentsArray(sample,true);
        if (!attachments || !CFArrayGetCount(attachments)) {
            CFRelease(sample);CFRelease(format);[self fail:@"换错探针拿不到样本附件，无法立即呈现" code:-1];return;
        }
        CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments,0),kCMSampleAttachmentKey_DisplayImmediately,kCFBooleanTrue);
        [_layer.sampleBufferRenderer enqueueSampleBuffer:sample];
    }
    if (sample) CFRelease(sample);
    if (format) CFRelease(format);
    if (status) {[self failStatus:status stage:@"换错探针创建送显样本"];return;}
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {[self failRenderer:renderer.error stage:@"换错探针送显"];return;}
    _lastRawStatus=[NSString stringWithFormat:@"换错探针 CM OSStatus=%@，renderer.status=%ld",DVStatus(status),(long)renderer.status];
    _wrongLog=_wrongResult.report;
    [self report:@"已提交同一亮帧。可切回原 RPU 复核，或继续播放。" force:YES];
}
- (void)handleWrongAction:(DVWrongRPUAction)action {
    if (_wrongResult) {
        switch (action) {
            case DVWrongRPUActionOriginal: [self showWrongVariant:DVWrongRPUVariantOriginal];return;
            case DVWrongRPUActionWrongDark: [self showWrongVariant:DVWrongRPUVariantWrongDark];return;
            case DVWrongRPUActionRemove: [self showWrongVariant:DVWrongRPUVariantNoRPU];return;
            default: [self report:@"亮帧已冻结，采新帧前请点继续播放。" force:YES];return;
        }
    }
    if (_paused) {[self wrongProbeMessage:@"同帧 A/B 正在显示，请先继续播放。"];return;}
    if (!_p7) {[self wrongProbeMessage:@"仅在 P7 实时转 P8.1 的播放上采集。"];return;}
    if (action!=DVWrongRPUActionMarkDark && action!=DVWrongRPUActionFreezeBright) {
        [self wrongProbeMessage:@"请先记暗场，再定格亮场。"];return;
    }
    BOOL verified=dv_conversion_verified(_conversion.converted,_conversion.verified,_rpus,_outputProfile,
                        _outputCompatibility,_outputEL,_conversion.failures+(_rewriteFailed ? 1 : 0));
    if (!verified || !_lastFrame || _lastFrame.epoch!=_epoch || !_lastFrame.hasRPU || _propagation.actual!=1 ||
        !_clockStarted || !CMTIME_IS_NUMERIC(_lastFrame.pts)) {
        [self wrongProbeMessage:@"采帧条件未满足。需要转换自检通过、传播读回 true、当前设置下已有带系统 RPU 的正常送显帧。"];return;
    }
    // Last submitted may be queued ahead of the tap. Wait until its presentation is due.
    CMTime due=CMTimeAdd(CMTimeSubtract(_lastFrame.pts,_origin),CMTimeMake(1,4));
    CFTimeInterval deadline=CACurrentMediaTime()+2;
    while (CMTimeCompare(CMTimebaseGetTime(_clock),due)<0 && ![self isStopped]) {
        if (_layer.sampleBufferRenderer.status==AVQueuedSampleBufferRenderingStatusFailed) {
            [self failRenderer:_layer.sampleBufferRenderer.error stage:@"换错探针等待目标亮度帧"];return;
        }
        if (CACurrentMediaTime()>=deadline) {[self wrongProbeMessage:@"目标帧在 2 秒内未到呈现时间，未采样。"];return;}
        usleep(5000);
    }
    if ([self isStopped]) return;
    NSError *error=nil;
    if (action==DVWrongRPUActionMarkDark) {
        if (![_wrongProbe rememberDarkPixel:_lastFrame.pixel pts:_lastFrame.pts error:&error]) {[self wrongProbeError:error];return;}
        [self wrongProbeMessage:[NSString stringWithFormat:@"已记下暗场系统 RPU，源 PTS %.6f s。到明显更亮的场景点“定格亮场”。",CMTimeGetSeconds(_lastFrame.pts)]];
        return;
    }
    CMTimebaseSetRate(_clock,0);
    _wrongResult=[_wrongProbe freezeBrightPixel:_lastFrame.pixel pts:_lastFrame.pts error:&error];
    if (!_wrongResult) {CMTimebaseSetRate(_clock,1);[self wrongProbeError:error];return;}
    [self showWrongVariant:DVWrongRPUVariantOriginal];
}
- (void)applyPendingControls {
    NSNumber *wrongAction=nil;
    @synchronized (_wrongActions) {
        if (_wrongActions.count) {wrongAction=_wrongActions.firstObject;[_wrongActions removeObjectAtIndex:0];}
    }
    if (_layerDecodesP5) {
        if ([self compressedDecoderFailed]) return;
        BOOL changed=atomic_exchange(&_metadataDirty,false);
        BOOL probe=atomic_exchange(&_probeRequested,false);
        BOOL resume=atomic_exchange(&_resumeRequested,false);
        if (changed || probe || resume || wrongAction) [self report:@"P5 压缩显示层使用内部解码；此入口没有可设置的主 VT 属性或供探针使用的解码帧。" force:YES];
        return;
    }
    if (!_decoder || [self isStopped] || _failed) return;
    if (wrongAction) [self handleWrongAction:(DVWrongRPUAction)wrongAction.integerValue];
    if (_failed) return;
    if (_wrongResult) {
        if (atomic_exchange(&_probeRequested,false)) [self report:@"换错对照进行中，继续播放后才能用同帧 A/B。" force:YES];
        if (atomic_exchange(&_resumeRequested,false) && [self restoreWrongSurface]) {
            _clockStarted=NO;
            _wrongLog=[_wrongLog stringByAppendingString:@"\n已恢复原亮场 RPU 并完成读回，继续播放。"];
            [self report:@"换错对照结束，原亮帧已复原。" force:YES];
        }
        return; // Apply any pending propagation change after restoring and resuming.
    }
    if (atomic_exchange(&_metadataDirty,false)) {
        /* Complete callbacks under the old setting before changing the epoch. */
        OSStatus finish=VTDecompressionSessionFinishDelayedFrames(_decoder);
        OSStatus wait=VTDecompressionSessionWaitForAsynchronousFrames(_decoder);
        if (finish || wait) {[self failStatus:finish ? finish : wait stage:@"切换前 VT Finish / Wait"];return;}
        _propagation=DVSetPropagation(_decoder,atomic_load(&_requestedMetadata));
        _epoch++;_epochDecoded=0;_epochRPU=0;
        @synchronized (self) {[_frames removeAllObjects];}
        [_layer.sampleBufferRenderer flush];_clockStarted=NO;
        if (_paused) [self showProbeFrame];
        else [self report:@"已清除旧设置的排队帧；后续帧按当前实际读回状态统计。" force:YES];
    }
    if (atomic_exchange(&_probeRequested,false)) {
        if (_paused) {[self showProbeFrame];return;}
        if (!_lastFrame || !CMTIME_IS_NUMERIC(_lastFrame.pts)) {
            _probeResult=[DVABResult new];_probeResult.report=@"同帧探针未执行：尚无正常送显帧，请稍后重试。";
            [self report:_probeResult.report force:YES];return;
        }
        CMTime target=_lastFrame.pts;
        CMTimebaseSetRate(_clock,0);
        /* Preserve the queue on failure and same-epoch resume; probe sessions are sequential. */
        [self report:@"同帧探针正在分别硬解传播开/关两档；短暂停顿，输入和目标 PTS 完全相同。" force:YES];
        _probeResult=[_probeCache compareFormat:_compressed specification:_decoderSpecification attributes:_decoderAttributes target:target stopped:^BOOL {return [self isStopped];}];
        if (_probeResult.onFrame && _probeResult.offFrame && ![self isStopped]) {_paused=YES;[self showProbeFrame];}
        else {
            _probeResult.onFrame=nil;_probeResult.offFrame=nil;
            CMTimebaseSetRate(_clock,1);[self report:@"同帧探针未完成，播放继续；详见探针日志。" force:YES];
        }
    }
    if (atomic_exchange(&_resumeRequested,false) && _paused) {
        _paused=NO;[_layer.sampleBufferRenderer flush];_clockStarted=NO;
        _probeResult.onFrame=nil;_probeResult.offFrame=nil;
        [self report:@"已继续播放；当前开关作用于主解码会话。底部保留最近一次同帧探针报告。" force:YES];
    }
}
- (void)serviceControls {
    [self applyPendingControls];
    while ((_paused || _wrongResult) && ![self isStopped] && !_failed) {
        [self applyPendingControls];
        if (_layer.sampleBufferRenderer.status==AVQueuedSampleBufferRenderingStatusFailed) {
            [self failRenderer:_layer.sampleBufferRenderer.error stage:@"同帧暂停时系统显示层拒绝画面"];break;
        }
        usleep(20000);
    }
}
- (BOOL)waitForPresentationEnd {
    AVSampleBufferVideoRenderer *renderer=_layer.sampleBufferRenderer;
    CMTime end=CMTimeAdd(_presentationEnd,CMTimeMake(1,10));
    while (![self isStopped]) {
        [self serviceControls];
        if (_failed) return NO;
        if (!_clockStarted) return YES; /* Controls at EOF must not wait on a frozen clock. */
        if (renderer.status==AVQueuedSampleBufferRenderingStatusFailed) {
            [self failRenderer:renderer.error stage:@"系统显示层在收尾时拒绝画面"];return NO;
        }
        if (CMTimeCompare(CMTimebaseGetTime(_clock),end)>=0) return YES;
        usleep(10000);
    }
    return NO;
}
@end

import SwiftUI
import UIKit
import WebKit
import CoreImage.CIFilterBuiltins
import AVFoundation
import DVProbeCore

@main @MainActor struct DVProbeApp:App {
    init() { _ = PhoneLog.run }
    var body:some Scene {
        WindowGroup {
            BrowserView()
#if targetEnvironment(simulator)
                .task { await PhoneLogSimulatorChecks.runIfRequested() }
#endif
        }
    }
}

@MainActor final class BrowserModel:ObservableObject {
    struct Folder { let id:String;let name:String }
    @Published var loggedIn=false
    @Published var busy=false
    @Published var status="检查本机会话…"
    @Published var files:[DriveFile]=[]
    @Published var folders=[Folder(id:"",name:"光鸭")]
    @Published var page=0
    @Published var hasMore=false
    @Published var authorization:DeviceAuthorization?
    @Published var loginVisible=false
    @Published var playback:PlaybackItem?
    private var loginTask:Task<Void,Never>?
    private var loginGeneration=0
    private var loginTrace:[String]=[]
    private var isForeground=true
    private var sceneRevision=0
    private var needsDirectoryRefresh=false
    private let client:GuangyaClient
    init() {
        let key="guangya-device-id"
        let device=UserDefaults.standard.string(forKey:key) ?? UUID().uuidString
        UserDefaults.standard.set(device,forKey:key)
        client=GuangyaClient(deviceID:device,storage:KeychainSession(),transport:APITransport())
    }
    func restore() async {
        do {
#if targetEnvironment(simulator)
            try SimulatorChecks.runIfRequested()
#endif
            loggedIn=try await client.hasSession()
            if loggedIn { await load(reset:true) } else { status="请扫码登录光鸭" }
        } catch { status=error.localizedDescription }
    }
    func login() {
        loginTask?.cancel();loginGeneration+=1
        let generation=loginGeneration
        authorization=nil;loginTrace=[];loginVisible=true;recordLogin("阶段：申请二维码")
        loginTask=Task {
            do {
                let auth=try await client.beginLogin()
                try Task.checkCancellation()
                guard generation==loginGeneration else{return}
                authorization=auth;recordLogin("已取得二维码；请在光鸭确认后返回 DVProbe")
                try await client.waitForLogin(auth,progress:{[weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self,self.loginGeneration==generation,self.loginVisible else{return}
                        self.recordLogin(progress.message)
                    }
                })
                try Task.checkCancellation();loginTask=nil;loggedIn=true;loginVisible=false
                authorization=nil;folders=[Folder(id:"",name:"光鸭")]
                status="登录凭据已保存；阶段：读取目录"
                if isForeground {await load(reset:true)} else {needsDirectoryRefresh=true}
            } catch is CancellationError { }
            catch {
                guard generation==loginGeneration else{return}
                loginTask=nil;authorization=nil;loginVisible=false
                recordLogin(error.localizedDescription)
            }
        }
    }
    func cancelLogin() {
        if loginTask != nil {loginGeneration+=1}
        loginTask?.cancel();loginTask=nil;authorization=nil
    }
    func sceneChanged(active:Bool) {
        isForeground=active
        sceneRevision+=1
        let revision=sceneRevision
        Task {
            await client.setLoginForeground(active,revision:revision)
            guard sceneRevision==revision else{return}
            if authorization != nil && loginVisible {recordLogin(active ? "App 返回前台，继续本次授权" : "App 暂离前台，保留本次授权")}
            if active && needsDirectoryRefresh {needsDirectoryRefresh=false;await load(reset:true)}
        }
    }
    private func recordLogin(_ message:String) {
        let formatter=DateFormatter();formatter.dateFormat="HH:mm:ss"
        loginTrace.append("\(formatter.string(from:Date())) \(message)")
        loginTrace=Array(loginTrace.suffix(6));status=loginTrace.joined(separator:"\n")
    }
    func enter(_ file:DriveFile) async {
        guard !busy else { return }
        if file.isDirectory { folders.append(Folder(id:file.id,name:file.name));await load(reset:true);return }
        let ext=(file.name as NSString).pathExtension.lowercased()
        guard ["mkv","mp4","mov","m4v"].contains(ext) else { status="本轮请选择 MKV、MP4、MOV 或 M4V 中的 HEVC 视频";return }
        let sample=PhoneLog.run.startSample(named:file.name)
        PhoneLog.run.recordEvent("获取原文件播放地址",for:sample)
        busy=true;defer{busy=false};status="获取原文件播放地址…"
        do {
            let ticket=try await client.download(fileID:file.id)
            playback=PlaybackItem(name:file.name,ticket:ticket,logSample:sample)
            status="已取得原文件地址"
        } catch {
            PhoneLog.run.recordEvent(PhoneLog.addressFailure(error),for:sample,finished:true)
            status=error.localizedDescription
        }
    }
    func up() async { guard !busy,folders.count>1 else{return};folders.removeLast();await load(reset:true) }
    func load(reset:Bool) async {
        guard !busy else {return};busy=true;defer{busy=false}
        if reset {page=0;files=[];hasMore=false}
        let next=reset ? 0 : page+1
        do {
            let result=try await client.list(parent:folders.last!.id,page:next)
            let existing=Set(files.map(\.id))
            files.append(contentsOf:result.files.filter{!existing.contains($0.id)})
            page=next;hasMore=result.hasMore;status="第 \(page+1) 页；已列出 \(files.count) 项"
        } catch { status="登录凭据已保存；\(error.localizedDescription)" }
    }
}
struct PlaybackItem:Identifiable {
    let id=UUID()
    let name:String
    let ticket:DownloadTicket
    let logSample:RunLog.Sample
}
struct BrowserView:View {
    @StateObject private var model=BrowserModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var logVisible=false
    var body:some View {
        NavigationStack {
            List {
                Section {
                    Button(model.loggedIn ? "重新扫码登录光鸭" : "扫码登录光鸭") {model.login()}.disabled(model.busy)
                    Text(model.status).font(.footnote).textSelection(.enabled)
                    if model.busy {ProgressView()}
                }
                if model.loggedIn {
                    Section(model.folders.last?.name ?? "光鸭") {
                        if model.folders.count>1 {Button("上级目录"){Task{await model.up()}}.disabled(model.busy)}
                        Button("刷新当前目录"){Task{await model.load(reset:true)}}.disabled(model.busy)
                        ForEach(model.files) { file in
                            Button {Task{await model.enter(file)}} label:{
                                VStack(alignment:.leading) {
                                    Text((file.isDirectory ? "📁 " : "")+file.name).foregroundStyle(.primary)
                                    if !file.isDirectory {Text(ByteCountFormatter.string(fromByteCount:file.size,countStyle:.file)).font(.caption).foregroundStyle(.secondary)}
                                }
                            }.disabled(model.busy)
                        }
                        if model.hasMore {Button("下一页"){Task{await model.load(reset:false)}}.disabled(model.busy)}
                    }
                }
            }.navigationTitle("DVProbe")
                .toolbar {ToolbarItem(placement:.topBarTrailing){Button("日志"){logVisible=true}}}
        }
        .task {await model.restore()}
        .onChange(of:scenePhase,initial:true) {_,phase in model.sceneChanged(active:phase == .active)}
        .sheet(isPresented:$model.loginVisible,onDismiss:{model.cancelLogin()}) {
            LoginView(model:model)
        }
        .sheet(isPresented:$logVisible) { PhoneLogView(run:PhoneLog.run) }
        .fullScreenCover(item:$model.playback) {item in PlaybackView(item:item)}
    }
}
struct LoginView:View {
    @ObservedObject var model:BrowserModel
    var body:some View {
        NavigationStack {
            VStack(spacing:8) {
                Text(model.status).font(.footnote).padding(.horizontal)
                if let auth=model.authorization {
                    if let qr=qrImage(auth.verificationURL.absoluteString) {
                        HStack {
                            Image(uiImage:qr).interpolation(.none).resizable().frame(width:120,height:120)
                            Text("用另一台设备扫描此授权码，或在下方光鸭官方网页完成登录。授权成功后自动返回。")
                                .font(.caption)
                        }.padding(.horizontal)
                    }
                    OfficialLoginPage(url:auth.verificationURL)
                } else {ProgressView();Spacer()}
            }
            .navigationTitle("光鸭官方授权")
            .toolbar {ToolbarItem(placement:.cancellationAction){Button("关闭"){model.loginVisible=false}}}
        }
    }
    private func qrImage(_ text:String)->UIImage? {
        let filter=CIFilter.qrCodeGenerator();filter.message=Data(text.utf8)
        guard let output=filter.outputImage?.transformed(by:CGAffineTransform(scaleX:6,y:6)),
              let cg=CIContext().createCGImage(output,from:output.extent) else{return nil}
        return UIImage(cgImage:cg)
    }
}
struct OfficialLoginPage:UIViewRepresentable {
    let url:URL
    func makeUIView(context:Context)->WKWebView {
        let config=WKWebViewConfiguration();config.websiteDataStore = .nonPersistent()
        let view=WKWebView(frame:.zero,configuration:config);view.load(URLRequest(url:url));return view
    }
    func updateUIView(_ view:WKWebView,context:Context) {}
    static func dismantleUIView(_ view:WKWebView,coordinator:()) {view.stopLoading()}
}
final class VideoSurface:UIView {
    override class var layerClass:AnyClass {AVSampleBufferDisplayLayer.self}
}
struct NativeVideo:UIViewRepresentable {
    let ticket:DownloadTicket
    let logSample:RunLog.Sample
    let metadataEnabled:Bool
    let probeGeneration:Int
    let resumeGeneration:Int
    let rpuGeneration:Int
    let rpuAction:DVWrongRPUAction
    let onDiagnostics:(String)->Void
    final class Coordinator {
        var player:DVNativePlayer?
        var metadataEnabled=true
        var probeGeneration=0
        var resumeGeneration=0
        var rpuGeneration=0
    }
    func makeCoordinator()->Coordinator {Coordinator()}
    func makeUIView(context:Context)->VideoSurface {
        let view=VideoSurface();view.backgroundColor = .black
        let player=DVNativePlayer(layer:view.layer as! AVSampleBufferDisplayLayer,diagnostics:onDiagnostics,
                                  history:PhoneLog.observer(for:logSample,in:PhoneLog.run))
        context.coordinator.player=player;context.coordinator.metadataEnabled=metadataEnabled
        player.setMetadataPropagation(enabled:metadataEnabled)
        player.play(url:ticket.url,headers:ticket.headers);return view
    }
    func updateUIView(_ view:VideoSurface,context:Context) {
        guard let player=context.coordinator.player else{return}
        if context.coordinator.metadataEnabled != metadataEnabled {
            context.coordinator.metadataEnabled=metadataEnabled
            player.setMetadataPropagation(enabled:metadataEnabled)
        }
        if context.coordinator.probeGeneration != probeGeneration {
            context.coordinator.probeGeneration=probeGeneration;player.requestSameFrameProbe()
        }
        if context.coordinator.resumeGeneration != resumeGeneration {
            context.coordinator.resumeGeneration=resumeGeneration;player.resumePlayback()
        }
        if context.coordinator.rpuGeneration != rpuGeneration {
            context.coordinator.rpuGeneration=rpuGeneration
            player.requestRPUAction(rpuAction)
        }
    }
    static func dismantleUIView(_ view:VideoSurface,coordinator:Coordinator) {
        coordinator.player?.stop();coordinator.player=nil
    }
}
struct PlaybackView:View {
    let item:PlaybackItem
    @Environment(\.dismiss) private var dismiss
    @State private var diagnostics="准备 FFmpeg → VideoToolbox → 系统显示层…"
    @State private var metadataEnabled=true
    @State private var probeGeneration=0
    @State private var resumeGeneration=0
    @State private var logVisible=false
    @State private var rpuGeneration=0
    @State private var rpuAction:DVWrongRPUAction = .markDark
    private func requestRPU(_ action:DVWrongRPUAction) {
        rpuAction=action
        rpuGeneration += 1
    }
    var body:some View {
        VStack(spacing:4) {
            HStack {
                Button("停止并返回"){dismiss()}
                Text(item.name).lineLimit(1).font(.footnote)
                Spacer(minLength:8)
                Button("日志"){logVisible=true}
            }.padding(.horizontal)
            NativeVideo(ticket:item.ticket,logSample:item.logSample,metadataEnabled:metadataEnabled,probeGeneration:probeGeneration,
                        resumeGeneration:resumeGeneration,rpuGeneration:rpuGeneration,rpuAction:rpuAction,
                        onDiagnostics:{diagnostics=$0})
                .frame(maxWidth:.infinity,maxHeight:.infinity)
            Toggle("逐帧 DV 元数据传播（请求）",isOn:$metadataEnabled).font(.footnote).padding(.horizontal)
            HStack {
                Button("同帧 A/B 探针"){probeGeneration += 1}
                Button("继续播放"){resumeGeneration += 1}
                Button("复制探针报告"){UIPasteboard.general.string=diagnostics}
            }.font(.footnote)
            HStack {
                Button("记暗场"){requestRPU(.markDark)}
                Button("定格亮场"){requestRPU(.freezeBright)}
                Button("原 RPU"){requestRPU(.original)}
                Button("错 RPU"){requestRPU(.wrongDark)}
                Button("无 RPU"){requestRPU(.remove)}
            }.font(.footnote)
            ScrollView {Text(diagnostics).font(.system(size:11,design:.monospaced)).frame(maxWidth:.infinity,alignment:.leading).padding(6)}
                .frame(maxHeight:250)
        }.onAppear {UIApplication.shared.isIdleTimerDisabled=true}
         .onDisappear {UIApplication.shared.isIdleTimerDisabled=false}
         .sheet(isPresented:$logVisible) { PhoneLogView(run:PhoneLog.run) }
    }
}

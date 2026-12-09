# 构建、安装与第一轮验收

公开仓库：<https://github.com/fengh7097-ux/DVProbe>。

## 构建

GitHub Actions 的 `Build unsigned IPA` 会运行以下检查：

1. Ubuntu 编译执行纯 C 边界和 Swift 协议回归测试，涵盖 token 轮换、401 有限重试、设备授权断线恢复/前后台约束/事件顺序、分页与回执解析。测试使用虚构凭据，不访问用户账号。
2. 从固定源码提交构建 FFmpeg 与 libdovi，分别生成 iPhoneOS arm64 和 iPhone Simulator arm64 静态库。FFmpeg 只启用 MOV/Matroska 拆包、HEVC parser 和 HTTPS 读取，未使用其视频解码器。`native-dependencies` 工件保存库、头文件、许可证和 FFmpeg 配置，可用于重新链接本 App。
3. XcodeGen 生成工程，Xcode 编译无签名 Release 设备包，检查 Mach-O 架构、平台、最低版本及无签名状态，再封装 `Payload/DVProbe.app`。
4. 编译模拟器版本，使用仅模拟器的临时 ad-hoc 签名，安装并启动；确认同一进程存活、Keychain 真实写入/读取/更新/删除均通过并截图。隔离夹具和临时应用标识不进入设备 IPA。模拟器不做扫码登录和杜比判定。

macOS 本地复现需要 Xcode、XcodeGen、Rust stable、Python 3：

```sh
bash Scripts/build-deps.sh
bash Scripts/build-app.sh
```

工件 `DVProbe-unsigned` 包含 IPA、构建元信息/SHA-256、构建日志和模拟器截图。依赖锁定在 `Scripts/build-deps.sh`，从源码重建后可替换静态库，重新生成/签名 App。libdovi 临时源码只增加 `staticlib` crate type，转换实现保持上游代码。

## 安装和验证

用 iloader 签名安装 `DVProbe-unsigned.ipa`。最低 iOS 17；硬件和系统必须实际支持输入规格的 HEVC/DV 硬解，App 不降级到软件解码。

本轮桌面交付文件名为 `DVProbe-0.1.1-unsigned.ipa`。安装新版后请生成新的二维码，再按原来的同机操作切到光鸭确认、返回 DVProbe。未过期且进程仍存活时会保留本次授权；客户端只在设备授权轮询中对指定网络故障做有上限的恢复。失败提示区分申请二维码、取回/保存凭据和读取目录，截图此阶段信息即可开始定位，不必先提供整份苹果系统日志。详见 [本轮记录](../.bug-hunts/2026-12-09-login-network-lost.md)。

1. 点“扫码登录光鸭”。App 打开光鸭官方设备授权网页，同时把同一授权地址显示为二维码。按官方网页提示登录，或用另一设备扫描授权码。App 轮询官方 token 端点取回本次设备授权；不是抓取网页密码。成功后 token/refresh token 保存于该手机的 Keychain。
2. 浏览光鸭目录，可回上级、刷新和下一页。选一个 MKV、MP4、MOV 或 M4V 中的 HEVC 视频。先用规格适中的 P5 或 P8.1 文件，接着用 P7 文件验证转换路径。本轮只接单一主视频流，不处理原盘目录、M2TS 或独立双轨 BL/EL 合成。
3. 画面下方核对输入 Profile、分辨率、`dvh1+dvcC` 或 `hvc1+dvvC`、实际硬解查询、像素格式、RPU/EL/解码/送显计数。P7 应显示转 P8.1 和 EL 丢弃；转换失败会停止并报错。
4. 由用户在真机观察画面是否正常、是否呈现预期杜比效果。附件名称、RPU 计数或 HDR 高亮都不能单独证明系统消费了杜比动态元数据，本轮不做严格脉冲对照实验。

仅视频，无音频、拖动进度条或其他播放器功能。退出播放页会触发读取/解码取消；下载地址失效或读流中断时，返回重选以获取新签名地址。不会把网盘 Bearer token 发给原文件对象存储，不在日志中打印签名 URL 或会话内容。

## 实现定位与证据

| 功能 | 代码 / 公开依据 |
| --- | --- |
| 官方设备码、轮询、refresh token 轮换、最多一次 401 重试 | `Sources/DVProbeCore/GuangyaClient.swift`、`Tests/DVProbeCoreTests/GuangyaClientTests.swift`；接口约定只读参考用户已有 QDAV，未拷贝其账号或修改文件 |
| Keychain、官方 WKWebView、目录和选文件 | `Sources/DVProbeApp/LocalSession.swift`、`DVProbeApp.swift` |
| MKV/MP4 DV 配置读取及描述记录 | `Sources/Native/DVNativePlayer.m`；FFmpeg 固定提交的 `libavformat/matroskadec.c` / `mov.c`、`AV_PKT_DATA_DOVI_CONF`；[VLC 配置参考](https://github.com/videolan/vlc/blob/96c6fc40/modules/codec/vt_utils.c) |
| 逐包 P7 → P8.1、EL 剔除 | `Sources/DOVICore/DVBitstream.c`、`Sources/Native/DoviAPI.h`；[上游 C API mode 2](https://github.com/quietvoid/dovi_tool/blob/41dae646193c12de152333ff5dbc33579cb9ef4a/dolby_vision/src/capi.rs) |
| 原生解码/显示 | `Sources/Native/DVNativePlayer.m`；[VLC VT 参考](https://github.com/videolan/vlc/commit/96c6fc40)、[系统显示层参考](https://github.com/videolan/vlc/blob/25b715a3/modules/video_output/apple/VLCSampleBufferDisplay.m)、[Apple 逐帧 HDR 属性](https://developer.apple.com/documentation/videotoolbox/kvtdecompressionpropertykey_propagateperframehdrdisplaymetadata) |

未验证：目标 iPhone 上官方网页的实际登录交互、目标账号的目录/原文件回执、目标机型是否接受相应 DV 配置并消费逐帧动态元数据。本次交付的自动检查不把这些写成“已通过”。

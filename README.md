# DVProbe

iPhone 杜比视界最小验证宿主。只接光鸭、只浏览目录和选文件、只显示视频画面与诊断信息。

指定路线：FFmpeg 解封装 → P7 时用 libdovi mode 2 转 P8.1 并去 EL → VideoToolbox 硬解 → 保留系统像素缓冲附件 → AVSampleBufferDisplayLayer。P8.1/P7 保留 RequireHardware+x420；P5 使用 iOS 会话配置候选，送显前必须实际读回硬解 true 和至少 10bit。

没有 AVPlayer/HLS 替代路径、Metal 色调映射、海报墙、刮削、弹幕或设置页。本轮不做脉冲对照实验。P7 转换会舍弃 FEL 残差。此宿主仅验证视频画面，未接音频。

登录采用光鸭官方设备授权，WKWebView 打开官方授权页，显示同一设备授权地址的二维码，App 轮询取得 token。会话存手机 Keychain，含 refresh token 的轮换；不读取 QDAV 的现有账号。

编译和交付方式见 [BUILD.md](docs/BUILD.md)。第二轮加入真实元数据传播开关、同帧 A/B 探针、转换验证、属性 Set/Get 和 EDR；使用方法及判定范围见 [第二轮测试说明](docs/round2-dolby-probe.md)。软件探针分别报告转换、系统属性和输出附件证据；没有公开的最终显示端消费回执，不能冒报“已证明杜比点亮”。

历史：[登录恢复修正版的云端构建](https://github.com/fengh7097-ux/DVProbe/actions/runs/48205994396)通过 17 项协议回归、设备/模拟器编译、启动与 Keychain 存取检查，交付 `0.1.1(2)`。用户随后确认 P8.1 直通、P7→P8.1 已在真机播放；P5 拒建返回 -4 是第二轮的排查起点。第二轮 P5 改动和杜比传播结果仍待用户真机反馈。诊断记录见 [登录恢复](.bug-hunts/2026-12-09-login-network-lost.md)、[P5 与探针](.bug-hunts/2026-12-09-p5-session.md)。

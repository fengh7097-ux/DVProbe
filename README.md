# DVProbe

iPhone 杜比视界最小验证宿主。只接光鸭、只浏览目录和选文件、只显示视频画面与诊断信息。

指定路线：FFmpeg 解封装 → P7 时用 libdovi mode 2 转 P8.1 并去 EL → VideoToolbox **强制硬解** → 保留系统像素缓冲附件 → AVSampleBufferDisplayLayer。

没有 AVPlayer/HLS 替代路径、Metal 色调映射、海报墙、刮削、弹幕或设置页。本轮不做脉冲对照实验。P7 转换会舍弃 FEL 残差。此宿主仅验证视频画面，未接音频。

登录采用光鸭官方设备授权，WKWebView 打开官方授权页，显示同一设备授权地址的二维码，App 轮询取得 token。会话存手机 Keychain，含 refresh token 的轮换；不读取 QDAV 的现有账号。

编译和交付方式见 `docs/BUILD.md`。画面和诊断信息不等于“已证明杜比点亮”；最终效果由用户在 iPhone 真机判断。

[已通过的云端构建](https://github.com/fengh7097-ux/DVProbe/actions/runs/48200264280)：设备/模拟器编译、启动与 Keychain 存取检查通过；原始失败与修复过程见 [验证记录](docs/验证记录.md)。IPA 对应 App 源码提交 `ac2c5ff`，真机扫码和播放待用户验收。

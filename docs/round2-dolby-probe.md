# DVProbe 0.1.2 第二轮测试说明

本轮只改 P5 会话配置、逐帧元数据传播控制和诊断探针。没有改光鸭登录、本地登录态、QDAV 或音频。

## 安装后怎么测

1. 先打开《多喜一家人》S01E02 的 P5 样本。观察是否出画、颜色是否正常，复制底部报告。报告保留每个会话配置的原始 OSStatus、实际硬解读回、像素格式、RPU/解码/送显计数。
2. 打开《权力的游戏》S01E01 的 P7 样本。默认开启元数据传播；查看“P7 转换探针”中 mode 2 成功、写回后重新解析为 P8 且 residual 禁用、输出 P8/CC1/EL无等证据。
3. 等视频正常播放，点击“同帧 A/B 探针”。探针用缓存中同一段**转换后的压缩数据**，分别建立传播 true/false 的临时会话，取得同一时间戳的两张硬解原像素缓冲，暂停呈现。然后切换“逐帧 DV 元数据传播（请求）”，比较同一帧；点击“继续播放”恢复。
4. 点击“复制探针报告”，把文字反馈过来即可。报告包括两档的 Set/Get、实际布尔值、硬解状态、输入及像素 SHA256、RPU 附件、播放前/当前 EDR，不需要先提供完整苹果系统日志。

普通播放时也可直接切换传播属性。为避免把旧设置排队帧误计成新设置，实时切换会清除旧代数的排队帧并重新对时；同帧 A/B 能避免不同画面位置干扰比较。探针失败、缺关键帧、重复时间戳、硬解/属性读回不合格时会明确报告失败；不会制作假的两档画面。播放会话已经失败或结束后，需要返回重播。

## 报告能证明什么

| 信号 | 能支持的判断 | 不能单独支持的判断 |
| --- | --- | --- |
| mode 2 返回成功、写回重新解析、Profile 8 / residual 禁用、CC1 / EL无 | P7 的转换调用和输出配置验证通过 | 最终屏幕已应用杜比映射 |
| Set=0、Get=0、实际 CFBoolean 与请求一致 | 系统会话接受并读回了真实属性状态 | 映射已被最终显示端消费 |
| 同 PTS 两档 RPU 附件有/无不同 | VT 输出端的逐帧杜比元数据传播出现差异 | 所有场景都必然有肉眼可见差异 |
| 同帧原始像素摘要相同/不同 | **解码输出像素**是否不同；跳过行尾填充 | 屏幕最后呈现的像素是否相同/不同 |
| 输出和送显入口均带 RPU 附件 | 元数据到达了这两个管线边界 | 系统显示端已经消费附件 |
| EDR headroom 播放前/当前值 | 实际屏幕当前 EDR 余量的变化 | 杜比专属点亮标识 |

旧版“逐帧 HDR 传播设置：0”打印的是 `VTSessionSetProperty` 的 OSStatus，0 表示调用成功，不是“关闭”。新版分别打印请求、Set、Get、实际值；尚未调用和读取失败明确标为未设置/未知。

开关操作的是真实 `kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata`，开=true，关=false。它不把 P8.1 拆成两幅独立图像，也不截断 HDR10 基础图像。Apple 指南将该属性用于控制 DV 色调映射，但示例讨论 P8.4；本轮 P7→P8.1 在目标 iPhone 上的结果仍待实测。没有找到显示层“最终已消费 DV 映射”的公开逐帧回执，所以界面明确保留这一证据边界，不预报点亮成功。

## P5 改动及尚未验证项

- 保留 `dvh1+dvcC+hvcC`；先省略 iOS 的显式 RequireHardware spec、保留 x420 请求。如果拒建，仅再尝试一次省略强制像素格式，让系统选择。每次返回码都保留。
- P5 每帧送显前要求实际硬解读回 true、已识别位深至少 10bit；未知或不合格会停止。P8.1/P7 默认仍是原来的 RequireHardware+x420，原拆包和转换算法未改。
- 最终是否解除 P5 的 -4、P5 颜色、目标设备的同帧临时会话资源余量、传播开关在 P7→P8.1 上的结果，以及最终显示端映射：**真机未验证**。
- 同帧探针只在主动点击时创建额外会话，开/关两档顺序执行。压缩缓存限制为 64 MiB / 256 包；为保证失败或同代数恢复不漏帧，保留正常播放的待送显帧。它有短时额外内存开销，不能承诺所有 iPhone 都有足够余量。

## 依据

- [Apple：Incorporating HDR video with Dolby Vision into your apps，第1–2页](https://developer.apple.com/av-foundation/Incorporating-HDR-video-with-Dolby-Vision-into-your-apps.pdf)
- [Apple：UIScreen.currentEDRHeadroom](https://developer.apple.com/documentation/uikit/uiscreen/currentedrheadroom)
- [Apple TN3121：像素格式与位深](https://developer.apple.com/documentation/technotes/tn3121-selecting-a-pixel-format-for-an-avcapturevideodataoutput)
- [Apple：kCVPixelFormatBitsPerComponent，iOS18+](https://developer.apple.com/documentation/corevideo/kcvpixelformatbitspercomponent)
- [固定 VLC 的 iOS/macOS 会话配置分支](https://github.com/videolan/vlc/blob/96c6fc40/modules/codec/videotoolbox/decoder.c)
- [固定 libdovi C ABI](https://github.com/quietvoid/dovi_tool/blob/41dae646193c12de152333ff5dbc33579cb9ef4a/dolby_vision/src/c_structs/rpu_data_header.rs)、[转换/解析接口](https://github.com/quietvoid/dovi_tool/blob/41dae646193c12de152333ff5dbc33579cb9ef4a/dolby_vision/src/capi.rs)
- 项目实现：`Sources/Native/DVNativePlayer.m`、`DVProbeSupport.m`、`Sources/DOVICore/DVProbePolicy.c`；诊断记录：`.bug-hunts/2026-12-09-p5-session.md`。

## 本次交付校验

- 交付版本：`0.1.2(3)`；源代码提交：`54d0e4cabe28b54d4c780e342325b14f35f54b38`。
- [最终 GitHub Actions](https://github.com/fengh7097-ux/DVProbe/actions/runs/48216977419)：原 bitstream、策略、17项 Swift 协议回归、macOS 原生探针回归、设备与模拟器编译、模拟器启动及 Keychain/合成探针检查全部通过。
- 重复时间戳回归：固定旧版实际失败于 `duplicate PTS must be rejected`，当前实现实际通过；这是预期 RED→GREEN 证明，不是最终构建失败。
- 封包校验：ZIP CRC、`0.1.2(3)`、iOS17+、arm64/iPhoneOS、无签名载荷与描述文件、无模拟器测试标记、构建提交与 SHA256、运行回执均通过。
- 桌面文件：`C:\Users\Administrator\Desktop\DVProbe-0.1.2-unsigned.ipa`，831243 字节。
- SHA256：`3883b339f6c98bbf384777afe878070c49e21ce0419cd9ec8b42cfd11dc57ae9`。桌面副本哈希一致后，已删除哈希匹配的旧 `DVProbe-0.1.1-unsigned.ipa`。
- 登录文件及 `VideoSurface` 前的源码前缀逐字节哈希不变；原 `DVBitstream.c` 与 `BitstreamTests.c` 相对基线无差异。没有操作 QDAV。
- 真机 P5、传播开关最终效果、目标设备内存余量：**未验证，按约定由用户装机反馈**。

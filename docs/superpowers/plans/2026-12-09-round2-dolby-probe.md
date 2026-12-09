# DVProbe 第二轮实施计划

> **For agentic workers:** 使用 superpowers:executing-plans 在当前会话实施，最后进行一次独立只读审查。用户已明确要求直接实施和交付，不再等待设计确认。

**Goal:** 修正 P5 的会话创建配置，加入真实的逐帧 HDR 元数据传播开关、同帧探针和 EDR / OSStatus 诊断，交付未签名 IPA。

**Architecture:** 保留 FFmpeg → libdovi（仅 P7）→ VideoToolbox → 原 CVPixelBuffer → 系统显示层的路径。P5 使用 VLC iOS 的会话配置线索；P8.1/P7 默认参数不变。开关通过 VT 属性设置并读回，不伪造独立的杜比图层。用户主动启动同帧探针时，用缓存的同一段转换后压缩数据分别解码两次。

**Tech Stack:** Objective-C / SwiftUI / C11 / FFmpeg / libdovi / VideoToolbox，iOS 17+。

**Spec:** 本会话用户《DVProbe 第二轮指令》及随后同意元数据传播开关、底部探针日志的消息。

## 全局约束

- 不改 QDAV、光鸭登录、Keychain、本地登录态、音频或产品 UI。
- P8.1/P7 默认开启传播，原码流转换逻辑和硬解要求保留。
- 原始 OSStatus 与属性实际 CFBoolean 分开；未知和未调用不能显示成 false。
- 不将附件存在、EDR 大于 1、像素相同/不同表述成最终显示端消费回执。
- P5 只有两个有区别的配置候选，禁止无界重试；实际硬解未知/false 不送显。
- 真机结果由用户验证；CI 成功不等于 P5 已修复或杜比最终映射已证实。

## 审查重点

1. P5 候选不能影响 P8/P7 默认会话参数，不能允许软件解码冒充硬解。
2. 属性切换在解码线程串行发生，旧队列不能被计作新设置的输出。
3. 同帧探针遇到缺关键帧、缓存超限、错误或不支持读回时明确失败，不能伪造成功。
4. 临时会话和输出像素的生命周期、安全停止、内存上限及播放恢复。
5. 登录相关源码字节不变，探针不记录 URL、token 或用户文件内容。

## Task 1：可测试策略和证据状态

**Files:** 新增 `Sources/DOVICore/DVProbePolicy.c`、`include/DVProbePolicy.h`、`Tests/ProbePolicyTests.c`。

**Interfaces:** `dv_decoder_candidate(profile,index)` 返回有界候选；`dv_propagation_matches` 区分 Set/Get 返回码和实际 bool；`dv_conversion_verified` 不接受空计数。

- [x] 先写测试，旧策略基线应拒绝新 P5 断言（RED）。
- [x] 实现 P5 两个候选和严格证据状态，其余 Profile 仅原候选（GREEN）。
- [x] 原 BitstreamTests 不改，两个 C 测试一起通过。

## Task 2：原生管线、开关和同帧探针

**Files:** 修改 `Sources/Native/DVNativePlayer.*`，新增 `DVProbeSupport.*`；只改 `DVProbeApp.swift` 中 VideoSurface 之后的播放界面。

**Interfaces:** `setMetadataPropagationEnabled` 串行请求；`requestSameFrameProbe`；`resumePlayback`。支持类提供真实属性 Set/Get 快照、原始像素/附件摘要以及有界压缩 GOP 缓存。

- [x] P5 dvh1+dvcC 保留，省略 iOS 的显式 Require spec，先 x420，失败才尝试默认输出格式；记录每次返回码。
- [x] P7 mode 2 写回 RPU 后重新解析并读取 Profile / residual 标记，不改写转换结果。
- [x] 默认和切换均读回传播属性；补原始 OSStatus、播放前及实时 EDR。
- [x] 同帧探针对同一输入 GOP 的同一 PTS，分别用 true/false 属性解码；分别保留原像素附件送显，不手动剥附件；按钮切换静止画面，继续播放恢复原管线。
- [x] 硬件/缓存不足/两档未读回等情况明确报证据不足。模拟器只检查功能可调用和失败路径，不冒充真机杜比验收。

## Task 3：构建和交付

**Files:** CI 增加策略测试；版本 0.1.2(3)；交付记录。

- [x] 核对登录文件/受保护前缀哈希和默认路径的差异。
- [x] 推送授权仓库，Actions 跑 C、Swift、设备和模拟器构建及烟雾检查。
- [x] 一次独立只读审查并修复实际缺陷，不扩大产品范围。
- [x] 下载并核对 IPA 的版本、架构、无签名状态；放桌面；新包通过后删除已确认的桌面旧 IPA。

## 进度

- 已核对用户真机 -4、已有 dvcC 分支、VLC iOS 不设置 Require spec、Apple 传播属性文档。
- 基线 HEAD：98ea689；用户默认播放路径真机已验证，P5 候选修正仍待真机。

- 最终状态：代码、自动检查和未签名 IPA 交付完成；真机验收由用户执行。最终云端构建 48216977419 全通过。交付证据及软件判定边界见 `docs/round2-dolby-probe.md`。

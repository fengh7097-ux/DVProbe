# 第二轮实现前核对：能否截断 HDR10、只显示杜比层

核对日期：2026-12-09。项目代码基线：`98ea6898a4dd7b5d1837d6ddbb8a0485ce9db576`。本轮用户的真机 P8.1/P7 跑通事实作为已提供输入采纳，没有重新验机。

## 历史核对与后续授权

按字面不能实现所定义的开关。P7 丢 EL 后的 P8.1 是 HDR10 兼容基础图像加 RPU 元数据，并没有独立可显示的杜比图像层；移除基础图像后，RPU 不能单独产生画面。最近的真实控制是保持同一基础图像，对逐帧 HDR/DV 元数据传播设 true/false。它与“开=屏蔽HDR10只剩DV、关=全输出”的两档定义不同，需要用户确认后才能替换。

这份核对形成时曾按用户要求停在实现前。**后续用户已明确同意真实元数据传播开关、底部探针，并要求直接实施和打包。下方“待确认/未实施”描述保留为当时记录，不再构成当前停点。实施计划见 `docs/superpowers/plans/2026-12-09-round2-dolby-probe.md`。**

**置信度：**单层结构与开关字面含义不相容为高；该属性在指定 iPhone/P7→P8.1 样本上的实际 A/B 效果仍待后续实测，不能由 P8.4 示例直接承诺。

## 要回答的问题

- 问题：当前 P7→P8.1→VT→AVSampleBufferDisplayLayer 链路是否有可独立开关的 HDR10 图像与 DV 图像两个输出？
- 决策用途：确认测试控件操作的对象，避免制作与标签定义不一致的开关。
- 判断依据：Dolby 官方层结构、固定版本 libdovi 转换代码、Apple 属性说明和本项目实际赋值。

## 主张表

| # | 主张 | 来源 | 层级/版本或日期 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | Profile 8 没有 EL，CCID 1 的基础层兼容 HDR10 | [Dolby profiles 表1及CCID说明](https://ott.dolby.com/OnDelKits/Dolby_Vision_Online_Delivery_Kit/v1/Documentation/Specs/Visio_Profiles/help_files/topics/c_dovi_profiles_public.html) | T1；页面日期2024-12-12，本次核对2026-12-09 | 高置信 |
| 2 | RPU 承载元数据；它与基础层样本处理有不同角色 | [Dolby low-level definition](https://ott.dolby.com/OnDelKits/Dolby_Vision_Online_Delivery_Kit/v1/Documentation/Specs/Visio_Profiles/help_files/topics/c_dovi_etsi_ov_public.html) | T1；2024-12-12版 | 高置信 |
| 3 | 当前转换确实去除 type63 EL、重写type62 RPU并把config设为P8/CCID1/EL0 | `Sources/DOVICore/DVBitstream.c:67`、`Sources/Native/DVNativePlayer.m:242`；[libdovi mode映射](https://github.com/quietvoid/dovi_tool/blob/41dae646/dolby_vision/src/rpu/mod.rs#L34-L43)、[P7转换](https://github.com/quietvoid/dovi_tool/blob/41dae646/dolby_vision/src/rpu/dovi_rpu.rs#L345-L436) | T1；本项目98ea689、libdovi3.4.0/41dae646 | 高置信，不把被丢弃FEL当成另一个现成输出 |
| 4 | Apple 的属性默认true，文档示例中false用于关闭DV色调映射；true使输出携带逐帧元数据 | [Apple PDF](https://developer.apple.com/av-foundation/Incorporating-HDR-video-with-Dolby-Vision-into-your-apps.pdf)，第1–2、5页 | T1；iPhone12/iOS14.1时期指南，讨论明确为P8.4；2026-12-09核对 | 属性含义已核验，P8.1实际链路效果仍需验证 |
| 5 | 当前显示的“逐帧HDR传播设置：0”是OSStatus，不是CFBoolean | `Sources/Native/DVNativePlayer.m:40`、`:123`、`:266` | T1；98ea689 | 已建会话且执行Set后，0表示设置调用成功；P5拒建会话时此0仍是默认初值，不能解读开关状态 |
| 6 | 当前代码显式请求true，但没有VTSessionCopyProperty读回真实值 | `Sources/Native/DVNativePlayer.m:266` | T1；98ea689 | 不能把OSStatus当作实际布尔值；后续应分别列出请求值、Set状态、Get状态、读回值/未知 |
| 7 | 当前P5已走DolbyVisionHEVC+dvcC；P8走HEVC+dvvC，仍带hvcC | `Sources/Native/DVNativePlayer.m:239–256`；[VLC配置写入](https://github.com/videolan/vlc/blob/96c6fc40/modules/codec/vt_utils.c#L46) | T1；98ea689、VLC固定功能提交96c6fc40 | 不能先验归因于把P5写成dvvC |
| 8 | 报“无法创建要求硬解的VT会话”的-4已是VT创建调用直接返回的OSStatus | `Sources/Native/DVNativePlayer.m:263–265`、`:130` | T1；98ea689 | 不是该分支内部另造的-4；为什么返回-4仍未验证 |
| 9 | currentEDRHeadroom 是屏幕当前EDR余量比，可随配置及EDR内容改变 | [Apple UIScreen文档](https://developer.apple.com/documentation/uikit/uiscreen/currentedrheadroom.md) | T1；iOS16+，2026-12-09核对 | 可做播放前/实时读数，不是独立的DV消费回执 |

## 最近的可行定义，尚未实施

两档应如实命名为“逐帧杜比/HDR显示元数据传播：启用（true）/停用（false）”。保留同一份P7→P8.1基础层与转换后RPU输入；不做HDR10截断、不伪造独立DV画面。Apple的示例语义对应启用DV动态映射/关闭该映射，不对应两个独立图像层选路。

若获确认，需要在同一PTS对照，并处理已排队的旧帧；只改VT属性而不清理旧帧就声称立即切换，可能测到旧模式。属性必须真实Set/Get核对，不支持/读不回时显示原始状态与“未知”，不能写死为开启。

“有差异”可作为该受控对照下显示受开关影响的证据，仍需确认两档除该变量外一致。“无差异→一定没生效”没有公开API契约保证：该属性不是显示端最终消费的回执，也不承诺每一场景都有可辨差异。本核对不以别的测试替换用户的正式判定，只列出这个判据的技术限制，等用户决定。

## 矛盾与范围

| 表面冲突 | 两端证据 | 处理 |
| --- | --- | --- |
| 用户把0理解为关；代码请求true | UI打印Set调用的OSStatus；实参是kCFBooleanTrue | 这是覆盖字命名错误，不能把0当false。P5创建失败时甚至没有执行Set |
| 2021指南谈8.4；用户已跑通8.1并有RPU附件 | 指南是该属性的8.4示例；用户报告的是当前iPhone自研链路 | 接受实测输入，不据旧指南否认8.1；也不据附件存在推断显示端已消费 |
| 要去掉HDR10只留DV；转换后没有EL | Dolby单层结构、当前EL剔除代码 | 无独立可保留的DV图像；必须先确认新的开关定义 |

## 未解决问题

- P5 -4 的真机根因未定位。VLC在选择dvh1前有硬解能力检查；其显式RequireHardware配置在读取的固定源码中处于macOS条件分支，本项目iOS也强制该键。这只是待验证差异，不能宣称改键一定修复；P5输出像素格式/hvcC/颜色扩展也尚需具体检查。没有修改已跑通P8/P7路径。
- P7→P8.1样本在目标OS上是否接受该属性动态切换、false后附件如何变化、显示是否产生差异，未验证。
- P5当前尚不能建会话，不能声称已有属性读回结果或RPU输出。只有用户确认开关语义后才继续本轮实现和云端打包。

## 访问限制

- Apple `VTSessionCopyProperty` 带参数的Markdown URL经Web工具打开失败（Internal Error），记录一次后跳过，没有循环重试。本文不借该失败页面断言任何额外行为。
- 当前属性符号页只提供声明与可用版本：[官方Markdown](https://developer.apple.com/documentation/videotoolbox/kvtdecompressionpropertykey_propagateperframehdrdisplaymetadata.md)。具体语义引用已实际读过的官方PDF，不把简略符号页补写成更强保证。

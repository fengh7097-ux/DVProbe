# 同机扫码后 URLError -1005

## 观察与范围

- 用户真机截图：扫码确认授权后回到 DVProbe，显示“光鸭网络请求失败（URLError -1005）”，未进入目录。
- 用户确认操作：同一台 iPhone，切到光鸭确认，再返回 DVProbe。
- 期望：授权未过期时保留 device code；返回前台能继续取回凭据。有限网络故障可恢复，永久失败说明阶段和错误码，不泄露凭据。
- 环境：首包 App 源码 `ac2c5ff`，仓库基线 `1361cf8`；iPhone 型号/iOS 版本未知。Windows 无本地 Swift，测试和编译在 Actions。
- 首次出现：用户验收首包；此前没有成功的真机端到端登录版本。
- 排查只限独立 DVProbe；QDAV 仅按现有授权只读参考，播放管线不改。

## 假设账本（运行前填写）

| # | 假设 | 什么结果会推翻它 | 观察 | 结论 |
| --- | --- | --- | --- | --- |
| 1 | 一次 -1005 就会终止 device-code 轮询，后续成功回执无机会处理 | 注入一次 -1005 后仍能取回并保存后续 grant | 48203819367：首个请求报错后直接抛出 -1005，grant 未处理 | 复现 |
| 2 | 当前轮询没有前后台约束，切到光鸭后仍发起新请求 | 设置非前台后没有网络请求，返回后同码继续 | 同次测试：后台请求数 1，期望 0 | 复现 |
| 3 | 当前提示不能辨别失败于发码、取凭据或目录 | 网络错误包含可信的固定阶段及错误码，且无敏感响应/URL | 同次测试：TLS 报错没有“取回登录凭据”阶段；断线也缺阶段 | 复现 |
| 4 | 真机的 TCP 断开由前后台切换触发 | 同样错误发生于始终前台，或真机日志证明其他链路原因 | 只有操作时序和截图，不能证明 TCP 根因 | 未验证，不能写成已定位 |
| 5 | 正常 pending 后未复位的网络退避会累计拉长 | 多轮“单次断线 → pending”后的恢复间隔均只为基础间隔两倍 | 48204661333：期望 [0.01,0.01,0.01]，实际 [0.01,0.02,0.04] | 复现 |
| 6 | 无版本的前后台写入允许旧事件覆盖新事件 | 先接纳前台事件3、后收到后台事件2仍能轮询 | 同次测试：请求0，期望1 | 复现 |

Apple 对 -1005 的说明：[QA1941](https://developer.apple.com/library/archive/qa/qa1941/_index.html)。它是进行中的请求连接中断；POST 不能统一无条件重放。本次只评估 OAuth 设备授权本来就需要重复进行的轮询，刷新 token 不增加网络重放。

## 复现

先新增测试：短间隔有效 device code；网络脚本返回 -1005 → pending → grant；应能保存 grant。另测后台暂停/前台恢复、连续三次网络失败停止、TLS/授权拒绝不重试、丢失回执后 invalid_grant 明确要求重扫。使用虚构账号，测试不访问用户数据。

命令：`swift test --filter GuangyaClientTests`。必须取得实际失败输出后再实现恢复。

实际执行全套 `swift test`：[48203819367](https://github.com/fengh7097-ux/DVProbe/actions/runs/48203819367)，15 个测试、7 处失败断言（5 个失败测试），原有 9 项及授权拒绝用例通过。代表性原文：`caught error: Error Domain=NSURLErrorDomain Code=-1005`；`XCTAssertEqual failed: ("1") is not equal to ("0") - 后台不应新发轮询`。测试 URL 和 token 字样均为虚构夹具，不是真实用户记录。

## 首次修复方案

仅设备授权轮询对指定暂时性网络错误做最多三次连续请求，指数退避；遵守原 interval/slow_down，不给 refresh-token 请求增加重放。后台暂停新轮询，保留原设备码与有效期，返回前台继续；已发出的请求不因切后台主动取消，以减少已签发 grant 的丢失。若服务器返回 invalid_grant/过期则明确重扫，不凭空恢复未知凭据。

阶段错误保留数值码，不暴露 URL/userInfo/回执；界面保留最近六条时间/前后台/阶段状态。参考 [RFC8628 §3.5](https://www.rfc-editor.org/rfc/rfc8628.html#section-3.5)、[Apple 生命周期](https://developer.apple.com/documentation/uikit/managing-your-app-s-life-cycle)。对真机 TCP 根因仍保留未验证结论。

## 审查与二次边界验证

[48204367278](https://github.com/fengh7097-ux/DVProbe/actions/runs/48204367278) 已观察到 15 项测试、0 失败。独立审查提出假设5/6后，先在 [48204661333](https://github.com/fengh7097-ux/DVProbe/actions/runs/48204661333) 新增两个测试取得真实 RED（17项、2处断言失败），再修正：正常 HTTP 回执后恢复基础 interval；slow_down 仍累加基础 interval；MainActor 在产生 scenePhase 事件时同步编号，Core 拒绝过时事件，UI 收尾也校验同一编号。未修改底层网络协议或播放代码。

最终协议测试的 macOS 运行器排队超过 7 分钟。依据 [GitHub 官方 Ubuntu 24.04 镜像软件清单](https://github.com/actions/runner-images/blob/main/images/ubuntu/Ubuntu2404-Readme.md) 的预装 Swift，将纯 Foundation 协议测试改到 Ubuntu；只对 Linux 条件导入 FoundationNetworking。iOS 编译、Keychain 实测和模拟器检查仍在 macOS，未用 Linux 冒充苹果平台验证。取消已被替代的排队任务，不无改动重试。

## 最终协议回归结果

[48205994396](https://github.com/fengh7097-ux/DVProbe/actions/runs/48205994396) 全部成功，编译源码 `64641b78ac3379eef9f19c61f86feae4cf92585e`。Ubuntu / Swift 6.4.3：`Executed 17 tests, with 0 failures`；C 边界与依赖检查也通过。macOS 上设备/模拟器均 `BUILD SUCCEEDED`；iPhone 16 Pro 模拟器同一 PID 存活、Keychain 写读更新删除通过，截图为正常待登录页。原始输出保存本机 `.local/48205994396-protocol-green.log` 和 `Artifacts/LoginFix-0.1.1`，不包含用户凭据。

## 诊断结论

**已复现的原因：**客户端把单次网络故障当作整个登录失败，并清掉待授权流程；没有前后台轮询约束；通用网络错误没有请求阶段。首次修复后审查另复现了退避累加与迟到场景事件问题，已分别用失败用例锁定再修复。它们解释了为什么旧版不能从这类连接中断恢复，不证明真机 TCP 为什么断开。

**修复：**保留未过期设备码、按前后台暂停/恢复、只在设备授权轮询中做有上限的暂时网络恢复、正常回执重置暂时退避、场景事件递增编号、固定阶段/时间/错误码提示。证据为两轮 RED 和最终 17 项 GREEN；真实 iPhone 仍需用户按同一操作再验一次。

**被推翻：**没有写入被实验推翻的假设；假设1/2/3/5/6均被测试复现，假设4保持未验证，不能因修复通过就升级为真机根因。

**影响范围：**`GuangyaClient.beginLogin/waitForLogin/api/refresh` 的错误被加上固定阶段；只有 `waitForLogin` 新增网络恢复。刷新 token 没增加重放，目录/下载没有自动网络重放。`APITransport`只保留URLError数值供上层分类。Native/VideoToolbox/libdovi与包处理代码相对首包无差异。

**仍待确认：**目标 iPhone 的最终登录与目录结果、实际 TCP 断线源头（客户端后台、网络链路、服务端或中间代理）；没有真机网络日志时不编造归因。过程未申请密码/token，也没有用用户账号访问网盘。

**探针清理：**源码/测试/脚本搜索 `BUGHUNT` 无临时探针；保留的六条阶段提示是本轮诊断交付的一部分，不含 URL、device code、账号标识或回执正文。

## 版本字段与最终封包

核对发现 XcodeGen 的 Info.plist 默认值覆盖了版本设置：CI 中可执行文件和所有检查正确，但 IPA 的版本为 `1.0(1)`。`project.yml` 现在显式把两个 Info 字段绑定到 `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`，未来构建会直接得到 `0.1.1(2)`。

当前交付对已经通过 macOS 编译和运行检查的**未签名** IPA 只重封两个版本字段，用 `Scripts/repackage-version.py` 逐项验证除 Info.plist 外的每个 ZIP 条目内容完全相同，Info 字典也仅改版本字段。没有重新编译或改动任何可执行代码。

```text
原 CI IPA SHA-256: fe5ee4ed38b2d4f7c16fb43b57a481e5910e1d868187027a3386918b590c8935
交付 IPA SHA-256: 54f5f9d993fed288be3415c798fae878726e63364ba3e13c9f304d805f15a8ea
可执行文件 SHA-256: 736f25596becb30ad1a8ebf47324a5ad4abe463f8054987560c6749f6d5c1bef
版本: 0.1.1 (2)
大小: 810002 字节
```

重封工具首次验证暴露 `BadZipFile: Bad magic number for file header`，根因为复用的 ZipInfo 对象被写入器改变内存偏移；已改成复制 ZipInfo，重新执行全部逐项校验通过，原始 CI 输入哈希不变。

交付位置：桌面 `DVProbe-0.1.1-unsigned.ipa`。按用户明确要求，核验新版后删除桌面旧文件 `DVProbe-unsigned.ipa`，不删除源代码、诊断证据或手机上的 App。手机由用户覆盖安装并生成新二维码，按原操作切到光鸭确认再返回。真实手机结果仍需此次验收；若失败，先记录新版阶段提示，再决定是否需要苹果网络日志。

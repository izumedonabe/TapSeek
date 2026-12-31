# IUA 输入实验

正式应用的签名、设置和验证见 [IUA 键盘](../../docs/keyboard.md)。本目录是独立的实验工程。它不依赖 IUA 的桥接库，不改变 IUA 的输入策略。只使用生成的测试串。请用专用模拟器运行。测试会在模拟器的系统设置中添加并切换键盘。

## DevicesApp 能否直接输入 Unicode

本次没有找到可供 IUA 稳定调用的跨 App Unicode 写入接口。检查范围如下。

- 真机的 `devicectl device info details` 返回 65 项 CoreDevice 能力。按 text、keyboard、unicode、input、accessibility 和 pasteboard 过滤，得到 `remote.hid.keyboard` 与 `pasteboard`。这份清单没有列出全部 RemoteAX 请求，不能用它证明系统内部不存在其他接口。
- IUA 的 [RemoteAxClient](../CoreDeviceBridge/src/lib.rs) 使用 `remoteAXService` 做命中测试、查询应用根节点和获取快照。当前桥接层的键盘接口发 HID 键码。拼音等输入法可以改变键码的实际结果。
- [AppServices](../../ios/IUA/Sources/AppServices.swift) 在关闭键盘扩展输入时将含非 ASCII 字符的输入交给 [PasteText](../CoreDeviceBridge/src/lib.rs)。后者写入系统剪贴板并发送 Command-V。这个路径可以触发跨 App 粘贴授权。仅收到桥接调用成功，无法判定文本已写入。
- [ipb 的输入说明](https://github.com/ipbtools/ipb/blob/main/docs/ui.md#text-replacement-and-scroll-to-visible) 仍通过剪贴板完成替换。文档提到 AX 整值设置，但未提供可验证的通用 Unicode 编辑流程。整值替换也不能保证保留选区、光标和应用编辑事件。
- 可利用 [ipb 的第一响应者验证记录](https://github.com/ipbtools/ipb/blob/main/docs/protocol.md#first-responder-is-not-ax-focus) 进一步核对目标。该项目按需请求应用根节点属性 3002，将其与当前控件身份比较。本次已在测试机的系统设置搜索框验证该属性。不能只依据 AX 焦点判断键盘输入目标。

## 键盘扩展的验证范围

在 iPhone 15 Pro Max 模拟器、iOS 27.2、简体中文环境下测试。真机 iOS 27.3.1 的后续验证使用已启用的第三方输入法，详见下节。实验工程通过 iPhone SDK 未签名构建。此阶段 IUA 描述文件还没有 App Groups 权限。实验宿主和扩展仅在模拟器上运行。

| 检查项 | 结果 |
| --- | --- |
| 激活 | 通过「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」添加 IUA Lab。首次聚焦仍可能显示系统键盘。长按地球键并选中 IUA Lab 后才可输入。 |
| 同机通信 | 宿主原子写入 App Group 的 JSON 文件。键盘在关闭完全访问时读取。两个进程不使用网络或剪贴板。 |
| 跨 App | 宿主生成含中文、组合重音、肤色和 ZWJ 表情、英文空格和随机后缀的测试串。切到系统设置搜索框后，键盘用 `textDocumentProxy.insertText` 输入。测试读取搜索框并与预期比较。[查看模拟器截图](Settings.png)。 |
| Safari 输入 | 通过 `TabBarItemTitle` 打开折叠地址栏。选择实验键盘后插入样本。读取 `URL` 字段并比对整串，包括 `Apple Intelligence` 中间的空格。点 `ClearTextButton` 后检查按钮禁用且原文消失。 |
| Safari 提交 | 测试启动仅监听 127.0.0.1 的临时 HTTP 服务。插入本机 URL 并核对后，键盘单独发送一次换行。检查地址栏退出编辑状态，网页显示本次生成的标记。仅请求随机指定的路径才会返回该标记。测试专用提交按钮只编入模拟器。 |
| 焦点切换 | 在 A 准备后切到 B，旧请求被阻止。重新准备后 B 收到文本。重复点击插入不会重复写入。宿主在准备后替换样本时，旧请求也被拦截。 |
| 安全输入 | 密码框切回系统键盘。初版把普通框 B 放在密码框前面，B 也出现系统键盘且选单中找不到扩展。把密码框延后显示后，两个普通框的测试通过。具体触发条件未确定。 |

## 真机键盘切换与焦点测试

2026-12-31，测试机 iPhone，系统「设置」搜索框。通过 USB 使用已配对的 CoreDevice 接口。测试以设备已有的第三方输入法为验证对象。没有输入文本、读取剪贴板或更改键盘权限。此记录只覆盖已有输入法。后续已在[正式 TapSeek 键盘说明](../../docs/keyboard.md)验证 App Group 数据投递与 Unicode 输入。

一次分步测试和一次独立自动化测试都完成了输入法往返切换。自动化测试在每次操作前从快照读取控件位置。它核对当前应用进程、搜索框身份、菜单项唯一性和选中状态。最终结果为 `PASS focus + switch + restore + blur`。

| 步骤 | 实测 |
|---|---|
| 聚焦前 | 页面已包含 UISearchBarTextField，根节点没有 3002 |
| HID 点击搜索框 | 根节点 3002 返回嵌套元素，其 pid 和 objectID 与目标控件相同 |
| 长按地球键 850 ms | 找到 UIKeyboardDockItemButton「下一个键盘」和 9 个 UIInputSwitcherTableCell 菜单项 |
| 选择第三方键盘 | 下次打开菜单时，目标行的 traits 选中位为 0x08。搜索框纵坐标改变，元素身份保持一致 |
| 选择原键盘 | 再次打开菜单，确认「简体拼音，全键盘」行已选中 |
| 退出搜索 | 3002 消失 |

### 只检查焦点时的查询成本

使用同一个 DevicesApp 深层快照请求入口，设置 maxDepth 为 1，maxChildren 和 maxArrayCount 为 8，属性仅请求 2003、5003、3002。自动化测试得到下表。时间单位为毫秒。AX 阶段包含建立 AX 会话、命中测试、查询应用根和请求快照，未包含 USB 建连、等待界面或 HID 操作。

| 自动化测试阶段 | 返回树节点数 | 快照耗时 | AX 阶段耗时 |
|---|---:|---:|---:|
| 首次聚焦，完整快照 | 325 | 2749 | 3183 |
| 首次聚焦，浅层快照 | 1 | 37 | 211 |
| 切到第三方输入法 | 1 | 43 | 201 |
| 切回原输入法 | 1 | 36 | 196 |
| 复核菜单并收起 | 1 | 58 | 240 |
| 退出搜索 | 1 | 46 | 198 |

浅层快照足以复查已知目标的焦点。定位新控件和读取输入法列表仍使用完整快照。菜单弹出后，屏幕中部的一次命中测试未返回 PID，改用菜单内部的可见行后成功。两种键盘下，菜单行宽分别为 228 和 146 点。实现时不能复用上次的固定坐标。此处只覆盖系统设置搜索框，未验证其他 App、锁屏、密码框及键盘权限受限时的真机行为。

## 实现边界

1. [Host.swift](Host.swift) 写入一个 [Sample](Sample.swift)。样本有效期 120 秒。扩展仅在按下 Arm sample 时读取并绑定当前文档。Insert sample 前重新核对文档标识、15 秒期限和共享文件。界面消失时清除准备状态。
2. [Keyboard.swift](Keyboard.swift) 的 Dispatched 只表示已调用插入。最终成功由宿主或 UI 测试回读确认。扩展不采集用户输入，不读取输入框上下文，不申请完全访问。[Apple 的沙箱说明](https://developer.apple.com/documentation/uikit/configuring-open-access-for-a-custom-keyboard) 允许默认键盘读取宿主共享容器，禁止向其写入回执。
3. [文档标识](https://developer.apple.com/documentation/uikit/uitextdocumentproxy/documentidentifier) 无法单独验证目标应用、准备前是否已点错字段或同一字段内的光标移动。准备和提交之间也存在竞态。样本去重仅保存在当前键盘实例中。实验没有承诺跨重启的恰好一次投递。
4. 用户需先添加键盘。测试通过系统界面选中键盘，不依赖静默切换。键盘不负责使目标控件获得焦点。切换 App 或输入框后须重新确认键盘和第一响应者。安全输入框、电话键盘以及禁用第三方键盘的应用不适用。见 [Apple 的键盘限制](https://developer.apple.com/documentation/uikit/configuring-a-custom-keyboard-interface) 和 [文本输入接口](https://developer.apple.com/documentation/uikit/handling-text-interactions-in-custom-keyboards)。
5. 接入 IUA 前还需验证真实签名、后台投递、目标应用兼容性、外接键盘和扩展重启。未确认目标或插入结果时应停止，避免重复写入或改用粘贴再次提交。

## IUA 正式路径与实验的区别

- [键盘映射](../hid_text.rs) 和 [正式输入路径](../../ios/IUA/Sources/AppServices.swift) 仍通过 HID 发送 ASCII，非 ASCII 仍可能出现系统粘贴提示。写入剪贴板前先确认键盘服务可用。发送 Cmd+V 出错时停止处理授权弹窗，尝试恢复原有文本并返回失败。已修正单独传入空格时被裁剪的问题。原来的文本输入已经把空格映射为 0x2C，尚不能确认真机丢空格的原因。
- [设备桥接](../CoreDeviceBridge/src/lib.rs) 用浅层 3002 检查第一响应者。清空前必须读到文本值，删除后必须确认同一进程的同一控件返回空串。无法确认时以本地错误停止。属性缺失、占位文本和某些 WebView 都可能使清空被拒绝。该检查不能消除检查与下次输入之间的焦点变化。
- 含空格的单行 HID 输入在可读时检查是否出现去掉空格后的文本。该检查只报告疑似失误。不会自动重发。回车操作只报告按键发送，仍需验证目标页面。
- 正式桥接尝试优先保留已观察到的 Safari 地址栏容器。XCUITest 的标识与 DevicesApp 的类名来源不同。尚未验证真机 Safari 的清空回读、地址栏覆盖范围和提交行为。

## 控屏生命周期

[两端共享的媒体逻辑](../control_stream.rs) 在已确认开始后，遇到后续启动失败会请求停止并取消接收任务。Mac 驱动在每条控屏命令结束时请求停止。iOS 驱动允许连续输入复用会话，在等待下一条命令超过 2 秒、收到非输入命令或主动断开时请求停止。空闲计时从上一条命令完成后开始。媒体停止等待确认的上限另计 2 秒。保留 WireGuard 连接与保留屏幕流是两个独立状态。

当视频启动请求超时，迟到的回复可能被误当成停止确认。驱动仍尝试停止，并将状态记为未确认。无法确认停止时，Mac 返回错误，iOS 在释放控屏时把警告留在设置页。强杀、进程挂起和链路中断可能阻止清理或确认。真机复测须用非敏感页面，先告知范围，切出目标立即结束，禁止自动拉回目标应用。检查结束后媒体服务的实际状态。仅凭提示图标或进程退出无法确认已停止。

## 全新模拟器复测记录

2026-12-31，已抹掉并重新启动的独立 iOS 27.2 模拟器。首轮在最后一个测试中途断开。以下为完整复测的 XCUITest 日志节选。

```text
Test Case '-[KeyboardLabUITests.Tests testEnable]' passed (30.324 seconds).
LAB selected after 1
LAB A matched
LAB superseded sample blocked
LAB selected after 0
LAB switched field blocked
LAB B matched
LAB secure system keyboard
Test Case '-[KeyboardLabUITests.Tests testInput]' passed (44.753 seconds).
LAB selected after 0
LAB other app matched
Test Case '-[KeyboardLabUITests.Tests testOtherApp]' passed (23.907 seconds).
LAB selected after 0
LAB Safari matched
LAB Safari cleared
Test Case '-[KeyboardLabUITests.Tests testSafariInput]' passed (31.162 seconds).
LAB selected after 0
LAB Safari Return loaded local page
Test Case '-[KeyboardLabUITests.Tests testSafariReturn]' passed (29.264 seconds).
Executed 5 tests, with 0 failures (0 unexpected) in 159.409 (159.427) seconds
```

## 复测

在工程根目录执行。选用简体中文的独立 iOS 27.2 模拟器。以下命令会创建一个新模拟器。

```sh
id=$(xcrun simctl create IUA-InputLab com.apple.CoreSimulator.SimDeviceType.iPhone-15-Pro-Max com.apple.CoreSimulator.SimRuntime.iOS-27-2)
xcrun simctl bootstatus "$id" -b
xcodebuild -project Experiments/KeyboardLab/KeyboardLab.xcodeproj \
  -scheme KeyboardLab -destination "platform=iOS Simulator,id=$id" \
  -parallel-testing-enabled NO test
```

[Tests.swift](Tests.swift) 只在模拟器上编译测试用例。测试按名称顺序执行。若键盘已添加，可加 `-skip-testing:KeyboardLabUITests/Tests/testEnable`。测试结束后可关闭并删除本次创建的模拟器。

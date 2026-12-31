# TapSeek 键盘

## 输入方式

在手机端，`await iua.getTextInputMode()` 查询当前输入设置。它不扫描屏幕，不读取正在使用的键盘，也不代表目标框已就绪。Agent 继续使用 `iua.typeText(text, {clear: true})`。省略 `clear` 可保留原有内容。

| 模式 | 发送方式 | 限制 |
| --- | --- | --- |
| `standard`，默认 | ASCII 使用 HID。含非 ASCII 字符的整段文本通过系统剪贴板粘贴 | 剪贴板可能被覆盖。手机端原有驱动会尝试点击「允许粘贴」，仍可能需要用户处理。 |
| `iuaKeyboard`，用户开启 | 非空文本通过 TapSeek 键盘插入 | 无法确认准备状态时停止。未确认发送结果时先检查输入框，不重发。 |

清空和独立按键仍用原有驱动。按回车后要检查页面是否已提交。Mac 上的 [MCP](../Tools/iua-mcp/README.md) 独立运行，不读取此开关。

## 启用

1. 在 iPhone 上打开「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」，选择 **TapSeek**。
2. 在键盘列表中点进 **TapSeek Keyboard**，开启 **「允许完全访问」**。该权限仅用于本机 App Group 共享容器的双向请求/回执同步，键盘扩展不发起任何网络请求、不读取剪贴板、不采集历史输入。
3. 在 TapSeek 的「设置 → 同机屏幕控制 → 文本输入」中开启「通过 TapSeek 键盘输入」（默认关闭）。
4. 使用 `iua.typeText` 或 MCP `iphone_type_text` 前先聚焦目标输入框。TapSeek 会先检查本机回执心跳；若当前尚未处于 TapSeek 键盘，会自动执行有界切换（优先识别地球键下一项，否则长按地球键并点击唯一匹配的 `TapSeek Keyboard` 菜单项）并完成输入。密码框、禁止第三方键盘的 App 和未开启「允许完全访问」时会自动中止，不会静默回退到剪贴板。

要停用，关闭 TapSeek 内的开关并在系统键盘列表中移除 TapSeek。TapSeek App 和已保存的会话会保留。

## 是否需要每次切换

系统键盘列表只需添加并授权一次。每次调用输入时：
- 若 TapSeek 键盘已在前台显示，直接通过本机 App Group 双向回执完成输入（0 次额外切换手势）；
- 若当前是其他输入法，TapSeek 会利用结构化无障碍元数据自动切换至 `TapSeek Keyboard`（单策略最多 1 次尝试，总预算 ≤ 5 秒，目标不唯一或切回异常时直接中止，绝不盲点）。

## 不带键盘的构建

无需键盘时可以在项目根目录执行以下命令。脚本通过临时 Xcode 工程移除键盘依赖、嵌入项和宿主的键盘授权，保留灵动岛扩展。主工程不变。输出位于 `.cache/standard`。构建驱动版时需同样传入项目原有的驱动编译和链接参数。

```sh
python3 scripts/build-without-keyboard.py -configuration Debug -destination 'generic/platform=iOS' build
```

此版隐藏键盘开关，忽略旧版保存的键盘偏好，使用 `standard`。两版使用同一个应用标识，安装会覆盖同一应用。只想关闭输入功能时无需重新安装。

## 签名

主应用的包名为 `site.izumedonabe.IUA.dev`，键盘的包名为 `site.izumedonabe.IUA.dev.Keyboard`。两个目标都使用 [Keyboard.entitlements](../ios/Shared/Keyboard.entitlements)，共享组为 `group.site.izumedonabe.IUA.dev.shared`（刻意避免与 `.Keyboard` 扩展包名大小写碰撞，确保 SideStore 重签时宿主与扩展共享同一 App Group）。灵动岛扩展不需要这个共享组。

更换开发团队时需核对包名与共享 App Group 名称。

在 Xcode 的 Signing & Capabilities 中，分别为 IUA 和 IUAKeyboard 指定同一个开发团队，勾选同一个 App Group。描述文件中仅有空列表时，不要安装。刷新后检查签名与设备授权。

```sh
python3 scripts/check-keyboard-signing.py /path/to/IUA.app <你的设备名>
```

## 输入与清理

- 键盘显示时会在共享容器写入短暂的 `keyboard-ack.json` 心跳（`alive`，带 `documentID` 与 `hasFullAccess` 标志），消失时立即删除。
- 宿主确认键盘存活后，向共享容器原子写入一次准备请求 `keyboard-request.json`（仅含随机 UUID 与时间戳）。键盘确认 `issued >= visibleSince` 后绑定当前文档并写回 `ready` 回执（同时保留无障碍标识供测试页核对）。
- 若需先清空输入框，宿主清空后会复核 `ready` 回执中的 `documentID` 未发生变化，随后才提交单次文本。键盘再次核对请求、时间与文档后调用一次 `insertText`，并写回 `sent` 回执。
- 键盘不发起网络请求，不读取输入框历史内容，不读写剪贴板。宿主在请求结束、取消、关闭开关和下次启动时删除请求文件。请求有效期为 12 秒，未收到 `sent` 回执时直接报错并提示核对，绝不重发。

## 独立验证

Debug 参数 `--verify-keyboard` 只打开两个测试输入框。此页不启动 Agent 或控屏服务。点 A，选中 IUA 键盘，点「准备」。键盘显示「已准备输入」后点「发送样本」。测试页应显示「样本匹配」。再次发送不得重复写入。点击「清理」应显示「已清理」。在 A 准备后切到 B，旧请求不能向 B 写入。

[集成测试](../ios/IUAUITests/InstallTests.swift) 在专用的简体中文模拟器 `IUA-Keyboard-Integration` 中运行。只选 `IUAUITests/KeyboardIntegrationTests/testKeyboardTransfer`。真机默认跳过。验证页通过 XCTest 读取键盘回执，和正式 Agent 通过 DevicesApp 读取回执是两条不同的观察路径。

### 真机验证

先按上文添加键盘。无需打开 IUA 的输入开关。安装 Debug 版后，仅在设备空闲且已解锁时运行以下命令。

```sh
xcrun devicectl device process launch --device <你的设备名> --console --timeout 105 \
  --environment-variables '{"NSUnbufferedIO":"YES"}' \
  site.izumedonabe.IUA.dev --verify-keyboard --auto-sample
```

在验证页长按地球键，选 TapSeek Keyboard。不要输入其他文本。程序在 A 框中核对中文、组合重音、表情和英文空格，再切到 B 框，确认旧请求没有写入。成功日志应同时包含 `matched=1`、`focus_safe=true` 和 `clean=true`。这个检查只能证明样本输入和切换后的结果。iOS 也可能在切换时收起第三方键盘。

点「停止并清理」可提前退出验证。测试结束后停止控制台连接，检查共享容器中没有 `keyboard-request.json`。如仅用于测试，从系统键盘列表移除 TapSeek Keyboard。不要删除 TapSeek 主应用。

```sh
xcrun devicectl device info files --device <你的设备名> --domain-type appGroupDataContainer \
  --domain-identifier group.site.izumedonabe.IUA.dev.shared --no-recurse
```

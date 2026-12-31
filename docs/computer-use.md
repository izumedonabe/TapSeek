# CUA 动作与模拟器测试

手机默认采用 Anthropic Messages 的动作和回执格式。保留 OpenAI Responses 兼容接口。动作定义在 [ComputerAction.swift](../Sources/AgentCore/Computer/ComputerAction.swift)，调用和回执在 [ComputerSession.swift](../Sources/AgentCore/Computer/ComputerSession.swift)。App 启动、停止、授权和网络管理不作为 CUA 工具提供给模型。

## iPhone 默认动作

[Anthropic 定义的工具集](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool)面向桌面。IUA 使用 `configs` 声明驱动能力。基础驱动最多开放以下 9 项。支持整批手势的驱动可额外开放 3 项。

| 用途 | 成员 | 约束 |
|---|---|---|
| 观察 | `screenshot`、`zoom` | 只有这两项返回图像。放大后继续使用全屏坐标。 |
| 触控 | `left_click`、`double_click`、`left_click_drag`、`scroll` | 明确提供坐标。拖动还要提供起点。触控不接受键盘修饰键。 |
| 输入 | `type`、`key` | 输入到已聚焦的控件。按键范围由驱动决定。 |
| 等待 | `wait` | 明确指定秒数。不轮询页面变化。 |

### 在同一轮中按下和松开

支持 `BatchPressDriver` 的手机驱动可接受以下连续调用。模拟器驱动已经实现。调用方要在模型指令中写明这一限制。

```text
mouse_move({"coordinate":[215,412]})
left_mouse_down({})
wait({"duration":0.85})
left_mouse_up({})
```

首个 `mouse_move` 只指定起点。按下后可以省略等待，也可以在松开前增加一次 `mouse_move` 指定拖动终点。IUA 先验证这组参数，再交给驱动执行一次完整手势。成功后按原调用 ID 逐项返回结果。缺少松开、坐标越界或中间插入截图都会拒绝这组手势。已经完成的前序操作不会回滚。

这个适配器把按住时间限制在 5 秒以内，以限制同步执行时的阻塞时间。单独的 `wait` 仍按官方协议处理。不能跨轮保持触点，也不支持独立悬停。其余驱动继续关闭这三个成员。

### 处理一轮调用

1. 为一次任务创建一个 `ComputerSession(driver:)`。将 `anthropicTool()` 输出的 JSON 对象放入 Messages 的 `tools`。调用方需说明设备没有指针，点击和滚动必须给坐标。普通 DSH 问答不携带该工具集。
2. 仅当完整的 assistant 消息以 `stop_reason=tool_use` 结束时，调用 `anthropicTurn(_:)`。这个入口只处理 computer 工具集。它忽略文本和推理块。混入其他工具、出现重复 ID 或消息被截断时整轮拒绝。上层保留原始 assistant 内容。
3. 依次执行动作。某项失败后，后续动作逐条返回跳过错误。将返回的 user 消息紧接在原 assistant 消息之后。同一会话内不重复执行已经处理的 ID。此保护不跨进程。旧的裸数组接口 `anthropic(_:)` 仅处理调用块，调用方负责去重。
4. 这套处理逻辑不包含模型网络请求。App 的检测按钮与模型工具相互独立。真机本地环回条件见项目根目录 [README.md](../README.md)。

## 接口对照

OpenAI 使用 Responses 的 `{"type":"computer"}`，接收一个 `computer_call` 的 `actions` 数组。按顺序执行后返回含原 `call_id` 的 `computer_call_output`，输出一张 PNG 截图。待处理的安全确认会阻止执行。参考 [OpenAI Computer use](https://developers.openai.com/api/docs/guides/tools-computer-use) 和 [动作字段](https://developers.openai.com/api/reference/resources/responses/subresources/input_items/methods/list)。

Anthropic 使用 Messages 的 `computer_toolset_20260801`。处理带 `toolset_name=computer` 的 `tool_use` 块。每个块返回对应的 `tool_result`。失败后跳过后续动作并逐条返回指定错误。旧版单工具的 `input.action` 格式不在此次范围内。参考 [Anthropic Computer use tool](https://platform.claude.com/docs/en/agents-and-tools/tool-use/computer-use-tool)。

| OpenAI，9 种动作 | Anthropic，17 个成员 | 参数差异 |
|---|---|---|
| screenshot | screenshot | 全屏截图 |
| — | zoom | 截取指定矩形。后续坐标仍以完整截图为准 |
| click | left_click、right_click、middle_click | OpenAI 的 button 还区分 back 和 forward，wheel 对应中键 |
| double_click | double_click | 可带修饰键 |
| — | triple_click | 三击 |
| drag | left_click_drag | OpenAI 用路径点，Anthropic 用起点与终点 |
| move | mouse_move | 移动指针 |
| — | left_mouse_down、left_mouse_up | 分开按下和释放 |
| — | cursor_position | 以文本返回坐标 |
| scroll | scroll | OpenAI 用横纵位移，Anthropic 用方向及滚轮刻度 |
| type | type | 原样输入文字 |
| keypress | key | OpenAI 用按键数组。Anthropic 使用组合键字符串，repeat 可取 1 至 100 |
| — | hold_key | 持续按键 |
| wait | wait | OpenAI 没有时长字段，按[官方示例](https://developers.openai.com/api/docs/guides/tools-computer-use-integration)等待 2 秒。Anthropic 使用 duration 秒 |

## 动画与坐标

执行器不比较两张截图是否一致，也不等待画面静止。只要屏幕尺寸和目标 App 仍符合条件，动画可以继续播放。同一批的点击和输入之间不强制截图。屏幕尺寸改变时，需要用新的坐标空间重新开始。这个检查无法识别同一个 App 内移动或被遮挡的按钮。此时坐标动作仍可能点到其他内容。

## 实现范围

- [协议测试](../Tests/AgentCoreTests/ComputerTests.swift)使用记录动作的替身，覆盖两套接口的全部名称、参数检查、回执、取消后续动作和禁用配置。
- [模拟器驱动](../ios/IUAUITests/ComputerTests.swift)位于 XCUITest 目标。只在 IUA 自建测试页面运行。动画测试页仅在模拟器 Debug 构建及指定启动参数下可见。测试将完整截图缩放至一个逻辑点对应一个像素。局部放大使用原始图像。
- 模拟器驱动在桌面兼容模式下禁用中键、独立按下和释放鼠标左键、持续按键。手机模式下禁用中键、右键、三击、持续按键和读取指针位置。OpenAI 的后退、前进鼠标键及超过两个点的连续拖动会返回不支持。三击只用于能精确匹配中心坐标的元素。cursor_position 表示驱动记录的最后操作位置。滚轮一格在这个测试驱动中映射为 40 个逻辑点。
- 此版没有接入真实 OpenAI 或 Anthropic 模型，没有把截图发到网络，也没有给现有 DeepSeek 问答授予屏幕权限。XCUITest 驱动不会进入 iPhone 安装包。跨 App 真机操作待验证。

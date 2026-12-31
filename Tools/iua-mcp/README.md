# `iua-mcp`（Mac 端手机控制 MCP 与 Siri 桥接）

一个零外部依赖的 Python 单组件服务，同时支持：
1. **标准 MCP（stdio, `2025-06-18`）**：直接接入 Claude Code、Codex 或 DeepSeek Harness，通过持久化原生 `iua-cd-mac` CoreDevice 桥接提供 `iphone_screenshot`、`iphone_tap`、`iphone_tap_batch`、`iphone_drag`、`iphone_type`、`iphone_press_key`、`iphone_launch_app`、`iphone_device_status`、`reply_siri`。
2. **同进程 Siri HTTP 回调入口**（`--siri-listen`）：提供 `/siri` 与 `/siri/status/<id>`，供 TapSeek App 的「Siri 与电脑端桥接」在局域网内把语音任务交给 Mac 端的 `codex`、`claude` 或活跃 MCP `channel` 会话执行。

## 文本输入

Mac 的 CoreDevice 后端独立于手机端的 [TapSeek 键盘设置](../../docs/keyboard.md)。`iphone_type` 和批量动作 `type` 使用 HID 输入 ASCII；`iphone_type_text_cn` 和 `type_cn` 会通过系统剪贴板粘贴非 ASCII 文本。提交前请核对输入框内容，结果不明时不要重复输入。

## 1. 接入 Codex

```sh
codex mcp add tapseek -- python3 /path/to/TapSeek/Tools/iua-mcp/iua_mcp.py \
  --backend coredevice --host-ip <手机局域网IP>
```

## 2. 接入 Claude Code

```sh
claude mcp add tapseek -- python3 /path/to/TapSeek/Tools/iua-mcp/iua_mcp.py \
  --backend coredevice --host-ip <手机局域网IP>
```

开启双向通知（Channel 模式，配合 TapSeek Siri 桥接原轮返回结果；非本机环回监听强制要求通过 `--env` 持久化设置 `IUA_SIRI_TOKEN`）：

```sh
claude mcp add --env IUA_SIRI_TOKEN="<自定义随机口令>" tapseek -- \
  python3 /path/to/TapSeek/Tools/iua-mcp/iua_mcp.py \
  --backend coredevice --host-ip <手机局域网IP> \
  --siri-listen 0.0.0.0:9288 --siri-backend channel
```

## 3. 自检测试

```sh
PYTHONPATH="$PWD/Tools/iua-mcp" python3 -m unittest Tools/iua-mcp/test_iua_mcp.py -v
```

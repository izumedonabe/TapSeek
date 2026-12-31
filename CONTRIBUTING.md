# Contributing to TapSeek

感谢你关注并愿意参与 **TapSeek** 的共建！在提交 Issue 或 Pull Request 之前，请先阅读以下约定。

## 许可协议

TapSeek 采用 **[CC BY-NC-SA 4.0](LICENSE)** 协议发布（署名 · 禁止商业用途 · 相同方式共享）。
向本仓库提交 Pull Request 即表示你同意你的贡献以同一 **CC BY-NC-SA 4.0** 协议纳入 TapSeek。

## 本地开发环境

### 基础依赖
- macOS + Xcode 26+（需要 Liquid Glass SwiftUI SDK，Swift 6.0，部署目标 iOS 17+）
- Node.js 20+ 与 npm（首次构建或更新 `Harness/` DSH 运行包时需要）
- Python 3.10+（打包与校验脚本）
- 可选：Rust（`aarch64-apple-ios` target）与 Go（仅在修改或重新编译 `Experiments/CoreDeviceBridge/` 或 `Experiments/LocalPeer/` 底层驱动时需要；Rust 驱动依赖锁定版本 `jkcoxson/idevice` 提交 `b907d7887b8c71290970c94972ece1dc1d1bbe6a`，可运行 `git clone https://github.com/jkcoxson/idevice.git .cache/idevice-src && git -C .cache/idevice-src checkout b907d7887b8c71290970c94972ece1dc1d1bbe6a` 获取）

### 本地签名配置（切勿提交）

仓库中的 Xcode 工程默认不写死任何个人 Apple Team ID，且主应用与两个扩展（灵动岛、键盘）均通过 `ios/Runtime.xcconfig` 引入本地可选的 `ios/Local.xcconfig`（已加入 `.gitignore`）。若需要真机签名调试，只需新建 `ios/Local.xcconfig`：

```xcconfig
DEVELOPMENT_TEAM = YOUR_APPLE_TEAM_ID
```

请**永远不要**将 `ios/Local.xcconfig`、配对文件（`rp-pairing.plist` / `.rppairing`）、API Key、MCP Bearer Token、WireGuard 私钥或个人设备日志提交到仓库中。

## 常用验证命令

提交 PR 前，请至少通过以下本地门禁检查：

```sh
# 0. 首次在干净目录构建时先生成锁定的 DSH 运行包
scripts/build-runtime.sh

# 1. Swift 核心单元测试（AgentCore / DSHBridge / MCP / KeyboardSwitcherResolver）
swift test --skip ProbeTests.testDownload

# 2. 标准无驱动 Release 构建与完整性门禁
xcodebuild -project ios/IUA.xcodeproj -scheme IUA -configuration Release \
  -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO \
  -derivedDataPath .cache/derived-release-gate build
scripts/check-app.sh Release .cache/derived-release-gate/Build/Products/Release-iphoneos/IUA.app

# 3. 校验无键盘扩展构建脚本对 project.pbxproj 的解析
python3 -c "from pathlib import Path; import importlib.util; spec = importlib.util.spec_from_file_location('bwk', 'scripts/build-without-keyboard.py'); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m); m.standard_project(Path('ios/IUA.xcodeproj'))"
```

如果修改了底层组件，请额外运行对应测试：
- Go 本地环回对端：`cd Experiments/LocalPeer && go test -v ./...`
- Mac MCP 服务：`PYTHONPATH="$PWD/Tools/iua-mcp" python3 -m unittest Tools/iua-mcp/test_iua_mcp.py -v`
- 打包侧载 Release IPA：`scripts/build-ipa.sh`（修改 Rust/Go 后加 `--rebuild-libs`）

## 代码与设计准则

1. **安全与隐私边界**：
   - 保持同机环回地址仅限 RFC1918 / 本机 / 链路本地地址，拒绝公网地址。
   - 保持 `TapSeek Keyboard` 零网络请求、不读剪贴板、不记录历史输入；开启键盘模式时 fail-closed，绝不静默回退至剪贴板粘贴。
   - 保持文档与代码**不捆绑特定第三方网络客户端的私有配置或导出模板**，仅描述标准协议参数。
2. **原生 Apple HIG / iOS 体验**：
   - UI 改动优先使用系统原生 SwiftUI / Liquid Glass 控件，兼容深浅色模式与动态字体。
3. **聚焦的 PR**：
   - 每个 PR 尽量只解决一个明确问题或实现一项完整功能，并在 PR 描述中附上测试结果或界面截图。

## 提交 Issue

- 报告缺陷请使用 **Bug Report** 模板，并尽量提供 iOS 版本、安装方式（SideStore / Xcode）、复现步骤与脱敏后的报错信息。
- 功能建议请使用 **Feature Request** 模板，说明使用场景与期望交互。
- 安全漏洞请勿公开提交 Issue，详见 [SECURITY.md](SECURITY.md)。

<p align="center">
  <img src="docs/brand/whale-tap-rounded.png" width="112" height="112" alt="TapSeek Logo" />
</p>

<h1 align="center">TapSeek</h1>

<p align="center">
  <strong>你说任务，它来操作手机。</strong>
</p>

<p align="center">
  运行在 iPhone 本地的自主 Agent 应用（基于 DeepSeek Harness 运行时）—— 集流式推理、本机工具调用与免 Mac 同机跨 App 屏幕操控于一体。
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-CC%20BY--NC--SA%204.0-blue.svg" alt="License: CC BY-NC-SA 4.0" /></a>
  <img src="https://img.shields.io/badge/Platform-iOS%2017.4%2B%20(Tested%20on%20iOS%2027)-111827.svg" alt="Platform: iOS 17.4+ (Tested on iOS 27)" />
  <img src="https://img.shields.io/badge/Swift-6.0-F05138.svg" alt="Swift 6.0" />
  <img src="https://img.shields.io/badge/Usage-Non--Commercial%20Only-amber.svg" alt="Non-Commercial Only" />
</p>

---

## 核心特性

- **移动端原生 Agent 体验**：采用 iOS 26+ Liquid Glass 浮层交互（旧版自动降级原生毛玻璃）与侧滑历史会话抽屉（置顶、重命名、时间分组与全历史搜索）；支持执行中途插话（Steer）、消息排队、随时取消与错误重试，权限管理统一收口至 DSH 权限档位与审批卡片。
- **免 Mac 同机跨 App 操控**：进程内集成 CoreDevice / RemotePairing / DevicesApp 深层无障碍树、精确坐标 HID 触控与按需多模态截图，通过 `iua_run_code` 持久异步 JS 沙箱将“启动 App → 等待控件 → 查找点击 → 结果校验”合并到单轮执行。
- **灵动岛与后台保活**：实时展示任务步进、思考摘要与敏感操作确认；任务结束时推送完成态提醒并保留锁屏隐私脱敏摘要；可选画中画实时字幕浮窗与 Siri 快捷指令。
- **多模型与插件生态**：支持 DeepSeek、Anthropic、OpenAI、Gemini 及自定义兼容接口，完整接入 DSH 插件、MCP、Skills、`/goal` 与 Plan 模式。
- **纯 MCP Server 模式与 Apple 原生数据源**：可在「设置 → 运行模式」关闭内置 DeepSeek Harness，让 TapSeek 直接以 Streamable HTTP MCP Server（强制 Bearer 令牌鉴权）向局域网内的外部 Agent 暴露本机控屏工具；并可在「设置 → 数据源与权限」按需逐项授权日历、提醒事项、通讯录、照片、单次位置、步数等原生只读/受控数据源（默认全关）。
- **可选本地输入键盘（TapSeek Keyboard）**：基于 App Group 共享容器双向回执与有界自动切换，零网络请求、不读写系统剪贴板，可在跨 App 场景下稳定输入中文与表情。

## 快速上手：从零安装与配置（无需 Xcode）

普通用户**无需 Xcode**，只需按以下 4 步即可在 iPhone 上跑通 TapSeek（所有 Release `.ipa` 均已内置通过 SHA-256 校验的 DSH 运行包与免 Mac 同机控屏驱动，**装完即用，无需联网下载 `dsh.js`**）。

> [!NOTE]
> 如果你只使用**纯对话 / 本机工具 / Apple 原生数据源**，完成「第 1 步」和「第 4 步」即可；如需**免 Mac 同机跨 App 屏幕操控**，请继续完成「第 2 步」与「第 3 步」。

---

### 第 1 步：通过 SideStore 安装 `TapSeek-Full.ipa`

TapSeek 推荐使用 **[SideStore](https://docs.sidestore.io/)** 侧载安装（首次配好 SideStore 需要连接一次 Windows / macOS 电脑，之后每 7 天可直接在手机上自动续签，不再依赖电脑）：

1. **在手机上准备好 SideStore（推荐使用 [iloader](https://iloader.app/)）**：
   - 推荐在电脑（Windows / macOS / Linux）下载开源一键安装工具 **[iloader](https://iloader.app/)**（[GitHub](https://github.com/nab138/iloader)），用数据线连接 iPhone 后按界面引导完成 SideStore 首次安装与配对文件初始化（也可参考 [SideStore 官方文档](https://docs.sidestore.io/docs/installation/prerequisites/)）；
   - *关于 SideStore 自身的本地环回 VPN*：由于 `LocalDevVPN` / `StosVPN` 已从 App Store 下架，新用户请直接从 App Store 免费下载官方 **[WireGuard](https://apps.apple.com/app/wireguard/id1441195209)** App，在 SideStore 的 **Settings → User Customizations** 开启 **EMProxy (WireGuard) Server** 并导入官方 `SideStore.conf`（已拥有 `LocalDevVPN` 的老用户可继续使用，切勿卸载）。
2. **下载并导入 TapSeek**：
   - 用 iPhone 打开 [GitHub Releases](https://github.com/izumedonabe/TapSeek/releases)，下载最新的 **`TapSeek-Full.ipa`**；
   - 在 SideStore 的 **My Apps** 左上角点 **`+`** 导入 `TapSeek-Full.ipa`。
3. **处理扩展签名弹窗（`App Contains Extensions`）**：
   - 弹窗提示应用包含 2 个扩展（灵动岛 + TapSeek 键盘）时，按你的免费 Apple ID 每周 10 个 App ID 余量选择：

| SideStore 弹窗选项 | 占用 App ID | 效果与建议 |
| --- | --- | --- |
| **`Keep App Extensions (Register App ID for Each Extension)`** | **3 个** | **推荐（满血体验）**。为主 App、灵动岛和 TapSeek 键盘分别注册独立 App ID 并自动配好共享 App Group，安装后两项扩展均可正常使用。 |
| **`Choose App Extensions`** | **2 个** | **按需精简**。例如只勾选 `IUALiveActivityExtension` 保留灵动岛、去掉键盘，既能用灵动岛又能省下 1 个 App ID。 |
| **`Remove App Extensions`** | **1 个** | **最省配额**。仅安装主应用（不含灵动岛与自定义键盘），内置 Agent、纯 MCP 模式与免 Mac 同机控屏均正常可用。 |
| **`Keep App Extensions (Use Main Profile)`** | 1 个 | **免费 Apple ID 不推荐**。免费账号的描述文件仅绑定单个精确 Bundle ID，拿主 App 描述文件去签扩展容易被系统 `installd` 拒装或导致扩展失效。 |

4. **完成首次侧载系统授权**（仅首次安装时需要）：
   - 前往 **设置 → 通用 → VPN 与设备管理** 信任你的签名证书；
   - 前往 **设置 → 隐私与安全性 → 开发者模式** 开启开发者模式并按提示重启一次。
   - 装完打开 TapSeek，可在 **「设置 → 关于 TapSeek → 扩展与特性检测」** 一眼确认灵动岛与键盘扩展的就绪状态。

---

### 第 2 步：导入本机 RemotePairing 配对文件（同机控屏必需）

同机控屏需要一份当前 iPhone 的 RemotePairing 配对文件（体积约 **500 字节**，包含 `public_key` / `private_key` / `identifier`）：

- **方式 A（最省事 · 直接复用 SideStore 配对文件）**：
  - 如果你刚配好新版 SideStore，直接打开 TapSeek → **「设置 → 同机屏幕控制 → 导入配对文件」**，在系统文件选择器中进入 SideStore 的 `Documents` 目录选中 **`PairingFile_RemoteRP.plist`** 即可（或从「文件」App 点 **「分享 → TapSeek」** 一键导入）。
- **方式 B（用 `idevice_pair` 自行导出）**：
  1. 在电脑下载开源工具 **[idevice_pair](https://github.com/jkcoxson/idevice_pair/releases)**（macOS：`brew install --cask idevice-pair`；Windows：`winget install jkcoxson.idevice_pair` 并安装官方非商店版 iTunes 驱动）；
  2. USB 连接 iPhone 并在手机上点「信任」，在 `idevice_pair` 中选择 **`Remote pairing → Create → Save to file`** 保存 `rp-pairing.plist`；
  3. **格式注意**：不要混用约 9.5 KB 的旧版 Lockdown 配对文件（`PairingFile_Lockdown.plist`）；
  4. 通过隔空投送 /「文件」App 发到手机，点 **「分享 → TapSeek」** 一键导入（导入后以 `0600` 权限保存于本机沙箱，不参与 iCloud 备份）。

---

### 第 3 步：打通本机网络环回（同机控屏必需）

iOS 系统会阻止 App 直接通过 `127.0.0.1` 访问本机的 RemotePairing / CoreDevice 服务，因此免 Mac 同机控屏需要一条**纯本机、不经过任何外部服务器**的网络环回通道，把发往虚拟回环 IP 的流量经系统级 TUN 接口反射回本机。

> [!IMPORTANT]
> 请先确保 iPhone 已连接至任意 **Wi-Fi 网络**（受 iOS `remotepairingdeviced` 策略限制，纯 4G/5G 蜂窝网络下暂无法建立 CoreDevice 会话，详见文末 Limitations）。

根据你手机上现有的环回工具，选择下面**三条路线之一**即可：

#### 路线 A（老用户最简）：已有 LocalDevVPN（零配置直连）

> **说明**：`LocalDevVPN` 目前已从 App Store 下架，新用户无法再直接搜索下载；但如果你之前安装过（建议关闭系统「卸载未使用的 App」防止被清）或曾用自己的 Apple ID 领取过（可在 **App Store → 头像 → App / 已购项目 → 不在此 iPhone 上** 中找回重下），它是免配置最省心的方案，且可与 SideStore 同时共用无需切换隧道：

1. 打开 **LocalDevVPN** 并开启本机环回开关；
2. 打开 TapSeek → **「设置 → 同机屏幕控制 → 环回模式」**，保持默认的 **「本地环回直连模式」**（回环地址默认 `10.7.0.1`，配对端口 `49152`）；
3. 点击 **「连接同机 CoreDevice」**，状态变为绿色 **「已连接」** 即可。

#### 路线 B（推荐新用户 · 零门槛）：使用 App Store 官方免费 WireGuard App

如果你没有 LocalDevVPN 且手机上没有常驻其他 VPN/TUN 工具，这是最直接的替代方案，且只路由单条本机虚拟 IP（`10.7.0.1/32`），**完全不影响你日常正常上网**：

1. 从 App Store 免费下载官方 **[WireGuard](https://apps.apple.com/app/wireguard/id1441195209)** App；
2. 打开 TapSeek，进入 **「设置 → 同机屏幕控制 → 环回模式」**，选择 **「内置 WireGuard 环回」**；
3. 展开下方的 **「WireGuard 节点配置」**，点击 **「复制标准 WireGuard 节点（含私钥）」**（剪贴板仅保留 60 秒且仅限本机）；
4. 打开官方 **WireGuard** App：
   - 方式 1（文件导入）：把刚复制的内容保存到「文件」App（命名为 `TapSeek.conf`），在 WireGuard 右上角点 **`+` → 从文件或归档创建** 并选中 `TapSeek.conf`；
   - 方式 2（手动粘贴）：在 WireGuard 右上角点 **`+` → 从头创建**，依次填入复制出来的 `[Interface]`（`PrivateKey`、`Address = 10.7.0.10/32`、`MTU = 1280`）和 `[Peer]`（`PublicKey`、`AllowedIPs = 10.7.0.1/32`、`Endpoint = 127.0.0.1:51829`、`PersistentKeepalive = 5`）；
5. 在 WireGuard App 中打开刚创建的隧道开关；
6. 回到 TapSeek → **「设置 → 同机屏幕控制」**，点击 **「连接同机 CoreDevice」**——连接状态变为绿色 **「已连接」** 即大功告成！

> [!TIP]
> **与 SideStore 续签共存说明**：iOS 同一时间只能激活一条 WireGuard 隧道。平时用 TapSeek 控屏时打开 TapSeek 隧道即可；每 7 天需要打开 SideStore 续签时，在 WireGuard App 里临时切到 SideStore 隧道，续签完再切回 TapSeek 隧道。

#### 路线 C：已有常驻 TUN / 路由工具的进阶用户（免抢占 VPN 槽位）

如果你手机上平时已经常驻了某个支持系统 TUN 或 WireGuard 节点的本地网络工具，可以把 TapSeek 的环回直接融入现有工具，避免来回切换 VPN。

> [!NOTE]
> 本仓库只给出 TapSeek 在网络层所需的标准协议参数，**刻意不提供任何特定第三方网络客户端的私有配置步骤或规则模板**。把下面的提示词直接发给你常用的 AI Agent，让它结合你设备上已有的工具帮你配置即可。

TapSeek 在 **「设置 → 同机屏幕控制 → 环回模式」** 中支持两种模式：

| 环回模式 | 核心原理 | 关键网络参数 |
| --- | --- | --- |
| **本地环回直连模式**（默认） | 直接向本机虚拟回环 IP 发起 TCP 连接，无需 WireGuard 密钥 | 需激活状态 TUN 将目标回环 IP（默认 `10.7.0.1`，可在设置自定义为任意私网 IP）反射回本机协议栈，放行 RemotePairing 端口（默认 `49152`）及动态隧道端口（`49152–65535`）。驱动层强制拒绝任何公网 IP。 |
| **内置 WireGuard 环回模式** | TapSeek 进程内运行仅绑定 `127.0.0.1` 的用户态 WireGuard Peer | UDP 端点 `127.0.0.1:51829`，客户端地址 `10.7.0.10/32`，目标路由 `AllowedIPs = 10.7.0.1/32`，MTU `1280`，Keepalive `5`，透传本机端口段 `49152–65535`（可选备用节点：`10.7.1.1/32 @ 51830`、`10.7.2.1/32 @ 51831`，用于强杀后绕过旧会话超时快速重连）。 |

**直接发给你的 Agent 的提示词**（把 `【填写你手机上使用的工具名称】` 替换成你实际使用的工具）：

```text
我正在 iPhone 上运行一个需要免 Mac 同机访问 CoreDevice（RemotePairing）的本地 Agent 应用 TapSeek。
由于 iOS 会拦截 App 直接访问 127.0.0.1 上的本机系统服务，我需要在手机上借助本地网络工具建立一条纯本机、不经过任何外部服务器的网络环回通道。

TapSeek 支持以下两种环回接入方式，请优先帮我判断是否适配「模式一」，若当前工具不支持再考虑「模式二」：

1. 本地环回直连模式（优先）：
   - 目标：让系统 TUN 虚拟网卡将发往本机虚拟回环 IP（默认 10.7.0.1，可自定义为其他私网 IP）的流量反射回本机协议栈；
   - 需要放行该回环地址上的 RemotePairing 端口（默认 49152）以及握手后动态建立的本地 TLS-PSK 隧道端口（49152–65535）。

2. 内置 WireGuard 环回模式（备选）：
   - TapSeek 会在本机 127.0.0.1:51829 启动一个仅限本地回环的用户态 WireGuard Peer，并提供标准 WireGuard [Interface]/[Peer] 节点配置（客户端地址 10.7.0.10/32，AllowedIPs 10.7.0.1/32，MTU 1280，Keepalive 5）；
   - 需要让 10.7.0.1/32 的流量命中该本地 WireGuard 节点，且允许本机端口段 49152–65535 透传回环（如需强杀快速重连，还可选配 10.7.1.1/32 @ UDP 51830 与 10.7.2.1/32 @ UDP 51831）。

我手机上当前使用的本地网络工具是：【填写你手机上使用的工具名称】。

请你：
1. 先分析我当前这个工具是否支持「本地环回直连」或「本地 WireGuard 环回」；
2. 给我一套只在本机生效、不泄露流量到外部节点、且不影响我日常正常上网的配置思路与排查要点；
3. 告诉我配好后如何结合 TapSeek 内的「设置 → 开发者诊断 → 检查本机回环」和「设置 → 同机屏幕控制 → 连接同机 CoreDevice」逐步验收。
```

**两步验收是否打通**：
1. 打开 TapSeek → **「设置 → 开发者诊断 → 检查本机回环」**，确认本地环回往返正常；
2. 进入 **「设置 → 同机屏幕控制」**，点击 **「连接同机 CoreDevice」**，状态变为绿色 **「已连接」** 即可开始跨 App 操控。

---

### 第 4 步：选择运行模式与可选 TapSeek 键盘

1. **选择运行模式**：
   - **内置 Agent 模式（默认 · 开箱即用）**：首次启动会自动校验内置的 DSH 运行包（约 1 秒，无需下载），前往 **「设置 → 模型与服务商」** 填入你的模型 API Key（支持 DeepSeek、Anthropic、OpenAI、Gemini 或自定义兼容接口）即可开始使用；
   - **纯 MCP Server 模式**：前往 **「设置 → 运行模式」** 切换为 **MCP 服务**，无需填写模型 Key，直接复制局域网 MCP 地址与 Bearer 令牌给电脑或其他外部 Agent 使用。
2. **可选：开启 TapSeek 安全输入键盘**（用于跨 App 不经过剪贴板输入中文与表情）：
   - 前往 iOS **「设置 → 通用 → 键盘 → 键盘 → 添加新键盘」**，添加 **TapSeek Keyboard**；
   - 在键盘列表中点进 **TapSeek Keyboard**，开启 **「允许完全访问」**（仅用于本机 App Group 共享容器双向回执，零网络请求、不读剪贴板、不记录历史输入）；
   - 回到 TapSeek → **「设置 → 同机屏幕控制 → 文本输入」**，点击下方的 **验证输入框** 并切出一次 `TapSeek Keyboard`，确认上方「允许完全访问」变为绿色 **「当前已验证」** 后，打开 **「通过 TapSeek 键盘输入」** 开关即可（此后 Agent 输入时会自动切换到 TapSeek Keyboard）。
3. **可选：按需开启 Apple 原生数据源**：
   - 前往 **「设置 → 数据源与权限」**，按需逐项授权日历、提醒事项、通讯录、照片、单次位置、步数等原生能力（默认全部关闭）。

---

### 常见问题排查

| 现象 | 常见原因与解决办法 |
| --- | --- |
| 环回往返正常，但 CoreDevice 报 `pair_verify(device socket io failed)` | 手机当前处于纯 4G/5G 蜂窝网络或个人热点，未连接 Wi-Fi。请连上任意 Wi-Fi 后重试。 |
| 导入配对文件提示格式无效 | 误导入了约 9.5 KB 的旧版 Lockdown 文件。请确认导入的是约 **500 字节**的 RemotePairing 文件（`rp-pairing.plist` 或 SideStore 的 `PairingFile_RemoteRP.plist`）。 |
| 「关于 TapSeek」提示灵动岛或键盘缺失 | SideStore 安装时选了 `Remove App Extensions` 或 `Use Main Profile`。请重装并在弹窗选择 `Keep App Extensions (Register App ID for Each Extension)`。 |
| 输入中文时提示未收到键盘回执 | 未开启 `TapSeek Keyboard` 的「允许完全访问」。开启后在「设置 → 同机屏幕控制 → 文本输入」验证框切出一次键盘确认变绿。 |
| 强杀 TapSeek 后短时间 WireGuard 重连不上 | 旧 UDP 会话尚未超时。等待约 20–30 秒重试，或在「设置 → 同机屏幕控制 → 强杀后快速重连」启用备用节点。 |

---

## 项目结构

| 目录 | 说明 |
| --- | --- |
| `ios/IUA/` | iOS 主应用（SwiftUI、Liquid Glass 交互与设置中心） |
| `ios/IUALiveActivity/` | 灵动岛与锁屏实时活动 WidgetKit 扩展 |
| `ios/IUAKeyboard/` | 可选的 TapSeek 自定义安全输入键盘扩展（详见 [docs/keyboard.md](docs/keyboard.md)） |
| `Sources/AgentCore/` | 核心引擎、会话持久化（SQLite）、状态协调器、本地环回配置与 CoreDevice 控制器 |
| `Sources/DSHBridge/` | JavaScriptCore 宿主与 DeepSeek Harness 运行时桥接 |
| `Harness/` | 运行包构建脚本与上游锁文件（[upstream.lock](Harness/upstream.lock)） |
| `Experiments/CoreDeviceBridge/` | Rust iOS 静态库（RemotePairing / CDTunnel / RSD / DevicesApp / HID / HEVC 实时流） |
| `Experiments/LocalPeer/` | Go iOS 静态库（仅绑定 `127.0.0.1` 的用户态本地 WireGuard 环回对端） |
| `Tools/iua-mcp/` | 面向 Mac 端调试与联动的 CUA MCP 服务 |
| `docs/brand/` | TapSeek 品牌视觉稿与图标预览页 |

## 可选：TapSeek 键盘扩展

TapSeek 附带一个可选的本地输入键盘扩展（`TapSeek Keyboard`），用于在跨 App 场景下不经过剪贴板输入中文与表情。开启「允许完全访问」（仅用于本机 App Group 共享容器双向回执，零网络、不读剪贴板）后，TapSeek 会在输入时自动切换至该键盘并完成双向确认。启用步骤、安全边界与签名校验见 [docs/keyboard.md](docs/keyboard.md)。

部署带键盘扩展的签名真机版本前，可用脚本校验主应用与扩展签名及共享组：

```sh
python3 scripts/check-keyboard-signing.py /path/to/IUA.app <设备名>
```

## 开发者源码构建与测试

> 仅面向需要自行修改源码或重新打包发布包的开发者；普通用户请直接按上方「下载与安装」使用 Release `.ipa`，无需 Xcode。为保持签名与本地数据兼容，Xcode 工程与内部 Target 保留 `IUA` 名称，安装到手机后的显示名为 **TapSeek**。详细开发与贡献约定见 [CONTRIBUTING.md](CONTRIBUTING.md)。

需要 Xcode、Node.js、npm、Git、Python 3（构建同机驱动另需 Go 与 Rust iOS 工具链）：

```sh
# 0. 若需从源码重编同机 Rust CoreDevice 驱动，请先拉取锁定版本的 jkcoxson/idevice：
# git clone https://github.com/jkcoxson/idevice.git .cache/idevice-src && git -C .cache/idevice-src checkout b907d7887b8c71290970c94972ece1dc1d1bbe6a

# 1. 重建 DSH 运行包（首次从源码构建或更新上游运行时需要）
scripts/build-runtime.sh

# 2. Swift 核心测试与检查
scripts/check.sh

# 3. 无签名 Release 门禁检查（确认运行包未打入、SHA-256 锁定一致）
xcodebuild -project ios/IUA.xcodeproj -scheme IUA -configuration Release \
  -destination 'generic/platform=iOS' -derivedDataPath .cache/build CODE_SIGNING_ALLOWED=NO build
scripts/check-app.sh Release

# 4. 本地驱动与桥接回归（Go + Rust + Swift）
scripts/check-bridge.sh

# 5. 打包无签名侧载发布包（默认内置 dsh-runtime.js，输出 TapSeek-Full.ipa + dsh.js + SHA256SUMS.txt）
scripts/build-ipa.sh
```

本地模拟器调试可运行 `python3 scripts/serve-runtime.py` 后用 Xcode 启动 Debug 构建（或执行 `scripts/test-simulator.sh <模拟器的UDID>`）。

更多技术文档：
- [贡献指南](CONTRIBUTING.md) · [安全策略](SECURITY.md) · [第三方开源致谢](THIRD_PARTY_NOTICES.md)
- [运行包生成器](Harness/build.mjs) 与 [Swift 宿主](Sources/DSHBridge)（源码仓库不收录 DSH 上游源码）
- [运行时移植说明](docs/runtime.md) · [手机动作协议对照](docs/computer-use.md) · [TapSeek 键盘说明](docs/keyboard.md)

## Limitations（已知限制）

- **系统版本实测范围**：工程部署目标为 iOS 17.0（高版本 API 已做 `#available` 降级），同机控屏的 Apple RemotePairing 协议最低要求 **iOS 17.4+**；但本项目目前**仅在 iOS 27 真机上完成过完整实测**，iOS 17.4–26 的真机兼容性（尤其是 `DevicesApp` 无障碍树与 UI 细节）尚未验证，欢迎社区实测反馈。
- **同机屏幕控制当前需要 Wi-Fi 接口在线**：受 iOS 系统 `remotepairingdeviced` 网络策略限制，在**纯蜂窝网络（4G/5G 且未连接 Wi-Fi，包括仅开启个人热点）**环境下，即使本机环回通道已连通，系统也会在 `pair_verify` 握手阶段断开连接（`device socket io failed`）。当前使用免 Mac 同机控屏时，设备需连接至任意 Wi-Fi 网络（日常对话、本地工具及 Apple 原生数据源授权在纯蜂窝网络下不受影响）。

## TODO

- [ ] 解决纯蜂窝网络（无 Wi-Fi 连接）环境下的同机屏幕控制限制——**目前我们正在着手解决这个问题**。

## 源码许可协议与致谢

TapSeek 采用 **[Creative Commons Attribution-NonCommercial-ShareAlike 4.0 International (CC BY-NC-SA 4.0)](LICENSE)** 许可协议公开源码：

- **允许**：在许可范围内进行个人学习、研究、使用、修改与非商业性质的分享分发；
- **必须**：分享原作品或改编作品时保留原作者署名，并按相同的 **CC BY-NC-SA 4.0**（或协议允许的后续/兼容版本）继续共享改编作品；
- **禁止商用**：未经版权方书面授权，禁止任何形式的商业使用、付费分发、商业 SaaS 托管或集成至闭源/商业产品中。

本项目用于个人设备开发与实验验证。运行包由 JavaScriptCore 解释执行，Apple 对解释型代码的用途与商店分发存在限制，当前不承诺通过 App Store 审核（参阅 [开发者协议](https://developer.apple.com/support/terms/apple-developer-program-license-agreement/) 与 [审核指南 2.5.2](https://developer.apple.com/app-store/review/guidelines/#software-requirements)）。

第三方依赖及其 MIT / Apache-2.0 协议声明见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)（致谢 DeepSeek Harness · Cordis · Cosmokit · Schemastery · zod · wireguard-go · gVisor · jkcoxson/idevice）。

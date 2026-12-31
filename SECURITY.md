# Security Policy

## Reporting a Vulnerability

如果你在 TapSeek 中发现了安全隐患（例如本地鉴权绕过、沙箱文件权限泄露、环回地址校验缺陷或越权控屏问题），**请勿直接提交公开 Issue**。

请通过 GitHub 仓库的 **Security → Advisories → Report a vulnerability** 私密通道提交报告，并尽可能附上：
- 影响范围与复现步骤；
- 涉及的代码位置或配置条件；
- 潜在安全影响评估。

我们会在确认问题后优先修复，并在发布修复版本后进行致谢。

## Architectural Security Boundaries

TapSeek 在设计上遵守以下核心安全边界：

1. **RemotePairing 凭据隔离**：
   - 导入的 `rp-pairing.plist` / `.rppairing` 经过严格结构校验与大小上限限制（≤ 64 KiB），仅以 `0600` 权限存储于 App 本机 Application Support 沙箱，并显式标记 `isExcludedFromBackup = true`（不参与 iCloud / iTunes 备份）。
2. **纯本机环回网络约束**：
   - App 层与 Rust 底层驱动均强制校验直连环回地址为本机 / RFC1918 私网 / 链路本地地址，拒绝任何公网 IP；内置 WireGuard Peer 仅绑定 `127.0.0.1`。
3. **纯 MCP Server 鉴权**：
   - 局域网 Streamable HTTP MCP 端点强制校验随机生成的 Bearer Token，不会无鉴权开放控屏能力。
4. **Apple 原生数据源最小权限**：
   - 日历、提醒事项、通讯录、照片、单次位置、步数等数据源默认全部关闭，须用户在「设置 → 数据源与权限」逐项手动开启并完成系统授权；不暴露系统剪贴板数据源。
5. **TapSeek Keyboard 隐私边界**：
   - `RequestsOpenAccess = true` 仅用于与主 App 在共享 App Group 容器（`group.site.izumedonabe.IUA.dev.shared`）内交换短暂的单次请求与回执：
     - `keyboard-ack.json`（`alive`/`ready`/`sent` 实时心跳与回执）仅在键盘可见期间存在，键盘隐藏时立即删除；
     - `keyboard-request.json` 有效期 12 秒，在发送完成、取消、关闭开关或宿主下次启动时清理；
     - `keyboard-status.json` 仅记录用于设置页展示的轻量级布尔与元数据（`hasFullAccess`、`verifiedAt`、`extensionBundleID`、`appGroupID`，24 小时自动过期，绝不含任何用户输入文本）。
   - 键盘扩展不发起任何网络请求、不读取系统剪贴板、不采集历史输入。
6. **运行包完整性锁定**：
   - DeepSeek Harness 运行包（`dsh-runtime.js` / `dsh.js`）在加载前强制校验与 `Info.plist` 内 `RuntimePin` 的 SHA-256 精确匹配，篡改文件会被拒绝执行。

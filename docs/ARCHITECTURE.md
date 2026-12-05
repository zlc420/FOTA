# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字快传，Phase 2 扩展图片/文件）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

整体架构面向 **Android / iOS / Windows / macOS** 四端统一设计，采用分层解耦：

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（当前）** | **Android + Windows** | **Protocol v2 AES-256-GCM 认证加密 + HKDF 密钥隔离**、局域网自动发现与直连、公网 WSS 云端中转、入站防重放与原子去重、安全凭据持久化、剪贴板文字快传 |
| **Phase 2** | **Android + Windows 增强** | 系统分享菜单接入、Windows 系统托盘与全局快捷键、**流式文件/图片分片传输（规划中）**、逐设备投递状态与端到端 ACK |
| **Phase 3** | **iOS + macOS 扩展** | 复用全部核心业务层，补充 iOS Share Extension / macOS 菜单栏常驻与 Bonjour mDNS 适配 |

## 2. 安全模型（Phase 1 基线）

- **密钥隔离（HKDF-SHA256）**：
  - `contentKey`：仅客户端持有，用于 **AES-256-GCM** 加密业务内容；
  - `relayRoomToken`：独立派生的中转准入凭据，绝不向服务端暴露 `pairKey`；
  - `deviceAuthToken`：由本机独立 `deviceSecret` 派生，中转服务端用其校验同 `deviceId` 的重连替换权限。
- **AEAD 与 AAD 绑定**：每条消息使用 12 字节 `Random.secure()` 随机 Nonce，并将 `(protocolVersion, roomId, senderId, recipientId, transferId, kind, sentAtMs)` 纳入 AAD 认证；彻底禁止明文降级。
- **入站防重放与原子去重**：LAN 与云端共用 `InboundTransferGuard`，校验协议版本、时间窗口（`±5 min`）与 AEAD 验签，在写入历史或剪贴板前做原子去重（去重保留期 `10 min` > 有效期）。
- **默认安全策略**：自动写入剪贴板默认关闭（由用户主动开启）；非回环云端中转强制使用 `wss://`；凭据与 `pairKey` 存储在系统安全存储（Android Keystore / Windows DPAPI）。

## 3. 智能双通道路由策略（两者结合）

1. **局域网直连（LAN Direct）**：同局域网优先直传，限制单次文本请求体上限（`1 MiB`），校验接收端 ACK。
2. **云端加密中转（Cloud Relay）**：跨网络或直连失败时按未送达设备定向回退；服务端基于 `github.com/coder/websocket`，采用连接后首帧鉴权、每客户端有界队列隔离慢连接、读写超时与速率限制。
3. **通道策略约束**：选择「仅云端」时自动停止 LAN 发现与本地监听；选择「仅局域网」时断开云端中转。

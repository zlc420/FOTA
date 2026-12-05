# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字快传，Phase 2 扩展图片/文件）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（当前）** | **Android + Windows** | **Protocol v2（256 位随机密钥 + Ed25519 双向设备身份 + AES-256-GCM 长度前缀 AAD）**、结构化 `fota2:` 配对邀请、持久元数据防重放、已认证 LAN ACK、WSS 握手防重定向、Go 持久准入与慢连接隔离、安全存储事务化提交 |
| **Phase 2（规划）** | **Android + Windows 增强** | 云端端到端应用层 ACK 与逐设备投递状态、流式文件/图片分片传输、Windows 托盘/快捷键、Android 分享菜单 |
| **Phase 3（规划）** | **iOS + macOS 扩展** | iOS Share Extension、macOS 菜单栏常驻与 Bonjour mDNS 适配 |

## 2. 配对信任边界与安全模型（Protocol v2）

1. **高熵配对与双向设备登记（`PairingInvite` + `TrustedPeer`）**：
   - 禁止用户手输低熵口令作为密钥；应用通过 `Random.secure()` 生成 256 位随机 `pairKey`、本机 `deviceSecret` 及 `Ed25519` 签名种子 `deviceSigningSeed`。
   - 两端通过导入彼此的 `fota2:` 结构化配对邀请码完成双向绑定，将对端 `(deviceId, Ed25519 publicKey, displayName)` 存入受信任设备表 `trustedPeers`。
   - 未在 `trustedPeers` 登记的设备即使获知 `roomId` 甚至组密钥，也无法通过接收端 Ed25519 验签；界面展示名一律取自已认证的 `TrustedPeer.displayName`。
2. **密钥隔离与无歧义 AAD**：
   - 通过 `HKDF-SHA256` 从 256 位 `pairKey` / `deviceSecret` 分别派生 `contentKey`、`relayRoomToken`、`deviceAuthToken`。
   - 所有 AAD 与 Ed25519 签名原文均使用带类型标签的 4 字节大端长度前缀编码（`encodeLengthPrefixed`），彻底消除字段拼接歧义。
3. **持久防重放与代际隔离（`InboundTransferGuard` + `PrefsReplayStore`）**：
   - 去重键按 `roomId | keyEpoch | senderId | transferId` 分区持久化，仅保存 `expiresAtMs` 时间戳（**零明文落盘**），容量上限 `512` 条并自动清理过期项。
   - 跨通道并发接收通过串行锁原子判重落盘后再触发历史/剪贴板副作用；提交前复核 `_pairingGeneration` 与当前通道策略，拦截切换期间的在途旧消息。
   - 普通设置变更不清空去重表，进程重启后仍在时间窗内的旧消息依然被拒绝。
4. **一致快照安全存储与 Android 备份保护（`SecureSettingsStore`）**：
   - 严格区分「首次安装未初始化」、「安全存储读取异常（如锁屏/Keystore 报错，绝不静默覆盖原密钥）」与「备份恢复导致的凭据缺失（需用户显式确认重置）」。
   - 保存时先写入并回读校验 `FlutterSecureStorage`，再提交 `SharedPreferences`；任一步骤失败自动回滚并保留内存与磁盘旧状态。
   - Android 主 Manifest 设置 `android:allowBackup="false"` 并配套 `@xml/backup_rules` 与 `@xml/data_extraction_rules` 排除偏好与安全存储文件。

## 3. 网络与中转可靠性

- **LAN 直传与已认证 ACK**：入站 HTTP 限制并发数（`8`）、单请求读取超时（`5s`）与请求体上限（`1 MiB`）；接收端用本机 Ed25519 私钥对 ACK 签名，发送端在单一端到端截止时间（`5s`）与 `4 KiB` 响应上限内验签通过后才标记 LAN 已送达。
- **云端 WSS 与 Go 中转服务**：
  - 客户端校验 `wss://`（禁止 userinfo/query/fragment），握手显式禁用 HTTP 重定向（`followRedirects = false`），限制单帧 `1 MiB`，并强制绑定中转外层 `fromDeviceId` 与内层 `senderId`。
  - 服务端将**房间与成员准入表（`RoomRecord` / `MemberRecord`，支持 `STATE_FILE` 原子持久化、设备撤销与令牌轮换）**与**在线会话表（`RoomSession`）**解耦：房间空置或服务重启不丢失身份绑定；升级前限制待认证并发与速率，保留默认 `Origin` 校验；慢连接满队列/超字节预算时仅异步触发取消，由连接自身生命周期非阻塞清理。
  - **确认语义说明**：Phase 1 中 LAN 直传基于已认证 HTTP ACK 确认对端接收（「已送达」）；云端中转发送代表已加密提交至中转队列（「云端已提交」），端到端云端回执将在 Phase 2 引入。

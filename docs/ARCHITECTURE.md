# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字快传，Phase 2 扩展图片/文件）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（当前）** | **Android + Windows** | **Protocol v2（256 位随机密钥 + Ed25519 双向设备身份 + AES-256-GCM 长度前缀 AAD）**、结构化 `fota2:` 配对邀请、持久元数据防重放（`4096` 上限）、已认证 LAN ACK 与云端端到端签名 ACK（`FOTA-CLOUD-ACK-v2`）、逐设备投递状态机与跨通道幂等回退、抖动指数退避重连与前台生命周期恢复、多网卡定向广播 + Android `MulticastLock` + 系统分享菜单（`ACTION_SEND`）、Go 持久准入与慢连接隔离 |
| **Phase 2（规划）** | **Android + Windows 增强** | 流式文件/图片分片加密传输、Windows 系统托盘常驻与全局快捷键 |
| **Phase 3（规划）** | **iOS + macOS 扩展** | iOS Share Extension、macOS 菜单栏常驻与 Bonjour mDNS 适配 |

## 2. 配对信任边界与安全模型（Protocol v2）

1. **高熵配对与双向设备登记（`PairingInvite` + `TrustedPeer`）**：
   - 禁止用户手输低熵口令作为密钥；应用通过 `Random.secure()` 生成 256 位随机 `pairKey`、本机 `deviceSecret` 及 `Ed25519` 签名种子 `deviceSigningSeed`。
   - 两端通过导入彼此的 `fota2:` 结构化配对邀请码完成双向绑定，将对端 `(deviceId, Ed25519 publicKey, displayName)` 存入受信任设备表 `trustedPeers`。
   - 未在 `trustedPeers` 登记的设备即使获知 `roomId` 甚至组密钥，也无法通过接收端 Ed25519 验签；界面展示名一律取自已认证的 `TrustedPeer.displayName`。
2. **密钥隔离与无歧义 AAD**：
   - 通过 `HKDF-SHA256` 从 256 位 `pairKey` / `deviceSecret` 分别派生 `contentKey`、`relayRoomToken`、`deviceAuthToken`。
   - 所有 AAD 与 Ed25519 签名原文均使用带类型标签的 4 字节大端长度前缀编码（`encodeLengthPrefixed`），并对 LAN 回执（`FOTA-LAN-ACK-v2`）与云端回执（`FOTA-CLOUD-ACK-v2`）实行严格域隔离。
3. **持久防重放与代际隔离（`InboundTransferGuard` + `PrefsReplayStore`）**：
   - 去重键按 `roomId | keyEpoch | senderId | transferId` 分区持久化，仅保存 `expiresAtMs` 时间戳（**零明文落盘**），活跃容量上限 `4096` 条，容量耗尽时拒绝新消息而绝不驱逐未过期记录。
   - 跨通道并发接收通过串行锁原子判重落盘后再触发历史/剪贴板副作用；提交前后均复核 `_pairingGeneration` 与当前通道策略，拦截切换期间的在途旧消息。
   - 同一消息在 LAN 直传超时回退至云端中转或云端重试时复用同一 `transferId`，接收端自动返回已签名的 `duplicate` ACK，实现**跨通道精确一次投递**。
4. **一致快照安全存储与 Android 备份保护（`SecureSettingsStore`）**：
   - 单锁串行化读写事务，严格区分「首次安装未初始化」、「安全存储读取异常（冻结普通保存，绝不静默覆盖原密钥）」与「备份恢复/旧版不兼容导致的凭据缺失（保留原设置，需用户显式确认重置）」。
   - 保存时将非敏感配置打包为单键原子 JSON 快照（`fota.v2.settingsSnapshot`），与 `FlutterSecureStorage` 回读校验联动回滚。
   - Android 主 Manifest 设置 `android:allowBackup="false"` 并配套 `@xml/backup_rules` 与 `@xml/data_extraction_rules` 排除偏好与安全存储文件。

## 3. 网络、中转与系统级可靠性（P1 已闭环）

- **多网卡局域网发现与 Android `MulticastLock`**：枚举所有可用 IPv4 网卡绑定独立发送套接字并发送接口广播与 `/24` 定向广播，规避 Windows WSL2/Hyper-V/VPN 虚拟网卡干扰；Android 通过原生 `PlatformBridge` 管理 `WifiManager.MulticastLock` 生命周期。
- **逐设备投递状态机（`DeliveryStatus`）**：每台目标设备独立追踪 `待发送 (pending) -> 云端已提交 (submitted) -> 对端已接收 (delivered) / 发送失败 (failed)`；仅在目标设备全部完成加密签名确认（`failedCount == 0`）后才清空发送输入框，避免部分失败导致文本丢失。
- **云端 WSS 端到端 ACK、指数退避与生命周期恢复**：
  - 客户端强制公网 `wss://` 并禁用握手重定向；云端投递等待对端 Ed25519 签名的 `FOTA-CLOUD-ACK-v2` 回执并支持超时幂等重发。
  - 断线重连采用带 `±20%` 抖动的 `1s..60s` 指数退避，仅在鉴权成功后清零计数；`FotaApp` 监听 `AppLifecycleState.resumed`，回到前台时立即唤醒离线通道且不打断在途握手。
- **Android 系统分享菜单安全接入（`Intent.ACTION_SEND`）**：支持从任意 Android 应用选中文本一键分享至 FOTA，原生与 Dart 层执行单次原子消费与 UTF-16 代理对安全截断（上限 `65536` 字符），自动切回首页填入输入框供用户确认发送（杜绝第三方恶意 Intent 静默外发）。

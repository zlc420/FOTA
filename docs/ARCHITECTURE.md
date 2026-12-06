# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字快传，Phase 2 扩展图片/文件）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（已完成）** | **Android + Windows** | **Protocol v2（256 位随机密钥 + Ed25519 双向设备身份 + AES-256-GCM 长度前缀 AAD）**、结构化 `fota2:` 配对邀请、持久元数据防重放（`4096` 上限）、已认证 LAN/Cloud 端到端签名 ACK、逐设备投递状态机与跨通道幂等回退、抖动指数退避重连与前台恢复、多网卡定向广播 + Android `MulticastLock` + 文本分享菜单、Go 持久准入与慢连接隔离 |
| **Phase 2（当前）** | **Android + Windows 增强** | **流式分片端到端加密图片/文件传输（`256 KiB` 分片 / `20 MiB` 上限 + 整文件 SHA-256 校验 + LAN→Cloud 断点无缝续传 + 排他不覆盖落盘）**、Android 图片/文件分享防混淆代理（UID + 路径校验）与文档选择器、**Windows 原生系统托盘常驻（`Shell_NotifyIconW`）+ 关闭最小化到托盘 + 全局剪贴板快传快捷键（`Ctrl+Alt+S`）** |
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
- **Android 系统分享菜单安全接入（`Intent.ACTION_SEND`）**：支持从任意 Android 应用选中文本或图片/文件分享至 FOTA；针对 `EXTRA_STREAM` 执行内核级 `Os.fstat(fd).st_uid != Process.myUid()` 与规范路径校验阻断混淆代理（Confused Deputy）私有数据窃取，并在后台单线程流式限额拷贝后交由首页展示确认发送。

## 4. 流式加密文件传输与 Windows 桌面端集成（Phase 2）

- **流式分片加密与跨通道续传（`InboundFileCoordinator` + `PreparedOutboundFile`）**：
  - 使用独立 HKDF 子密钥 `fota-v2-file-chunk-key` 对每片 `256 KiB` 数据做 AES-256-GCM 封装与 Ed25519 签名，绑定整文件 `fileSha256`、`totalBytes`、`totalChunks` 与 `chunkIndex`。
  - 接收端在 `.staging/*.part` 限额暂存（最多 `4` 并发会话，`3 min` 超时自动清扫），全部收齐并通过流式 SHA-256 校验后，以 `O_EXCL` / `CREATE_NEW` 排他创建目标文件（重名自动追加 `(1)` 后缀，绝不覆盖现有文件），落盘成功后再提交防重放记录。
  - 若 LAN 直传在途中某分片中断，`TransferRouter` 复用同一 `transferId` 自动切至云端中转，接收端识别已落盘前缀分片并无缝续传剩余分片。
  - **已收文件安全导出与定位**：Android 端默认落盘于免备份沙盒 `noBackupFilesDir/received_files`，并在历史记录页提供一键 SAF 另存为导出（`ACTION_CREATE_DOCUMENT`，严格校验源文件规范路径与目标 `ContentProvider` UID）；Windows 端默认落盘于 `Downloads\FOTA` 并支持一键调用 `SHOpenFolderAndSelectItems` 在资源管理器中高亮定位。
- **Windows 原生系统托盘与全局热键（`flutter_window.cpp`）**：
  - 基于原生 Win32 `Shell_NotifyIconW`（监听 `TaskbarCreated` 自动重建图标）提供托盘菜单（「打开主界面」、「一键发送剪贴板」、「退出 FOTA」），支持拦截 `WM_CLOSE` 最小化到托盘且不影响系统关机注销（`WM_QUERYENDSESSION`）。
  - 基于 `RegisterHotKey` 按用户配置注册 `Ctrl+Alt+S` 全局快捷键，后台一键加密发送当前剪贴板文本。

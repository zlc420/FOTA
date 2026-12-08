# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字快传，Phase 2 扩展图片/文件）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（当前）** | **Android + Windows** | **Protocol v2（256 位随机密钥 + Ed25519 双向设备身份 + AES-256-GCM 长度前缀 AAD）**、结构化 `fota2:` 配对邀请、持久元数据防重放（`4096` 上限）、已认证 LAN ACK 与云端端到端签名 ACK（`FOTA-CLOUD-ACK-v2`）、逐设备投递状态机与跨通道幂等回退、抖动指数退避重连与前台生命周期恢复、多网卡定向广播 + Android `MulticastLock` + 系统分享菜单（`ACTION_SEND`）、Go 持久准入与慢连接隔离 |
| **Phase 2（规划）** | **Android + Windows 增强** | 流式文件/图片分片加密传输与断点续传、Go 云端加密离线暂存队列（Offline Inbox，离线密文暂存 + 上线按序拉取防剪贴板风暴）、接收端文件/图片可选直入系统剪贴板（`CF_HDROP` + 本地缓存兜底与过期清理）、Android 零权限秒传触达（`TileService` + 无动画全透明瞬时聚焦 Activity 读取剪贴板秒发、`ACTION_PROCESS_TEXT` 选中文本菜单直发）与桌面端验证码 60s 自动清理、Windows 系统托盘常驻与全局快捷键 |
| **Phase 3（规划）** | **iOS + macOS 扩展** | iOS Share Extension + 快捷指令、发送端可选 `HEIC → JPG` 保 EXIF 元数据兼容转换、macOS 菜单栏常驻（`NSPasteboard` 文件引用写入）与 Bonjour mDNS 适配 |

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

- **多网卡局域网发现、代理绕行与移动端后台呼吸式省电**：
  - 枚举所有可用 IPv4 网卡绑定独立发送套接字并发送接口广播与 `/24` 定向广播，规避 Windows WSL2/Hyper-V/VPN 虚拟网卡干扰；局域网 HTTP 直传客户端强制 `findProxy = DIRECT`，防止本机系统 HTTP 代理截胡内网流量。
  - Android 通过原生 `PlatformBridge` 管理 `WifiManager.MulticastLock` 生命周期；移动端进入 `AppLifecycleState.paused` 后台且无在途收发任务满宽限期（`5s`）后，自动停止 `5s` 周期广播定时器并释放 `MulticastLock`（桌面端保持后台可发现性），回到 `resumed` 时立即重获锁并恢复发现，消除手机息屏待机掉电。
- **逐设备投递状态机（`DeliveryStatus`）**：每台目标设备独立追踪 `待发送 (pending) -> 云端已提交 (submitted) -> 对端已接收 (delivered) / 发送失败 (failed)`；仅在目标设备全部完成加密签名确认（`failedCount == 0`）后才清空发送输入框，避免部分失败导致文本丢失。
- **云端 WSS 端到端 ACK、指数退避与生命周期恢复**：
  - 客户端强制公网 `wss://` 并禁用握手重定向；云端投递等待对端 Ed25519 签名的 `FOTA-CLOUD-ACK-v2` 回执并支持超时幂等重发。
  - 断线重连采用带 `±20%` 抖动的 `1s..60s` 指数退避，仅在鉴权成功后清零计数；`FotaApp` 监听 `AppLifecycleState.resumed`，回到前台时立即唤醒离线通道且不打断在途握手。
- **Android 系统分享菜单安全接入（`Intent.ACTION_SEND`）**：支持从任意 Android 应用选中文本一键分享至 FOTA，原生与 Dart 层执行单次原子消费与 UTF-16 代理对安全截断（上限 `65536` 字符），自动切回首页填入输入框供用户确认发送（杜绝第三方恶意 Intent 静默外发）。

## 4. Phase 2 规划能力的安全、功耗与资源红线（设计基线）

为确保 Phase 2 新增能力不削弱 Phase 1 已闭环的安全不变量，且彻底规避全网同类工具的高频卸载痛点（详见 [RESEARCH-TOP-COMPLAINTS.md](./RESEARCH-TOP-COMPLAINTS.md)），后续协议与客户端实现须遵守以下红线：

1. **加密离线暂存队列（Offline Inbox）与实时防重放隔离**：
   - 保持实时通道（LAN / 在线 WSS）原有的 `±5 min` 时间窗与 `10 min` 防重放窗口不变，绝不因支持离线暂存而放宽实时通道重放窗口。
   - 离线消息采用独立帧语义（如 `inbox_enqueue` / `inbox_pull`），服务端仅按配额（条数 + 密文总字节预算）与 TTL（如 `24h~72h`）暂存密文及外层已认证 `fromDeviceId`；设备撤销（`revoke`）或房间令牌轮换（`rotate_token`）时同步清理或拒绝拉取失效成员队列。
   - 接收端拉取离线队列时，须校验证书/成员未撤销、匹配当前 `keyEpoch`，并使用与离线 TTL 对齐的独立游标/去重索引；批量拉取多条积压消息时仅允许最新一条（或仅收件箱归档）更新剪贴板，防止启动时连环覆盖用户当前剪贴板。
2. **接收文件/图片可选直入剪贴板（Opt-in）与路径隔离**：
   - 延续 `autoCopy` **默认关闭（用户显式开启）** 的安全基线。
   - 入站文件名严格剥离目录分隔符、控制字符与保留设备名，强制落盘于应用受控的专用缓存子目录后，再以文件引用列表（Windows `CF_HDROP` / macOS `NSPasteboard` fileURL）写入剪贴板，并提供明确的缓存配额与到期清理策略。
3. **Android 零权限快传入口的调用方信任区分**：
   - **下拉快捷磁贴（`TileService`）**：受系统 `BIND_QUICK_SETTINGS_TILE` 权限保护，仅系统 SystemUI 可触发；其拉起的无动画全透明聚焦 `Activity` 须设为 `android:exported="false"`（通过内部签名 `PendingIntent` 启动），确保第三方恶意应用无法伪造调用实现静默外发剪贴板。
   - **选中文本菜单（`ACTION_PROCESS_TEXT`）**：因需对第三方应用暴露 `android:exported="true"`，不得直接静默外发，须延续 `ACTION_SEND` 的安全模型——弹出轻量级单次确认浮层或带入发送页由用户一键确认后再发出。
   - **维持零敏感权限基线**：不申请 `READ_SMS`、`RECEIVE_SMS` 或 `BIND_NOTIFICATION_LISTENER_SERVICE`；桌面端针对验证码类短文本的「60s 自动清理/还原剪贴板」仅在剪贴板当前内容仍等于 FOTA 写入值时执行清理，避免误删用户后续新复制的内容。
4. **功耗、内存、磁盘与系统唤醒锁工程红线**：
   - **恒定有界流式内存**：大文件/长剪贴板严禁整包读入内存，须采用固定分片（如 `512 KiB`）有界流式背压与独立 Worker Isolate 加解密；多文件传输 UI 进度刷新节流至 `<= 10Hz`（目录级聚合渲染），杜绝内存飙升与多碎文件 UI 假死。
   - **零双倍空间与孤儿分片自清理**：同分区接收采用目标目录 `.fota.part` 原地流式写入，整文件哈希校验通过后原子 `rename` 转正（避免沙盒二次拷贝导致双倍磁盘占用及中断残留坏文件）；启动与异常终态自动回收过期 `.fota.part`，并在设置页暴露缓存大小与保留密钥的一键清理入口。
   - **唤醒锁最小权限与终态释放**：活跃传输期间仅允许持有系统/网络计算级唤醒锁（`Partial WakeLock` / 系统空闲阻止），**严禁申请阻止显示器息屏与系统自动锁屏的 `Display` 唤醒锁**，且必须在传输流 `finally` 终态（完成/失败/取消/僵死超时）无条件立即释放；Android 日常待机保持零常驻前台通知，桌面托盘隐藏时冻结全部动画 Ticker（空闲 CPU `~0%`）。


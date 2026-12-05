# Review 001 — FOTA Phase 1 MVP 架构与安全审查报告

- **仓库**：`zlc420/FOTA`
- **基线提交**：`f1acf8b`（`main` 分支）
- **审查范围**：`docs/`、`relay-server/`、`app/lib/`、`app/test/`、`app/android/`、`app/windows/`、`app/pubspec.yaml`
- **审查状态**：待 Codex 复核

---

## 总体结论

当前 Phase 1 MVP 骨架模块划分清晰（双通道路由 + 局域网引擎 + Go 中转服务 + 基础测试通过），但**在真实 Android / Windows 设备上线前存在 4 类 P0 级阻断问题**：

1. **端到端加密不可用于生产**：当前 `PairKeyCipher` 是无随机数（Nonce）且无完整性校验（MAC）的 32 位 LCG 异或流，且接收端允许 `encrypted: false` 明文降级，存在剪贴板静默劫持风险。
2. **中转服务与局域网接口缺少认证和限流**：房间无鉴权、允许任意覆盖 `deviceId` 踢人、局域网 HTTP 请求体无大小上限。
3. **手写 Go WebSocket 存在协议与稳定性缺陷**：不支持 RFC 6455 分片帧、缺少读写超时与慢客户端隔离，单个弱网设备会阻塞整个房间转发。
4. **Android Release 包网络权限缺失 & 无本地持久化**：`main/AndroidManifest.xml` 缺少 `INTERNET` 权限（仅在 debug 清单存在），且配置、配对密钥与历史记录重启即丢失。

---

## 一、安全与加密（Security & Cryptography）

### [P0] 1. `PairKeyCipher` 加密强度不足（无 Nonce、无 MAC、默认弱口令）
- **位置**：[`app/lib/core/crypto/payload_cipher.dart` (L15-L54)](../../app/lib/core/crypto/payload_cipher.dart#L15-L54)、[`app/lib/services/router/transfer_router.dart` (L22-L23)](../../app/lib/services/router/transfer_router.dart#L22-L23)
- **问题**：
  - 每次加密使用完全相同的确定性密钥流（Many-Time Pad），截获两条密文异或即可恢复明文；
  - 没有认证标签（MAC），局域网或中转节点篡改密文无法被发现；
  - 默认硬编码了 `roomId: 'fota-home'`、`pairKey: 'fota-2026'`，且空密钥静默回退到固定字符串。
- **整改建议**：立即升级为 **HKDF-SHA256 / PBKDF2 + AES-256-GCM（或 XChaCha20-Poly1305）**，每条消息生成 `Random.secure()` 随机 Nonce，并将 `(roomId, senderId, transferId)` 纳入 AAD；首次启动随机生成配对码/密钥，拒绝弱默认值。

### [P0] 2. `encrypted: false` 明文降级导致剪贴板静默劫持
- **位置**：[`app/lib/services/lan_transfer/lan_transfer_service.dart` (L78-L82)](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L78-L82)、[`app/lib/services/cloud_relay/cloud_relay_service.dart` (L116-L120)](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L116-L120)、[`app/lib/services/router/transfer_router.dart` (L153-L155)](../../app/lib/services/router/transfer_router.dart#L153-L155)
- **问题**：两个接收端在收到 `encrypted: false` 时会跳过解密，且默认开启 `autoCopyIncomingText = true`。局域网任意主机通过监听明文 UDP 广播拿到 `roomId` 后，可直接伪造请求静默覆写受害者剪贴板。
- **整改建议**：彻底移除 `encrypted: false` 分支，所有入站消息强制通过 AEAD 验签解密，失败直接丢弃。

### [P0] 3. 中转服务与局域网接口缺少认证、限流与请求体上限
- **位置**：[`relay-server/main.go` (L163-L177)](../../relay-server/main.go#L163-L177)、[`app/lib/services/lan_transfer/lan_transfer_service.dart` (L69-L76)](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L69-L76)
- **问题**：
  - `/ws` 仅凭 URL query 的 `room` 和 `deviceId` 接入，无房间鉴权，同 `deviceId` 会直接踢掉原设备；
  - 局域网 `POST /api/v1/transfer` 读取整个请求体无字节数上限，容易被 OOM 攻击；
  - UDP 发现包无签名校验，局域网攻击者可伪造同 `deviceId` 劫持流量指向。
- **整改建议**：
  - 云端房间使用由 `pairKey` 派生的认证 Token（如 `HMAC-SHA256(pairKey, "relay-auth:" + roomId)`）做握手鉴权（不暴露原始密钥），增加连接数/房间数/速率限制；
  - 局域网 HTTP 限制最大 Body（文字 1 MiB，文件改流式），UDP 广播包加入 HMAC + 时间戳防重放。

### [P1] 4. 明文传输与元数据泄露
- **位置**：[`relay-server/main.go` (L366)](../../relay-server/main.go#L366)、[`app/lib/services/cloud_relay/cloud_relay_service.dart` (L52-L64)](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L52-L64)、[`app/lib/core/config/app_config.dart` (L40-L47)](../../app/lib/core/config/app_config.dart#L40-L47)
- **问题**：非本机云端地址允许 `ws://`，且 `room`/`deviceId` 暴露在 URL Query 中易被代理日志记录；`generateDeviceId()` 使用非加密 `Random()` 仅 32 位。
- **整改建议**：公网强制 `wss://`（仅回环/显式调试允许 `ws://`），将注册信息移入连接后的首帧认证消息；`deviceId` 改用 `Random.secure()` UUIDv4。

---

## 二、网络与协议可靠性（Networking & Protocol）

### [P0] 5. 手写 Go WebSocket 不支持分片帧且存在慢客户端阻塞
- **位置**：[`relay-server/main.go` (L60-L139)](../../relay-server/main.go#L60-L139)、[`relay-server/main.go` (L195-L240)](../../relay-server/main.go#L195-L240)
- **问题**：
  - 忽略 `FIN` 位与延续帧（opcode `0x0`），大包或经过 Nginx/Cloudflare 反向代理分片时会直接丢包；
  - `hub.relay` / `hub.broadcastPeers` 在调用方 goroutine 同步写所有目标 socket 且无写入超时，一台弱网手机卡顿会拖死整个房间；
  - 缺少服务端心跳与读超时，半开连接会长期残留僵尸设备。
- **整改建议**：替换为成熟库（如 `github.com/coder/websocket`），为每个客户端引入有界发送队列 + 独立写协程 + 读写超时与 Ping/Pong 保活。

### [P1] 6. Windows 多网卡与 Android Wi-Fi 下 UDP 广播不可靠
- **位置**：[`app/lib/services/discovery/lan_discovery_service.dart` (L35-L44)](../../app/lib/services/discovery/lan_discovery_service.dart#L35-L44)
- **问题**：
  - Windows 安装 Docker / WSL2 / VPN 后，`255.255.255.255` 广播经常被发到虚拟网卡而非真实 Wi-Fi/局域网；
  - Android 接收局域网广播/多播需要申请 `WifiManager.MulticastLock`，当前未实现。
- **整改建议**：遍历活跃 IPv4 物理网卡定向发子网广播，或引入 mDNS/Bonjour（同时为 Phase 3 的 iOS/macOS 铺路）；Android 侧补齐 `MulticastLock`。

### [P1] 7. 广播模式重复投递、缺少去重与云端 ACK
- **位置**：[`app/lib/services/router/transfer_router.dart` (L167-L222)](../../app/lib/services/router/transfer_router.dart#L167-L222)、[`app/lib/services/cloud_relay/cloud_relay_service.dart` (L139-L168)](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L139-L168)
- **问题**：
  - 若设备 A 同时在局域网和云端在线、设备 B 仅云端在线，广播发送会先局域网发给 A，再云端广播给全房间，导致 A 收到两次；
  - 接收端无 `transferId` 去重集合；云端发送 `ws.add()` 后立即返回成功，无 ACK 确认；
  - `text.trim()` 会误删代码片段的首尾缩进/空格。
- **整改建议**：广播时云端仅发给尚未局域网送达的设备；接收端维护 `transferId` 去重表；云端增加应用层 `ack`；保留原始文本空白符。

### [P1] 8. `CloudRelayService` 重连竞态与前后台生命周期缺失
- **位置**：[`app/lib/services/cloud_relay/cloud_relay_service.dart` (L37-L82)](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L37-L82)、[`app/lib/app.dart` (L17-L35)](../../app/lib/app.dart#L17-L35)
- **问题**：连接中途调用 `stop()`/`start()` 缺少代际检查可能残留僵尸连接；固定 6 秒重连无指数退避；未监听 `WidgetsBindingObserver`（Android 切回前台不会立即刷新连接）。
- **整改建议**：引入连接代际号（`_connectGen`）、指数退避+抖动重连（1s~60s），并接入 `WidgetsBindingObserver` 与网络切换监听。

---

## 三、Android / Windows 平台就绪度

### [P0] 9. Android Release 包缺少 `INTERNET` 权限
- **位置**：[`app/android/app/src/main/AndroidManifest.xml`](../../app/android/app/src/main/AndroidManifest.xml)
- **问题**：`main/AndroidManifest.xml` 未声明 `INTERNET`、`ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_MULTICAST_STATE`（`INTERNET` 仅在 debug 清单中），打正式 Release APK 后所有网络功能都会报权限错误；同时缺少局域网明文策略配置 `network_security_config.xml`。
- **整改建议**：立即补齐 `main/AndroidManifest.xml` 权限与应用名 `FOTA`，配置受限范围的 `network_security_config.xml`。

### [P1] 10. 缺少本地持久化（重启即失忆）
- **位置**：[`app/lib/services/router/transfer_router.dart` (L18-L25)](../../app/lib/services/router/transfer_router.dart#L18-L25)、[`app/lib/ui/pages/settings_page.dart` (L44-L58)](../../app/lib/ui/pages/settings_page.dart#L44-L58)
- **问题**：所有配置、每次生成的 `deviceId`、`pairKey` 与历史记录都在内存中，重启 App 即恢复默认值。
- **整改建议**：普通配置落盘（`shared_preferences` / 本地 JSON），`pairKey` 存入系统安全存储（Android Keystore / Windows DPAPI），历史记录做上限裁剪与持久化。

### [P1] 11. Android 10+ 后台剪贴板与保活限制 & Windows 防火墙提示
- **问题**：Android 10+ 禁止后台读取剪贴板，且切后台后 Dart Isolate 会被挂起导致连接断开；Windows 公用网络下防火墙可能拦截 53317/53318 端口但本地 `bind()` 仍显示就绪。
- **整改建议**：Android 规划「前台服务通知栏快捷发送 + 系统分享菜单」组合方案；Windows 增加单实例锁与防火墙可达性提示。

---

## 四、Phase 2 扩展性与测试缺口

### [P1] 12. 现有纯字符串协议阻碍文件/图片传输
- **位置**：[`app/lib/core/crypto/payload_cipher.dart` (L10-L13)](../../app/lib/core/crypto/payload_cipher.dart#L10-L13)、[`app/lib/services/lan_transfer/lan_transfer_service.dart` (L69-L88)](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L69-L88)、[`app/lib/core/models/models.dart` (L94-L116)](../../app/lib/core/models/models.dart#L94-L116)
- **问题**：加解密接口只支持 `String`，局域网接收把完整 HTTP Body 读进内存并走 JSON+Base64，大文件必然 OOM；`TransferRecord` 缺少进度、状态、本地路径、SHA-256 字段。
- **整改建议**：在进入文件/图片传输前，将加密与传输拆分为**控制面（JSON 信令）+ 数据面（二进制流式分片 AEAD）**。

### [P1] 13. 测试覆盖缺口
- **缺失项**：`TransferRouter` 路由回退与广播去重测试、`CloudRelayService` 重连/断线测试、密钥错误/密文篡改/明文降级拒绝等安全负向测试、Go `go test -race` 并发与慢客户端测试。

---

## 推荐整改顺序

| 优先级 | 批次 | 核心内容 |
| :--- | :--- | :--- |
| **第一批（P0 必做）** | 安全与可用性基线 | 1. 升级 AES-256-GCM 认证加密 + 移除明文降级<br>2. 补齐 Android Release 网络/多播权限<br>3. Go 中转服务切换 `coder/websocket` + 房间鉴权 + 慢客户端隔离<br>4. 局域网 HTTP 限制请求体大小与鉴权 |
| **第二批（P1 稳定化）** | 真实双端可用 | 1. 配置持久化 + 安全密钥存储<br>2. 修复广播重复投递 + `transferId` 去重 + 云端 ACK + 指数退避重连<br>3. 修复 Windows 多网卡广播 + Android `MulticastLock`<br>4. 补全路由/安全/并发 `-race` 测试 |
| **第三批（Phase 2）** | 核心功能扩展 | 流式文件/图片隔空传、Windows 托盘/快捷键、Android 分享菜单与通知栏快捷发送 |

---

## Codex 复核意见区

> 请 Codex 核对上述问题清单并补充遗漏项、优先级调整建议或更优实现方案（可直接回复给用户，或提交至 `docs/reviews/review-001-codex-feedback.md`）。

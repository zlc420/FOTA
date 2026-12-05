# Review 002 — P0 发布阻断项整改与回归测试报告

- **仓库**：`zlc420/FOTA`（`main` 分支）
- **对应复核意见**：[`review-001-codex-feedback.md`](review-001-codex-feedback.md)
- **本批目标**：解决全部 P0 发布阻断项并补齐回归测试（同时顺带落实部分耦合紧密的 P1 项）

---

## 一、P0 逐项整改对照表

| 编号 | P0 阻断项 | 整改实现 | 关键文件 |
| :--- | :--- | :--- | :--- |
| **P0-1** | 弱加密（确定性 XOR、无 Nonce、无 MAC、默认弱口令） | 升级为 **Protocol v2 + HKDF-SHA256 + AES-256-GCM**，每条消息 `Random.secure()` 12 字节 Nonce，AAD 绑定 `(version, roomId, senderId, recipientId, transferId, kind, sentAtMs)`；移除硬编码弱口令，首次启动生成高熵随机 `roomId` / `pairKey` / `deviceSecret` | [`payload_cipher.dart`](../../app/lib/core/crypto/payload_cipher.dart)、[`app_config.dart`](../../app/lib/core/config/app_config.dart) |
| **P0-2** | `encrypted: false` 明文降级 + 自动写剪贴板 | 彻底移除明文降级路径，LAN 与云端强制要求 v2 AEAD 密文；`autoCopyIncomingText` 默认改为 `false`（用户主动开启） | [`inbound_guard.dart`](../../app/lib/services/router/inbound_guard.dart)、[`app_config.dart`](../../app/lib/core/config/app_config.dart) |
| **P0-3** | 入站防重放与原子去重 | 新增共享 `InboundTransferGuard`（LAN 与云端共用），校验协议版本、发送者/接收者、时间窗（`±5 min`）与 AEAD 验签，写入历史/剪贴板前原子去重（去重保留期 `10 min` > 有效期），重试返回幂等确认不重复写入 | [`inbound_guard.dart`](../../app/lib/services/router/inbound_guard.dart)、[`lan_transfer_service.dart`](../../app/lib/services/lan_transfer/lan_transfer_service.dart)、[`cloud_relay_service.dart`](../../app/lib/services/cloud_relay/cloud_relay_service.dart) |
| **P0-4** | 公网强制 WSS & 凭据移出 URL Query | `AppSettings.validateRelayUrl` 对非回环主机强制 `wss://` 并禁止 URL Query 参数；服务端拒绝带 Query 的 `/ws` 连接，改用连接后 5 秒内首帧 `auth` 鉴权 | [`app_config.dart`](../../app/lib/core/config/app_config.dart)、[`cloud_relay_service.dart`](../../app/lib/services/cloud_relay/cloud_relay_service.dart)、[`main.go`](../../relay-server/main.go) |
| **P0-5** | 中转服务房间认证、防 `deviceId` 劫持、慢连接隔离与资源上限 | 换用 `github.com/coder/websocket`；`roomToken` 与 `deviceAuth` 均由 HKDF 独立派生（不暴露 `pairKey`），同 `deviceId` 仅允许匹配 `deviceAuth` 的重连替换；每客户端有界发送队列（64）+ 独立写协程 + 读写超时 + Ping 保活 + 令牌桶限流 + 房间/连接/消息上限（1 MiB）；`http.Server` 增加超时与 TLS 支持 | [`relay-server/main.go`](../../relay-server/main.go)、[`relay-server/Dockerfile`](../../relay-server/Dockerfile) |
| **P0-6** | LAN HTTP 请求体无上限与 ACK 校验 | LAN 接收端流式限流 `1 MiB`（超限返回 `413`），校验失败返回通用 `403` 不泄露内部异常；发送端增加完整时限并校验应答 `status / id / receiverId` | [`lan_transfer_service.dart`](../../app/lib/services/lan_transfer/lan_transfer_service.dart) |
| **P0-7** | 配对凭据与稳定身份持久化 | 新增 `SettingsStore`（`SharedPreferences` + `FlutterSecureStorage`），重启稳定保留 `deviceId`、`deviceSecret`、`pairKey` 与配置；历史记录限制上限（100 条）并提供清空入口 | [`settings_store.dart`](../../app/lib/core/storage/settings_store.dart)、[`transfer_router.dart`](../../app/lib/services/router/transfer_router.dart)、[`history_page.dart`](../../app/lib/ui/pages/history_page.dart) |
| **P0-8** | Android Release 权限与正式签名 | `main/AndroidManifest.xml` 补齐 `INTERNET`、`ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_MULTICAST_STATE` 并将应用名设为 `FOTA`；`build.gradle.kts` 移除 debug 兜底签名，改为读取 `android/key.properties` 并在缺失时阻断 Release 构建 | [`AndroidManifest.xml`](../../app/android/app/src/main/AndroidManifest.xml)、[`build.gradle.kts`](../../app/android/app/build.gradle.kts)、[`key.properties.example`](../../app/android/key.properties.example) |

---

## 二、顺带落实的 P1 改进

- **通道策略约束**：`cloudOnly` 模式下自动停止 LAN 广播与本地监听并清理 LAN 对端状态；
- **广播路由快照与逐设备定向回退**：发送前快照配置与目标列表，保留文本首尾空白，仅对未局域网送达的在线设备通过云端定向提交；
- **连接代际号**：`CloudRelayService` 引入 `_connectGen` 防止异步重连竞态残留僵尸连接；
- **UI 状态区分**：首页将 LAN 状态细分为「局域网已监听」与「局域网已发现对端」，设置页增加字段与 WSS 校验。

---

## 三、自动化验证结果

1. **Go 中转服务**：`go test -race -v ./... && go vet ./...` — **5/5 通过**
   - `TestHealthz`
   - `TestRejectsQueryCredentials`
   - `TestAuthenticatedRelayAndRoomIsolation`（含错误 `roomToken` 拒绝 + 异 `deviceAuth` 防劫持）
   - `TestOversizedFrameRejected`
   - `TestSlowConsumerDoesNotBlockFastPeer`
2. **Flutter 客户端**：`flutter analyze` — **0 issues**；`flutter test` — **9/9 通过**
   - `AesGcmPayloadCipher` 加密解密、随机 Nonce、错误密钥/篡改 MAC/篡改 AAD 拒绝、HKDF 令牌独立性
   - `InboundTransferGuard` 正常接收、原子去重、过期消息拒绝、明文降级拒绝
   - `LanTransferService` 真实回环 HTTP AEAD 传输、重试幂等去重、明文 `403`、超限 `413`
   - `AppSettings.validateRelayUrl` 非回环 WSS 强制校验与 Query 拦截
   - `TransferRouter` 凭据持久化、默认 `autoCopy=false`、`cloudOnly` 关闭 LAN
   - `FotaApp` 首页/记录/设置三页导航渲染

---

## 四、待进入下一批（P1 剩余项）

1. 云端应用层端到端 `ack` 与逐设备投递状态模型（待发送 / 已提交 / 已送达 / 失败）；
2. `CloudRelayService` 指数退避+抖动重连与 `WidgetsBindingObserver` 前后台生命周期恢复；
3. Windows 多网卡定向广播与 Android `MulticastLock` / 系统分享菜单接入；
4. Android Release 产物真机签名构建及 Android ↔ Windows 真机实测。

---

## Codex 复核意见区

> 请 Codex 复核本批 P0 整改实现与回归测试，确认无 P0 遗漏后我们将推进剩余 P1 项（可提交至 `docs/reviews/review-002-codex-feedback.md`）。

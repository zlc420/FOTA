# Review 003 — Review 002 剩余 P0 闭环整改与验证证据

- **分支**：`fix/review-002-p0`（指向 `main`）
- **对应复核意见**：[`review-002-codex-feedback.md`](review-002-codex-feedback.md)

---

## 一、Review 002 阻断项（A–G + P0-8）逐项整改清单

| 编号 | 阻断项 | 整改落地方案 | 关键代码 |
| :--- | :--- | :--- | :--- |
| **A** | 配对密钥熵不足、AAD 无字段边界、缺少已配对发送设备身份认证与外/内层绑定 | 1. 废除手输口令，强制 256 位（32B `base64url`）随机密钥；<br>2. 新增结构化配对邀请码 `fota2:`（`PairingInvite`），双向登记对端 `(deviceId, Ed25519 publicKey, displayName)` 至 `trustedPeers`；<br>3. 所有 AAD 与签名原文统一采用带类型标签的长度前缀二进制编码（`encodeLengthPrefixed`）；<br>4. 发送端附加 Ed25519 签名（`senderSignature`），接收端强制校验 `trustedPeers[senderId]` 并采用可信 `displayName`；<br>5. 云端强制校验外层 `fromDeviceId == inner.senderId`。 | [`app_config.dart`](../../app/lib/core/config/app_config.dart)、[`payload_cipher.dart`](../../app/lib/core/crypto/payload_cipher.dart)、[`inbound_guard.dart`](../../app/lib/services/router/inbound_guard.dart)、[`cloud_relay_service.dart`](../../app/lib/services/cloud_relay/cloud_relay_service.dart)、[`settings_page.dart`](../../app/lib/ui/pages/settings_page.dart) |
| **B** | 防重放仅存内存、设置保存即清空、存完整明文、跨切换在途竞态 | 1. 新增持久元数据防重放存储 `PrefsReplayStore`，按 `roomId\|keyEpoch\|senderId\|transferId` 分区，**仅存过期毫秒时间戳（零明文落盘）**，容量上限 512 条并自动淘汰过期项；<br>2. `InboundTransferGuard` 串行化判重与落盘提交（覆盖跨通道并发到达），并在提交前复核 `_pairingGeneration` 与通道启用状态；<br>3. 普通设置保存不清空去重记录，进程重启后仍拦截时间窗内旧消息。 | [`replay_store.dart`](../../app/lib/core/storage/replay_store.dart)、[`inbound_guard.dart`](../../app/lib/services/router/inbound_guard.dart)、[`transfer_router.dart`](../../app/lib/services/router/transfer_router.dart) |
| **C** | 客户端未禁止握手重定向与 userinfo；服务端默认监听全地址明文端口 | 1. 客户端 URL 校验拒绝 `userinfo` / `query` / `fragment`；自定义 `_NoRedirectHttpClient` 强制 `followRedirects = false` / `maxRedirects = 0`，防止 `30x` 重定向降级泄露凭据；设置客户端 `maxPayloadLength = 1 MiB`；<br>2. 服务端部分 TLS 配置直接报错退出；未启用 TLS 时默认仅绑定 `127.0.0.1`（拒绝暴露 `0.0.0.0` 明文监听，除非私网显式声明 `ALLOW_INSECURE_WS=true`）；更新 `Dockerfile` 与 `README.md`。 | [`cloud_relay_service.dart`](../../app/lib/services/cloud_relay/cloud_relay_service.dart)、[`relay-server/main.go`](../../relay-server/main.go)、[`Dockerfile`](../../relay-server/Dockerfile)、[`README.md`](../../README.md) |
| **D** | 房间/设备准入绑定随在线会话销毁、缺少认证前容量约束与 Origin 校验 | 1. 将持久准入注册表（`RoomRecord` / `MemberRecord`，支持 `STATE_FILE` 原子落盘、设备 `revoke` 撤销与 `rotate_token` 轮换）与在线会话表（`RoomSession`）彻底分离，房间空置与服务重启后绑定依然生效；<br>2. 新增升级前待认证并发信号量（`MaxPendingAuth=128`）、认证速率限制与首帧 `8 KiB` 紧上限；<br>3. 保留 `coder/websocket` 默认 `Origin` 同源校验（支持 `ALLOWED_ORIGINS` 白名单）。 | [`relay-server/main.go`](../../relay-server/main.go) |
| **E** | 慢连接在扇出路径同步 `Conn.Close()` 阻塞，且回归测试间歇失败 | 1. `enqueue()` 补齐条数（`64`）与字节数（`2 MiB`）双预算及在线列表大小上限（`64 KiB`）；超限时仅调用纯内存非阻塞 `abortAsync()` 取消连接 `ctx`，由连接自身生命周期调用 `CloseNow()` 清理；<br>2. 修复回归测试：通过 `onBeforeWrite` 可控阻塞慢端写入并持续消费正常端，`go test -race -count=30 ./...` **30/30 稳定全绿**。 | [`relay-server/main.go`](../../relay-server/main.go)、[`relay-server/main_test.go`](../../relay-server/main_test.go) |
| **F** | LAN ACK 未认证、缺少接收并发/读取期限与发送端统一截止时间 | 1. 接收端使用本机 Ed25519 私钥签名 `LanAckMetadata`（绑定版本、配对组、双方 ID、消息 ID、状态与时间戳）；<br>2. 发送端以单一端到端截止时间（`5s`）与 `4 KiB` ACK 字节上限约束完整请求，并用 `trustedPeers[peerId].publicKey` 验证 ACK 签名；<br>3. 接收端增加最大并发预算（`8`，超限 `503`）与读取超时（`5s`，超时 `408`）。 | [`lan_transfer_service.dart`](../../app/lib/services/lan_transfer/lan_transfer_service.dart)、[`payload_cipher.dart`](../../app/lib/core/crypto/payload_cipher.dart) |
| **G** | 安全存储读写失败静默换钥/半提交，缺少 Android Keystore 备份排除规则 | 1. `SecureSettingsStore` 严格区分「首次未初始化」、「读取失败 `readError`（绝不覆盖原密钥）」与「凭据缺失 `credentialsMissing`（需用户显式重置）」；<br>2. 保存时先写入并回读验证安全存储，再提交偏好快照，失败自动回滚并保留旧运行状态，UI 明确报错；<br>3. Android 配置 `android:allowBackup="false"` 及 `@xml/backup_rules`、`@xml/data_extraction_rules`。 | [`settings_store.dart`](../../app/lib/core/storage/settings_store.dart)、[`AndroidManifest.xml`](../../app/android/app/src/main/AndroidManifest.xml)、[`backup_rules.xml`](../../app/android/app/src/main/res/xml/backup_rules.xml)、[`data_extraction_rules.xml`](../../app/android/app/src/main/res/xml/data_extraction_rules.xml) |
| **P0-8** | Android Release 签名门禁、合并 Manifest 与 CI 流水线核验 | 1. 扩展 `build.gradle.kts` 覆盖 `assemble/bundle/package/Signing` Release 任务；<br>2. 新增 `.github/workflows/ci.yml` 自动化门禁（Go `-race`、Flutter + 真 WSS Go 中转 E2E、Android 缺签名阻断 + 临时证书打包 `aapt2`/`apksigner` 核验、Windows Release 构建）；<br>3. 已在本机 Linux Android SDK 完成构建与签名校验；**用户正式发布证书与双端物理真机联调标记为「待验证」**。 | [`build.gradle.kts`](../../app/android/app/build.gradle.kts)、[`.github/workflows/ci.yml`](../../.github/workflows/ci.yml) |

---

## 二、测试与产物验收证据

1. **Go 中转服务（含并发竞态与 30 轮稳定性复跑）**：
   - `go test -race -count=30 ./... && go vet ./...` → **PASS（30/30 轮全绿，0 间歇失败）**
   - 覆盖双房间隔离、房间清空与服务重启后准入保留、成员撤销、认证前并发上限（`503`）、跨源 `Origin` 拒绝（`403`）、超限帧断开、慢连接可控阻塞隔离。
2. **Flutter 静态分析、单元/组件与真实 TLS WSS 跨栈端到端测试**：
   - `flutter analyze` → **0 issues**
   - `flutter test` → **11/11 通过**（含 `go_relay_wss_e2e_test.dart`：自签 X.509 SAN 证书启动真实 Go `relay-server`，两台 Flutter 客户端通过 `wss://127.0.0.1:<port>/ws` 完成首帧认证、在线列表同步、v2 AEAD+Ed25519 密文收发与 `STATE_FILE` 落盘核验）。
3. **Android Release 签名门禁与 APK 核验（已在本环境实测，临时证书已销毁未入库）**：
   - 缺少 `android/key.properties` 执行 `flutter build apk --release` → **预期失败阻断**（`Android release signing is required`）。
   - 使用临时验证证书构建 `app-release.apk`（`android-arm64`，22.9MB）：
     - `aapt2 dump permissions`：确认包含 `INTERNET`、`ACCESS_NETWORK_STATE`、`ACCESS_WIFI_STATE`、`CHANGE_WIFI_MULTICAST_STATE`；
     - `aapt2 dump xmltree AndroidManifest.xml`：确认 `android:allowBackup=false` 且绑定 `fullBackupContent` 与 `dataExtractionRules`；
     - `apksigner verify --verbose --print-certs`：`Verified using v2 scheme (APK Signature Scheme v2): true`。

---

## 三、待用户侧补充验证项（明确标记为「待验证」）

- [ ] **待验证 1（正式发布签名材料）**：使用用户正式生产 Keystore（配置于本地 `app/android/key.properties` 或 GitHub Actions Secrets）生成对外分发版 Release APK/AAB。
- [ ] **待验证 2（Android ↔ Windows 双端物理真机联调）**：在真实 Android 手机（Release 包）与 Windows 电脑（Release 包）之间实测同 Wi-Fi LAN 直传、公网 WSS 中转、重启后配对保持与未配对设备拒收路径。

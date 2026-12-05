# Review 002 — FOTA P0 整改独立复核

**本轮未通过 P0 发布验收。** 审查基线为 `main` 的 `60fa1ec7684d379545d8d330eacc72c9a63ebe22`。建议先关闭下列阻断项，再将剩余 P1 作为下一批验收范围。v2 认证加密、拒收明文、默认关闭自动写剪贴板、请求体字节上限和 Android Release 权限等基础改动已落实。 [整改报告](review-002-p0-remediation.md) · [上一轮复核](review-001-codex-feedback.md)

## P0 逐项结论

| 原整改项 | 复核结论 |
| --- | --- |
| **P0-1 弱加密** | **部分通过。** AES-256-GCM、随机 12 字节 nonce、HKDF 用途隔离和随机初始密钥已落实。正常设置入口仍接受任意 12 字符密钥，HKDF 无法补足人为口令的熵。AAD 使用未定界的字符串拼接，入站又允许自由格式标识符。见 A。 |
| **P0-2 明文降级** | **代码验收通过。** LAN 和云端均使用同一 v2 AEAD 校验入口，拒绝 `encrypted: false` 与缺失加密信封，自动写剪贴板默认关闭。云端真实链路仍应补一项回归验证。 [校验入口](../../app/lib/services/router/inbound_guard.dart#L61-L135) · [默认配置](../../app/lib/core/config/app_config.dart#L34-L45) |
| **P0-3 防重放** | **未闭环。** 进程内、同一配置下的跨通道去重已实现，进程重启、设置变更和在途旧消息仍存在缺口。见 B。 |
| **P0-4 公网 WSS** | **未闭环。** 初始 URL 校验和服务端拒绝 Query 已实现。客户端没有限制握手重定向，仓库提供的默认公网部署方式仍可暴露明文监听。见 C。 |
| **P0-5 房间、身份、慢连接与资源上限** | **未闭环。** `coder/websocket`、消息上限、写超时和队列已接入。房间及设备认证绑定跟随在线会话丢失，认证前缺少容量约束，队列满时仍在转发路径同步关连接。见 D、E。 |
| **P0-6 LAN 请求限制与 ACK** | **未闭环。** 单个请求体的 1 MiB 流式上限和 `413` 已实现。ACK 未认证，接收端缺少读取期限与并发预算，发送端也缺少 ACK 字节上限和端到端截止时间。见 F。 |
| **P0-7 凭据与身份持久化** | **未闭环。** 已接入系统安全存储，读取或写入失败仍可能隐式换钥、形成半提交并显示保存成功。现有测试使用内存替身。见 G。 |
| **P0-8 Android Release** | **代码修复已见，发布门槛待验。** `main` Manifest 已声明 `INTERNET`，Gradle 移除了 debug 签名回退，对常规 `assemble` / `bundle` Release 任务检查签名配置。已签名产物、合并 Manifest、证书和 Android ↔ Windows 真机联通应保留为 P0 发布验收。 [Manifest](../../app/android/app/src/main/AndroidManifest.xml#L1-L10) · [签名配置](../../app/android/app/build.gradle.kts#L35-L75) |

## 仍需整改的发布阻断项

### A. 配对密钥和发送设备身份

- 设置页和密码层以字符串长度作为有效性标准，产品仍允许用户把可预测的口令直接当 `pairKey`。首选应用生成并通过结构化配对邀请导入高熵随机密钥。如果产品需要人类可输入的短码，使用成熟 PAKE 建立会话密钥。AAD 改为有明确字段边界的编码，并严格校验字段类型、格式和长度。 [配对输入验证](../../app/lib/ui/pages/settings_page.dart#L45-L62) · [AAD 与密钥验证](../../app/lib/core/crypto/payload_cipher.dart#L14-L38) · [HKDF](../../app/lib/core/crypto/payload_cipher.dart#L113-L131)
- 组共享 AEAD 证明发送者持有组密钥。接收端尚未验证它对应哪台已配对设备。云端还忽略中转写入的 `fromDeviceId`，直接使用内层发送者字段。显示名未经过认证。云端应绑定外层已认证设备与内层发送者，LAN 应通过配对时登记的设备身份验证数据及应答。显示名从可信设备记录获取，或纳入认证。 [中转来源字段](../../relay-server/main.go#L295-L303) · [云端接收](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L142-L154) · [入站身份及显示名](../../app/lib/services/router/inbound_guard.dart#L76-L99)

### B. 防重放记录的生命周期

去重表只保存在内存，且每次保存设置都会清空。已接收、仍在时间窗内的消息在进程重启或普通设置变更后可被再次接受。旧通道的异步验签也可能跨越配置切换并写入当前历史或剪贴板。使用按配对组、密钥代际、发送设备和消息 ID 分区的短期持久去重记录，在副作用前提交接收状态。切换配对或通道时让在途接收在提交前再次校验代际。去重表设置容量和到期清理，只保留验证重试所需元数据。目前它保存完整明文，清空历史也不会释放这部分记录。 [去重存储](../../app/lib/services/router/inbound_guard.dart#L138-L169) · [保存设置与清空历史](../../app/lib/services/router/transfer_router.dart#L148-L159) · [异步云端接收](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L113-L154)

### C. 约束最终 WebSocket 握手并让部署默认安全

客户端只验证初始 `wss://` URL。锁定的 Dart 3.14.0 中，`WebSocket.connect` 通过默认跟随重定向的 `HttpClient` 发起握手，应用在升级完成后才发送房间和设备凭据。必须禁止握手重定向，或逐跳验证最终协议与授权目标，通过后再发送凭据。同时拒绝 URL userinfo。服务端在缺少任一 TLS 配置时会监听所有地址的明文端口，README 仍示范直接公开容器端口。生产配置应要求有效 TLS，或明确启用仅可由受信反代访问的私网监听，部分 TLS 配置应报错退出。 [URL 校验](../../app/lib/core/config/app_config.dart#L96-L114) · [客户端握手及凭据发送](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L76-L98) · [服务端启动](../../relay-server/main.go#L450-L475) · [部署说明](../../README.md#L24-L40)

### D. 把准入绑定与在线会话分开

房间首次连接时信任调用方提交的凭据，最后一个会话离开时删除房间，设备凭据也只挂在在线连接上。房间 ID 会出现在 LAN 发现报文里。房间空置、设备下线或中转重启后，相应身份绑定无法继续执行。采用授权建房、成员注册与持久验证记录，支持设备撤销和凭据轮换。独立限制升级前及待认证的连接数、认证速率和首帧大小，短超时与仅限制已登记连接的 `MaxTotalClients` 无法覆盖这些阶段。保留成熟库的默认 Origin 校验或明确允许名单。 [注册与注销](../../relay-server/main.go#L199-L259) · [握手与认证次序](../../relay-server/main.go#L346-L421) · [LAN 发现报文](../../app/lib/services/discovery/lan_discovery_service.dart#L103-L112)

### E. 把慢连接清理移出转发路径

`enqueue()` 在队列满时同步执行 `closeWithStatus()`，其中的 `Conn.Close()` 可能等待 WebSocket 关闭握手。调用者包含房间转发和设备列表广播，因此独立写协程尚未保证扇出路径无阻塞。现有测试也会间歇断开本应正常接收的连接。关闭由连接自己的生命周期处理，扇出仅做有界入队。补齐消息和字节双重预算、认证字段与在线列表大小限制，并给客户端设置消息上限。回归测试应可控地阻塞一个写端，同时持续读取正常端，分别断言满队列隔离和正常端送达。 [入队和关闭](../../relay-server/main.go#L121-L168) · [转发](../../relay-server/main.go#L315-L331) · [当前测试](../../relay-server/main_test.go#L179-L222)

### F. 认证 LAN ACK，约束完整请求生命周期

当前 HTTP ACK 的 `status`、`id`、`receiverId` 都是未认证字段。UDP 发现提供地址提示，发送端不能据此确认应答来自目标设备。用目标设备身份认证应答，绑定配对组、双方 ID、请求标识及接收结果，再标记送达或停止云端回退。入站 HTTP 设置读取截止时间和并发／字节预算，发送端给小型响应设上限并以单一截止时间覆盖整个请求。分别验证有效确认、无认证确认、请求超限、并发与超时。 [接收体限制](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L56-L70) · [应答生成](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L108-L140) · [发送端应答校验](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L196-L241)

### G. 安全存储保存失败应可见且可恢复

安全存储读异常与首次安装被合并处理，可能在重启时悄悄生成新凭据。保存先写普通配置，随后吞掉安全存储写入错误，界面仍会显示「配置已加密保存」。区分未初始化、读取失败及凭据确实丢失。配对配置和凭据作为一致快照提交，成功后再启用新设置，失败时保留旧配置并提示。Android 应补齐与 Keystore 配套的备份／恢复规则，避免恢复出缺少原密钥的偏好数据。通过真实存储或平台通道测试读写异常、重启、备份恢复及旧状态保留。 [读取](../../app/lib/core/storage/settings_store.dart#L60-L92) · [写入](../../app/lib/core/storage/settings_store.dart#L95-L113) · [界面结果](../../app/lib/ui/pages/settings_page.dart#L71-L82) · [插件 Android 备份说明](https://pub.dev/packages/flutter_secure_storage/versions/11.2.0#android)

## 回归验证与放行条件

- 使用 Flutter 3.50.0 / Dart 3.14.0，锁文件解析成功，`flutter test --no-pub` **9/9 通过**，`flutter analyze --no-pub` 无问题。去重测试为同一实例的顺序调用，持久化测试共享 `InMemorySettingsStore`，URL 测试只调用校验函数。应补充真正跨通道并发接收、重启及切换设置、存储失败、WSS 握手与客户端/Go 中转对接。 [Flutter 回归测试](../../app/test/lan_transfer_test.dart#L170-L371)
- 使用 Go 1.24.13，`go vet ./...` 通过。完整 `go test -race -count=1 -v ./...` 为 **4/5 通过**。独立将 `TestSlowConsumerDoesNotBlockFastPeer` 复跑 15 次，**5 次通过、10 次失败**，失败包含 EOF 和 `slow consumer` 关闭。房间隔离测试目前覆盖在线房间的凭据拒绝，应补两个房间的隔离、房间清空及服务重启后的绑定，并断言预期关闭状态。 [Go 回归测试](../../relay-server/main_test.go#L101-L222)
- 当前 Linux 环境无 Android SDK、正式签名材料和 Android／Windows 真机，尚未产出可验收的 Release。请在发布流水线核验签名证书、合并后的网络权限和缺签名时的构建失败，在两端实测 LAN 直连、WSS 中转、身份持久化及协议拒绝路径。

协议文档的 LAN「端点身份校验」和架构中的「防重放」在相关修复通过前应描述为部分实现。配对信任边界、消息确认语义、凭据生命周期、大小限制和生产 TLS 部署方式应与实际实现及回归测试同步。 [协议](../PROTOCOL.md) · [架构](../ARCHITECTURE.md)

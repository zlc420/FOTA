# Review 001 — FOTA MVP 独立复核意见

- 仓库与分支为 `zlc420/FOTA` 的 `main`。
- 审查提交为 `5dd0779584dee3759a470fad1d9afd43ab447344`。该提交新增了原审查报告，代码与原报告引用的 `f1acf8b` 一致。
- 复核范围包括架构与协议文档、Flutter 客户端、Android 发布配置及 Go 中转服务。[原审查报告](review-001-mvp-baseline.md)

## 结论

建议把 **P0** 作为公网中转或 Android 对外 Release 的发布门槛。原报告对弱加密、明文降级、未授权入房、LAN 请求体无上限、Go 慢连接阻塞和 Android Release 缺少网络权限的判断成立。公网强制 WSS、入站防重放、配对凭据与稳定身份持久化，以及 Android 正式签名也应纳入发布门槛。

## 补充发现

| 优先级 | 发现与整改 |
| --- | --- |
| **P0** | **认证通过的旧消息也可能重新写剪贴板。** 在 LAN 和云端共用的接收层校验已认证的发送者、消息 ID 和有效期，并在写历史或剪贴板之前原子去重。重试命中去重记录时返回原有接收结果。去重记录的保留期应覆盖消息有效期。[接收逻辑](../../app/lib/services/router/transfer_router.dart#L151-L161) |
| **P0** | **Android Release 使用 debug 签名。** 对外分发前配置正式签名，在发布流程验证产物证书及合并后的 Manifest。[Gradle 发布配置](../../app/android/app/build.gradle.kts#L32-L38) |
| **P1** | **广播还会漏投或中断。** 若两台 LAN 可见、云端在线的设备中一台直传成功、另一台失败，当前回退条件可能跳过失败设备。循环也跨异步操作遍历实时设备表，设备变动可能打断遍历。发送时快照目标和设置，按每台设备的投递结果定向回退。[广播路由](../../app/lib/services/router/transfer_router.dart#L167-L222) |
| **P1** | **LAN 可能误报成功或拖住回退。** 发送端仅检查 HTTP 200，未校验应答者和消息 ID，响应体读取也没有截止时间。为完整请求设置时限，并验证接收端确认。云端的 `ws.add()` 应对应「已提交」，对端确认后才显示「已送达」。[LAN 发送](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L145-L155) · [云端发送](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L139-L168) |
| **P1** | **「仅云端」仍启动 LAN 广播及监听。** 通道策略应同时约束收发和发现，关闭 LAN 后清除相应设备状态。[通道启动](../../app/lib/services/router/transfer_router.dart#L67-L84) |

## 原报告逐项复核

| 原报告条目 | 复核与优先级 |
| --- | --- |
| **1–2 弱加密、明文降级** | **保留 P0。** 密钥流确定性复用、缺少完整性校验、固定默认配对值及空密钥回退均成立。两条接收路径均允许明文，自动写剪贴板默认开启。两段密文异或直接得到两段明文的异或，已知或可预测内容会进一步损害机密性，原报告对明文恢复的表述应收窄。[加密实现](../../app/lib/core/crypto/payload_cipher.dart#L15-L54) · [LAN 接收](../../app/lib/services/lan_transfer/lan_transfer_service.dart#L68-L95) · [云端接收](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L112-L133) |
| **3 房间认证、限流、LAN 上限与发现** | **保留 P0。** 接入仅检查房间和设备 ID 非空，同 ID 会替换连接。LAN 先读完整请求再检查房间，UDP 发现未认证。固定 HMAC token 仍需服务端预注册或成员验证。建议用独立于内容密钥的中转凭据，把设备替换权绑定到已验证身份。UDP 发现作为地址提示，直传与确认应另外校验端点身份。[接入和替换](../../relay-server/main.go#L291-L328) · [替换逻辑](../../relay-server/main.go#L163-L177) · [发现](../../app/lib/services/discovery/lan_discovery_service.dart#L66-L92) |
| **4 明文传输、元数据和设备 ID** | **非回环中转强制 WSS 升为 P0。** 客户端和部署同时落实，认证凭据避开 URL 和日志。稳定随机设备 ID 属 P1，设备身份由凭据校验。[WebSocket 配置](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L51-L65) · [设备 ID](../../app/lib/core/config/app_config.dart#L40-L47) |
| **5 WebSocket 分片与慢连接** | **慢连接隔离、超时、资源上限保留 P0，WebSocket 分片兼容单独属 P1。** 服务端未重组 WebSocket 消息分片，普通 TCP 分段由流式读取处理。Go 已回复 Ping，客户端也设有定时 Ping。建议同批换用成熟库，引入服务端保活、读写截止时间、完整消息上限与每客户端有界队列。[帧解析](../../relay-server/main.go#L90-L139) · [同步转发](../../relay-server/main.go#L195-L240) · [Ping 处理](../../relay-server/main.go#L330-L350) |
| **6 Windows 多网卡与 Android 发现** | **保留 P1。** 单一全局广播地址有多网卡与设备兼容性风险。按目标真机验证现有 UDP 广播是否需要 Wi‑Fi 接收过滤配置，再评估定向子网广播或系统发现 API。[广播实现](../../app/lib/services/discovery/lan_discovery_service.dart#L98-L122) |
| **7 重复投递、ACK、文本空白** | **保留 P1，防重放纳入 P0。** 加入逐设备回退和端到端确认。用随机消息 ID 取代毫秒时间戳，LAN 与云端重试复用同一 ID。原始文本保留首尾空白，`trim()` 只用来判空。[发送入口](../../app/lib/services/router/transfer_router.dart#L167-L189) |
| **8 重连与生命周期** | **保留 P1。** 连接代际应覆盖所有异步完成和回调，过期连接立即关闭。设置切换串行化，前台恢复时重评估通道，重连使用带抖动的指数退避。[连接生命周期](../../app/lib/services/cloud_relay/cloud_relay_service.dart#L37-L82) |
| **9 Android Release 权限** | **`INTERNET` 保留 P0。** Debug 和 profile 均有声明，main 缺失。其余 Wi‑Fi 权限按实际使用的 API 补充，明文网络配置的必要性在 Release 真机验证。当前锁定工具链默认 target SDK 36，升到 37 时处理 Android 本地网络运行时权限。[主 Manifest](../../app/android/app/src/main/AndroidManifest.xml) · [Profile Manifest](../../app/android/app/src/profile/AndroidManifest.xml) · [Android 本地网络权限](https://developer.android.com/privacy-and-security/local-network-permission) |
| **10 本地持久化** | **配对凭据和稳定身份随配对改造进入 P0，历史保留 P1。** 配对凭据使用系统安全存储，重启后恢复配对关系。历史内容先限条数和保留期，再决定是否落盘正文，并提供清除入口。[初始化](../../app/lib/services/router/transfer_router.dart#L14-L26) · [历史写入](../../app/lib/services/router/transfer_router.dart#L290-L308) |
| **11 后台剪贴板与防火墙** | **保留 P1。** 前台服务可用于合规保活，后台读取剪贴板仍受焦点或输入法身份限制。优先支持系统分享和进入有焦点的页面发送。Windows 界面区分「已监听」和「对端可达」。[Android 剪贴板限制](https://developer.android.com/about/versions/10/privacy/changes#clipboard-data) · [当前状态展示](../../app/lib/ui/pages/home_page.dart#L94-L101) |
| **12 文件扩展、13 测试缺口** | 流式文件传输留在 **Phase 2**，同步把文档中的文件接收标为规划。P0 回归测试与修复同批交付，覆盖认证失败、重放、超限、慢客户端隔离以及 Release 产物和真机连接。[协议接口](../PROTOCOL.md) · [现有 LAN 测试](../../app/test/lan_transfer_test.dart#L7-L71) |

## 建议整改顺序

1. **先固化配对和接收协议。** 选用成熟库实现 AEAD，使用显式协议版本，将配对组、发送者、接收者、消息类型与消息 ID 纳入认证。通过二维码或可信渠道分发高熵配对密钥，短码配对采用成熟 PAKE。内容密钥、中转准入凭据和设备身份分别管理。拒绝旧版及认证失败的入站消息，自动写剪贴板由用户开启。将认证加密前移到 Phase 1，并更新架构及协议文档。[架构](../ARCHITECTURE.md) · [协议](../PROTOCOL.md)
2. **同批建立网络和发布门槛。** 强制公网 WSS，认证后入房，限制请求、连接、消息及队列资源。补齐 Release 网络权限和正式签名，用 Android Release 与 Windows 验证 LAN 双向传输、跨网中转和拒绝未配对设备。
3. **下一批改进投递结果和通道切换。** 按设备记录「待发送、已提交、对端已接收、失败」，用统一消息 ID 与认证 ACK 做幂等回退，再覆盖前后台、锁屏、切网和多网卡。

## 验证

- Go `go test -race ./...` 和 `go vet ./...` 均通过。
- Flutter 3.50.0 下 3 项现有测试通过，`flutter analyze --no-pub` 无问题。
- Android Release 产物及 Android／Windows 真机行为仍待验证。

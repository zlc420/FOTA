# FOTA 通信协议规范（v2）

> 本规范对应 **Protocol v2**（Phase 1 + Phase 2 完整基线）。旧版（v1）、未加密（`encrypted: false`）、未配对设备或签名/AEAD 校验失败的消息一律丢弃。  
> **支持负载类型**：文本快传（`kind: "text"`）与流式分片加密图片/文件传输（`kind: "file"`，单文件上限 `20 MiB`，原始分片 `256 KiB`）。

## 1. 标识符、密钥规格与长度前缀编码

- **标识符约束**：`roomId`、`deviceId`、`recipientId`、`transferId` 必须匹配 `^[a-zA-Z0-9_-]{4,64}$`。
- **高熵密钥规格**：`pairKey`、`deviceSecret`、`deviceSigningSeed`、`publicKey` 均为 256 位（32 字节）无填充 `base64url`（固定 43 字符），拒绝人为口令。
- **无歧义二进制转录编码（`encodeLengthPrefixed`）**：
  - 整数：`0x01 || int64_be(v)`
  - 字符串：`0x02 || uint32_be(len(utf8(s))) || utf8(s)`
  - 字节数组：`0x03 || uint32_be(len(b)) || b`

### 派生密钥（HKDF-SHA256）

- `contentKey = HKDF-SHA256(ikm=raw(pairKey), salt="fota-v2-salt:" + roomId, info="fota-v2-content-key")`
- `relayRoomToken = base64url(HKDF-SHA256(ikm=raw(pairKey), salt="fota-v2-salt:" + roomId, info="fota-v2-relay-room-auth"))`
- `deviceAuthToken = base64url(HKDF-SHA256(ikm=raw(deviceSecret), salt="fota-v2-salt:" + roomId, info="fota-v2-device-auth:" + deviceId))`
- `keyEpoch = base64url(SHA256("fota-v2-key-epoch:" || raw(pairKey))[0..12])`

## 2. 结构化配对邀请码（`fota2:`）

配对双方互相导入 `fota2:<base64url(json)>` 完成组密钥共享与 Ed25519 公钥登记：

```json
{
  "v": 2,
  "roomId": "fota-0123456789abcdef",
  "pairKey": "<43-char-base64url-32B>",
  "relayUrl": "wss://relay.example.com:8443/ws",
  "device": {
    "id": "<uuidv4>",
    "pub": "<43-char-base64url-ed25519-pub>",
    "name": "My Windows PC"
  }
}
```

## 3. 消息加密与发送端 Ed25519 签名

1. **AEAD AAD**：
   `encodeLengthPrefixed(["FOTA-AAD-v2", protocolVersion, roomId, senderId, recipientId, transferId, kind, sentAtMs])`
2. **AES-256-GCM 封装**：使用 12 字节 `Random.secure()` Nonce 生成 `(nonce, ciphertext, mac)`。
3. **发送端设备签名（`senderSignature`）**：使用本机 Ed25519 私钥签名：
   `encodeLengthPrefixed(["FOTA-MSG-SIG-v2", protocolVersion, roomId, senderId, recipientId, transferId, kind, sentAtMs, nonce, ciphertext, mac])`

## 4. 局域网多网卡发现、直传与已认证 ACK

- **多网卡 UDP 发现（默认端口 `53317`）**：
  - 监听 `0.0.0.0:<discoveryPort>`，同时枚举所有非回环、非 `169.254.0.0/16` APIPA 的活跃 IPv4 网卡，按每张网卡绑定独立发送套接字并同时发送接口受限广播（`255.255.255.255`）与 `/24` 定向子网广播（`x.y.z.255`），避免 Windows 虚拟网卡（WSL2 / Hyper-V / VPN）劫持广播；Android 端配合 `WifiManager.MulticastLock` 保障广播收发。
  - 仅在入站 HTTP 服务实际绑定成功时广播实际监听端口（`boundHttpPort`），发现报文仅作为 IP/端口提示（间隔 `5s`，超时 `15s`），不赋予任何信任。
- **HTTP 传输（`POST /api/v1/transfer`，默认端口 `53318`）**：
  - 接收端预算：最大并发 `8`（超限 `503`）、读取截止时间 `5s`（超时 `408`）、最大请求体 `1 MiB`（超限 `413`）。
  - 发送端预算：禁止重定向，单一端到端截止时间 `5s`，最大 ACK 响应体 `4 KiB`。
- **已认证 LAN ACK 响应（`200 OK`）**：接收端用本机 Ed25519 私钥签名 `encodeLengthPrefixed(["FOTA-LAN-ACK-v2", 2, roomId, senderId, receiverId, transferId, status, ackAtMs])`：

```json
{
  "protocolVersion": 2,
  "status": "received",
  "id": "<transfer-uuid>",
  "receiverId": "<receiver-device-uuid>",
  "ackAtMs": 1733356800123,
  "signature": "<86-char-base64url-ed25519-sig>"
}
```

发送端必须用 `trustedPeers[receiverId].publicKey` 验证 `signature` 及 `±5 min` 新鲜度通过后，才确认 LAN 送达。

## 5. 云端加密中转（WSS）与端到端签名 ACK

- **握手与退避重连**：公网强制 `wss://`，拒绝 URL `userinfo` / `query` / `fragment`，客户端禁用握手重定向（`followRedirects = false`），客户端与服务端消息上限均为 `1 MiB`。断线重连采用带 `±20%` 随机抖动的指数退避（`1s -> 2s -> 4s ... -> 60s` 上限），仅在收到鉴权后服务端消息（`peers` / `relay`）时清零退避计数；应用回到前台时立即触发唤醒重连。
- **部署约束**：服务端未同时提供 `TLS_CERT_FILE` 与 `TLS_KEY_FILE` 时，部分配置直接报错退出；无 TLS 时默认仅允许绑定回环地址（如 `127.0.0.1:8080`），除非在隔离私网显式设置 `ALLOW_INSECURE_WS=true`。
- **升级前与首帧鉴权**：限制待认证并发（默认 `128`）、认证速率与首帧大小（`8 KiB`），保留默认 `Origin` 校验。
- **持久准入与会话分离**：房间 `tokenHash` 与成员 `(deviceAuthHash, publicKey, revoked)` 保存在持久准入表（`STATE_FILE`），房间空置或服务重启后依然生效；支持已认证成员发送 `revoke` 撤销设备与 `rotate_token` 轮换房间令牌。
- **慢连接非阻塞隔离**：每客户端设消息条数（`64`）与字节数（`2 MiB`）双预算，扇出路径仅做内存入队；超限时异步标记取消，由连接自身生命周期关闭套接字。
- **外层与内层身份绑定**：服务端在 `relay` 帧写入已认证会话的 `fromDeviceId`；客户端强制校验 `outer.fromDeviceId == inner.senderId`。
- **云端端到端签名回执（`frameKind: "ack"` / `"FOTA-CLOUD-ACK-v2"`）**：
  - 数据帧携带 `payload.frameKind = "transfer"`；接收端验签解密通过（`received`）或判定幂等重复（`duplicate`）后，向原发送端回发 `payload.frameKind = "ack"` 的 `relay` 帧，并用接收端 Ed25519 私钥签名域隔离转录：
    `encodeLengthPrefixed(["FOTA-CLOUD-ACK-v2", 2, roomId, senderId, receiverId, transferId, status, ackAtMs])`
  - 发送端同时校验 `outer.fromDeviceId == receiverId`、`±5 min` 新鲜度及 `FOTA-CLOUD-ACK-v2` Ed25519 签名（拒绝重放 LAN 域签名）；单次等待超时（默认 `3s`）时使用完全相同的 `transferId` 与密文帧重试（默认最多 `2` 次），同一对端在 LAN 直传回退至云端中转时亦复用同一 `transferId` 实现跨通道精确一次投递。

## 6. 持久防重放规范

接收端在触发历史记录或剪贴板副作用前，串行化检查并持久化键 `roomId|keyEpoch|senderId|transferId`：
- 消息时间窗：`|now - sentAtMs| <= 5 min`；
- 去重保留期：`10 min`（仅存过期毫秒时间戳，活跃窗口上限 `4096` 条，无明文内容；容量满时拒绝新消息而绝不驱逐未过期记录）；
- 磁盘写入成功后再发布内存去重缓存，且提交前后均复核当前配对代际与通道启用状态。

## 7. 流式分片加密图片与文件传输（`kind: "file"`）

- **容量与分片约束**：`0 <= totalBytes <= 20 MiB`，原始分片大小 `256 KiB`（最大 `80` 片）；HKDF 独立派生文件专用子密钥 `fota-v2-file-chunk-key`（与文本子密钥域隔离）。
- **逐片 AAD 与签名绑定**：
  - AAD：`encodeLengthPrefixed(["FOTA-FILE-CHUNK-AAD-v2", 2, roomId, senderId, recipientId, transferId, fileName, mimeType, totalBytes, totalChunks, fileSha256, chunkIndex, chunkPlainBytes, sentAtMs])`
  - 发送端签名：对 `"FOTA-FILE-CHUNK-SIG-v2"` 加上 `(nonce, ciphertext, mac)` 进行 Ed25519 签名；发送端在末片发出前复核源文件长度与流式 SHA-256 未在读取期间变动。
- **双通道逐片签名回执与停等流控**：
  - LAN 直传（`POST /api/v1/file-chunk`）返回 `"FOTA-LAN-FILE-ACK-v2"` Ed25519 签名回执；云端中转（`frameKind: "file_chunk"` -> `"file_ack"`）返回 `"FOTA-CLOUD-FILE-ACK-v2"` Ed25519 签名回执。
  - 中间分片状态为 `"chunk_received"`（或幂等重试 `"duplicate"`），末片状态必须为 `"received"` 或 `"duplicate"`；逐片停等确认确保云端中转单连接在途数据不超过 1 片，不触发慢连接保护。
- **安全暂存与事务化落盘**：
  - 接收端限制并发未完成文件会话（`4` 个，`3 min` TTL），写入 `.staging/*.part` 并在末片校验整文件流式 SHA-256 `== fileSha256`。
  - 文件名经跨平台净化（剥离路径穿越、控制字符、尾随点/空格及 Windows 保留设备名 `CON`/`NUL`/`COM1` 等），通过原子排他创建（`O_EXCL` / `CREATE_NEW`）落盘且绝不覆盖已有文件，落盘成功后再提交防重放表；支持 LAN 半途中断后复用同一 `transferId` 在云端无缝续传剩余分片。

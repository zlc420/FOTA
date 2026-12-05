# FOTA 通信协议规范（v2）

> 本规范对应 **Protocol v2**（Phase 1 安全基线）。旧版（v1）、未加密（`encrypted: false`）、未配对设备或签名/AEAD 校验失败的消息一律丢弃。  
> **范围说明**：流式图片与文件传输属于 **Phase 2 规划**，当前 v2 仅开放 `kind: "text"`。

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

## 4. 局域网直传与已认证 ACK

- **UDP 发现（端口 `53317`）**：仅作为局域网 IP/端口提示（间隔 `5s`，超时 `15s`），不赋予任何信任。
- **HTTP 传输（`POST /api/v1/transfer`，默认端口 `53318`）**：
  - 接收端预算：最大并发 `8`（超限 `503`）、读取截止时间 `5s`（超时 `408`）、最大请求体 `1 MiB`（超限 `413`）。
  - 发送端预算：禁止重定向，单一端到端截止时间 `5s`，最大 ACK 响应体 `4 KiB`。
- **已认证 ACK 响应（`200 OK`）**：接收端用本机 Ed25519 私钥签名 `encodeLengthPrefixed(["FOTA-LAN-ACK-v2", 2, roomId, senderId, receiverId, transferId, status, ackAtMs])`：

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

## 5. 云端加密中转（WSS）

- **握手约束**：公网强制 `wss://`，拒绝 URL `userinfo` / `query` / `fragment`，客户端禁用握手重定向（`followRedirects = false`），客户端与服务端消息上限均为 `1 MiB`。
- **部署约束**：服务端未同时提供 `TLS_CERT_FILE` 与 `TLS_KEY_FILE` 时，部分配置直接报错退出；无 TLS 时默认仅允许绑定回环地址（如 `127.0.0.1:8080`），除非在隔离私网显式设置 `ALLOW_INSECURE_WS=true`。
- **升级前与首帧鉴权**：限制待认证并发（默认 `128`）、认证速率与首帧大小（`8 KiB`），保留默认 `Origin` 校验。
- **持久准入与会话分离**：房间 `tokenHash` 与成员 `(deviceAuthHash, publicKey, revoked)` 保存在持久准入表（`STATE_FILE`），房间空置或服务重启后依然生效；支持已认证成员发送 `revoke` 撤销设备与 `rotate_token` 轮换房间令牌。
- **慢连接非阻塞隔离**：每客户端设消息条数（`64`）与字节数（`2 MiB`）双预算，扇出路径仅做内存入队；超限时异步标记取消，由连接自身生命周期关闭套接字。
- **外层与内层身份绑定**：服务端在 `relay` 帧写入已认证会话的 `fromDeviceId`；客户端强制校验 `outer.fromDeviceId == inner.senderId`。

## 6. 持久防重放规范

接收端在触发历史记录或剪贴板副作用前，串行化检查并持久化键 `roomId|keyEpoch|senderId|transferId`：
- 消息时间窗：`|now - sentAtMs| <= 5 min`；
- 去重保留期：`10 min`（仅存过期毫秒时间戳，上限 `512` 条，无明文内容）；
- 提交前复核当前配对代际与通道启用状态。

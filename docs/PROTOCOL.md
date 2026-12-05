# FOTA 通信协议规范（v2）

> 本规范对应 **Protocol v2**（Phase 1 安全基线）。旧版（v1）或未加密（`encrypted: false`）入站消息将被接收端直接拒绝。  
> **说明**：流式图片与文件传输属于 **Phase 2 规划**，当前 v2 仅开放 `kind: "text"`。

## 1. 密钥派生与 AEAD 封装

由高熵 `pairKey` 与 `roomId` 通过 **HKDF-SHA256** 派生相互独立的密钥：

- `contentKey = HKDF-SHA256(ikm=pairKey, salt="fota-v2-salt:" + roomId, info="fota-v2-content-key")`
- `relayRoomToken = base64url(HKDF-SHA256(ikm=pairKey, salt="fota-v2-salt:" + roomId, info="fota-v2-relay-room-auth"))`
- `deviceAuthToken = base64url(HKDF-SHA256(ikm=deviceSecret, salt="fota-v2-salt:" + roomId, info="fota-v2-device-auth:" + deviceId))`

业务载荷使用 **AES-256-GCM**（12 字节 `Random.secure()` Nonce），AAD 固定格式：

```text
fota-v2|<roomId>|<senderId>|<recipientId>|<transferId>|<kind>|<sentAtMs>
```

## 2. 局域网设备发现（UDP 广播提示）

- **默认端口**：`53317`（UDP）；心跳间隔 `5s`，超时 `15s`。
- UDP 发现包仅作为局域网地址提示；真正的数据接收与确认一律由 AEAD 加密与端点身份校验保护。

## 3. 局域网直传接口（本地 HTTP Server）

- **默认端口**：`53318`（TCP）；单次文本请求体上限 **`1 MiB`**（超限返回 `413`）。
- `GET /api/v1/ping`：返回 `200 OK` 及设备信息（含 `protocolVersion: 2`）。
- `POST /api/v1/transfer`：接收已认证的 v2 密文载荷：

```json
{
  "protocolVersion": 2,
  "id": "<uuidv4>",
  "roomId": "fota-a1b2c3d4e5f6",
  "senderId": "<uuidv4>",
  "senderName": "Pixel 9",
  "senderPlatform": "android",
  "recipientId": "<target-device-uuid>",
  "kind": "text",
  "sentAtMs": 1733356800000,
  "envelope": {
    "nonce": "<base64-12-bytes>",
    "ciphertext": "<base64>",
    "mac": "<base64-16-bytes>"
  }
}
```

- **成功响应（`200 OK`）**：`{ "status": "received" | "duplicate", "id": "<uuidv4>", "receiverId": "<receiver-device-uuid>" }`
- **校验失败（`403 Forbidden`）**：版本不符、密钥错误、篡改、超时（超出 `±5 min`）或明文降级均返回 `{ "status": "rejected" }`。

## 4. 云端加密中转协议（WebSocket / 公网强制 WSS）

- **连接地址**：`wss://<host>/ws`（仅 `localhost` / `127.0.0.1` / `::1` 允许 `ws://`；禁止在 URL Query 中携带凭据）。
- **连接后首帧认证（5 秒超时）**：

```json
{
  "type": "auth",
  "protocolVersion": 2,
  "roomId": "fota-a1b2c3d4e5f6",
  "roomToken": "<relayRoomToken>",
  "deviceId": "<uuidv4>",
  "deviceAuth": "<deviceAuthToken>",
  "deviceName": "My Windows PC",
  "platform": "windows"
}
```

- **房间与身份校验**：
  - 房间首次创建时绑定 `SHA-256(roomToken)`，后续入房设备必须提供匹配的 `roomToken`；
  - 相同 `deviceId` 重连时必须提供匹配的 `deviceAuth`，否则拒绝连接（防止会话劫持）。
- **透传帧（`type: "relay"`）**：服务端不解析密文内容，通过每客户端有界队列异步转发给目标设备或同房其他设备。

## 5. 防重放与原子去重

LAN 与云端共用 `InboundTransferGuard`：
1. 拒绝 `|now - sentAtMs| > 5 min` 的消息；
2. AEAD 验签通过后，按 `(senderId, transferId)` 原子去重，去重记录保留 `10 min`（覆盖有效期）；
3. 命中去重记录时直接返回幂等确认，不重复写入历史或剪贴板。

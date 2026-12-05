# FOTA 通信协议规范（v1）

## 1. 局域网设备发现（UDP 广播）

- **默认端口**：`53317`（UDP）
- **广播频率**：每 5 秒发送一次心跳包；设备超过 15 秒未收到心跳则标记为局域网离线。
- **消息格式（UTF-8 JSON）**：

```json
{
  "type": "announce",
  "protocolVersion": 1,
  "deviceId": "dev-a1b2c3d4",
  "deviceName": "My Windows PC",
  "platform": "windows",
  "roomId": "fota-default",
  "httpPort": 53318,
  "timestamp": 1733356800000
}
```

## 2. 局域网直传接口（本地 HTTP Server）

- **默认端口**：`53318`（TCP / HTTP）
- **接口列表**：
  - `GET /api/v1/ping`：存活检测，返回 `200 OK` 及设备信息 JSON。
  - `POST /api/v1/transfer`：接收文字/剪贴板/文件载荷。

### 请求体示例（`POST /api/v1/transfer`）

```json
{
  "id": "tx-1733356800000-1",
  "senderId": "dev-a1b2c3d4",
  "senderName": "Pixel 9",
  "senderPlatform": "android",
  "kind": "text",
  "roomId": "fota-default",
  "encrypted": true,
  "payload": "<base64-encoded-payload>",
  "fileName": null,
  "fileSize": 18,
  "createdAt": "2026-12-05T03:30:00Z"
}
```

## 3. 云端加密中转协议（WebSocket）

- **连接地址**：`ws://<host>:8080/ws?room=<roomId>&deviceId=<deviceId>&deviceName=<name>&platform=<platform>`
  - 生产环境使用 `wss://`（TLS 加密）。
- **服务端信令事件**：
  - `peers`：房间内在线设备列表（加入或离开时广播）。
  - `relay`：透传给指定 `targetDeviceId`（为空则广播给房间内其他全部设备）的加密载荷。

### 透传消息示例

```json
{
  "type": "relay",
  "roomId": "fota-default",
  "fromDeviceId": "dev-a1b2c3d4",
  "targetDeviceId": "",
  "payload": {
    "id": "tx-1733356800000-2",
    "kind": "text",
    "encrypted": true,
    "data": "<base64-ciphertext>"
  }
}
```

## 4. 安全与加密规划

- **MVP 阶段**：通过配对密钥（Pair Key）派生对称密钥对载荷进行加解密封装，中转服务器不解析业务内容。
- **进阶阶段**：升级为 `HKDF-SHA256 + AES-256-GCM` 认证加密 + 设备公钥指纹校验，防止局域网/公网中间人攻击。

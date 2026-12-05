# FOTA — 跨平台隔空传送（局域网直连 + 云端加密中转）

FOTA 是一款类似微信输入法「跨设备复制粘贴 / 隔空传送」的跨平台应用，支持**同局域网高速直连**与**跨网络云端加密中转**双通道自动切换。

- **架构规划**：面向 `Android / iOS / Windows / macOS` 四端统一设计
- **当前阶段（Phase 1）**：实现 **Android + Windows** 客户端（Protocol v2 安全基线）与 Go 云端中转服务

## 仓库结构

```text
FOTA/
├── app/             # Flutter 客户端（当前启用 Android + Windows）
├── relay-server/    # Go WebSocket 云端加密中转服务（coder/websocket + 持久成员准入）
└── docs/            # 架构设计 (ARCHITECTURE.md)、协议规范 (PROTOCOL.md) 与审查记录 (reviews/)
```

## 核心安全与功能特性（Phase 1 · Protocol v2）

1. **256 位随机配对密钥 + Ed25519 设备双向认证**：拒绝人为低熵口令，通过结构化 `fota2:` 配对邀请码分发 256 位随机组密钥并互相登记设备 Ed25519 公钥。
2. **AES-256-GCM + 长度前缀 AAD + 已认证 LAN ACK**：每条消息随机 12 字节 Nonce，无歧义长度前缀编码 AAD；LAN 直传请求与响应 ACK 均由设备 Ed25519 私钥签名。
3. **持久元数据防重放**：按 `(roomId, keyEpoch, senderId, transferId)` 分区落盘去重（仅存过期时间戳，零明文落盘），覆盖进程重启与通道并发投递。
4. **默认安全的云端中转**：公网强制 `wss://` 且禁止握手重定向；服务端将房间/成员准入与在线会话分离持久化，隔离慢连接并约束认证前并发。

## 快速开始

### 1. 部署云端中转服务（公网生产必须启用 TLS / WSS）

**方式 A：直接加载 TLS 证书（推荐公网部署）**

```bash
cd relay-server
docker build -t fota-relay .
docker run -d \
  -p 8443:8443 \
  -v fota-relay-data:/data \
  -v /etc/letsencrypt/live/relay.example.com:/certs:ro \
  -e PORT=8443 \
  -e TLS_CERT_FILE=/certs/fullchain.pem \
  -e TLS_KEY_FILE=/certs/privkey.pem \
  --name fota-relay fota-relay
# 客户端填写：wss://relay.example.com:8443/ws
```

**方式 B：本机回环监听 + 本机 Caddy/Nginx 终止 TLS**

若未配置 `TLS_CERT_FILE` / `TLS_KEY_FILE`，`fota-relay` 默认仅绑定 `127.0.0.1`（拒绝直接暴露 `0.0.0.0` 明文端口）：

```bash
cd relay-server
STATE_FILE=./data/relay-state.json go run .
# 默认仅监听 127.0.0.1:8080，由本机受信反向代理对外提供 wss://
```

### 2. 运行与构建 Flutter 客户端（Android / Windows）

```bash
cd app
flutter pub get

# 运行 Windows 桌面端
flutter run -d windows

# 运行 Android 调试端
flutter run -d android
```

> **Android Release 正式签名**：构建对外 Release 前，请参考 `app/android/key.properties.example` 创建本地 `app/android/key.properties`（已被 `.gitignore` 忽略）；未提供正式签名配置时 Gradle 会主动阻断 Release 构建。

## 路线图

- [x] **Phase 1（代码与自动化门禁）**：Protocol v2 AEAD + Ed25519 设备双向认证、持久防重放、WSS 握手防重定向、Go 持久准入与慢连接隔离、Android Release 签名门禁与备份排除规则
- [ ] **Phase 1 发布前实机验收**：注入正式发布签名证书 + Android ↔ Windows 双端真机实测
- [ ] **Phase 2**：云端应用层端到端 ACK 与投递状态机、流式文件/图片分片传输、Windows 系统托盘/快捷键、Android 系统分享菜单
- [ ] **Phase 3**：启用 `iOS` 与 `macOS` 平台构建与系统能力适配

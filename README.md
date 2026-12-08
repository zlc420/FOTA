# FOTA — 跨平台隔空传送（局域网直连 + 云端加密中转）

FOTA 是一款类似微信输入法「跨设备复制粘贴 / 隔空传送」的跨平台应用，支持**同局域网高速直连**与**跨网络云端加密中转**双通道自动切换。

- **架构规划**：面向 `Android / iOS / Windows / macOS` 四端统一设计
- **当前阶段（Phase 1）**：实现 **Android + Windows** 客户端（Protocol v2 安全基线）与 Go 云端中转服务

## 仓库结构

```text
FOTA/
├── app/             # Flutter 客户端（当前启用 Android + Windows）
├── relay-server/    # Go WebSocket 云端加密中转服务（coder/websocket + 持久成员准入）
└── docs/            # 架构设计 (ARCHITECTURE.md)、协议规范 (PROTOCOL.md)、需求与痛点调研 (RESEARCH-*.md) 与审查记录 (reviews/)
```

## 核心安全与功能特性（Phase 1 · Protocol v2）

1. **256 位随机配对密钥 + Ed25519 设备双向认证**：拒绝人为低熵口令，通过结构化 `fota2:` 配对邀请码分发 256 位随机组密钥并互相登记设备 Ed25519 公钥。
2. **AES-256-GCM + 双通道端到端签名 ACK**：每条消息随机 12 字节 Nonce 与无歧义长度前缀编码 AAD；LAN 直传（`FOTA-LAN-ACK-v2`）与云端中转（`FOTA-CLOUD-ACK-v2`）均由接收端 Ed25519 私钥签名回执，按设备独立追踪投递状态并支持 LAN → Cloud 幂等回退。
3. **持久元数据防重放**：按 `(roomId, keyEpoch, senderId, transferId)` 分区落盘去重（仅存过期时间戳，零明文落盘，容量上限 `4096`），覆盖进程重启、云端超时重发与跨通道回退。
4. **多网卡局域网直连 + 移动端呼吸式省电**：多网卡绑定定向子网广播（兼容 Windows WSL2/Hyper-V/VPN 环境），局域网直传强制 `DIRECT` 绕过系统 HTTP 代理防截胡；Android 原生集成 `WifiManager.MulticastLock` 与系统分享菜单（`ACTION_SEND`），并在退入后台空闲后自动释放硬件多播锁与周期广播定时器，实现待机零额外耗电。
5. **高可靠云端中转**：公网强制 `wss://` 且禁止握手重定向，客户端配备带抖动的 `1s..60s` 指数退避重连与前台唤醒恢复；Go 服务端将房间/成员准入与在线会话分离持久化，隔离慢连接并约束认证前并发。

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

- [x] **Phase 1 P0（安全基线与自动化门禁）**：Protocol v2 AEAD + Ed25519 设备双向认证、持久防重放、WSS 握手防重定向、Go 持久准入与慢连接隔离、Android Release 签名门禁与备份排除规则
- [x] **Phase 1 P1（传输可靠性与平台适配）**：云端端到端签名 ACK（`FOTA-CLOUD-ACK-v2`）与逐设备投递状态机、LAN→Cloud 幂等回退、抖动指数退避与前台恢复、多网卡定向广播、Android `MulticastLock` 与系统分享菜单
- [ ] **Phase 1 发布前实机验收**：注入正式发布签名证书 + Android ↔ Windows 双端真机实测
- [ ] **Phase 2**：流式文件/图片分片加密传输（含断点续传）、Go 云端加密离线暂存队列（Offline Inbox）、接收端文件/图片可选直入系统剪贴板与临时缓存自动清理、Android 零权限快传入口（下拉快捷磁贴透明瞬时聚焦发送 + `PROCESS_TEXT` 划词直传）与验证码接收端阅后自动清理、Windows 系统托盘常驻与全局快捷键
- [ ] **Phase 3**：启用 `iOS` 与 `macOS` 平台构建与系统能力适配（iOS Share Extension / 快捷指令、可选 HEIC→JPG 保 EXIF 兼容转换、macOS 菜单栏常驻与 Bonjour mDNS 适配）

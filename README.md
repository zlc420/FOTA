# FOTA — 跨平台隔空传送（局域网直连 + 云端加密中转）

FOTA 是一款类似微信输入法「跨设备复制粘贴 / 隔空传送」的跨平台应用，支持**同局域网高速直连**与**跨网络云端加密中转**双通道自动切换。

- **架构规划**：面向 `Android / iOS / Windows / macOS` 四端统一设计
- **当前阶段（Phase 2 已完成）**：实现 **Android + Windows** 客户端（Protocol v2 双通道文字/大文件分片加密传输、Android 安全分享与 SAF 导出、Windows 托盘与全局热键）与 Go 云端加密中转服务，并提供一键多平台安装包构建工作流

## 仓库结构

```text
FOTA/
├── app/             # Flutter 客户端（当前启用 Android + Windows）
├── relay-server/    # Go WebSocket 云端加密中转服务（含 Docker Compose + Caddy WSS 部署模板）
└── docs/            # 架构设计 (ARCHITECTURE.md)、协议规范 (PROTOCOL.md)、打包部署与双机验收指南 (DEPLOYMENT_AND_TESTING.md)
```

## 核心安全与功能特性（Phase 1 & Phase 2 · Protocol v2）

1. **256 位随机配对密钥 + Ed25519 设备双向认证**：拒绝人为低熵口令，通过结构化 `fota2:` 配对邀请码分发 256 位随机组密钥并互相登记设备 Ed25519 公钥。
2. **AES-256-GCM + 双通道端到端签名 ACK**：每条消息随机 12 字节 Nonce 与无歧义长度前缀编码 AAD；LAN 直传（`FOTA-LAN-ACK-v2`）与云端中转（`FOTA-CLOUD-ACK-v2`）均由接收端 Ed25519 私钥签名回执，按设备独立追踪投递状态并支持 LAN → Cloud 幂等回退。
3. **持久元数据防重放**：按 `(roomId, keyEpoch, senderId, transferId)` 分区落盘去重（仅存过期时间戳，零明文落盘，容量上限 `4096`），覆盖进程重启、云端超时重发与跨通道回退。
4. **流式图片与文件分片端到端加密传输**：支持最大 `20 MiB` 图片/文档/压缩包按 `256 KiB` 分片加密直传或云端停等中转，内置逐片 Ed25519 签名回执、整文件 SHA-256 校验、LAN→Cloud 中断无缝续传、崩溃可恢复 `.commit.json` 原子不覆盖发布。
5. **双端原生系统深度集成**：Android 集成 `WifiManager.MulticastLock`、系统文件选择器、防混淆代理加固的分享菜单（`ACTION_SEND`）及跨重启保留的接收目录 SAF 导出；Windows 原生集成系统托盘常驻、关闭最小化到托盘、`Ctrl+Alt+S` 全局剪贴板快传快捷键及资源管理器高亮定位。
6. **高可靠云端中转**：公网强制 `wss://` 且禁止握手重定向，客户端配备带抖动的 `1s..60s` 指数退避重连与前台唤醒恢复；Go 服务端将房间/成员准入与在线会话分离持久化，隔离慢连接并约束认证前并发。

## 快速开始

> 完整的 **Windows / Android 安装包一键下载、正式签名证书配置、Docker Compose + Caddy 自动 HTTPS 部署及双机实测验收清单** 请参阅 **[docs/DEPLOYMENT_AND_TESTING.md](docs/DEPLOYMENT_AND_TESTING.md)**。

### 1. 一键获取预编译安装包（GitHub Actions）

在 GitHub 仓库 **Actions → FOTA Release & Test Package Builder → Run workflow** 即可一键打包产出：
- `fota-<version>-windows-x64.zip`（Windows 10/11 免安装绿色包，内置 MSVC 运行库）
- `fota-<version>-android-arm64-v8a-*.apk`（Android 手机安装包）
- `fota-<version>-relay-linux-amd64.tar.gz` / `arm64.tar.gz` / `windows-amd64.zip`（云端中转静态可执行文件与部署模板）
- `SHA256SUMS.txt` 校验清单

### 2. 部署云端中转服务（公网生产必须启用 TLS / WSS）

**方式 A：Docker Compose + Caddy 自动签发 Let's Encrypt 证书（推荐）**

```bash
cd relay-server
cp Caddyfile.example Caddyfile
echo "RELAY_DOMAIN=relay.example.com" > .env
docker compose up -d --build
# 客户端填写：wss://relay.example.com/ws
```

**方式 B：直接加载已有 TLS 证书**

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

### 3. 本地开发运行 Flutter 客户端（Android / Windows）

```bash
cd app
flutter pub get

# 运行 Windows 桌面端
flutter run -d windows

# 运行 Android 调试端
flutter run -d android
```

> **Android Release 正式签名**：本地构建 Release 前请参考 `app/android/key.properties.example` 创建 `app/android/key.properties`（已被 `.gitignore` 忽略）；云端自动化打包请在 GitHub Actions Secrets 配置 `ANDROID_KEYSTORE_BASE64` 等 4 项密钥（详见 `docs/DEPLOYMENT_AND_TESTING.md`）。

## 路线图

- [x] **Phase 1 P0（安全基线与自动化门禁）**：Protocol v2 AEAD + Ed25519 设备双向认证、持久防重放、WSS 握手防重定向、Go 持久准入与慢连接隔离、Android Release 签名门禁与备份排除规则
- [x] **Phase 1 P1（传输可靠性与平台适配）**：云端端到端签名 ACK（`FOTA-CLOUD-ACK-v2`）与逐设备投递状态机、LAN→Cloud 幂等回退、抖动指数退避与前台恢复、多网卡定向广播、Android `MulticastLock` 与文本分享菜单
- [x] **Phase 2（流式文件快传与桌面常驻）**：流式文件/图片分片加密传输（`256 KiB` 分片 + SHA-256 完整性 + LAN→Cloud 续传 + 崩溃可恢复原子发布）、Android 图片/文件分享与 SAF 导出、Windows 系统托盘常驻与 `Ctrl+Alt+S` 全局快捷键
- [x] **自动化多端发行打包与部署模板**：GitHub Actions 一键产出 Windows `x64` / Android `arm64` / Go Relay 压缩包与 `SHA256SUMS.txt`、Docker Compose + Caddy `wss://` 部署栈
- [ ] **发布前实机验收**：注入正式发布签名证书 + Android ↔ Windows 双端真机实测
- [ ] **Phase 3**：启用 `iOS` 与 `macOS` 平台构建与系统能力适配

# FOTA — 跨平台隔空传送（局域网直连 + 云端加密中转）

FOTA 是一款类似微信输入法「跨设备复制粘贴 / 隔空传送」的跨平台应用。支持**同局域网高速直连**与**跨网络云端加密中转**双通道自动切换。

- **架构规划**：面向 `Android / iOS / Windows / macOS` 四端统一设计
- **当前阶段（Phase 1）**：优先实现 **Android + Windows** 客户端与轻量级 Go 云端中转服务

## 仓库结构

```text
FOTA/
├── app/             # Flutter 客户端（当前启用 Android + Windows）
├── relay-server/    # 轻量级 Go WebSocket 云端加密中转服务（纯标准库，支持 Docker）
└── docs/            # 架构设计 (ARCHITECTURE.md) 与通信协议 (PROTOCOL.md)
```

## 核心特性（MVP 骨架）

1. **局域网自动发现与直传**：通过 UDP 广播（默认端口 `53317`）自动发现同配对组设备，并通过内置 HTTP 服务（默认端口 `53318`）直传。
2. **云端加密中转**：通过 `relay-server` 的 WebSocket 房间实现跨网络实时转发；载荷在客户端按配对密钥加密，服务端零明文落盘。
3. **智能双通道路由**：同一局域网优先直连；跨网络或直连失败自动回退到云端中转。
4. **剪贴板快传体验**：支持一键发送本机剪贴板，以及收到文字后自动写入剪贴板。

## 快速开始

### 1. 启动云端中转服务（可选，仅跨网时需要）

```bash
cd relay-server
go run .
# 默认监听 :8080，WebSocket 地址为 ws://<server-ip>:8080/ws
```

或使用 Docker 部署：

```bash
cd relay-server
docker build -t fota-relay .
docker run -d -p 8080:8080 --name fota-relay fota-relay
```

### 2. 运行 Flutter 客户端（Android / Windows）

```bash
cd app
flutter pub get

# 运行 Windows 桌面端
flutter run -d windows

# 运行 Android 设备/模拟器
flutter run -d android
```

## 路线图

- [x] **Phase 1**：项目架构、协议规范、Android + Windows Flutter 客户端骨架、局域网直连、Go 云端中转服务与自动化测试
- [ ] **Phase 2**：文件/图片分片传输与进度条、AES-256-GCM 认证加密、Windows 系统托盘与全局快捷键、Android 系统分享菜单
- [ ] **Phase 3**：启用 `iOS` 与 `macOS` 平台构建与系统能力适配

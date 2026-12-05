# FOTA 架构设计文档

FOTA 是一款跨平台**隔空传送（剪贴板同步 + 文字/图片/文件快传）**应用，灵感来自微信输入法「跨设备复制粘贴」与局域网隔空传输工具。

## 1. 平台规划与分阶段目标

整体架构面向 **Android / iOS / Windows / macOS** 四端统一设计，采用分层解耦：

| 阶段 | 目标平台 | 核心能力 |
| :--- | :--- | :--- |
| **Phase 1（当前）** | **Android + Windows** | 局域网自动发现与高速直连、云端加密中转、剪贴板文字快传、传输历史、设备配对 |
| **Phase 2** | **Android + Windows 增强** | 系统分享菜单接入、Windows 系统托盘与全局快捷键、大文件分片断点续传、AES-256-GCM 完整加密 |
| **Phase 3** | **iOS + macOS 扩展** | 复用全部核心业务层，补充 iOS Share Extension / macOS 菜单栏常驻与 Bonjour mDNS 适配 |

## 2. 系统总体架构

```mermaid
flowchart TB
    subgraph Client["Flutter 客户端 (Android / Windows / 预留 iOS & macOS)"]
        UI["UI 层 (Home / History / Settings)"]
        Router["智能传输路由器 (TransferRouter)"]
        Clipboard["剪贴板与文件服务"]
        Crypto["端到端加密模块 (E2EE)"]
        LAN["局域网引擎 (UDP 发现 + 本地 HTTP 直传)"]
        Cloud["云端中转客户端 (WebSocket 长连接)"]
        Platform["平台抽象层 (PlatformAdapter)"]
    end

    subgraph Peer["对端设备 (同一配对组)"]
        PeerLAN["对端局域网 HTTP Server"]
        PeerCloud["对端 WebSocket 客户端"]
    end

    subgraph Server["云端中转服务 (relay-server / Go)"]
        Hub["Room Hub (按配对组路由密文，零明文落盘)"]
    end

    UI --> Router
    Clipboard --> Router
    Router --> Crypto
    Crypto --> LAN
    Crypto --> Cloud
    LAN <-->|"同局域网优先直连"| PeerLAN
    Cloud <-->|"跨网络自动切换"| Hub
    Hub <--> PeerCloud
    Platform -.-> UI
```

## 3. 智能双通道路由策略（两者结合）

发送任意内容（剪贴板文字 / 文件）给目标设备时，`TransferRouter` 按以下优先级执行：

1. **局域网直连（LAN Direct）**：
   - 条件：目标设备最近通过 UDP 局域网广播上报在线，且局域网地址可达。
   - 优点：零外网流量、局域网满速传输大文件、低延迟。
2. **云端加密中转（Cloud Relay）**：
   - 条件：目标设备不在同一局域网，或局域网直连超时/失败。
   - 优点：手机 5G 与公司/家中电脑跨网络依然能实现“复制即传”。
   - 隐私保护：内容在客户端加密后发送，中转服务端仅按 `roomId` 透传密文帧，不持久化明文数据。

## 4. 目录结构

- `app/`：Flutter 跨平台客户端
  - `lib/core/`：配置、数据模型、加密接口、平台抽象层
  - `lib/services/`：局域网发现、局域网直传、云端 WebSocket 中转、路由调度、剪贴板服务
  - `lib/ui/`：Material 3 页面与组件
- `relay-server/`：轻量级 Go 云端中转服务（纯标准库、单二进制、支持 Docker）
- `docs/`：架构与通信协议规范

# FOTA 打包下载、云端中转部署与双机实测验收指南

本文档提供 **Android + Windows 客户端安装包一键获取**、**正式签名证书注入说明**、**Go 云端加密中转服务（WSS）部署步骤**，以及**物理双机全链路验收清单**。

---

## 1. 一键生成并下载 Windows & Android 安装包

仓库已配置多平台自动化打包工作流 `.github/workflows/release.yml`（`FOTA Release & Test Package Builder`）：

### 方式 A：GitHub Actions 手动一键打包（支持测试签名即刻联调）
1. 打开 GitHub 仓库 → **Actions** → 选择左侧 **FOTA Release & Test Package Builder** → 点击 **Run workflow**。
2. 填写参数：
   - `version_label`：例如 `v0.2.0-rc1`
   - `publish_github_release`：勾选后将自动创建/更新带 **Pre-release** 标识的 GitHub Release 页面，方便手机和电脑直接点击链接下载。
   - `allow_ephemeral_test_signing`：默认 `true`（未配置正式签名密钥时自动使用 1 天有效期临时测试证书签名并标注 `UNVERIFIED-TEST-KEY`）。
3. 工作流完成后，可在该次运行底部的 **Artifacts** 下载整合压缩包 `fota-dist-<version>`（若勾选了 `publish_github_release`，也可直接在仓库 **Releases** 页面下载单个文件）：
   - `fota-<version>-windows-x64.zip`：Windows 10/11 64 位免安装绿色包（解压后双击 `fota_app.exe` 即可运行，已内置 MSVC 运行库）。
   - `fota-<version>-android-arm64-v8a-*.apk`：Android 手机真机安装包（主流 ARM64 机型）。
   - `fota-<version>-android-x86_64-*.apk`：Android PC 模拟器安装包。
   - `fota-<version>-relay-linux-amd64.tar.gz` / `arm64.tar.gz` / `windows-amd64.zip`：云端加密中转服务端静态二进制及部署配置。
   - `SHA256SUMS.txt` & `BUILD-MANIFEST.txt`：产物 SHA-256 哈希与签名模式清单。

> **⚠️ 临时测试签名升级提示**：当使用 `UNVERIFIED-TEST-KEY` 临时签名包联调时，每次打包生成的测试证书不同；安装新测试包前请先在手机上卸载旧版测试包。配置下方第 2 节的正式签名密钥后即可无缝覆盖升级并保留配对数据。

---

## 2. 配置 Android 正式发布签名密钥（GitHub Secrets）

推送正式版本标签（`v*`，如 `v0.2.0`）时，工作流强制要求配置你自己的正式签名密钥（绝不入库代码仓库）：

1. 在你本机生成正式签名库（请妥善离线备份 `.jks` 文件与密码）：
   ```bash
   keytool -genkeypair -v \
     -keystore fota-release.jks \
     -alias fota_release \
     -keyalg RSA -keysize 4096 -validity 10000
   ```
2. 将 `.jks` 编码为单行 Base64：
   - Linux / macOS：`base64 -w0 fota-release.jks`（macOS 使用 `base64 -i fota-release.jks | tr -d '\n'`）
   - Windows PowerShell：`[Convert]::ToBase64String([IO.File]::ReadAllBytes("fota-release.jks"))`
3. 在 GitHub 仓库 **Settings → Secrets and variables → Actions → New repository secret** 中添加以下 4 项：
   - `ANDROID_KEYSTORE_BASE64`：上一步输出的 Base64 字符串
   - `ANDROID_STORE_PASSWORD`：Keystore 密码
   - `ANDROID_KEY_ALIAS`：别名（如 `fota_release`）
   - `ANDROID_KEY_PASSWORD`：密钥密码

配置完成后，无论是手动触发 `Run workflow` 还是推送 `git tag v0.2.0 && git push origin v0.2.0`，都会自动产出正式签名的 `*-release.apk` 并支持手机端覆盖升级。

---

## 3. 部署云端加密中转服务（跨网络 WSS 通道）

> 若仅在同一 Wi-Fi / 局域网内测试，无需部署云端中转，Android 与 Windows 会通过局域网发现自动直连。跨网（如手机切 4G/5G 流量）则需一台拥有公网域名与 80/443 端口的云服务器。

### 推荐方案：Docker Compose + Caddy 自动申请 HTTPS/WSS 证书
1. 将仓库 `relay-server/` 目录（或产物包中的 `fota-relay-linux-amd64`）上传至云服务器，并将域名（例如 `relay.yourdomain.com`）A 记录解析至服务器公网 IP。
2. 在 `relay-server/` 目录准备配置并启动：
   ```bash
   cd relay-server
   cp Caddyfile.example Caddyfile
   echo "RELAY_DOMAIN=relay.yourdomain.com" > .env
   docker compose up -d --build
   ```
3. 验证健康检查：
   ```bash
   curl -fsSL https://relay.yourdomain.com/healthz
   # 返回 ok 即表示 TLS 证书与中转服务就绪
   ```
4. 客户端采用**官方云端自动下发、免手动填写 URL**设计：
   - 未启用官方云端服务时，客户端顶部自动显示「云端不可用」，同一 Wi‑Fi / 热点下默认走局域网高速直连。
   - 部署好官方云端中转后，在 GitHub 仓库 **Settings → Secrets and variables → Actions → Variables** 中新建变量 `FOTA_OFFICIAL_RELAY_URL`（值为 `wss://relay.yourdomain.com/ws`），之后打包生成的 Android / Windows 客户端即内置官方云端服务，客户端自动显示「云端可用」并在有局域网时优先局域网、无局域网时自动切换云端中转。

---

## 4. Android ↔ Windows 双机实测验收清单

完成以下 5 步即可完整闭环双端真机验收：

- [ ] **步骤 1：8 位数字码一键双向配对**
  - 将手机与电脑连接同一 Wi‑Fi（或手机开启热点供电脑连接），分别打开 FOTA（确认手机端顶部自动显示真实手机型号而非 `localhost`，Windows 端呈现与手机一致的竖屏精致窗口）。
  - 在任意一端「设备配对」框内输入另一端屏幕显示的 **8 位数字配对码** 并点击「连接」，确认**两端同时**变为「已配对」并在「我的设备」中显示对方「局域网在线」。
- [ ] **步骤 2：同局域网直连文字与剪贴板快传**
  - 测试双向发送文字与「一键发送剪贴板」，核对发送端「记录」页状态变为「对端已接收」；开启「收到文字后自动写入剪贴板」后可在对端直接粘贴。
- [ ] **步骤 3：Windows 系统托盘常驻与 `Ctrl+Alt+S` 全局快捷键**
  - 点击 Windows 窗口右上角关闭按钮，确认窗口最小化隐藏至右下角系统托盘而不退出进程。
  - 在任意其他窗口复制一段文字，按下 `Ctrl+Alt+S`（或右键托盘图标点击「一键发送剪贴板」），确认 Android 端即时收到。
- [ ] **步骤 4：多分片大文件/图片加密直传与导出定位**
  - 在 Android 相册或文件管理器任选一张高清原图或 `5~20 MiB` PDF/压缩包 → 点击系统「分享」→ 选择 **FOTA**，确认自动跳转「隔空传」首页展示待发附件卡片后点击「发送文件」。
  - 在 Windows 端「记录」页点击已收文件右侧定位按钮，确认资源管理器自动打开 `Downloads\FOTA` 并高亮选中该文件，校验文件可正常打开且字节大小一致。
  - 反向从 Windows 端点击「选择文件」发送至 Android 端，在 Android「记录」页验证**清空内存记录或杀进程重启 FOTA 后**，「已保存的接收文件」区域仍保留该文件，点击导出按钮可通过系统 SAF 另存至手机「下载」目录。
- [ ] **步骤 5：跨网络云端加密中转与半途断网无缝续传（需已配置第 3 节 `FOTA_OFFICIAL_RELAY_URL`）**
  - 关闭手机 Wi-Fi 切换至 4G/5G 蜂窝网络，确认双端顶部显示「云端可用」且对端切换为「云端在线」，测试文字与文件跨网端到端加密互传。
  - 在 Wi-Fi 环境下发起一个 `10~20 MiB` 文件传输，在分片进度进行到一半时关闭手机 Wi-Fi，确认发送端自动无缝切换至「云端中转」续传剩余分片并最终送达。

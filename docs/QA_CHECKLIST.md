# FOTA 发布前独立 QA 必测场景清单（Release Gate Checklist）

每次发布新版本前，独立 QA 测试员必须逐项验证以下真实用户场景（自动化回归测试 + Windows/Android CI 实机编译与门禁），**任一项不通过均不得打包发布**：

## 1. 多终端 8 位配对矩阵（3+ 台设备）
- [ ] **正向加第 3 台（Host 复用）**：A↔B 已配对，C 输入 A 的 8 位配对码 → A 同时保留 B 和 C，A↔B 不断连、A↔C 正常通信。
- [ ] **反向加第 3 台（Joiner 复用）**：A↔B 已配对，**已配对的 A** 输入全新空设备 C 的 8 位配对码 → C 采纳 A 的房间密钥，B 不被挤下线，A 同时保留 B 和 C。
- [ ] **三端全互联（Mesh）**：B 再与 C 配对 → A、B、C 三台设备两两互通，互发文字和文件均成功。
- [ ] **安全隔离与精准单端解绑（v0.4.10）**：未参与配对的第 3 台设备不会被泄漏到新设备的 `trustedPeers`；解绑单台设备时**仅移除该选中终端**、发送云端 `revoke` 并立即拦截其后续收发，同时**其余已配对设备不受影响、持续在线互通**；解绑最后一台设备时自动轮换 `(roomId, pairKey)`。

## 2. 跨端剪贴板静默同步矩阵（免打扰）
- [ ] **PC ↔ PC 文字自动同步（含抢锁重试）**：模拟源软件短暂占用剪贴板锁（首次读取返回 `null`），自动重试后成功同步给已配对电脑。
- [ ] **PC ↔ PC 截图位图自动同步（`PNG` / `CF_DIB`）**：微信截图 / Snipaste / PixPin / `Win+Shift+S` 进剪贴板后自动压缩为 PNG 同步，相同截图 SHA-256 去重不重复发送，接收端写入 `CF_HDROP` + `CF_DIB` + `PNG` + `FOTA_SELF_CLIPBOARD` 防回环。
- [ ] **剪贴板静默免打扰**：同步剪贴板文字和自动截图（`screenshot_*.png` / `screenshot_*.bmp`）时，**不弹系统通知、不弹顶部横幅**（但历史记录中仍保留可查）。
- [ ] **真实文件/相册原图保留通知**：主动发送普通文件或相册原图（如 `IMG_001.jpg`、`报告.pdf`）时，接收端**正常弹出通知事件**方便点击打开。

## 3. 批量文件接收与记录去重矩阵
- [ ] **Android 默认免弹窗自动保存**：未设置自定义 SAF 目录时，照片/视频/普通文件自动异步写入公共目录（`Pictures/FOTA`、`Movies/FOTA`、`Download/FOTA`，特殊 MIME 降级到 `Download/FOTA`），无需逐个点击保存。
- [ ] **批量接收记录去重**：连续接收多张图片/文件（含 Android `/data/user/0` vs `/data/data` 路径别名），记录页每个文件严格只显示 **1 条记录**，不重复刷屏。

## 4. 快捷发送与大小策略矩阵（v0.4.6 ~ v0.4.8）
- [ ] **首页「传照片」入口一致**：首页隔空快传区同时展示「传照片」「选择文件」「发送剪贴板」，340px 窄屏 0 溢出。
- [ ] **局域网无限大小 / 云端 200MB 上限**：局域网直传 >20MB 文件成功；云端中转 >200MB 文件被拦截并提示上限。
- [ ] **防手机误离线（桌面端保活探测）**：桌面端每 15s 自动向静默超过 12s 的已配对局域网设备发轻量 HTTP `/ping`，手机后台零定时也能保持在线状态。
- [ ] **桌面端 `Ctrl+V` 粘贴单/多文件与截图**：在首页按 `Ctrl+V` 自动暂存剪贴板文件/截图；在单设备对传页按 `Ctrl+V` 直接发送；纯文本粘贴不受影响。
- [ ] **桌面端 `Enter` 发送 / `Shift+Enter` 换行**：首页与对传页输入框支持 `Enter` 直接发送、`Shift+Enter` 换行，中文输入法组词期间不误发。
- [ ] **对传页拖入直发 + 气泡直开**：在单设备对传页拖入文件直接发给该设备（不弹选设备窗）；点击已接收文件/图片气泡直接打开/导出。

## 5. 云端零知识元数据加密矩阵（v0.4.9）
- [ ] **云端全帧 `sealed_v1` 密文封包**：经云端中转发送文字与多分片文件时，所有 `type == 'relay'` 报文 `payload` 仅包含 `frameKind: 'sealed_v1'` 与 `envelope`，在线路抓包中零泄露文件名、MIME、文件大小、`fileSha256`、`file_chunk`/`file_ack` 或明文正文，且单帧字节数严格低于 `1 MiB` (`MaxMessageBytes`)。
- [ ] **AAD 绑定与恶意中转篡改拦截**：`unsealCloudPayload` 严格校验 `fota-sealed-v1|roomId|senderId|recipientId` AAD，拒绝被篡改的 `ciphertext`/`mac` 或跨房间/跨设备重放；`CloudRelayService` 丢弃被中转站篡改的 `sealed_v1` 帧。

## 6. 平台原生与 CI 门禁
- [ ] `flutter analyze`：0 error / 0 warning。
- [ ] `flutter test`：全量单测 + 独立 QA 回归测试 100% 通过。
- [ ] `go vet` & `go test -race`：Go Relay 服务端 0 数据竞争。
- [ ] `windows-latest` CI：Release `.exe` 编译通过、UTF-16 中文标题/托盘校验通过、Windows 单元测试通过。
- [ ] `Android` CI：Signed Release APK 编译与 Manifest 权限校验通过。

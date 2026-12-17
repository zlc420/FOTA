# FOTA 发布前独立 QA 必测场景清单（Release Gate Checklist）

每次发布新版本前，独立 QA 测试员必须逐项验证以下真实用户场景（自动化回归测试 + Windows/Android CI 实机编译与门禁），**任一项不通过均不得打包发布**：

## 1. 多终端 8 位配对矩阵（3+ 台设备）
- [ ] **正向加第 3 台（Host 复用）**：A↔B 已配对，C 输入 A 的 8 位配对码 → A 同时保留 B 和 C，A↔B 不断连、A↔C 正常通信。
- [ ] **反向加第 3 台（Joiner 复用）**：A↔B 已配对，**已配对的 A** 输入全新空设备 C 的 8 位配对码 → C 采纳 A 的房间密钥，B 不被挤下线，A 同时保留 B 和 C。
- [ ] **三端全互联（Mesh）**：B 再与 C 配对 → A、B、C 三台设备两两互通，互发文字和文件均成功。
- [ ] **安全隔离与解绑**：未参与配对的第 3 台设备不会被泄漏到新设备的 `trustedPeers`；解绑单台设备后立即轮换 `(roomId, pairKey)` 并清空活跃配对码，防并发重放。

## 2. 跨端剪贴板静默同步矩阵（免打扰）
- [ ] **PC ↔ PC 文字自动同步（含抢锁重试）**：模拟源软件短暂占用剪贴板锁（首次读取返回 `null`），自动重试后成功同步给已配对电脑。
- [ ] **PC ↔ PC 截图位图自动同步（`PNG` / `CF_DIB`）**：微信截图 / Snipaste / PixPin / `Win+Shift+S` 进剪贴板后自动压缩为 PNG 同步，相同截图 SHA-256 去重不重复发送，接收端写入 `CF_HDROP` + `CF_DIB` + `PNG` + `FOTA_SELF_CLIPBOARD` 防回环。
- [ ] **剪贴板静默免打扰**：同步剪贴板文字和自动截图（`screenshot_*.png` / `screenshot_*.bmp`）时，**不弹系统通知、不弹顶部横幅**（但历史记录中仍保留可查）。
- [ ] **真实文件/相册原图保留通知**：主动发送普通文件或相册原图（如 `IMG_001.jpg`、`报告.pdf`）时，接收端**正常弹出通知事件**方便点击打开。

## 3. 批量文件接收与记录去重矩阵
- [ ] **Android 默认免弹窗自动保存**：未设置自定义 SAF 目录时，照片/视频/普通文件自动异步写入公共目录（`Pictures/FOTA`、`Movies/FOTA`、`Download/FOTA`，特殊 MIME 降级到 `Download/FOTA`），无需逐个点击保存。
- [ ] **批量接收记录去重**：连续接收多张图片/文件（含 Android `/data/user/0` vs `/data/data` 路径别名），记录页每个文件严格只显示 **1 条记录**，不重复刷屏。

## 4. 平台原生与 CI 门禁
- [ ] `flutter analyze`：0 error / 0 warning。
- [ ] `flutter test`：全量单测 + 独立 QA 回归测试 100% 通过。
- [ ] `go vet` & `go test -race`：Go Relay 服务端 0 数据竞争。
- [ ] `windows-latest` CI：Release `.exe` 编译通过、UTF-16 中文标题/托盘校验通过、Windows 单元测试通过。
- [ ] `Android` CI：Signed Release APK 编译与 Manifest 权限校验通过。

# PhoneLens —— 手机拍照直连 DeepSeek Harness

> 手机拍照 / 录像 / 实时取景，一键送达本机 **dsh** 会话，成为模型可直接消费的图片输入；模型也能反过来调用手机相机（默认逐次审批）。

![](assets/screenshots/hero-overlay.png)

- **主机插件**（`packages/phone-lens`）：dsh 双面插件——host 半边是 Node HTTP + WebSocket 接收服务，client 半边在 Web UI 右下角挂悬浮取景小窗
- **手机 App**（`packages/app`）：Flutter / Android，扫码配对、实时取景、拍照与录像上传

链路为局域网 HTTP/WebSocket，扫码一次性配对；USB 网络共享复用同一协议。支持 dsh Web 与 dsh 0.4.0 桌面端（同时兼容 0.2.x / 0.3.x）。

---

## ✨ 特性

- **扫码配对**：一次性 8 位配对码，15 分钟有效，临期自动刷新；设备 token 只存 SHA-256

![](assets/screenshots/pair-qr.png)

- **实时取景**：手机以 MJPEG over WebSocket 推流，电脑端悬浮小窗 / 独立取景页实时显示
- **取景控制**：捏合缩放、闪光灯三态、点击对焦、长按锁定

![](assets/screenshots/viewfinder-zoom.png)

![](assets/screenshots/viewfinder-focus.png)

- **双端快门**：任一端按快门，同一条上传 → 注入管线
- **注入会话**：照片自动写入 dsh 会话输入框，模型下一轮直接看到；目标会话可锁定（默认「最近活跃」）

![](assets/screenshots/inject-draft.png)

- **模型相机工具**：在会话里说「用手机拍一张现在的屏幕」，模型即可调用 `phone_take_photo` / `phone_camera_pause` / `phone_camera_resume` 自己完成拍照，照片直接进会话；每次调用默认弹审批卡片确认，免确认须在设置里显式开启；远程拍照时手机震动提醒
- **投递模式**：注入对话 / 保存到指定文件夹 / 两者

![](assets/screenshots/delivery-modes.png)

- **上传队列**：拍照与上传解耦，断网时照片进后台队列不丢片，网络恢复自动续传；队列页可查看进度、逐张取消、失败重试
- **上传画质五档**：原图 / 高 / 中(默认) / 低 / 极低
- **视频录制**：取景页长按快门 1.5 秒开始录像（进度环 + 提示），再点快门停止，最长 60 秒；视频画质 360P / 720P / 1080P 可选；录像只保存到电脑端保存目录，历史记录页支持用其他应用打开 / 保存相册
- **远程连接（实验，默认关闭）**：支持扫码(v2)或手动输入 `https://域名:443:配对码` / `[IPv6地址]:端口:配对码` 连接远程 host（需电脑端配置反向代理 / 隧道或虚拟局域网）；与局域网连接严格隔离、互不影响；远程模式不推流预览
- **IPv6 公网直连**：电脑端有全局 IPv6 时自动发现并生成远程 v2 配对码（配置 `remote.enabled: true` + `remote.host: '::'` 即可，自动码走 http 仅建议实验/可信网络；公网长期使用建议域名 + TLS 反代并填 `remote.publicHost`）
- **虚拟网 / 远程配对码（EasyTier）**：电脑端接入 EasyTier 等虚拟网时，终端与 Web 面板额外显示一张「虚拟网 / 远程配对码」；手机接入同一虚拟网并开启「远程连接(实验)」后直接扫码即可（无需手输 IP + 8 位码），走远程策略不推流预览
- **仅 P2P 直连（默认开启）**：`设置 → 连接与配对 → 仅 P2P 直连（避免中转流量）`；电脑端通过 EasyTier（`easytier-cli`）检测到手机是 P2P 直连还是经中继转发——经中继时自动断开并提示，打洞直连恢复后自动重连；局域网/域名直连不受影响
- **照片加工**：裁剪、90° 旋转、画笔标注、马赛克

![](assets/screenshots/crop-pen-mosaic.png)

- **相册批量连续裁剪**：多选后逐张「下一张」→ 裁剪 → 上传，一口气处理整批
- **多设备并存**：多台手机同时配对，电脑端切换预览，手机端「设为主机」一键抢占

![](assets/screenshots/multi-device.png)

- **心跳保活**：双端互唤醒心跳，自动识别半开连接并重连
- **空闲自动关相机**：默认 5 分钟，可调 1 / 5 / 30 / 永不；再点快门首击唤醒、二击拍摄
- **发送历史三档**（仅上传 / 图片与视频留档 / 不留痕迹）+ 可选自动清理
- **App 内检查更新**（Gitee / GitHub 双源），有新版时设置页亮角标

![](assets/screenshots/settings-hub.png)

![](assets/screenshots/settings-capture.png)

- **降级取景页**：`http://127.0.0.1:8791/view.html` 不依赖 dsh，支持画中画置顶小窗

### 工作 (Beta)

手机不止是相机，还能直接参与 dsh 会话：

- **实时对话**：手机上看到完整会话气泡（Markdown / LaTeX 公式渲染）、工具调用两级折叠与已编辑文件摘要，跟模型来回对话、发图（自动压缩 ≤1.2MB）
- **审批与提问**：模型要跑危险操作时手机弹审批卡、要澄清时弹问题选项卡；多台手机同时在线时「先答先生效」，另一端自动撤卡
- **斜杠命令与 @ 引用**：输入 `/` 弹命令面板（不进模型上下文），`@` 引用项目文件与其他会话
- **会话管理**：新建 / fork（AI 回答尾部一键分叉子会话）/ 复制原文 / 归档，全部从手机操作
- **多设备协作**：多台手机连同一台电脑互不干扰，会话页右上角设备卡片显示每台设备正在哪个会话（本会话高亮 / 同项目次级 / 其他项目无强调）
- **工作文件**：会话产物按需下载，支持原生预览与「用其他应用打开」（兼容国产 ROM 默认应用劫持）；历史页按工作区管理下载文件

---

## 🧭 新人快速安装（非开发者）

### 1. 手机端

1. 打开 [Releases](https://github.com/yxqfg/phone-lens/releases)（国内可走 [Gitee 镜像](https://gitee.com/qianfengbingtang/phone-lens/releases)）
2. 下载最新版 `app-release.apk` 并安装（arm64-v8a）
3. 打开 PhoneLens

### 2. 电脑端

```powershell
dsh plugin --profile web add phone-lens
```

重启 `dsh web` 即可。也可以用预构建 tarball：

```powershell
dsh plugin --profile web add https://github.com/yxqfg/phone-lens/releases/latest/download/phone-lens.tgz
```

或从源码（管理员 PowerShell）：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\dev-install.ps1
```

### 3. 配对

手机扫电脑端二维码（dsh 终端 ASCII 码，或 Web UI 小窗）→ 配对成功 → 取景页拍照或「启动预览」。

> 手机没装 App？电脑端小窗「点此扫码下载」直接扫码下载 APK。

## 🚀 快速开始（开发）

```powershell
# 主机插件：构建并装进 dsh web profile（需要 pnpm）
powershell -ExecutionPolicy Bypass -File scripts\dev-install.ps1

# 手机 App（需 Flutter SDK）
powershell -ExecutionPolicy Bypass -File scripts\adb-install.ps1 -Run
```

重启 `dsh web` 后终端打印配对二维码。

```powershell
# 防火墙（首次，管理员）：放行 8791（仅私有网段）
powershell -ExecutionPolicy Bypass -File scripts\firewall.ps1

# 无手机冒烟验证电脑端
cd packages\phone-lens; $env:LENS_DATA_DIR="$PWD\.smoke-data"; node lib\dev.js   # 终端 A
node scripts\smoke\smoke.mjs 8791                                              # 终端 B
```

完整使用说明见 [`docs/usage.md`](docs/usage.md)。

## 📁 目录结构

```
.
├── README.md
├── LICENSE                      # MIT
├── docs/
│   ├── protocol.md              # 传输协议：配对/上传/取景（HTTP + WS）
│   └── usage.md                 # 使用说明：日常操作与常见问题
├── packages/
│   ├── phone-lens/               # dsh 双面插件（电脑端主体，包名 phone-lens）
│   │   ├── src/                 #   host 半边（Node）：server / inject / store
│   │   ├── lib/client.js        #   browser 半边：Web UI 悬浮取景小窗
│   │   └── package.json         #   dsh.bundle.patch + dsh.client 声明
│   └── app/                     # Flutter 手机端
│       ├── lib/core/            #   HTTP 客户端 / WS uplink / 上传队列 / 检查更新
│       └── lib/features/        #   配对、取景、裁剪、上传队列、历史、设置、关于
└── scripts/
    ├── dev-install.ps1          # 把插件装进 dsh web profile
    ├── firewall.ps1             # 放行 8791（仅私有网段）
    ├── adb-install.ps1          # flutter build apk + adb install
    └── smoke/                   # 协议冒烟测试
```

> 注：插件包名与目录名统一为 **`phone-lens`**，应用显示名为 **PhoneLens**。

## 🛠️ 开发

```bash
# 主机插件
cd packages/phone-lens
pnpm install
pnpm build            # tsdown 构建 lib/index.js + lib/dev.js

# 手机 App
cd packages/app
flutter pub get
flutter run           # 或 flutter build apk --release
```

## 🛡️ 安全要点

- **安全要点**
  - 回环（127.0.0.1）免鉴权；非回环必须设备 token（配对签发，只存 SHA-256）
  - 配对码一次性 + TTL，签发即焚；`/ws/view`、`/view.html`、`/qr*` 仅回环
  - 上传白名单 JPEG/PNG，双验 Content-Type + magic bytes，≤10MB（可配）；视频走独立的 `POST /upload-video`（MP4 校验、独立大小上限默认 100MB、只写保存目录）
  - 远程接入面 `remote.enabled` 默认关闭：独立监听端口（默认 8792，只绑 127.0.0.1 供反代/隧道）、域名 Host 白名单、**不享有 loopback 特权**、不暴露 `/qr*` 等本机路由
  - 「仅 P2P 直连」守卫（`p2pGuard`，默认开启但只对带 `X-LM-P2P-Only: 1` / `p2pOnly=1` 标记的新版 App 生效）：host 调 `easytier-cli -o json peer` 读 `cost`（`p2p`/`Local` 放行，`relay(N)`/`ring` 拒绝，HTTP 503 `P2P_RELAY_BLOCKED` / WS close 4009）；旧客户端零影响
  - 模型相机工具默认逐次审批；安全披露方式见 [SECURITY.md](SECURITY.md)

## 📄 许可

[MIT](LICENSE)。参与开发请阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 与 [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)。

## 🏷️ 版本

当前 `v1.4.0`，详见 [CHANGELOG.md](CHANGELOG.md)。

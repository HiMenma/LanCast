# LanCast — 局域网低延迟屏幕串流（Mac → Windows 4K / Mac → Mac）

[English](README.md) | [简体中文](README.zh-CN.md)

局域网 4K 低延迟屏幕投屏工具：
- **Mac 发送端**：ScreenCaptureKit 采集 + VideoToolbox 硬编（HEVC Main / H.264 High）+ 自研 UDP 分片 / RS-FEC / AES-128-GCM / TCP 控制与配对。
- **Windows 4K 接收端（纯 Go 标准库零第三方依赖）**：从 Mac 交叉编译（`syscall.SyscallN` / `NewLazyDLL` 调 Win32/COM），MF H.264 MFT（DXVA GPU 路径）或可选 FFmpeg `d3d11va` 管道解码，D3D11 全屏 PerMonitorV2 渲染（Mitchell-Netravali 缩放 + BT.709 + 纯黑边 + backbuffer BMP 自截图）。
- **Mac → Mac 接收端（与发送端同一个 `.app`）**：SwiftUI Liquid Glass 主窗口 + VideoToolbox 硬解 + `AVSampleBufferDisplayLayer`（`DisplayImmediately`、无 `controlTimebase`）全屏/窗口渲染 + HUD。

## 目录

- [实测性能数据](#实测性能数据)
- [架构](#架构)
- [构建与测试](#构建与测试)
- [Windows 端：MyGo 桌面 App（GUI + 托盘 + 安装器）与 CLI 共存](#windows-端mygo-桌面-appgui--托盘--安装器与-cli-共存)
- [Windows 纯 CLI 接收端部署与一键验收](#windows-纯-cli-接收端部署与一键验收scripts)
- [Mac App 使用说明与权限](#mac-app-使用说明与权限)
- [快捷键](#快捷键)
- [UI 与实机截图](#ui-与实机截图)
- [用手机 240fps 慢动作测端到端光延迟（G2G）](#用手机-240fps-慢动作测端到端光延迟g2g)
- [故障排查](#故障排查)
- [已知边界与一次性手动事项](#已知边界与一次性手动事项)

---

## 实测性能数据

测试环境：
- 发送 Mac：Apple M3、macOS 27.3.1、内建屏 backing 像素 3420×2214 @ 60Hz（非 16 倍数高度）。
- 接收 Windows（SSH `win-ai`，192.168.2.106）：Win11 Pro、AMD RX 6750 GRE 12GB、物理输出 **3840×2160 @ 60Hz**、DPI **168（175%，PerMonitorV2）**、CPU Ryzen 5 5600X、Wi-Fi 6E（1.2 Gbps 链路）。
- 两端时钟通过 TCP `PING`/`PONG` + `ClockSync` 互相同步，延迟指标为**软件管线口径**（capture PTS → 接收端渲染完成；纯本机「帧重组完成→上屏」另计 `completeToPresentP50Ms`）。

### 1. Milestone 0 基准（详见 `docs/BENCHMARK.md`）
| 项目 | 实测结果 |
|---|---|
| Mac SCK 采集 + VT HEVC `speedPrio=true` | 56.5 fps，稳态编码延迟 P50 **13.1 ms** / P95 **24.6 ms**，平均码率 10.9 Mbps |
| Mac SCK 采集 + VT H.264 `speedPrio=true` | 56.7 fps，稳态 P50 **28.1 ms** / P95 **50.7 ms** |
| Windows FFmpeg `d3d11va` 管道解码 4K HEVC | 存在裸 HEVC 帧级 look-ahead；60fps 喂流仅 **37.3 fps**、P50 **123.5 ms**（`+nobuffer` 会破坏 HEVC 参考帧，不可用） |
| Windows MF H.264 MFT（DXVA GPU 路径） | `burst 341 fps`、60fps 实时喂 5s **59.8 fps**、单帧 Decode 平均 **2.67 ms**、P95 **4.63 ms** |

**默认选择**：Mac→Windows `auto` = **H.264 High + MF MFT**；Mac→Mac `auto` = **HEVC + VT 硬解**。

### 2. Mac → Windows 4K 端到端 25 秒验收（`patternWindow` 清晰度测试图案）
证据：`docs/verification/win_e2e_verify_h264_patternWindow.json`、`docs/verification/win_e2e_h264.json`、BMP `docs/verification/snap_win_h264.bmp`（不入库，可再生）、PNG `docs/screenshots/win_e2e_4k_pattern.png`。

| 指标 | 实测值 |
|---|---|
| 持续时长 / 推流 FPS | 25 秒连续推流，发送 **58.0 fps**（`framesSent=1431`） |
| 接收稳态 `decodeFps` | **均值 57.0 fps**（20s 稳态段），`state` 全程 `streaming`，**无进程重启** |
| 客户端尺寸 / DPI / Session | `clientW=3840, clientH=2160, dpiForWindow=168`，Session 1 |
| 端到端软件管线延迟（最近窗口 P50） | **22~26 ms**（实时端到端稳态 P50 常见 22.2~24.5 ms，P95 约 25~39 ms，受 Wi-Fi 瞬时抖动影响） |
| 纯本机段（组包完成 → 上屏） | P50 **~0.5 ms**（不跨机，不含采集/编码/MFT 内部驻留） |
| 黑边像素 | 左右 pillarbox 均值 **RGB(0.0, 0.0, 0.0)**、最大 **0**（阈值 ≤1 / ≤3） |
| 左右黑边对称误差 | **1 px**（阈值 ≤2 px） |
| 宽高比误差 | **0.000%**（阈值 <0.5%） |
| 200px 方块缩放尺寸 | 实测宽 **195 px**，期望 **195.1 px**（误差 0.05%） |
| 色块与边缘白标 | 白/黑/红/绿/蓝/灰 6 色块中心均值与 BT.709 期望全部吻合；右/下 4px 白标 R=255 |
| `LanInputService` | 测试前后均 `Running`，PID **4932 → 4932**（未重启未停止） |

> 真实桌面 SCK 采集（`--source display`，屏幕内容持续变化时）：Windows 解码 **58.0 fps**、管线 P50 **22.1 ms**、0 丢帧，截图 `docs/screenshots/win_e2e_desktop_4k.png`（早期未修 `colorSpaceName` 时拍的，当前版本色彩已修正；静态桌面下 SCK 会自动降帧到 ~30 fps，属系统节能行为）。

### 3. Mac → Mac 本机 loopback（127.0.0.1，HEVC 硬解）
证据：`docs/verification/mac_loopback_clean.json`、`docs/verification/mac_loopback_loss03.json`、截图 `docs/screenshots/loopback_clean.png` 与 `loopback_loss03.png`。

| 场景 | 发送 FPS | 接收解码 FPS | 硬解 | 解码耗时均值 | 管线 P50 / P95 | 抗丢包恢复 |
|---|---:|---:|---|---:|---|---|
| 无损基线 10 s（`--simulate-loss 0`） | 58.00 | **58.00** | 是（VT） | 0.96 ms | **5.02 ms / 5.52 ms** | — |
| **0.3% 模拟丢包 15 s** | 58.00 | **58.00** | 是（VT） | 0.95 ms | **5.03 ms / 6.04 ms** | 人为丢 93 个包：**RS-FEC 恢复 66 个分片** + **NACK 重传补回 33 包**（`retxCount=33`），触发 2 次 IDR 请求并全部恢复，无持续卡死 |

---

## 架构

```
                        ┌────────────── Mac 发送端 (LanCast.app) ──────────────┐
   显示器 / 窗口 / 系统选屏 │ ScreenCaptureKit (sRGB+BT.709 NV12) → 帧槽(不丢已编码P帧) │
                        │ VideoToolbox HEVC/H.264 硬编 (RealTime, 无B帧, AVCC→AnnexB)│
                        └──────────────┬───────────────────────────────────────┘
                                       │ Annex B 帧
              ┌────────────────────────▼─────────────────────────┐
              │ SenderCore: RS-FEC (GF256 0x11d, K=12, P:2/IDR:3) │
              │ AES-128-GCM (4B salt || 8B packetSeq, AAD=40B头)  │
              │ 令牌桶 Pacer + 突发节奏控制 → UDP :47801 (1392B包) │
              └────────────────────────┬─────────────────────────┘
                                       │ UDP 1392B 固定包 (40B头+1336B块+16B tag)
   TCP :47800 控制通道                   │ 反方向：NACK / IDR_REQ (UDP + TCP 冗余) / PONG
  (HELLO/PIN/AUTH/ACCEPT/STATS/ ────────┤
   PING/PONG/SNAPSHOT/CLOCK_SYNC)       │
                        ┌──────────────▼───────────────────────────────────────┐
                        │ Windows 接收端 receiver.exe (纯 Go 标准库, 零三方依赖) │
                        │ UDP 重组 + RS-FEC 恢复 + NACK + 6ms 帧截止 + NEED_IDR  │
                        │ ┌─ MF H.264 MFT (DXVA GPU) ── 默认, ~58-60fps, ~2.7ms  │
                        │ └─ FFmpeg d3d11va 管道 ─── 兼容兜底 (高延迟, 非默认)  │
                        │ D3D11 全屏 PMv2: Mitchell 缩放 + BT.709 + 纯黑黑边     │
                        └──────────────────────────────────────────────────────┘

  Mac → Mac: 同一套 LanCast.app，接收端走 VTDecompressionSession (硬解 HEVC/H.264)
             → AVSampleBufferDisplayLayer (resizeAspect, DisplayImmediately, 无 controlTimebase)
```

线格式、RS-FEC 生成矩阵、nonce/HKDF 推导、重组/NACK/IDR 状态机在 Go（`internal/`）与 Swift（`mac/LanCastCore/`）两端各实现一份，并由同一份黄金向量 `testdata/protocol_vectors.json` 双向校验字节一致。

---

## 构建与测试

### 1. Go（Mac 本地 + 交叉编译 Windows）
```bash
# 单元测试与竞态检测（协议头/控制帧/RS-FEC/黄金向量/加解密/Aspect-Fit/重组与 NACK/IDR 状态机）
go test ./...
go test -race ./internal/...

# Windows 交叉编译与静态检查（零第三方依赖）
GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...
CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath \
  -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver
```
也可用 `make test`、`make vet-win`、`make build-win`、`make build-mac`。

### 2. macOS App 与 XCTest
```bash
# 纯逻辑跨语言黄金向量与 loopback 单测（XCTest，9 项）
swift test --package-path mac/LanCastCore

# Debug / Release App 构建（本工程使用手写 xcodeproj，无需 xcodegen）
xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Debug \
  -derivedDataPath build build
xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Release \
  -derivedDataPath build-release build
# 产物：
#   build/Build/Products/Debug/LanCast.app
#   build-release/Build/Products/Release/LanCast.app
```

---

## Windows 端：MyGo 桌面 App（GUI + 托盘 + 安装器）与 CLI 共存

Windows 端有两种使用方式，共用同一个解码/渲染/协议内核（`internal/win`）：

| 形态 | 入口 | 说明 |
|---|---|---|
| **MyGo 桌面 App（推荐给普通用户）** | 安装后的 `LanCast.exe`（**无参数双击**） | MyGo 原生 UI（D3D11 绘制，不需要 WebView2）+ 通知区域托盘图标与菜单、开机自启、单实例、偏好存储、安装/卸载与签名自动更新 |
| **独立 CLI 接收端（自动化/部署）** | `receiver.exe`，或 `LanCast.exe <参数>` | 无参数以外的任何命令行参数都会让 `LanCast.exe` 完全按原来的 CLI 行为运行（`--self-test-ui`、`--exit-after`、`--auto-accept`、`--pin`、`--windowed` 等全部保留） |

### 1. GUI 功能一览
- **主窗口**：本机名称、局域网 IP、6 位配对 PIN（首次启动自动生成并持久化）、实时连接状态（未连接 / 等待投屏 / 配对中 / 投屏中及解码器、`fps · Mbps`）、「开始接收 / 停止接收」按钮。
- **首次运行引导**：窗口内提示「在 Mac 上打开 LanCast，选择投屏到这台设备，然后输入配对码」。
- **设置**：TCP 控制端口（默认 47800）、UDP 媒体端口（默认 47801）、6 位配对码、全屏/窗口模式、开机自启（MyGo `App.SetOpenAtLogin`）。「保存并应用」校验端口与 PIN 后写入 MyGo 偏好存储（`%APPDATA%\LanCast\preferences.json`），并重启接收内核。
- **托盘**：独立的彩色托盘图标（开发构建自动使用青色 `art/app-dev.ico` / `art/tray-dev.png`），菜单含当前状态、「开始/停止接收」「显示主窗口」「退出 LanCast」；与主窗口共享同一份内核状态。关闭主窗口只是隐藏到托盘，进程和接收继续运行。
- **视频显示窗口**：按需创建（未推流时桌面不被遮挡），全屏模式为置顶窗口，投屏结束或点「停止接收」后自动隐藏。
- **单实例**：由 MyGo `RequestSingleInstanceLock` 保证；重复双击不会起第二个进程抢端口，而是把已有窗口提到前台。
- **国际化**：界面文案走 MyGo catalogs（`locales/en.json` 为源语言，缺省回落英文；`locales/zh-Hans.json` 为简体中文），系统为英文时界面不会残留中文。

### 2. 构建安装包（在 Mac 上交叉构建）
前置条件（MyGo 官方要求）：Go 1.27+；`mygo.config.ts` 由 **Node.js 22.6+**（或 Bun）求值；制作 Windows 安装器需要 **NSIS 3（`makensis`）**。`mygo` CLI 已作为 `go.mod` 的 `tool` 依赖固定版本（`v1.0.0-beta.19`），无需全局安装 MyGo。

```bash
make icons          # 生成 App 图标、art/app.ico、art/app-dev.ico、art/tray*.png 与 .syso
make build-winapp   # 交叉编译 CLI receiver → 作为 MyGo 平台资源打包 → go tool mygo build
# 产物目录：build/mygo/windows-amd64/
#   LanCast.exe                        主程序（图标取自 art/app.ico，已含 PerMonitorV2 清单）
#   lancast-setup-1.0.0-amd64.exe      NSIS 安装器（per-user，无需管理员）
#   cli/receiver.exe                   打包进应用资源的 CLI 接收端
#   lancast-1.0.0-windows-amd64.tar.gz 自动更新归档（配 MYGO_UPDATER_PRIVATE_KEY 时生成）
#   update-windows-amd64.json          已签名更新清单（同上）
#   install.ps1                        一键安装脚本

make build-winapp-debug  # 开发版（带 MyGo automation inspector，图标用 art/app-dev.ico / tray-dev.png）
```

不想全局 `brew install makensis`（或 `osslsigncode`）时，可把 Homebrew bottle 下载后解压到工作区本地目录 `work/tools/`（`scripts/build-winapp.sh` 会自动识别并导出 `NSISDIR`/`PATH`）：
```bash
brew fetch makensis osslsigncode   # 只下载到 brew 缓存，不做全局安装
# 解压 bottle tar.gz 到 work/tools/makensis 与 work/tools/osslsigncode（详见 scripts/build-winapp.sh 中的路径）
```
若本机没有 `makensis`，脚本会降级为 `-skip-installer` 并打印提示；`mygo dev` **不透传参数给应用**，要测 `--self-test-ui` 等 CLI 分支请运行构建出来的 `LanCast.exe`（或 `receiver.exe`）。

### 3. 安装、更新同步与卸载
- **安装位置**：`%LOCALAPPDATA%\Programs\LanCast\`（与 `windows.installDirName = "LanCast"` 对齐；同时兼容 `scripts/deploy-win.sh` 往同一路径部署纯 CLI `receiver.exe`）。安装器生成开始菜单快捷方式、「设置 → 应用」卸载项；桌面快捷方式默认勾选（静默安装 `/S` 不创建桌面快捷方式）。
- **CLI 如何随 App 一起安装、更新**：
  - MyGo 应用资源里带 `cli\receiver.exe`，`installer/installer.nsh` 的 `customInstall` 宏在安装时把它复制到 `$INSTDIR\receiver.exe`（与 NSIS 脚本放在受版本控制的 `installer/` 目录而非被忽略的 `build/`）。
  - 自动更新只替换应用文件、不会重跑 NSIS 宏；因此 App 每次启动还会执行 `syncBundledCLI()`，把资源里的 `cli\receiver.exe` 同步覆盖到 `$INSTDIR\receiver.exe`（内容一致时跳过写入），保证更新后旁边的 CLI 不会过期。
  - 安装器脚本路径由 `windows.installerInclude` 指向 `installer/installer.nsh`；若路径不存在，`mygo build` 会直接失败。
- **卸载**：运行 `$INSTDIR\Uninstall.exe`（或系统「设置 → 应用 → 卸载」）。`customUnInstall` 删除 `receiver.exe`、`%APPDATA%\LanCast`（偏好设置、配对身份、日志）与 `%LOCALAPPDATA%\LanCast`；MyGo 卸载器负责删除安装目录、开始菜单快捷方式、注册表卸载项与开机自启 Run 项（已实测 `/S` 静默卸载后以上全部不存在）。

### 4. 代码签名与自动更新
- **代码签名**：把 Authenticode 证书放到 `certs/code-signing.pfx`（`certs/` 已 gitignore；路径可用环境变量 `LANCAST_WINDOWS_CERT` 覆盖），并设置密码环境变量：
  ```bash
  export MYGO_WINDOWS_CERTIFICATE_PASSWORD='你的pfx密码'
  make build-winapp
  ```
  MyGo 会自动给 `LanCast.exe`、资源中未签名的 `cli\receiver.exe`、安装器和卸载器一起签名。在 macOS 上签名用 `osslsigncode`，在 Windows 上用 `signtool`；没有 pfx 文件时构建不签名（SmartScreen 首次可能提示）。`certs/` 不在 `resources/` 下，证书文件本身不会被打包进应用或安装包。
- **自动更新**：使用 `mygo.config.ts` 里的 `updates` 配置（已配 `publicKey` 与示例 `url`）。
  - **发布前必须把 `updates.url` 改成真实 HTTPS 更新目录**（或改成 `github: "owner/repo"`），并保管好 `mygo keygen` 生成的私钥（仓库外，例如 `~/Library/Application Support/mygo/update-keys/mygo-update.key`）。
  - 构建时通过环境变量传入私钥生成带签名的更新归档与清单：`export MYGO_UPDATER_PRIVATE_KEY="$(cat /path/to/mygo-update.key)"`。
  - App 内置 MyGo `updater` 插件：启动后后台定期检查、主窗口底部「检查更新」手动检查，更新窗口为原生 UI 绘制。

---

## Windows 纯 CLI 接收端部署与一键验收（`scripts/`）

纯 CLI `receiver.exe` **零第三方 Go 依赖、纯静态链接**，Windows 端不需要 Go、Python 或任何运行库，脚本从 Mac 通过 SSH 自动部署（用于开发验收与无界面环境）。

### 一键部署到 `win-ai` 并在物理桌面（Session 1）启动监听
```bash
PIN=246810 ./scripts/deploy-win.sh
# 可选环境变量：
#   WIN_HOST=win-ai      (SSH 别名，默认 win-ai)
#   PIN=246810           (固定 6 位测试配对码；不设则接收端自动生成随机配对码弹窗/日志显示，或使用已配对信任)
#   CODEC=auto|h264|hevc DECODER=auto|mf|ffmpeg
#   AUTO_ACCEPT=1        (仅测试用：免 PIN 自动接受)
```
脚本的安全约束：
- 运行前断言 `LanInputService` 必须为 `Running`；停止进程时**只匹配精确路径** `%LOCALAPPDATA%\Programs\LanCast\receiver.exe`。
- 部署后通过 `New-ScheduledTaskPrincipal -LogonType Interactive` 注册计划任务 `LanCast-Receiver` 拉起到 Session 1（真正显示在物理显示器上），日志与 `stats.json` 在 `%LOCALAPPDATA%\Programs\LanCast\data\`。
- 自动清理仅针对我们 `receiver.exe` 路径由 Windows 安全提示生成的 `Block` 入站规则，并确保以下三条入站规则存在（`Private` profile + `LocalSubnet`）：
  - `LanCast-TCP-47800`、`LanCast-UDP-47801`、`LanCast-UDP-47802`。

### 停止接收端并清理计划任务
```bash
./scripts/stop-win.sh
```
只按精确路径停止我们的 `receiver.exe`、注销 `LanCast-Receiver` 计划任务并断言 `LanInputService` 仍为 `Running`。**三条 `LanCast-*` 防火墙规则保留**，方便以后直接双击或在局域网用 App 投屏；如需删除：
```powershell
Remove-NetFirewallRule -DisplayName 'LanCast-*'
```

### Windows 接收端命令行参数（手动运行时）
| 参数 | 说明 |
|---|---|
| `--port 47800 --udp-port 47801 --discovery-port 47802` | TCP 控制、UDP 媒体、UDP 发现端口（避开 42051/5353） |
| `--decoder auto\|mf\|ffmpeg` | 解码后端偏好（默认 `auto`：H.264 走 MF，HEVC 走 FFmpeg） |
| `--codec auto\|h264\|hevc` | 编码格式偏好（`auto` 优先 H.264） |
| `--pin 246810` | 固定 6 位配对 PIN（测试用） |
| `--auto-accept` | 自动接受未配对设备（默认关闭） |
| `--windowed` / `--fullscreen` | 窗口 / 全屏模式（默认全屏） |
| `--tearing` | 关闭垂直同步使用 `Present(0, ALLOW_TEARING)`（默认关） |
| `--stats-json <path>` `--log <path>` | 统计 JSON（每 500ms 原子重写）与日志路径 |
| `--self-test-ui` | 无网络自检：渲染内置测试图并写 backbuffer BMP 与 `stats.json` |
| `--self-test-decode <annexb文件>` | 离线解码吞吐自检（配 `--selftest-codec h264\|hevc --decoder mf\|ffmpeg --snapshot-path ...`） |

### 一键复现 25 秒端到端验收
```bash
make e2e-win          # 等价于 SOURCE=patternWindow VARIANT=window ./scripts/verify-win-e2e.sh
```
该脚本自动完成：前置 `LanInputService` 状态断言 → 交叉编译与部署 → 25s 推流每 2s 拉取 `stats.json` → 拉回 backbuffer BMP 转 PNG → 纯 Python 无第三方依赖像素断言（`scripts/verify-win-e2e.py`，直接 `struct` 解析 32 位 BMP）+ 稳态 FPS 断言 → `./scripts/stop-win.sh` 清理现场。

---

## Mac App 使用说明与权限

### 1. 屏幕录制权限（TCC）与「系统选择器选屏」的区别
- **本机直接选屏/窗口/测试图案采集**依赖 Screen Recording（屏幕录制）TCC 授权：
  - 首次在 `.app` 中点击「开始投屏」时系统会弹出「LanCast 请求录制此电脑屏幕」；若没弹出或被拒，可点界面里的「去授权屏幕录制」，或手动到 **系统设置 → 隐私与安全性 → 屏幕录制** 勾选 `LanCast.app`，然后重启 App。
  - 使用 Xcode 调试命令行直接跑二进制时，TCC 责任主体可能是终端（如 Terminal / herdr）。用 `open -na build/Build/Products/Release/LanCast.app` 启动 `.app` 可确保授权主体是 LanCast 自身。
- **「系统选择器选屏」按钮**调用 macOS 原生 `SCContentSharingPicker`：走系统级的每次会话内容选择授权，**通常无需先在系统设置里永久开启屏幕录制权限**，由用户每次选哪块屏/哪个窗口/哪个 App。两者二选一即可。
- **「本地网络」权限**：macOS 15+ 会请求「本地网络」权限以发送 UDP 广播发现和连接局域网 IP；请允许（Info.plist 已写 `NSLocalNetworkUsageDescription`）。

### 2. Mac → Windows 使用方法
1. 在 Windows 电脑上用 Mac 跑 `./scripts/deploy-win.sh`（或用其他机器部署好的 `receiver.exe` 监听 `47800`）。
2. 打开 LanCast.app → 选择「投出屏幕」。
3. 在设备列表中点选 `win-ai`（UDP 广播自动发现），或在 IP 框输入 `192.168.2.106` 点「直连」。
4. 首次连接若接收端要求配对：接收端 Windows 屏幕日志/`data` 目录或弹出提示给出 6 位 PIN；在 Mac 弹出的配对输入框输入 6 位配对码（也可测试时两端都指定相同固定 PIN，如 `246810`）。配对成功后指纹会被双方记住。
5. 选画质（清晰 100M / 均衡 60M / 省流 35M）和编码（自动 / HEVC / H.264；投 Windows 推荐自动或 H.264，HEVC 在没装微软 HEVC 扩展的 Windows 上只能走较慢的 FFmpeg 管道）。
6. 点「开始投屏」。底部实时显示 `FPS · Mbps · 编码 ms · RTT ms · 管线延迟 P50 ms`。

### 3. Mac → Mac 使用方法
1. 在接收 Mac 上打开同一个 `LanCast.app` → 切到「接收投屏」。
2. 可看到本机局域网 IP（点击复制）；开启「允许已配对设备自动连接」可让已配对设备免输 PIN。
3. 发送 Mac 在「投出屏幕」中选择这台 Mac（或手输它的 IP），输入接收端窗口里显示的 6 位配对码，点「同意并投屏」。
4. 接收端会在所选显示器上以纯黑背景全屏（或窗口）显示画面，3 秒无鼠标操作自动隐藏光标与 HUD。

### 4. 自动化自检参数（命令行）
`.app/Contents/MacOS/LanCast` 支持以下参数（适合脚本化验收）：
- `--loopback --duration 10 --snapshot-at 7 --simulate-loss 0.003 --codec hevc --pin 246810 --stats-out a.json --snapshot-out a.png`：Mac→Mac 完整握手/PIN/UDP/FEC/加密/硬解 loopback 自测。
- `--e2e-send <host> --source display|patternWindow|synthetic --codec h264 --duration 25 --snapshot-at 18 --stats-out out.json`：仅发送端到指定接收端。
- `--preview-state sender|sending|receiver|pairing|settings --tone dark|light --style tinted|clear --window-only shot.png`：UI 假数据态截图并退出。
- `--hide-hud`：接收测试时隐藏 HUD 防止入镜影响像素断言。

---

## 快捷键

| 快捷键 | 场景 | 行为 |
|---|---|---|
| `Esc` | Mac 接收全屏窗口 | 退出全屏回窗口态（或呼出 HUD），**不会误断连接** |
| `Ctrl + Option + Esc` | Mac 接收窗口 | 断开本次投屏连接并回到「接收投屏」监听页 |
| `Cmd + Q` | Mac App | 退出 App（同时优雅停止收发会话） |
| `鼠标移动` | 全屏接收中 | 3 秒无操作自动隐藏光标与悬浮 HUD |

---

## UI 与实机截图

主窗口为 SwiftUI Liquid Glass（macOS 26+ `.glassEffect(.regular)` 挂容器自身；macOS 15~25 自动降级 `NSVisualEffectView`），严格遵循 4 档字体（25 Bold / 21 Bold / 13.5 Semibold / 11.5 Medium）、单一暖琥珀强调色、无 Bento 卡片、强制窗口 `NSAppearance` 锁定（系统切浅色时深色墨镜不糊白）。

- 深色墨镜（Dark Tinted）：`docs/screenshots/ui/sending_dark_tinted.png`、`sender_dark_tinted.png`、`receiver_dark_tinted.png`、`pairing_dark_tinted.png`、`settings_dark_tinted.png`
- 雾面浅色（Light Tinted）：`docs/screenshots/ui/sender_light_tinted.png`、`receiver_light_tinted.png`、`pairing_light_tinted.png`、`settings_light_tinted.png`
- Dark Clear 变体与「系统浅色外观下深色墨镜仍为深色」验证：`docs/screenshots/ui/sender_dark_under_light_system.png`（测试脚本不改用户全局系统外观）
- Windows 4K backbuffer 实截：`docs/screenshots/win_e2e_4k_pattern.png`（3840×2160，测试图 + 中文文字 + 彩条/方块/灰阶，左右 251px 纯黑对称黑边）
- Windows MyGo App 实截：`docs/screenshots/winapp_gui_waiting_zh.png`（中文界面、本机名称/IP/PIN、琥珀主题、全设置项可见）、`docs/screenshots/winapp_gui_stream_4k.png`（App 内核接收 3840×2160 backbuffer）、`docs/screenshots/winapp_gui_desktop_stream.png`（GUI 按需弹出的全屏置顶投屏窗口盖住桌面，会话结束自动隐藏）、`docs/screenshots/winapp_exe_icon.png`（安装后的 `LanCast.exe`、`Uninstall.exe` 与安装器抽取的图标一致）
- Mac→Mac loopback 解码实截：`docs/screenshots/loopback_clean.png`、`docs/screenshots/loopback_loss03.png`

![Windows 4K backbuffer 验收截图](docs/screenshots/win_e2e_4k_pattern.png)
![Mac 深色墨镜投屏中界面](docs/screenshots/ui/sending_dark_tinted.png)
![Mac 雾面浅色配对界面](docs/screenshots/ui/pairing_light_tinted.png)

---

## 用手机 240fps 慢动作测端到端光延迟（G2G）

软件管线 P50 只统计「capture PTS → 解码上屏」，不含显示器像素响应与相机快门。要测真实 **Glass-to-Glass** 延迟：
1. 让 Mac 屏幕打开一个**带毫秒刷新数字的大计时器**（例如展示秒表网页或用 `TestPatternWindow` 时钟；投 Windows 时 `--source display` 直接全屏采集桌面）。
2. Mac 开始投屏，把 win-ai 显示器与 Mac 屏幕**并排放在同一视野内**（两者显示同一毫秒计时画面）。
3. 手机（iPhone 慢动作 240fps）固定在支架上对准两块屏拍摄 10~20 秒。
4. 逐帧回放（240fps 每帧约 4.17 ms）：读取同一时刻两屏计时数字的差值，或对比数字跳变帧号差：`延迟 ms ≈ (Windows 跳变帧号 − Mac 跳变帧号) × 4.167 ms`。多次取 P50 即为实测 G2G 光延迟。

---

## 故障排查

1. **设备列表为空 / 发现不了设备**：
   - 检查两端是否在同一局域网/VLAN（UDP 广播 `47802` 不跨子网），macOS 是否允许「本地网络」权限，Windows 防火墙是否放行 `LanCast-*` 规则。
   - 广播不通时直接在「投出屏幕」的 IP 输入框手输接收端 IP 点「直连」（走 TCP 47800，不依赖 UDP 广播）。
2. **连接后立刻提示「no-common-codec」**：
   - 发送端选「HEVC」，但接收端设了 `--decoder mf`（本机 win-ai 未装微软 HEVC 扩展，MF 没有 HEVC CLSID）。改回「自动」或「H.264」即可。
3. **Windows 画面颜色发灰、偏绿或偏色**：
   - 确认走最新构建（已修复 `SCK colorSpaceName` 缺失导致的 P3 原色偏色与 `CODECAPI_AVLowLatencyMode` VT_BOOL 错误）。若换自定义采集源出现偏色，检查是否用 BT.601 系数写了 YUV 而按 BT.709 解码。
   - 颜色范围检查：输入 NV12 应为 TV（limited，Y 16~235 / UV 16~240），D3D11 backbuffer 是 `B8G8R8A8_UNORM`（非 sRGB），shader 已按 limited→full 转码，黑边 `ClearColor=(0,0,0,1)`。
4. **Windows 端完全没反应（连接超时）**：
   - 用 `Get-ScheduledTask -TaskName LanCast-Receiver` 确认任务在跑；`Get-Process` 确认进程 `SessionId == 1` 且 `Path` 为 `%LOCALAPPDATA%\Programs\LanCast\receiver.exe`。
   - 首次连接时 Windows 若弹「Windows 安全中心警报」无人点击，系统会自动生成同名 `Block` 规则覆盖 `Allow`；重跑一次 `./scripts/deploy-win.sh` 会自动只清除绑定我们 `receiver.exe` 精确路径的这条 Block 规则。
   - 查看 `%LOCALAPPDATA%\Programs\LanCast\data\receiver.log` 与 `stats.json` 的 `lastError`。
5. **帧率掉到 30 fps**：静态桌面下 ScreenCaptureKit 在没有画面变化时不发新帧（系统节能机制），拖动窗口或播放动态画面即回到 ~58 fps。投 Windows 请用 Release 构建（Debug `-Onone` 下 Swift 打包/FEC 会慢很多）。

---

## 已知边界与一次性手动事项

### 已知边界
- 首版只做**视频（无音频回传）**、固定最高 **60 fps**、无键鼠反向回传（Windows 端键鼠由本机 LanInput 或其他工具负责，互不干扰）。
- Mac 接收渲染默认 `AVSampleBufferDisplayLayer`（硬解直出、纯黑边）；Metal Mitchell 渲染器列为后续增强项（设置页标注「后续」）。
- Windows HEVC 解码依赖 FFmpeg 管道后端（延迟 ~120 ms 级，吞吐 ~37 fps 左右），只作为未安装微软 HEVC 扩展环境下的兼容选项；日常 Mac→Win 请用默认 `auto`（H.264 High + MF MFT）。
- 配对 PIN 验证协议字段沿用设计定稿的 `HMAC(PINKey, transcript)`（PIN 数字用于人在回路确认而非口令爆破熵源，6 位 PIN 仅作为连接确认码，30 次错误锁定 60 秒）；局域网非对抗环境使用，公网部署需另加认证层。
- `stats.json` 中的 `pipelineP50Ms/P95Ms` 基于网络时钟同步估算，受 Wi-Fi RTT 与两端晶振偏差影响会有几毫秒波动。

### 需要用户手动做的一次性事项
1. **Mac 屏幕录制授权（TCC）**：首次在非终端环境使用 `LanCast.app` 采集屏幕时，在系统弹窗点「允许」（或在 系统设置 → 隐私与安全性 → 屏幕录制 勾选 `LanCast`）；使用「系统选择器选屏」则可按会话授权。首次连接局域网设备时点「允许本地网络」。
2. **win-ai 首次防火墙提示**：若 Windows 弹出「Windows 安全中心警报」询问 `receiver.exe` 或 `LanCast.exe` 网络访问，勾选「专用网络」并点「允许访问」（`deploy-win.sh` 已预先写好了 `Private + LocalSubnet` 的入站规则，正常情况下不会再弹）。
3. **安装 MyGo Windows App（可选）**：也可在 Mac 上 `make build-winapp` 生成 `build/mygo/windows-amd64/lancast-setup-*.exe`，复制到 Windows 双击安装后从开始菜单启动 LanCast（无参数即 GUI，自动开始监听并显示本机 PIN）。首次发布正式版前还需在 `mygo.config.ts` 中把 `updates.url` 换成真实的 HTTPS 更新源地址（或配 `github` 仓库），并提供 `MYGO_WINDOWS_CERTIFICATE_PASSWORD` 指向的 `certs/code-signing.pfx` 做签名（不配也能用，只是首次会有 SmartScreen 提示）。
4. **可选：若未来要在 win-ai 上用 MF 硬解 HEVC**，需用户在 Microsoft Store 安装官方「HEVC 视频扩展」（一次性手动安装，安装后把接收端参数 `--decoder mf` 与 `--codec hevc` 打开即可）。

### 开源许可
MIT License（见 `LICENSE`）。未使用任何 GPL 代码；D3D11 shader、RS-FEC、协议实现均为独立编写。

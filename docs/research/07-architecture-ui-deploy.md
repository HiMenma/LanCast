# 工程架构、Liquid Glass UI、LAN 发现配对、Socket 调优与验收闭环调研

## 1. OneSwitch 工程与 Liquid Glass 资产审查（直接可搬）

位置 `~/Documents/GitHub/OneSwitch`（注意：根目录 `OneSwitch/` 下有 `App/`、`Models/`、`UI/`、`Services/` 等子目录；`OneSwitch/UI/DesignSystem.swift` 等路径如下）。`Makefile`：
```
xcodebuild -project OneSwitch.xcodeproj -scheme OneSwitch -configuration Debug -derivedDataPath build build
```
`xcodebuild -showBuildSettings` 实测：`MACOSX_DEPLOYMENT_TARGET = 15.0`、`SWIFT_VERSION = 5.0`、`ARCHS = arm64`、SDK `MacOSX27.3.sdk`；`CODE_SIGN_IDENTITY = "-"`（ad-hoc）、`CODE_SIGN_STYLE = Manual`、`ENABLE_HARDENED_RUNTIME = NO`、bundle id `dev.menmapro.OneSwitch`。本机 `security find-identity -v -p codesigning` = **0 valid identities found**。

可直接参考/搬运的文件（已核实存在）：
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/DesignSystem.swift`：`Theme`（茶色渐变/琥珀色/文字不透明度）、`Squircle`（`RoundedRectangle(cornerRadius: r, style: .continuous)`）、`GlassSurface`、`PanelSlab`、`VisualEffectView`、`PressScaleStyle`。
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/PanelRootView.swift`：`GlassEffectContainer(spacing: 16)` 包 `ZStack`（渐变层+内容+Toast 都在 ZStack **内部**），挂 `.glassEffect(.regular, in: Squircle(radius: 42))` + `.glassEffectID("slab", in: ns)` + `.clipShape(...)`。
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/SwitchCell.swift`、`ToastView.swift`
- `~/Documents/GitHub/OneSwitch/OneSwitch/App/PanelController.swift`（NSPanel 窗口配置、`ClearWindowBackground`、`NSAppearance` 锁定）
- `~/Documents/GitHub/OneSwitch/OneSwitch/App/AppDelegate.swift`（`applyDebugLaunchArguments()` 的 `#if DEBUG` `--show-*`/`--tone`/`--style` 参数模式）

**设计纪律（`macos-liquid-glass-ui` skill，本项目必守）**：
- `.glassEffect` 只在 **macOS 26.0+** 可用（不是 15+），用 `if #available(macOS 26.0, *)` 隔离，macOS 15–25 降级 `NSVisualEffectView(material: .hudWindow, blendingMode: .behindWindow)`（`state = .active`）+ 同一茶色渐变 + 0.8pt 白 0.26→0.04 高光边 + 圆角裁剪。
- **玻璃必须挂在承载文字的内容容器自身上**，不能拿玻璃 Shape 当兄弟背景垫在文字下面（否则文字发虚重影）。
- 面板底板用 `.regular`，控件（按钮/胶囊/toggle）用 `Glass.clear.interactive()`。茶色 Dark Tinted 渐变默认 `tintStrength = 0.75`：顶 `rgb(0.33, 0.225, 0.13)` α=`lerp(0.44,0.72,t)=0.65`，底 `rgb(0.085,0.06,0.04)` α=`min(0.86, 0.65+0.08)=0.73`；Dark Clear 顶 `rgb(0.13,0.115,0.10)` α=`0.30..0.58` → 底 `rgb(0.025,0.02,0.018)`。Light Tinted 顶 `rgb(1.0,0.93,0.82)` → 底 `rgb(0.90,0.81,0.67)`。
- 单一暖琥珀强调色：dark `rgb(1.0,0.69,0.30)`（`#FFB04D`）、light `rgb(0.76,0.40,0.06)`（`#C2660F`）。文字白 0.96/0.60/0.38（浅色模式深字 `rgb(0.11,0.095,0.08)` 0.96/0.60/0.38），hover 白 0.07。
- 字号严格 **4 档**：`25 Bold` / `21 Bold` / `13.5 Semibold` / `11.5 Medium`（迁移时不要把 OneSwitch 里的 10.5/12 混进来）。
- 无 Bento 卡片（不给每个分组画框/卡片底），靠留白（8 / 18 / 30pt）与对齐分组。
- 强制锁定窗口 `appearance = NSAppearance(named: .darkAqua)`（或 `.aqua` 随茶色模式），不随系统浅色把深色玻璃面板变白。
- Toast 用高不透明实色底 `rgb(0.10,0.085,0.07).opacity(0.93)` 不叠玻璃。

**主窗口与接收窗口窗口配置（不同于 OneSwitch 的菜单栏 NSPanel）**：
- 主窗口用标准 `NSWindow`：`styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`，`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`、`isOpaque = false`、`backgroundColor = .clear`，默认 `760×540`（最小 `680×480`），保留红绿灯按钮、原生缩放。外圆角桌面窗口建议 `28`（连续圆角），内容边距 ≥24pt 确保所有文字按钮在玻璃内。
- 视频接收窗口：**纯黑不透明** `isOpaque = true`、`backgroundColor = .black`，不用玻璃材质（避免染色和影响色彩还原）。
- 接收端悬浮 HUD 才用 `.borderless + .nonactivatingPanel` 小胶囊（`collectionBehavior` 含 `.fullScreenAuxiliary` 使其能浮在全屏窗口上，`level` 合理设置不挡其他 App），上面挂 `.regular` 胶囊 + 内部 `.clear.interactive()` 按钮。
- 自检启动参数：`--preview-state sender|receiver|pairing`、`--tone dark|light`、`--style tinted|clear`、`--window-only <png路径>`（对自身窗口截图后退出，或外部 `screencapture -x` + `sips` 裁剪）+ `--no-auto-close`。

## 2. LanInput 资产与禁区（绝不触碰）

仓库 `~/Documents/GitHub/lan-input-control-tool`（`go.mod` 模块 `laninput`，Go 1.27.5）：
- 可借鉴模式（读思路，不破坏其运行实例）：
  - `internal/protocol/protocol.go`：TCP 帧 `4B uint32 BE 长度 + 1B FrameType + JSON`（`MaxFrameSize=64KiB`），含 Ping/Pong 微秒时间戳回显帧（可直接借鉴做 RTT 时钟同步）。
  - `internal/identity` / `internal/trust` / `internal/secure`：设备指纹、Keychain/DPAPI 保护密钥、`peers.json` 原子写（临时文件+rename，0600 权限）、6 位 SAS 配对码、120s 超时思路。
  - `docs/E2E-VERIFICATION.md`：明确写了 Session 0 与物理桌面隔离问题。
- **LanInput 没有任何屏幕采集或 H.264/HEVC 视频代码**（`internal/capture/capture_darwin.go` 是 CGEventTap 键鼠采集）。所以本项目独立新建，不依赖 LanInput 代码。
- **严格禁区**：
  - 绝不停止/重启/修改 `LanInputService`（实测 Running），不碰 `lan-input-service.exe`、Windows 托盘 agent。
  - 绝不碰目录：`C:\Program Files\LanInput`、`C:\ProgramData\LanInput`（`identity.json`/`peers.json`）、`%LOCALAPPDATA%\LanInput`、Mac `~/Library/Application Support/LanInput`。
  - 绝不绑定/占用 LanInput 端口：**TCP `42051`** 与 **UDP `5353`**；避开 22、3389 等。
- 新项目数据目录：Mac `~/Library/Application Support/LanCast/`，Windows `%LOCALAPPDATA%\LanCast\`（即 `C:\Users\Menma\AppData\Local\LanCast\`，已实测这个路径 Session 1 计划任务拉起完全正常）。

## 3. UDP Socket Buffer 实测（极重要，默认值必丢包！）

- **macOS**：
  - 默认原始 socket `SO_RCVBUF` 实测回读 = **786,896 B（~768KB）**，`SO_SNDBUF` 默认仅 **9,216 B（9KB！）**；`kern.ipc.maxsockbuf = 8,388,608`（8MiB）。
  - 请求 32/16/8MiB 的 `setsockopt` 均返回成功不报错，但 `getsockopt` 回读**被静默截断到 8MiB**！4MiB 精确回读。
  - **Mac 发送端必须设 `SO_SNDBUF`（建议请求 4MiB，读回确认 ≥2MiB），Mac 接收端设 `SO_RCVBUF`（建议 8MiB）**。9KB 默认发送缓冲遇到 1MB IDR 瞬间发包必在内核大量丢包！
- **Windows `win-ai`**：
  - 默认 `SO_RCVBUF` = **65,536 B（64KB）**（不足一个 4K IDR 的十分之一！）。
  - 设 32MiB 成功，`getsockopt` 回读 **精确 33,554,432 B（不翻倍）**。注意 Go `UDPConn.SetReadBuffer` 在 Windows 上一般可用，但如果底层用 syscall 要确认 `getsockopt` 读回真实值打日志。
  - **Windows 接收端设 `SO_RCVBUF = 32MiB`**。
- 统一策略：按 `[32, 16, 8, 4]MiB` 依次尝试 `setsockopt` 并 `getsockopt` 读回真实生效值写入日志，低于 4MiB 打警告（但 macOS 接收上限就是 8MiB 属正常）。

## 4. 端口与发现（全部实测确认空闲）

- 选定端口（Mac `0.0.0.0` bind 实测 OK、`lsof` 无占用；`win-ai` 实测 bind 均空闲）：
  - **TCP `47800`**：控制/配对/会话协商/统计命令/快照触发（媒体不走 TCP）
  - **UDP `47801`**：视频媒体流（发送→接收）+ 反馈 NACK/IDR_REQ（接收→发送，走同一 UDP 通道回包或发到对端来源地址端口）
  - **UDP `47802`**：局域网发现广播/响应
- `win-ai` **未安装 Apple Bonjour 服务**（`Get-Service *bonjour*` 为空）。所以**不依赖 Bonjour 守护进程**，用 **UDP 广播发现 + 手动 IP 直连（一等公民入口）**：
  - 发现包：`magic="LCST"(4B) + ver(1B) + type(1B, 1=probe/2=beacon)` + JSON（<500B，含 `deviceId, name, fingerprint, role("sender"/"receiver"), tcpPort:47800, udpPort:47801, displays:[...], version`）。
  - 广播目标：`255.255.255.255` 与各活动物理接口定向广播地址（`getifaddrs` 枚举 `IFF_BROADCAST` 且非 `IFF_LOOPBACK`、非 point-to-point 虚拟网卡；排除 `utun`/`bridge` 如 `10.37.x`/`10.211.x`），每 1s 一次（可缓存最近活跃列表 5s 过期）。
  - **手动 IP 输入框 + 最近连接记录**常驻主界面一级位置（路由器 AP Client Isolation 或跨有线/无线策略可能拦广播，手动直连必须随时可用）。本机默认 Windows 机器 IP `192.168.2.106` 可预填/快捷选择。

## 5. 签名、TCC 与 herdr 权限环境（主代理补充见 08）

- `herdr` pane 进程链在 `Herdr Core.app`（`dev.herdr.core`）下，与 Alma（`com.yetone.alma`）是**不同的 TCC 责任 bundle**。不能假设 herdr shell 继承了 Alma 的屏幕录制权限（主代理实测 Alma shell 的 `CGPreflightScreenCaptureAccess() = true`，但 herdr 需自己测）。
- **交互使用最佳方案**：`SCContentSharingPicker`（macOS 14+）让用户用系统原生选择器选屏幕/窗口，拿到当次捕获授权（避开持久 TCC 列表与按月提醒）；常规直接采集走 `SCContentFilter(display:...)` + `CGPreflightScreenCaptureAccess()`，未授权时提供「打开系统设置授权」按钮（跳 `x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture`）并可调一次 `CGRequestScreenCaptureAccess()`。
- 自动化测试：Claude 先在自己 herdr shell 跑 `CGPreflightScreenCaptureAccess()`；若为 false，尝试 `open -na` 拉起签名 `.app` 跑内置自检/测试，或把最小采集自测程序放到已授权宿主上下文执行（例如 Alma 主会话可代跑一次触发授权后复测），并在需要用户点一次「允许屏幕录制」时明确报告，绝不静默假装采集成功。

## 6. 端到端验收闭环要点（完整 SOP 见 `DESIGN.md` 第 9 节）

- 发送端内置延迟时钟 + 条码测试窗口（`--latency-clock`）和清晰度测试图案页，支持 `SCContentFilter(desktopIndependentWindow:)` 单窗口采集。
- Windows 接收端：
  - 原子写 `stats.json` 每 500ms（不额外开 HTTP 端口）：`fps, decodeFps, rxMbps, lostPkts, nackCount, retxCount, fecRecovered, idrRequests, decodeMsAvg, decodeMsP95, renderQueueDepth, srcW, srcH, dstX, dstY, dstW, dstH, dpiForWindow, clientW, clientH, decoderPath, sessionId`。
  - `SNAPSHOT` 命令（TCP 控制帧或启动参数 `--snapshot-after <seconds>`）：在 `Present` 前把 backbuffer `CopyResource` 到 `D3D11_USAGE_STAGING`+`D3D11_CPU_ACCESS_READ` 纹理 → `Map` 读像素 → 写 BMP/PNG 到 `data\snap.bmp`（或 `snap_<n>.bmp`），Mac 端 `scp` 拉回并用 `sips -s format png` 转 PNG 后用 Read 亲眼看图 + Python 像素断言。
- 延迟口径分清：
  1. **管线延迟**（时钟同步后 `capturePts` → `present` 的 P50/P95，连续可测）；
  2. **帧内容时效**（计时器条码帧解码后比对，误差 ±半帧）；
  3. **真实玻璃到玻璃光延迟（G2G）**（软件无法测光子出屏，终极标准是用手机 240fps 慢动作同屏拍摄两台显示器上的 `--latency-clock` 毫秒大数字——在 README 给用户写清这个 30 秒自测方法）。

参考链接：
- Apple TN3179：https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy
- `NSLocalNetworkUsageDescription`：https://developer.apple.com/documentation/bundleresources/information-property-list/nslocalnetworkusagedescription
- `SCContentFilter`：https://developer.apple.com/documentation/screencapturekit/sccontentfilter
- `macos-liquid-glass-ui` skill：`~/.claude/skills/macos-liquid-glass-ui/SKILL.md`（或 `~/.config/alma/skills/macos-liquid-glass-ui/SKILL.md`）

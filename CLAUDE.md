# LanCast — Claude Code 工作指南

本项目是局域网 4K 低延迟屏幕投屏工具（Mac → Windows 4K 与 Mac → Mac），UI 用 SwiftUI 原生 Liquid Glass（液态玻璃）。

## 开工必读（按顺序）
1. **`DESIGN.md`（最高决策依据）**：技术栈、协议 40B 头精确定义、RS-FEC/NACK/IDR 状态机、色彩与缩放、UI 规格、Milestone 0 基准、验收 SOP、红线全在里面。**任何细节与调研笔记冲突时以 `DESIGN.md` 为准**。
2. 液态玻璃 UI：加载 Skill **`macos-liquid-glass-ui`**（`~/.claude/skills/macos-liquid-glass-ui/SKILL.md`）并阅读它，UI 代码参考今天已验证的 OneSwitch 工程：
   - `~/Documents/GitHub/OneSwitch/OneSwitch/UI/DesignSystem.swift`
   - `~/Documents/GitHub/OneSwitch/OneSwitch/UI/PanelRootView.swift`
   - `~/Documents/GitHub/OneSwitch/OneSwitch/UI/SwitchCell.swift`、`ToastView.swift`
   - `~/Documents/GitHub/OneSwitch/OneSwitch/App/PanelController.swift`
   - `~/Documents/GitHub/OneSwitch/Makefile` 与 `~/Documents/GitHub/OneSwitch/OneSwitch.xcodeproj`（本机**没装 xcodegen**，`.xcodeproj` 参照 OneSwitch 手写/适配生成，改好 scheme/build settings 并用 `xcodebuild` 实测编译）。
3. macOS 权限/窗口/调试问题：加载 Skill **`macos-utility-debugging`** 查阅（TCC 屏幕录制、窗口截图自检、清理进程纪律）。
4. `docs/research/` 目录：
   - `01-macos-capture.md`：SCK 单位/参数/权限/零拷贝骨架（`width/height` 像素、`SCDisplay` points、`.idle` 丢帧、`queueDepth=3` 等）
   - `02-codec-quality.md`：M3 VT 编码实测属性（`MaxFrameDelayCount` 只读勿写、LTR 不支持、AV1 无硬编、`PrioritizeEncodingSpeedOverQuality` 必开 true、Session 颜色键 BT.709、参数集 VPS/SPS/PPS 顺序）
   - `03-transport-protocol.md`：为什么自研 UDP+RS-FEC+NACK、Moonlight GPL 许可证核实、丢包概率与延迟预算模型
   - `04-windows-receiver.md`：Windows 解码/渲染/Session 1 拉起/D3D11 参数与 HLSL
   - `05-mac-to-mac.md`：Mac 硬解 + `AVSampleBufferDisplayLayer` 正确姿势（`sampleBufferRenderer`、`DisplayImmediately`、无 controlTimebase、`contentsScale`、IOSurface、AVCC 长度前缀）
   - `06-scaling-hidpi.md`：Aspect-Fit 黑边数学、DPI PerMonitorV2 生死线、Mitchell/CAS 参数、清晰度量化验收表
   - `07-architecture-ui-deploy.md`：Liquid Glass 参数、UDP Socket Buffer 实测（Windows 默认 64KB 必须调 32MiB、Mac 发送默认 9KB 必须调大）、端口与局域网权限 TN3179
   - `08-extra-hardware-verification.md`：补充实测（`win-ai` 无 Rust/MSVC 工具链、MF HEVC MFT count=0 且 AppX 远程注册拒绝、H.264 MFT count=1、Session 1 计划任务成功配方与 `C:\Windows\Temp` ACL 失败坑、`shcore.dll` `GetDpiForMonitor` 坑、PMv2 实测 3840×2160、H.264 编码吞吐临界）
   - `win-com-vtable-ref.md`：**纯 Go 调 COM 的精确 GUID / vtable 槽位号 / x64 结构体字段偏移 / HRESULT / D3DCompile 与 MFCreateMemoryBuffer 模板**——写 `internal/win/` COM 代码前必须查阅并对照这里的槽位号，禁止凭记忆猜 vtable 槽位！若对某个槽位有疑问，自行拉 mingw-w64 头文件复核（WebFetch 工具可拉 `https://raw.githubusercontent.com/mingw-w64/mingw-w64/master/mingw-w64-headers/include/<header>`）。

## 硬性约束（违反即返工）
- **所有代码、构建、测试、git commit 都在本工作区内完成**（`/Users/menmapro/Documents/Alma/2026-12-30/lan-screen-streaming-tool`）。只做**本地 commit，不 push、不创建 GitHub 远程仓库**、不动其他仓库。
- Windows 端必须能用 **Mac 交叉编译**：`CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -ldflags "-s -w -H windowsgui"`，且**零第三方 Go 依赖**（标准库 `syscall.SyscallN` / `syscall.NewLazyDLL` 全搞定）。不要在 `win-ai` 上安装 Rust/MSVC/任何大型工具链，不要在 Mac 上全局 brew 安装软件。
- `win-ai` 上**严禁触碰 LanInput**：不停/不重启 `LanInputService`（验收前后确认它 `Running` 且 PID 不变），不碰 `C:\Program Files\LanInput`、`C:\ProgramData\LanInput`、`%LOCALAPPDATA%\LanInput`，不绑端口 `42051` 和 `5353`。
- 不修改 Mac 和 Windows 的显示分辨率/缩放设置。测试完清理所有测试进程、临时计划任务和临时文件；Windows 只结束我们部署路径下的 `receiver.exe`（按精确 Path 匹配），禁止按通用进程名乱杀。
- 所有测试/截图结论必须**真实跑出来并用 Read 工具亲眼看截图**（UI 玻璃截图 + Windows 4K backbuffer 截图 + Mac 解码截图），禁止「应该能跑」「理论可行」交差。遇到 TCC 权限阻挡若自行无法解决，明确记录并告知主代理需要用户点一次授权，同时先把不依赖权限的部分全部完成验证。

## 推荐执行顺序
1. 初始化目录、MIT LICENSE、`.gitignore`、本地 `git init -b main`；先写 Milestone 0 最小基准探针实测 SCK→VT 编码 FPS/延迟、`win-ai` FFmpeg d3d11va 管道 HEVC 解码吞吐/lookahead、纯 Go MF H.264 解码能力，写入 `docs/BENCHMARK.md` 并据此确定 `auto` 默认解码后端与 codec 优先级（本机 herdr 的屏幕录制权限第一步就测）。
2. 写跨平台纯 Go `internal/{protocol,fec,stream,crypto,scale}` + 单元测试 + 生成 `testdata/protocol_vectors.json`（先让 `go test -race ./internal/...` 全绿）。
3. 写 Windows 纯 Go 平台层：先做 `--self-test-ui` 把 D3D11 全屏 3840×2160（PMv2）、Mitchell 缩放 shader、BT.709、纯黑边、backbuffer BMP 自截图跑通并拉回 Mac Read 验证；再接 MF MFT 与 FFmpeg 两个解码后端、网络重组/FEC/NACK/IDR、X25519 配对控制通道。Mac 交叉编译通过、`GOOS=windows go vet` 通过。
4. 写 macOS `LanCast`（SCK + VT 编码 + 自研 UDP 发送/FEC/加密 + TCP 控制/发现配对；Mac 端 VT 解码 + `AVSampleBufferDisplayLayer` + Metal 备选 + 全屏/HUD；SwiftUI Liquid Glass 主窗口与配对界面）。XCTest 验证与 Go 的黄金向量字节一致。
5. 跑 `DESIGN.md` 第 10 节全部验收：UI 各状态深浅色截图检查、Mac→Mac loopback（含 0.3% 模拟丢包恢复）、Mac→Windows `win-ai` 真机 4K 连续推流 25 秒 + `stats.json` + backbuffer 截图像素断言与看图。
6. 写 `README.md`、构建/部署脚本（`scripts/`、`Makefile`），清理现场，`git` 按阶段本地 commit，最终回复里汇报：技术实现摘要、实测 FPS/延迟/丢包数据、所有验收证据路径、已知限制与需要用户手动做的一次性事项（如屏幕录制授权点击）。

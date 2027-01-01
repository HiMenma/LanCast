# LanCast —— 局域网低延迟屏幕串流工具 总体设计（最终决策文档）

> 本文档是实现的**最高优先级依据**。`docs/research/01..08` 是各方向调研的一手实证材料，`docs/research/win-com-vtable-ref.md` 是纯 Go COM vtable/GUID/结构体偏移参考表。若研究文件之间个别细节表述不同，**一律以本文档 `DESIGN.md` 为准**。

## 1. 目标、场景与硬性要求

- **场景 A：Mac → Windows 投屏**。把当前 Mac 屏幕实时投影到 `win-ai` 的物理 4K 显示器（实测 `3840×2160 @ 60Hz`、`rcMonitor=(0,0,3840,2160)`、系统 DPI 缩放 **175% / DPI 168**、AMD RX 6750 GRE 12GB、CPU Ryzen 5 5600X、网络 Wi-Fi 6E MT7902 链路 1.2Gbps、Windows IP `192.168.2.106`）。
- **场景 B：Mac → Mac 投屏**。两台 Mac 上运行同一个 macOS App（LanCast），一台「投出屏幕」，另一台「接收投屏」（全屏观看）。支持无第二台 Mac 时的**本机 loopback 端到端自测**。
- **核心硬指标**：
  1. **低延迟**：全链路无 B 帧、无 `controlTimebase` 排队、latest-frame-wins、任何环节不积帧。目标 4K60 无丢包稳态**玻璃到玻璃（G2G）典型 25~40ms 量级**（乐观 ~22ms；这是调优目标而非拍胸脯保证，最终以实测为准并如实记录）。管线内延迟（capture → encode → send → recv → decode → present）必须打点并实时展示 P50/P95。
  2. **缩放清晰、无失真**：采集按 Mac backing 物理像素 **1:1**；长宽比不一致时**默认只做 Aspect-Fit 等比缩放 + 纯黑 `#000` 黑边**，**禁止非等比拉伸**（桌面默认也不做裁切画面的 aspect-fill）；接收端只做一次几何缩放，用高质量缩放核（Mitchell-Netravali）+ 轻度 CAS 锐化；BT.709 色彩端到端配对不串色、不发灰；正确处理非 16 倍数宽高（本机 `3420×2214`）与编码器 padding（边缘绝不能有绿线/灰线）。
  3. **UI 用今天的液态玻璃**：SwiftUI + AppKit 原生 Liquid Glass（遵循 `macos-liquid-glass-ui` skill 的全部硬规则，复用今天 OneSwitch 验证过的视觉配方）。
- **首版边界（明确不做，写进 README 说明）**：不做音频采集/播放（`capturesAudio = false`，专心做画面）；不做键鼠回传（网络与控制协议预留扩展字段即可）；默认锁 **60fps**（120Hz ProMotion 留接口不做首版承诺）；首版不做虚拟 16:9 显示器、不改任何系统显示设置、不做 HDR（统一 SDR BT.709）。光标首版烘进画面 `showsCursor = true`（保证形状正确），side-channel 独立光标仅作可选增强不阻塞主链路。

## 2. 技术栈选型与关键取舍理由

| 层 | 选定方案 | 为什么选它（实证依据见 research） | 明确排除与理由 |
|---|---|---|---|
| macOS 采集 | **ScreenCaptureKit (`SCStream`)**，1:1 backing 像素、`'420v'`（NV12 video-range，备选 `BGRA` 可切） | macOS 唯一现代低延迟采集 API（CGDisplayStream 已废弃）；SCK 输出 IOSurface CVPixelBuffer 直接零拷贝喂 VT；`.idle` 帧不编码，静态画面近零码率 | CGDisplayStream / CGWindowListCreateImage（macOS 14 废弃 15 obsolete）；让 SCK 缩放到 3840×2160（实测触发 SCK 内部未知滤波器重采样且黑边 alpha=0 透明黑） |
| 编码 | **VideoToolbox HEVC Main (8bit 4:2:0)**，`PrioritizeEncodingSpeedOverQuality = true`、`RealTime = true`、`AllowFrameReordering = false`；备选 H.264 High（协商/手动可切） | M3 HEVC 硬编在速度优先下吞吐充足（实测 74~88fps 量级；不开 speedPrio 实测掉到 ~46fps）；HEVC 同码率画质比 H.264 高；M3 H.264 4K 实测吞吐 ~54~57fps 临界。H.264 留作自动回退 | HEVC 4:4:4（M3 编码压线且 RX 6750 GRE D3D11VA **无 4:4:4 硬解 profile**，静默退软解）；AV1（**M3 无 AV1 硬编**，实测 -12908）；LTR（**M3 硬编不支持 LTR**，实测 -12900）；`MaxFrameDelayCount=0`（AVE 只读属性，写返回 -12900，**别写**） |
| 传输协议 | **自研精简 UDP 媒体协议 + 分组 RS-FEC + 有界 NACK 重传 + IDR_REQ 节流 + latest-frame 组装**，AES-128-GCM AEAD 加密 | 完全自控延迟窗口与帧边界，happy path **0 等待窗**（凑齐立即送解码）；自有代码 MIT 干净，可在 Swift（发送）与 Go（接收）用同一套线格式实现且跨语言测试向量验证 | `moonlight-common-c`（**GPL-3.0**、仅客户端无 Mac 发送端、无 NACK、单帧超 4 FEC 块就关 FEC）；QUIC datagram（受拥塞控制约束、`quic-go` 32 帧队列满阻塞）；SRT（延迟窗口下限 40~60ms，G2G 50ms+）；WebRTC 浏览器（GCC 限速 + 大 jitter buffer）；Pion WebRTC（Swift 端需 Go sidecar、默认 NACK 100ms 不适合 4K） |
| Windows 接收端 | **纯 Go 单进程（`CGO_ENABLED=0`，零第三方 Go 依赖，全部标准库）**，Mac 上 `GOOS=windows GOARCH=amd64` 交叉编译 | `win-ai` **无 Rust 工具链（只有 shim）也无 MSVC linker**，Rust/C++ 原生编译需装几 GB 工具链；纯 Go 交叉编译 1 秒出单文件 GUI exe（`-ldflags "-H windowsgui -s -w"`），零依赖零安装。Go 标准库自带 `syscall.SyscallN` 和 `syscall.NewLazyDLL`（已实测验证），COM 调用完全够用 | Rust/C++ 在 `win-ai` 编译（工具链缺失）；纯 Go `LoadLibrary` 调 FFmpeg DLL（无 cgo 下 `AVCodecContext` 结构体偏移/C 回调易崩）；WebView2/WebCodecs（多一层合成延迟且 HEVC 依赖系统 MF） |
| Windows 解码后端 | 统一 `Decoder` 接口，两种后端按能力自动选择、UI/参数可手动切：<br>**① MF MFT 后端**（H.264 首选；若其他 Windows 机器有 HEVC MFT 也自动支持 HEVC）<br>**② FFmpeg `d3d11va` 管道后端**（`win-ai` 上 HEVC 的现实路径） | `win-ai` 实测 MF H.264 MFT `count=1` 可用（一帧一个 sample，无 lookahead）；MF HEVC MFT 对 Menma `count=0` 且 SSH 注册 AppX 报 `0x80070005`，但 GPU 的 D3D11VA HEVC 硬解实测达 **176fps**，机器已有静态 `ffmpeg.exe`（PATH 可找）可调 `d3d11va` 硬解。Milestone 0 实测定默认优先级 | 强行依赖 Store HEVC 解码扩展（Menma 未装、远程注册被拒）；手写纯 Go `DXVA_PicParams_HEVC` 解析 SPS 直调底层 D3D11VA（工作量与正确性风险大，仅作远期可选） |
| Windows 渲染 | **D3D11 Flip-Model SwapChain + 自定义 HLSL 缩放/CAS shader**（`D3DCompiler_47.dll` 运行期 `D3DCompile` 编译，无需预编译工具） | 控制精确到帧延迟（`FLIP_DISCARD`、非 `_SRGB` backbuffer、`SetMaximumFrameLatency(1)`、waitable event、`Present(1,0)` 默认防撕裂）、几何清晰缩放与纯黑边完全自控 | WebView/canvas 上屏（不可控排队）；`Present(0,0)` 伪低延迟（DWM 下仍等合成周期） |
| Mac → Mac 接收 | **与发送端同一个 `LanCast.app`**，VT 硬解（异步、无 temporal processing）+ 默认 `AVSampleBufferDisplayLayer`（`sampleBufferRenderer` + `DisplayImmediately`），P1 提供 Metal `MTKView` 清晰缩放模式 | 原生 VT 硬解直接出 IOSurface NV12，`AVSampleBufferDisplayLayer` 全系统最快上屏路径，Moonlight 同款机制 | `AVPlayer`/`VideoPlayer`（为 HLS/文件设计，秒级延迟）；`controlTimebase` rate=1 播放实时流（延迟单向累积） |
| macOS UI | **SwiftUI + AppKit Liquid Glass**（`MACOSX_DEPLOYMENT_TARGET = 15.0`，Swift 5 语言模式；macOS 26+ 原生 `.glassEffect`，15~25 用 `NSVisualEffectView` 降级） | 用户明确指定「今天用过的玻璃 UI」——即今天 OneSwitch 复刻的这套 SwiftUI 液态玻璃，本机 macOS 27.3.1 原生支持 | Tauri/Electron/WebView 壳（违背用户玻璃 UI 指定、非原生手感） |
| 局域网发现 | **UDP 广播信标（端口 47802）+ 手动输入 IP 直连（一等公民）** | `win-ai` 没装 Bonjour 服务；跨有线/无线广播可能被 AP 隔离，手动 IP + 最近连接历史永远保底 | 纯 Bonjour/mDNS 唯一入口（`win-ai` 无 Bonjour 守护进程，AP 组播抑制时失效） |
| 配对与加密 | 控制 TCP：X25519 ECDH（CryptoKit / `crypto/ecdh`）+ HKDF-SHA256 + 6 位 SAS 配对确认；媒体 UDP：AES-128-GCM（AAD=40B 头，nonce=`4B salt||8B packetSeq`） | 双方都硬件 AES 加速，开销极小；nonce 构造在乱序/重传下绝不重用；重传发缓存密文不变 nonce | 明文裸奔无配对确认（邻居误投/偷窥风险）；每次重传换 seq 重加密（nonce 错乱隐患） |

## 3. 仓库布局、模块划分与构建

根目录即工作区根：`/Users/menmapro/Documents/GitHub/LanCast`。

```
├── CLAUDE.md                      # Claude 工作守则（自动加载）
├── DESIGN.md                      # 本文档
├── README.md                      # 用户文档：功能、构建、运行、快捷键、参数、测试、已知边界（中文为主）
├── LICENSE                        # MIT（我们自己的原创代码；不拷 GPL 代码）
├── Makefile                       # build-mac / build-win / test / vet / deploy-win / clean / selftest 等
├── go.mod                         # module lancast，go 1.27，零第三方 require（纯标准库）
├── cmd/receiver/main.go           # Windows 接收端入口（//go:build windows），也可留 main_stub 防 Mac go build ./... 失败
├── internal/
│   ├── protocol/                  # 跨平台纯 Go：包格式编解码、TCP 控制帧、握手 JSON 类型（纯标准库，Mac 可 go test）
│   ├── fec/                       # GF(256) 多项式 0x11d + 系统 Vandermonde RS 编码与纠删恢复（纯 Go 高斯消元，含测试）
│   ├── stream/                    # 跨平台：发送端分片/FEC 分组/pacing 算法、接收端重组/NACK/帧截止窗/WAIT_IDR 状态机（纯逻辑可单测）
│   ├── crypto/                    # X25519+HKDF 密钥协商、AES-128-GCM 包加解密封装、nonce/AAD 规则、6位 SAS 派生
│   ├── scale/                     # Aspect-Fit / Aspect-Fill(显式开启时) 视口计算、黑边矩形、采样 clamp UV 计算（纯 Go，表驱动单测）
│   └── win/                       # 全部 //go:build windows：COM 基础封装、Win32 窗口与 DPI、D3D11 交换链/纹理/shader/截图、
│                                  # MF MFT 解码器后端、FFmpeg 管道解码器后端、统计与日志
├── testdata/
│   └── protocol_vectors.json      # Go 生成、Swift XCTest 与 Go test 共同校验的跨语言黄金测试向量（包头/FEC/密钥流/AEAD）
├── scripts/
│   ├── build-win.sh               # 交叉编译 receiver.exe + 生成版本信息（如需 .syso 用纯 Python 脚本本地生成，不依赖联网拉工具）
│   ├── deploy-win.sh              # scp 到 %LOCALAPPDATA%\LanCast、防火墙规则、Session 1 拉起、停止清理
│   ├── verify-win-e2e.py          # 端到端自动化验收脚本（SSH 拉流、轮询 stats.json、拉 backbuffer 截图转 PNG、像素断言）
│   └── verify-mac-ui.sh           # 构建、自签/授权检查、UI 预览截图、loopback 自检
└── mac/
    ├── LanCast.xcodeproj          # 参照 ~/Documents/GitHub/OneSwitch/OneSwitch.xcodeproj 手写/适配（机器没装 xcodegen，不要依赖 xcodegen）
    ├── LanCast/
    │   ├── Info.plist             # 含 NSLocalNetworkUsageDescription（NSBonjourServices 若用 Bonjour 才加）
    │   ├── LanCastApp.swift / AppDelegate.swift
    │   ├── UI/                    # DesignSystem.swift（搬 OneSwitch 适配）、MainWindowView.swift、SenderView.swift、
    │   │                          # ReceiverSettingsView.swift、PairingView.swift、GlassComponents.swift、WindowAccessor.swift
    │   ├── Capture/               # ScreenCapture.swift（SCK）、DisplayEnumerator.swift、TestPatternWindow.swift（清晰度测试图 + 延迟时钟窗口）
    │   ├── Encode/                # VideoToolboxEncoder.swift（HEVC/H264 配置、参数集提取、AVCC→Annex B、ForceKeyFrame 队列）
    │   ├── Net/                   # UDPSocket.swift（BSD socket 非阻塞 + SO_SNDBUF/SO_RCVBUF 设置）、FECCodec.swift（与 Go 完全同矩阵 GF256 RS）、
    │   │                          # Packetizer.swift、StreamSender.swift（发送 pacing/IDR 节流/NACK 重传缓存）、Discovery.swift（UDP 广播）、
    │   │                          # ControlChannel.swift（TCP 4B 长度帧 + JSON + X25519/HKDF 握手 + PIN/SAS 配对）
    │   ├── Decode/                # VideoToolboxDecoder.swift（Annex B→AVCC、参数集缓存、异步解码、重建/flush 恢复）
    │   ├── Render/                # DisplayLayerView.swift（AVSampleBufferDisplayLayer + sampleBufferRenderer）、
    │   │                          # MetalRendererView.swift（MTKView + CVMetalTextureCache，P1 窗口清晰缩放）、ReceiverWindowController.swift（全屏/多屏/HUD 浮条/快捷键/光标隐藏）
    │   └── Debug/                 # PreviewLaunchArgs.swift（--preview-state、--tone、--style、--window-only 等）、SelfTestRunner.swift（loopback 自检）
    └── LanCastTests/              # XCTest：线格式编解码、跨语言黄金向量（读 testdata/protocol_vectors.json）、AnnexB↔AVCC 转换、Aspect-Fit 几何、FEC 与 Go 互验
```

### 构建与基础验证命令（必须全绿）
- macOS App：
  `xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Debug -derivedDataPath build CODE_SIGN_IDENTITY="-" CODE_SIGN_STYLE=Manual build`
  （若后续生成了固定自签名证书，优先用固定自签证书签名 bundle，保持 Bundle ID `dev.menmapro.LanCast` 不变，TCC 授权不因重编译失效。）
- Windows 接收端（在 Mac 上跑）：
  `CGO_ENABLED=0 GOOS=windows GOARCH=amd64 go build -trimpath -ldflags "-s -w -H windowsgui" -o build/windows/receiver.exe ./cmd/receiver`
  交叉 vet：`GOOS=windows GOARCH=amd64 go vet ./...`
- 纯逻辑测试（在 Mac 上原生跑）：`go test ./...`（`internal/*` 全部纯 Go 无 build tag 或跨平台实现，必须 `go test -race ./internal/...` 也通过！）。
- 注意让 Mac 上直接跑 `go build ./...` 或 `go test ./...` 不会因为 `./cmd/receiver` 或 `./internal/win` 全部是 `//go:build windows` 而报 `build constraints exclude all Go files`——给跨平台占位文件（`//go:build !windows` 的 main stub 或文档文件）保证两条命令都干净通过。

### Go 纯标准库 Windows 调用约定（务必遵守，防低级崩溃）
- 使用 Go 标准库 `syscall`：`syscall.NewLazyDLL("user32.dll").NewProc("...")`，缓存 `proc.Addr()` 后用 `syscall.SyscallN(fn, args...)` 调用任意参数个数函数（D3DCompile 13 参、CreateWindowExW 12 参均可）。
- `SyscallN` 返回 `r1`：`HRESULT` 判 `int32(r1) < 0`（注意是 **int32** 有符号判负，不是判断 `r1 == 0`！很多 HRESULT 警告/S_FALSE=1 成功）；Win32 `BOOL` 判 `r1 != 0`；句柄判 `r1 != 0`。
- 所有 UI 消息循环与 D3D11 渲染所在 goroutine 必须 `runtime.LockOSThread()`，且 `CoInitializeEx(nil, COINIT_APARTMENTTHREADED=0x2)`；解码/MFT 线程 `LockOSThread()` + `CoInitializeEx(nil, COINIT_MULTITHREADED=0x0)`。D3D11 设备开多线程保护（QI `ID3D10Multithread` → `SetMultithreadProtected(true)`）。
- COM 对象生命周期显式 `AddRef`/`Release`，不要依赖 GC；传 Go 切片给 C 接口只传指针用于同步调用期间并在返回后 `runtime.KeepAlive(buf)`；需要被 MFT/解码器跨调用持有的缓冲区一律用 `MFCreateMemoryBuffer` 或 `VirtualAlloc` native 内存（详见 research 04 与 `win-com-vtable-ref.md`）。
- **PerMonitorV2 在窗口创建前生效**：`main()` 第一行（任何 GDI/窗口/DLL 初始化前）就调用 `user32.SetProcessDpiAwarenessContext(uintptr(0) - 4)`（即 `-4`，`DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2`）。这已经在我们 Session 1 探针里实测生效（`GetSystemMetrics` 精确返回 3840×2160）。若方便再嵌入含 `<dpiAwareness>PerMonitorV2</dpiAwareness>` 的 `.syso` manifest 更好（双保险，非必需）。
- 编译产物加 `-ldflags "-H windowsgui"`，杜绝在 `win-ai` 4K 屏上多出黑色控制台终端窗口。日志同时写 `data\receiver.log`（带时间戳滚动或每次启动覆盖），`stats.json` 每 500ms 原子写（写 `.tmp` 后 rename）到 `data\stats.json`。

## 4. 媒体与控制协议（线格式精确定义）

### 端口（已实测 Mac 和 `win-ai` 均未占用，避开 LanInput 的 42051 与 5353）
- **TCP `47800`**：控制/握手/配对/参数协商/会话心跳/IDR 备用通知/截图与测试命令/遥测汇总。
- **UDP `47801`**：媒体数据与 FEC 校验下行；NACK / IDR_REQ / 丢包统计反馈上行（发到对端 UDP socket 来源地址端口——接收端直接从收到的媒体 UDP 包源地址回反馈包；**不要另开视频 UDP 端口**，Windows 防火墙只需放 1 个视频 UDP 端口）。
- **UDP `47802`**：LAN 发现广播/单播响应（JSON 信标，`magic "LCST"`）。
- 地址字节序：线格式多字节整数统一**大端 Big-Endian**（网络字节序）。

### UDP 固定 40 字节头（同时作为 AES-GCM 的 AAD 原文）
```
offset  size  field              说明
0       4     magic              'L','C','S','T' (0x4C 0x43 0x53 0x54)
4       1     version            = 1
5       1     pktType            1=video_data, 2=fec_parity, 3=nack, 4=idr_req, 5=ping, 6=pong
6       2     flags (u16 BE)     bit0=isKeyFrame(IDR), bit1=endOfFrame(该帧最后一个数据分片),
                                bit2=hasParamSets(该分片属于带内联参数集的头部), bit3=retransmitted(重发包标记，仅发送端重传时用？见下方铁律!)
```
**注意上面的 bit3 铁律**：因为重传要求**原封不动重发已加密好的整包字节**（AAD 不变、nonce 不变），重发包**不能去改 flags 里的 retransmitted 位再加密**！所以 bit3 保留为 0 不用（接收端靠本地是否已收到过该 `packetSeq` 自然知道它是重传包并统计 `duplicateOrRetxPkts`）。注释里写清楚，不要埋自相矛盾的地雷。

继续 40B 头布局（修正 bit3 保留后）：
```
offset  size  field              说明
0..3    4     magic              "LCST"
4       1     version            1
5       1     pktType            1=data, 2=fec, 3=nack, 4=idr_req, 5=ping, 6=pong
6..7    2     flags              bit0=isIDR, bit1=endOfFrame；bit2..15 保留写 0
8..11   4     epoch              u32 BE，本次会话随机 epoch（与密钥盐一起隔离会话）
12..19  8     packetSeq          u64 BE，严格递增（发送端每个发出的加密数据报唯一值，从 1 开始）
20..23  4     frameID            u32 BE，帧序号单调递增；pktType=4(idr_req) 时填 requestID（非 0 递增）
24..25  2     payloadLen         u16 BE，解密后有效负载字节数（0..1336，不含补齐填充字节）
26      1     fecGroup           u8，组号 g（当前帧内 FEC 组索引，0..255）
27      1     shardIndex         u8，组内索引：数据片为 0..k_g-1，校验片为 k_g..k_g+m_g-1
28      1     fecK               u8，基准组大小 K（如 12）；当组实际数据片数 k_g = min(K, totalDataShards - g*K)
29      1     fecM               u8，**该组实际的校验片数量 m_g**（IDR 组可比 P 帧组多）
30..31  2     totalDataShards    u16 BE，当前 frameID 的总数据分片数 S（任何包都能据此算出总片数与组数 ceil(S/K)，单帧上限 65535 片≈85MB 绰绰有余）
32..39  8     ptsUs              u64 BE，发送端采集时刻单调微秒时间戳（Mac 用 mach_absolute_time 转 µs，启动时记录基准；原封不动写进编码 PTS 与包头，避免重排抖动传导）
```
- 线上每个 UDP 数据报（加密开启时）：`40B header (AAD) || ciphertext (含实际 payloadLen 有效字节 + 组内 RS 等长补齐字节) || 16B GCM tag`。
  - 为了让 RS 纠删恢复后每个数据分片长度可还原：组内所有分片在发送编码前**统一补齐到本组最大分片长度 `shardSize`**（组内最大 `payloadLen`，由发送端在分片时就知道：分片时固定按最大 **1336B** 切数据片，所以除最后一片外所有片都是满 1336B，最后一片 `payloadLen < 1336` 也补齐成 **1336B** 做 RS！）。
  - **简化铁律：所有参与 RS 的分片统一按固定 `1336B` 长度做 RS 编码/补齐**（`0` 填充到 1336B），加密时**加密完整 1336B**（包固定 40 + 1336 + 16 = **1392B UDP payload**）。解密后按各分片 `payloadLen`（封装在解密后的前 2 字节？不，`payloadLen` 在 AAD 头里！**注意坑**：AAD 头的 `payloadLen` 不会被 RS 恢复出来，因为 AAD 不参与 RS！）。
  - **解决 AAD payloadLen 不在 RS 保护内的关键设计**：把每个分片有效长度放进**被加密的 payload 内部**（payload 明文前 2 字节存 `validDataLen: u16 BE` + 后跟 `validDataLen` 字节数据 + 0 填充至总长 1336B）！这样 RS 重建出一个 1336B 数据分片后，从前 2 字节直接读出该分片真实长度 `validDataLen`，无需依赖外部 AAD 元数据！然后把 AAD 头的 `payloadLen` 字段直接固定填 `1336`（表示密文数据区长度固定 1336B），`shardIndex/fecK/fecM/totalDataShards` 放在头部用于找到该组属于哪些槽位——**但注意如果头部不在 RS 内，校验片恢复出来的数据片内容是完整 1336B（含前 2 字节长度），没问题；而校验片本身的头部 `totalDataShards/fecK/fecM/frameID/fecGroup` 是本机直接收到的（校验片若丢了不需要恢复校验片，只用它恢复数据片）**。因此该设计完全自洽！
  - 最终敲定（写代码就按这个，不要再改）：
    - **每个媒体数据/校验包解密后的 1336B 数据块布局**：`[0:2]` = `validLen`（u16 BE，≤1332）｜`[2 : 2+validLen]` = 实际 Annex B 数据字节｜其余填充 0。
    - **固定大小**：RS 固定 shard size = **1336** 字节。线上加密后 UDP 报文固定长度 = **40 (AAD 头) + 1336 (GCM 密文) + 16 (GCM tag) = 1392 字节**（控制类 UDP 包如 NACK/ping/pong 同样格式：payload 区按 1336 补齐加密，或直接不加密、长度可变但 ≤1392B——**为了简单统一，控制类 UDP 包（pktType 3~6）也走同样 1336B 加密格式**，包长恒定 1392B，防火墙/解析器极简，多几个 0 字节开销忽略不计）。NACK/IDR_REQ 的明文数据放在 1336B 块里按各自 TLV/二进制格式编码（`validLen` 字段复用为控制负载长度）。
    - `frameID` 的重组：数据分片按 `shardIndex`（=全局数据分片序号吗？**注意：`shardIndex` 目前是组内索引 `0..k_g-1`，重组全局顺序要算 `globalShardIdx = fecGroup * fecK + shardIndex`！**）。对！当 `pktType==1`（数据片）时，它在本帧内的全局序号 = `int(fecGroup) * int(fecK) + int(shardIndex)`（因为每组前 K 个数据片除最后一组外都是满 K 个：`k_g = min(K, S - g*K)`，验证：`g` 组之前共有 `g*K` 个数据片——恒等成立！）。所以接收端全局数据分片位置 `pos = int(fecGroup)*int(fecK) + int(shardIndex)`，当 `0 <= pos < totalDataShards` 即有效。组 `g` 的校验片 `shardIndex` 从 `k_g` 到 `k_g + m_g - 1`（`pktType==2`）。**自洽且无需额外字段！**
    - `flags` bit1 `endOfFrame` 给 `pos == totalDataShards-1` 的最后数据片打上（方便调试断言），帧完整性直接由「`pos ∈ [0, totalDataShards-1]` 是否全部收齐」判断。

### 分片、RS-FEC 与 NACK/IDR 精确流程
1. **发送端**：
   - VT 编码回调拿到一帧 `Annex B` 字节流（`00 00 00 01` 分隔的 NAL 串联；**若是关键帧，先内联 VPS+SPS+PPS（HEVC）或 SPS+PPS（H.264）再拼 VCL/SEI NAL**），帧头带 `ptsUs`（采集 PTS 换算微秒）、`isIDR`。
   - 将帧字节按每片 **1332B 有效载荷**切片，得到 `S = ceil(len(frame)/1332)` 片（`S >= 1`；`S` 超 65535 报错保护），`totalDataShards = S`。
   - 按固定 `K = fecK`（默认 **12**）分组：组 `g` 的数据片为 `pos ∈ [g*K, min((g+1)*K, S))`，数量 `k_g`；每组生成 `m_g` 个校验片（P 帧组默认 `m_g=2`，IDR 帧组默认 `m_g=3`，参数可调但组内所有包的 `fecM` 字段写该组真实 `m_g`）。组内分片 RS 块长度统一 **1336B**（前 2B `validLen` + 数据 + 0 补齐）。
   - **交织发送**：把一个帧所有组的数据分片与校验分片**交错顺序发出**（例如按组内 shard 序号轮转发：各组第 0 片、各组第 1 片…，或组内 `[d0..d_{k-1}, p0..p_{m-1}]` 混合打散相邻发送），使 Wi-Fi 短促突发丢包分散到不同 FEC 组而非集中打爆某一组。每个发出的包赋严格递增 `packetSeq`（uint64 从 1 递增），先 AES-GCM 加密成完整 1392B 字节，把这份密文包存入**重传环形缓存**（容量 **4096 个槽位**，覆盖最近数百 ms 发送量）。
   - **Pacing（防突发打爆 Wi-Fi 队列）**：单帧 burst 按速率 `max(当前档位码率 × 1.3, 实时平滑码率 × 1.25, 5Mbps)` 均匀发出，但最多摊在 **P 帧 6ms / IDR 帧 12ms** 内（`DefaultPacingSpreadPMs=6`、`DefaultPacingSpreadIDRMs=12`，均小于 16.7ms 帧间隔，pacing 不会造成发送端帧积压；超长帧只压缩到 spread cap，不再压缩进 4ms——那会让大 IDR 以 Gbps 级速率打爆 Wi-Fi 队列）。用亚毫秒 sleep（Swift `mach_wait_until`，Go `Pacer.Delays`）发包，不要一次性打完上千包。发送 socket `SO_SNDBUF` 设 4MiB 非阻塞，遇到 `EAGAIN/ENOBUFS` 极短暂让出重试，不阻塞采集回调线程（采集回调只投递最新帧槽位，编码与发送在专用高优先级串行队列）。

2. **Reed-Solomon GF(2^8) 精确定义（保证 Swift 与 Go 100% 字节兼容）**：
   - 域：GF(256)，本原多项式 **`0x11d`**（`x^8 + x^4 + x^3 + x^2 + 1`），生成元 **`2`**。预计算 `exp[0..511]` 与 `log[0..255]` 表（`exp[0]=1`，`exp[i] = gf_mul(exp[i-1], 2)`）。`gf_div(a,b)`：`b==0` panic/error，`a==0` 返回 0，否则 `exp[log[a] + 255 - log[b]]`（或 `log[a] - log[b]` 查 `exp` 双表防负数）。`gf_pow(x, n)`：`x==0` 且 `n==0` 时返回 **1**（`0^0 = 1` 约定，用于 Vandermonde 第 0 列！）。
   - 基矩阵 `V`：行 `i = 0 .. K+M-1`（共 `K+M ≤ 255` 行），列 `j = 0 .. K-1`：`V[i][j] = gf_pow(GFElement(i), j)`，其中第 `i` 行对应的求值点取 GF 元素值 `byte(i)`（`i=0` 对应 GF 元素 `0x00`，`i=1` 对应 `0x01`，…）。
   - 系统化编码矩阵 `G = V × (V[0..K-1, 0..K-1])^{-1}`（`K×K` 子方阵在 GF(256) 上用高斯消元求逆）。这样 `G` 的前 `K` 行正好是单位阵 `I_K`，第 `K+p` 行（`p ∈ [0, m_g)`）是第 `p` 个校验片的系数向量。
   - 编码：`parity[p][byteIdx] = XOR_{j=0}^{k_g-1} gf_mul(G[K + p][j], dataShard[j][byteIdx])`（注意：若末组 `k_g < K`，**系数取 `G` 的前 `k_g` 列？不行！`G` 的列对应 `K` 个槽位，末组 `k_g<K` 时若只取前 `k_g` 列则系数仍是 `G[K+p][0..k_g-1]`，因为数据片 `j` 乘的就是 `G[row][j]`，把缺失的后 `K-k_g` 个数据槽视为全 0 贡献 0 即可！** 验证：对任意 `k_g` 个数据片，`c_{K+p} = Σ_{j=0}^{K-1} G[K+p][j] * d_j` 中令 `d_{j>=k_g} = 0` 向量，公式严格成立！解码时收齐任意 `k_g` 个有效分片（数据槽 `j` 或校验槽 `K+p`），取 `G` 对应的行子矩阵 `M_sub`（`k_g × K`）：
     - 若收齐的是原始数据槽 `j < k_g`，其 `G` 行是单位向量 `e_j`——所以直接把已收到的数据分片放到位置 `d[j]`，剩下的 `k_g - (已收数据片数)` 个未知数据槽用 `M_parity × D_unknown = P_recv - M_known × D_known` 解出！更简单通用写法：构造行子矩阵 `A`（`k_g` 行 × `K` 列，每行是 `G` 中对应槽位的行）与向量 `B`（`k_g` 列已收分片字节），对增广矩阵 `[A | B]` 做 GF(256) 高斯消元（按列找主元交换行、主元归一、消去其他行），当 `A` 满秩（Vandermonde 系统阵任意 `k_g` 行必线性无关！）时变换后左半变为单位阵，右半即为恢复出的全部 `d[0..k_g-1]`，O(k²×1336) 仅对未知列或全列做一次 XOR 流处理很快）。
   - **跨语言黄金测试向量**：Go 生成器固定种子生成若干组 `(K, m_g, 原始数据分片字节)`，计算期望 `parity` 十六进制与「随机删去若干分片后的恢复结果」，写入 `testdata/protocol_vectors.json`；Swift XCTest 读该文件逐字节断言相等，Go test 也断言。并加单帧丢包模拟测试（随机丢 10% 包 ×1000 帧，验证 FEC+NACK 后无花屏帧、状态机能进 IDR 恢复）。

3. **接收端组帧与释放（happy path 零等待）**：
   - 收包：UDP socket `SO_RCVBUF = 32MiB`（读回真实值打日志）非阻塞 + 专用读循环批量 `recvfrom`（每次循环尽量收空内核缓冲，如每次最多连续读 256 包再让出）。
   - 解密前先做 **`packetSeq` 抗重放/去重滑动窗口**（最近 4096 个 `packetSeq` 的环形位图）：已见过的 `packetSeq` 直接丢弃（这就是重传去重！无需解密重复包），未见过再验 AES-GCM tag + 解出 1336B 明文。解密失败计数增加并丢弃。
   - 按 `(frameID, pos)` 存入该帧的组装结构（容量上限只保留最近 **16 个 `frameID`** 的缓冲，旧帧直接丢弃回收 `[]byte` 防内存膨胀）。对组 `g`：若本组 `k_g` 个数据片已齐，标记该组完成；若组内已收分片总数（数据+校验）`>= k_g` 且还有缺的数据片，**立即在组内触发 RS 恢复**算出缺失数据片填入对应 `pos`（统计 `fecRecovered`）。
   - **帧完整即立即上交**：当某 `frameID` 的所有 `pos ∈ [0, totalDataShards-1]` 都有数据后，按 `pos` 升序拼接（每片取前 2B `validLen` 再截 `2 : 2+validLen`）得到完整 Annex B 帧 → **立即推入解码队列（深度 1~2，latest-frame-wins）**，不等任何固定毫秒定时器！
   - **缺包反馈（NACK）与截止窗**：维护期望连续 `packetSeq` 轨道，发现中间有空洞且对应帧还在有效期内 → 立即发 `pktType=3` NACK 包（payload 内放缺失 `packetSeq` u64 BE 列表，合批最多 32 个，每 1~2ms 或空洞出现时发送；同一 `packetSeq` 在 10ms 内最多 NACK 2 次）。发送端收到 NACK 查 4096 环形缓存，命中则**原封不动重发缓存的 1392B 密文**（不重加密！统计 `retxCount`），未命中忽略。
   - 某不完整帧从**首包到达时刻**起等待超过 **`frameDeadlineMs`（默认 12ms，硬上限 20ms；IDR 帧用 `DefaultIDRFrameDeadlineMs=30ms`）** 仍未齐，或已有更新帧（`frameID >= 当前帧+2`）完成并上交 → 该帧判失败丢弃（**绝不把缺片帧送解码器**！）。deadline 必须 ≥ 发送端 P 帧 spread cap（6ms）+ Wi-Fi 抖动与一次 NACK 往返余量；6ms/4ms 的旧组合在零丢包但抖动 2~3ms 的链路上就会持续超时，触发 NEED_IDR 连锁。帧被判死/丢弃时同步清理该帧的待 NACK 表项（缺失 seq 归属于它之前已收到的最后一个 seq 所在帧），不再为死帧请求重传。
   - **参考链保护与 `IDR_REQ`**：因为 HEVC/H.264 有 P 帧参考依赖，丢了一帧后后续 P 帧可能参考缺失帧：
     - 只要发生「不完整帧超时丢弃」或「解码器报错/`NumberOfFramesBeingDecoded` 异常积压」或「渲染输出帧序跳变检测到参考断链」，接收端进入 `NEED_IDR` 状态：**后续所有非 IDR 帧直接丢弃不解码**（防止参考链污染花屏！），同时通过 UDP 反馈（`pktType=4`，携带 `requestID`）发 `IDR_REQ`（连发 2 份间隔 2ms 防丢；距上次发送不足 **200ms**（`DefaultIDRThrottleMs`）则跳过本次发送，严格节流；等待期间每个被丢弃的非 IDR 帧都会重新检查节流，超时后发新 `requestID` 重试，避免一次 IDR 丢失后干等下一个 GOP）。
     - 发送端收到 `IDR_REQ`：按 `requestID` 去重（同一 ID 忽略），并做 **150ms 最小间隔防抖**（严格小于接收端 200ms 节流，否则接收端在节流边界发的合法重试会被防抖吞掉）→ 设置原子标志，下一次 `VTCompressionSessionEncodeFrame` 的 `frameProperties` 传 `[kVTEncodeFrameOptionKey_ForceKeyFrame: true]`。同时也在 TCP 控制通道收到 `IDR_REQ` JSON 消息（冗余通道二选一，都做上防 UDP 控制包丢）。强制 IDR 当帧 `isIDR=true`，内联 VPS/SPS/PPS。
     - 接收端收到完整 IDR 帧并**确认硬解成功输出首帧**后退出 `NEED_IDR` 恢复正常解码。

### TCP 控制通道（端口 47800）
- 帧格式：`uint32 BE payloadLength`（上限 256KB）+ `1B msgType` + JSON UTF-8 负载（或配对阶段二进制 payload）。与 LanInput 思路一致，简单可调试。
- 角色与连接方向：
  - 为方便「Mac 投屏到 Windows」和「Mac 投屏到 Mac」以及 NAT/防火墙一致性，统一约定：**接收端监听 TCP 47800 + UDP 47801**，发送端主动通过 TCP 连接接收端 `IP:47800` 发起会话（Windows 接收端只需放行 TCP 47800 与 UDP 47801/47802 入站）。接收端 UDP 反馈发往「握手时发送端告知的 feedbackAddr 或媒体包来源 UDP 地址端口」（发送端绑定本地 UDP `0.0.0.0:<本地视频端口，默认47801可配>`，向接收端 `IP:47801` 发媒体包；这样 NAT 映射/端口都自然一致，loopback 时两端用不同 `--video-port` 参数错开）。
- 会话流程：
  1. `HELLO`（msgType 1）→ `HELLO_ACK`（2）：交换协议版本、设备名、指纹（公钥 SHA256 hex）、支持的 codec 列表（如 `["hevc","h264"]`）、接收端支持的解码后端列表与默认选择、源显示宽高 `srcW/srcH`、FPS（60）、码率档位、nonceA/nonceB（32B 随机）、双方临时 X25519 公钥。
  2. 密钥派生：`shared = X25519(priv, peerPub)`，`HKDF-SHA256(ikm=shared, salt=nonceA||nonceB, info="lancast-v1")` 派生 64B → 前 32B 作媒体加密主密钥（按方向 HKDF 再派生 `K_s2r` / `K_r2s` 各 16B 用于 AES-128-GCM），4B saltPrefix 由 `HKDF(..., info="nonce-salt")` 取前 4B（每方向独立）。
  3. 配对与授权：
     - 若设备指纹已在接收端 `peers.json` 信任列表中且 `autoAcceptPaired=true`（默认开），无需弹窗直接 `ACCEPT`（msgType 4）携带会话参数与选定 codec/分辨率。
     - 未配对设备：接收端生成或双方从 ECDH 导出密钥材料派生 **6 位数字 SAS**（或接收端显示 6 位配对 PIN，发送端 UI 输入 PIN / 自动输入测试参数）：首版用**简单清晰防离线穷举的 PIN 流程**——接收端界面显示 6 位配对码（同时计算 HMAC 绑定 ECDH 会话），发送端界面弹输入框填 6 位码 → 发送端发 `AUTH_PIN`（`HMAC-SHA256(key=HKDF(sasBytes, info="pin-auth"), msg=transcriptHash)`，**绝不直接发 PIN 哈希让嗅探者离线穷举**，且失败 5 次锁 60s、120s 超时）；接收端本地同样算 HMAC 比对，一致则写入 `peers.json` 并回 `ACCEPT`。无头测试/自动化脚本可用 `--pin <6位数字>` 启动参数指定固定测试 PIN（文档注明生产界面随机生成，测试模式显式指定）。
  4. 控制心跳与遥测：每 1s `PING/PONG`（带 `t0Us` 回显算 RTT 并维护双方单调时钟 offset 估计，用于计算跨机管线延迟）；每 1s 接收端发 `STATS` 或发送端拉取，含解码 FPS、码率、丢包/重传/FEC 恢复次数、`IDR_REQ` 次数、解码 ms、管线延迟估算 P50/P95。
  5. 其他控制消息：`START_STREAM` / `STOP_STREAM` / `IDR_REQ` / `SNAPSHOT`（让接收端下一帧保存 backbuffer 截图并把路径回传）/ `SET_QUALITY` / `GOODBYE`。

## 5. macOS 发送端实现要点

1. **屏幕枚举与 1:1 采集**：
   - 用 `SCShareableContent.current`（Swift async 属性，别加 `()`）拿 `displays`；匹配 `NSScreen` 通过 `displayID`（`NSScreenNumber`），`scale = screen.backingScaleFactor`，`pixelW = Int(round(Double(scDisplay.width) * scale))`，`pixelH = Int(round(Double(scDisplay.height) * scale))`（本机即 `3420×2214`）。确保 `pixelW`/`pixelH` 为偶数（NV12 要求；若奇数减 1 并相应把 `sourceRect` 按像素比例微调 1px，别拉伸）。
   - `SCStreamConfiguration`：`width = pixelW`、`height = pixelH`、`sourceRect` 设为整屏 points 矩形（保证 1:1）、`pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ('420v')`（UI/调试参数可切 `32BGRA` 对比）、`colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2`、`captureResolution = .best`、`minimumFrameInterval = CMTime(value: 1, timescale: 60)`、`queueDepth = 3`、`showsCursor = true`、`capturesAudio = false`、`captureDynamicRange = .SDR`、`ignoreShadowsDisplay = true`、`preservesAspectRatio = true`。
   - 实测确认：SCK 输出 CVPixelBuffer 尺寸恰为 `pixelW × pixelH` 且 `ContentScale == 1`（`SCStreamFrameInfo.contentScale`）才符合 1:1；若用户主动选了测试窗口模式则用 `SCContentFilter(desktopIndependentWindow:)` 同理按窗口 backing 像素设置。
   - `sampleHandlerQueue` 用专用 `DispatchQueue(label: "lancast.sck", qos: .userInteractive)`；回调里只处理 `.complete` / `.started`（`.idle` 丢弃），取 `CVPixelBuffer` + PTS 覆盖式写入容量 1 的「最新帧槽位」唤醒编码队列，**绝不在 SCK 回调队列里阻塞做编码或 socket 发送**。用 in-flight 计数（≤3）保护 IOSurface 池不被耗尽。
2. **VideoToolbox 编码**：
   - `VTCompressionSessionCreate`：`codecType = kCMVideoCodecType_HEVC`（或 H264 档），`encoderSpecification` 含 `kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true`，`imageBufferAttributes` 传 `nil`（让 VT 直接收 SCK 的 IOSurface CVPixelBuffer，避免 pool 属性不匹配触发拷贝——`01` 报告实证建议）。`sourceFrameRefcon` 或 PTS 映射表用于把发送时间戳/统计关联回回调。
   - 属性严格按 `02-codec-quality.md`：`RealTime=true`、`ProfileLevel=kVTProfileLevel_HEVC_Main_AutoLevel`（H.264 时 `kVTProfileLevel_H264_High_AutoLevel`）、`AllowFrameReordering=false`、`PrioritizeEncodingSpeedOverQuality=true`、`AverageBitRate`（默认 60_000_000，档可切 100M/35M）、`ExpectedFrameRate=60`、`MaxAllowedFrameQP`（默认均衡 32，清晰 30，省流 36）、`MaxKeyFrameIntervalDuration=2.0`、`MaxKeyFrameInterval=120`、Session 颜色三键全 `ITU_R_709_2`。**不要设 `MaxFrameDelayCount`（只读会报 -12900）**。设完关键属性后调 `VTCompressionSessionPrepareToEncodeFrames` 预热。
   - 强制 IDR 请求通过线程安全标志位传递，在编码队列下一次 `EncodeFrame` 时带 `frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true]`。
   - 编码回调内：提取 AVCC NAL（按 4B BE 长度切分），从 `CMVideoFormatDescription` 提取参数集（HEVC index 0/1/2 分别对应 VPS/SPS/PPS；H.264 index 0/1 对应 SPS/PPS；注意每次参数集版本变化时重取，参数集字节缓存为 `[Data]`），关键帧前拼 `00 00 00 01 + param + ... + IDR NALs`（所有 NAL 统一加 `00 00 00 01` start code 成 Annex B 帧）。把 Annex B 帧 + `ptsUs` + `isIDR` 交给网络发送器（非阻塞入队到深度 1~2 的最新帧队列；若上一帧还没发完则丢弃旧待发 P 帧并触发内部丢帧计数——**绝不让待发送队列积压导致延迟上涨**！）。
   - 非 16 倍数处理：直接以 `3420×2214` 创建 VT session 实测（主代理已实测 VT 接受 3420×2214 并成功编码，ffprobe 输出 width=3420? 主代理验证的是 3840×2160 ffprobe，但 3420×2214 `VTCompressionSessionCreate` 成功且 120 帧编码成功）。注意解码端宽高以握手声明的 `srcW/srcH` 和 SPS 为准。
3. **权限与交互**：
   - 默认提供两种投屏入口：
     - 「投出整个显示器」：检查 `CGPreflightScreenCaptureAccess()`，未授权则显示引导按钮（打开系统设置屏幕录制页 + 调 `CGRequestScreenCaptureAccess()`），已授权直接采集；
     - 「用系统选择器选屏幕/窗口」（推荐无感体验）：调 `SCContentSharingPicker.shared`（macOS 14+，配置 `.allowedPickerModes` 含 screen/window，delegate 拿 `SCContentFilter` 后 startCapture）——通过系统选择器选屏可获得本次捕获授权，绕开持久 TCC 列表与按月弹窗。
   - Info.plist 必含 `NSLocalNetworkUsageDescription`（值写清楚中文说明）。如用 Bonjour 再加 `NSBonjourServices = ["_lancast._tcp"]`（纯 UDP 广播不用加）。

## 6. Windows 接收端实现要点

1. **启动参数（全部支持）**：
   - `--listen`（默认行为即监听）：监听 `0.0.0.0:47800` (TCP) 与 `0.0.0.0:47801` (UDP)，另监听 UDP `47802` 广播发现（收到 probe 单播回复 beacon，也可周期广播自身 beacon）。
   - `--fullscreen`（默认 true，进入即全屏在物理主 4K 屏）：全屏到 `--monitor` 指定索引或物理 3840×2160 主屏 `rcMonitor`；`--windowed` 切窗口模式方便用户日常使用。
   - `--decoder auto|mf|ffmpeg`（默认 `auto`）、`--ffmpeg <path>`（默认从 PATH 找 `ffmpeg.exe`）、`--codec hevc|h264`（限制只接受某编码或优先顺序，默认 auto）。
   - `--pin <6位数字>`（测试模式固定配对码；不设则随机生成并在窗口 HUD/日志中显示）、`--require-pair`（默认对未配对设备要求配对确认；`--auto-accept` 或已配对指纹自动接受供无人值守测试）。
   - `--stats-json <path>`（默认 `data\stats.json`）、`--log <path>`（默认 `data\receiver.log`）、`--snapshot-after <duration>`（例如 `8s`，收到完整帧且渲染稳定后自动触发一次截图保存）。
   - `--self-test-ui`：不接收网络流时显示内置测试色块/文字画面（便于单独验证渲染器 shader、DPI、色彩与全屏摆放，和 Mac→Win 链路解耦排查！**强烈建议先做这个 30 分钟的自检**，Claude 在写解码器之前就能先用内置 NV12 合成帧或纯色纹理把 D3D11 交换链、全屏 3840×2160、shader、截图跑通并截图验证！）。
2. **解码后端接口**：
   ```go
   // internal/win 中定义（接口本身放跨平台 internal/decoderapi 便于单测 mock）
   type DecodedFrame struct {
       TexNV12   unsafe.Pointer // ID3D11Texture2D*（若来自 CPU 则内部已上传到常驻纹理）
       Width     int            // 实际有效显示宽（非 padding）
       Height    int            // 实际有效显示高
       FrameID   uint32
       PtsUs     uint64
       IsGPU     bool
       Release   func()         // 渲染消费完或替换时释放/归还解码资源
   }
   type Decoder interface {
       Decode(annexB []byte, isIDR bool, frameID uint32, ptsUs uint64) ([]*DecodedFrame, error) // 同步/拉取产出 0..n 帧
       FlushAndReset() error // 丢包断链或 codec 变化时清理内部状态
       Close() error
   }
   ```
   - **MF 后端（H.264 默认路径）**：按 research 04 §3 步骤（`MFTEnumEx` 枚举 H.264→NV12 → `IMFActivate::ActivateObject` → `GetAttributes` 设低延迟 attributes / `ICodecAPI` `CODECAPI_AVLowLatencyMode` → `MFCreateDXGIDeviceManager` + `SetInputType` + `MFT_MESSAGE_SET_D3D_MANAGER` + `SetOutputType(NV12)` + `ID3D10Multithread` 多线程保护）。输入 Annex B 每帧一个 sample（`MFCreateMemoryBuffer` 拷贝法，`SetSampleTime` HNS 单位，`ProcessInput`），循环 `ProcessOutput` 处理 `MF_E_TRANSFORM_NEED_MORE_INPUT` 和 `MF_E_TRANSFORM_STREAM_CHANGE`。
     - 输出若是 `IMFDXGIBuffer`：`GetResource` + `GetSubresourceIndex` → `CopySubresourceRegion` 拷入自有常驻 NV12 纹理（双缓冲或随解码池多张常驻纹理，槽位带引用计数防覆盖未渲染帧——**注意池大小至少 4 张纹理循环 + 原子 latest 槽位持引用，避免解码线程覆盖渲染线程正在采样的纹理导致撕裂**！用 `D3D11_QUERY` 事件查询或简单 4 槽轮换 + 延迟 3 帧复用也可，优先用引用计数池 + `AddRef/Release`）。
     - 输出若是 CPU `IMFMediaBuffer`：`Lock` 读 NV12（注意 `GetCurrentLength` 和 `IMF2DBuffer` 的 stride——可以 QI `IMF2DBuffer` 用 `Lock2D` 拿真实行跨度更稳，若不用 `IMF2DBuffer` 就按连续紧密 NV12 `W*H*3/2` 处理并实测验证；推荐 QI `IMF2DBuffer` 以正确处理 D3D surface stride）上传 `UpdateSubresource`（Y subresource 0 rowPitch 用 Y stride，UV subresource 1 rowPitch 用 UV stride，宽按像素 W）到自有 NV12 纹理，上报 `decoderPath: "mf-h264-dxva"` 或 `"mf-h264-cpu"`。
   - **FFmpeg 管道后端（HEVC 路径）**：启动 `ffmpeg.exe` 子进程（`exec.Command`，`SysProcAttr` 设 `HideWindow: true` 防 ffmpeg 黑窗闪烁！Windows 下 `syscall.SysProcAttr{HideWindow: true, CreationFlags: 0x08000000 /*CREATE_NO_WINDOW*/}` 双保险），参数在 Milestone 0 定稿（初值：`-hide_banner -loglevel error -fflags +nobuffer -flags low_delay -f <codec> -i pipe:0 -hwaccel d3d11va -hwaccel_output_format nv12 -an -sn -dn -f rawvideo pipe:1`）。后台 goroutine 持续 `io.ReadFull` 读 `srcW*srcH*3/2` 字节到预分配池缓冲并原子替换「最新解码帧槽位」（latest-frame-wins，慢于输入时丢弃旧槽帧）；另一 goroutine drain stderr 到限量 ring buffer（防 stderr 管道满死锁）。上传 NV12 纹理时严格按 `srcW`/`srcH` 和 padding 有效尺寸映射。
     - 若 Milestone 0 证明管道吞吐不够 60fps 或 lookahead 无法消除且引入过高延迟，在 `docs/BENCHMARK.md` 如实记录，并把 Windows `auto` 默认切到表现最好的后端/编码组合；同时保留 UI 下拉框让用户手动切。
3. **渲染管线（D3D11，详见 research 04 与 `win-com-vtable-ref.md`）**：
   - `D3D11CreateDevice`（`D3D11_CREATE_DEVICE_BGRA_SUPPORT=0x20`，`D3D11_SDK_VERSION=7`）→ `IDXGIFactory2::CreateSwapChainForHwnd`：`Format=DXGI_FORMAT_B8G8R8A8_UNORM (87)`（**非 `_SRGB`**）、`SwapEffect=DXGI_SWAP_EFFECT_FLIP_DISCARD (4)`、`BufferCount=2`（ starving 时允许设 3）、`Width=3840, Height=2160`（取自目标显示器 `rcMonitor` 实际像素）、`Flags=DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT (0x40)`。QI `IDXGISwapChain2` → `SetMaximumFrameLatency(1)` → 保存 `GetFrameLatencyWaitableObject()` 句柄，画前 `WaitForSingleObject(h, 100)`。
   - Shader 编译：运行期 `LoadLibrary("d3dcompiler_47.dll")` 调 `D3DCompile` 编译内嵌 HLSL 字符串（`vs_5_0` / `ps_5_0`），全屏大三角形 VS 用 `SV_VertexID` 生成（无需顶点 buffer 与 InputLayout：`pos = float2((vid<<1)&2, vid&2)` 映射 NDC，`uv` 正确翻转 Y：`uv = float2(ndc.x*0.5+0.5, 0.5-ndc.y*0.5)`），`IASetPrimitiveTopology(TRIANGLELIST=4)` + `Draw(3,0)`。
   - 渲染 Pass（清晰缩放核心）：
     - 视口计算：纯函数 `computeAspectFit(srcW, srcH, dstW, dstH) -> (vx, vy, vw, vh)`（`scale = min(float64(dstW)/srcW, float64(dstH)/srcH)`，`vw = int(math.Round(srcW*scale))` 取偶或整数、`vh` 同理，居中，`vx=(dstW-vw)/2`）。本机 `3420×2214` 投 `3840×2160` 应得 `vw≈3337, vh=2160`，左右黑边各 ~251~252px。
     - 先 `ClearRenderTargetView` 把 backbuffer（或中间纹理）清成纯黑 `float4{0,0,0,1}`。
     - **Pass 1（采样与缩放）**：从 NV12 SRV（Y=`R8_UNORM`、UV=`R8G8_UNORM`）采样：Y 用 **Mitchell-Netravali（B=1/3, C=1/3）** 4×4 tap（16 次 `SampleLevel` 或等效折叠，采样坐标基于源有效宽高 `srcW/srcH` 映射 `uv`，注意 half-texel 中心和缩小抗混叠）；UV 线性 `Sample`（带 LEFT siting 水平偏移 `+0.5/lumaW` 且 clamp 到有效色度范围，避免 padding 越界）；BT.709 TV→PC 矩阵转 RGB；用 `RSSetViewports` 把输出限制在 letterbox 目标视口 `(vx, vy, vw, vh)` 画全屏三角形（这样视口外保持纯黑 clear，黑边绝对纯黑无杂色）。输出写中间纹理（`DXGI_FORMAT_R16G16B16A16_FLOAT` linear `RGBA16Float`）供 CAS；若 CAS 关闭可直接画到 backbuffer。
     - **Pass 2（CAS 轻度锐化，可开关）**：开启时按 FidelityFX CAS `noScaling=true`（MIT 实现，注释保留 MIT 许可证说明与来源链接）做 3×3 对比度自适应锐化，sharpness 默认 `0.15`（用户可在配置调，「关闭」时完全跳过此 Pass 而非传 0）；黑边区域不锐化（像素在视口外直接输出 `(0,0,0,1)` 原样黑色，边界处防 halo 可判断采样是否在视口内或输出处与黑边 mask 混合，保证黑边测量均值 ≤1）。输入是线性 RGBA16Float 符合 CAS 线性输入要求——CAS 输出后若目标是线性转非线性需明确（**最稳简单做法**：Pass 1 用 `RGBA16Float` 存**非线性 R'G'B' 值**（显示编码后的 0..1 值），Pass 2 CAS 前在 shader 内将采样值平方近似转线性（或按 CAS 官方建议对非线性输入做近似 gamma 处理）算完再还原，或者干脆 Pass 1 输出非线性值直接上屏 + 只对 Y 亮度做轻锐化——**避免被 CAS 色彩空间折腾出偏色/黑白场偏差：首版默认采用「Mitchell Pass 直接输出到非 sRGB backbuffer」保证黑白场与色彩 100% 准确，CAS Pass 做成默认关、开启时可对比测试的可选开关**！**主代理拍板：首版默认 Mitchell 直出 backbuffer（颜色几何最稳最可控），CAS 实现为可选开关 `--cas` / UI「额外锐化」开关，用截图对比确认无副作用后再考虑默认开启**。这样守住「色彩不发灰、黑白位准」的底线！）。
   - Present 默认 `Present(1, 0)`；可选 `--tearing` 或 UI 开关切 `Present(0, DXGI_PRESENT_ALLOW_TEARING)`（若开了 tearing 需在 swapchain flags 加 `ALLOW_TEARING` 并在 resize 时保持）。
   - 渲染循环：latest-frame-wins——每次 waitable event 触发或新解码帧到达信号触发，只取当前「最新未显示帧」画一次，画完把旧未显示帧释放掉，绝不按队列顺序补画。
4. **Backbuffer 自截图（验收神器）**：
   - 收到 TCP `SNAPSHOT` 命令或 `--snapshot-after` 到期，在 `Present` **之前**把当前 backbuffer 纹理 `CopyResource` 到预先创建的 `D3D11_USAGE_STAGING` + `CPU_ACCESS_READ` 普通纹理（尺寸 3840×2160，`DXGI_FORMAT_B8G8R8A8_UNORM`），`Map(D3D11_MAP_READ)` 按 `RowPitch` 逐行读出 BGRA 像素，写成标准 **32-bit BMP 文件**（54 字节 BITMAPINFOHEADER 头 + BGRA 像素，注意 BMP 底向上存储把行序翻转或写负高度 top-down，用 `biHeight = -H` 顶向下最直观）到 `<data>/snap_<unixms>.bmp`，通过 TCP 回 `SNAPSHOT_DONE {path}`。Mac 端 `scp` 拉回来 `sips -s format png` 转 PNG 后用 Read 看图。

## 7. Mac → Mac 接收端与收发一体 App

- **同一 `LanCast.app` 内实现发送与接收两种角色**，主界面顶部胶囊分段控件切换「投出屏幕」/「接收投屏」，**默认角色互斥**（切到接收监听时停止本机发送推流，切到发送时停止本机对外接收全屏窗口），防止两台 Mac 互投无限套娃。内置显式 `--loopback` 自测模式才同进程并起本地发送管线与本地接收管线。
- **Mac 接收端监听与协议复用**：与 Windows 接收端说同一套 TCP 控制（握手、X25519/HKDF、PIN 配对、`ACCEPT`、心跳、SNAPSHOT）与 UDP 媒体（40B 头 + RS-FEC + NACK + 6ms 帧截止窗 + NEED_IDR 状态机）！这样发送端代码 100% 复用，网络层逻辑可抽成跨平台 C 或纯 Swift `NetCore`（Mac 收发共用同一套 `FECCodec.swift` / `PacketAssembler.swift` / `StreamSender.swift`）。
- **Mac 硬解管线（`VideoToolboxDecoder`）**：
  - 输入完整 Annex B 帧：扫 `00 00 01`（兼容 4 字节 start code 转成统一 3 字节再切）分出各 NAL；
  - 参数集缓存 `[Int: Data]`（HEVC type 32=VPS、33=SPS、34=PPS；H.264 type 7=SPS、8=PPS），key 用 `type`；若参数集 NAL 字节与缓存不同则更新并标 `formatDirty`（**只在参数集内容变化时重建 session**）；参数集 NAL 不进解码 payload，payload 只含 VCL 与 SEI（type 非参数集的类型）；
  - 建 `CMVideoFormatDescription`（HEVC 调 `CMVideoFormatDescriptionCreateFromHEVCParameterSets` **7 参版含 `extensions: nil`**，`parameterSetCount: 3`，`nalUnitHeaderLength: 4`；H.264 6 参版 `count: 2`；数组指针必须用存活的 `[NSData]` 的 `bytes` 指针构建并 `withUnsafeBufferPointer` 保证调用期有效）；
  - 组 AVCC block buffer（每个 payload NAL 前加 4 字节大端长度，用 `CMBlockBufferCreateWithMemoryBlock` 分配非自有或自有 `malloc` 内存由 CF 释放回调释放——用 `CMBlockBufferCreateWithMemoryBlock` 传 `kCFAllocatorDefault` 分配的内存并给 `kCFAllocatorMalloc` 让 CoreMedia 释放最稳妥）+ `CMSampleBufferCreate`（`numSamples: 1`）；
  - `VTDecompressionSessionCreate`：`decoderSpecification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]`，`imageBufferAttributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true]`，session 属性 `RealTime = true`（`MaximizePowerEfficiency` 保持 false）。用 `VTDecompressionSessionDecodeFrame(session, sampleBuffer:flags:infoFlagsOut:outputHandler:)` 带 `flags: [._EnableAsynchronousDecompression]`（**不要加 `.EnableTemporalProcessing` / `._1xRealTimePlayback`**）。
  - 解码报错（返回非 noErr 或 outputHandler status != 0）：丢弃后续非 IDR 帧直到关键帧，`VTDecompressionSessionInvalidate` 旧 session 并用当前参数集缓存重建新 session，发 `IDR_REQ`。
- **默认渲染层 `AVSampleBufferDisplayLayer`**（`DisplayLayerView: NSView`）：
  - layer-hosted：先 `self.layer = displayLayer` 再 `self.wantsLayer = true`；`videoGravity = .resizeAspect`（自动等比留黑边，**黑边色由 `displayLayer.backgroundColor = NSColor.black.cgColor` 决定，纯黑不透明**）；`isOpaque = true`；`contentsScale = window.backingScaleFactor` 并在 `viewDidChangeBackingProperties` / `setFrameSize` 时同步更新。
  - 解码 outputHandler 回调里：对 `pb` 调 `CVBufferRemoveAttachment(pb, kCVImageBufferPixelAspectRatioKey)`，设 `kCVImageBufferCGColorSpaceKey = kCGColorSpaceITUR_709`（`.shouldPropagate`），用 `CMSampleBufferCreateReadyWithImageBuffer` 包装（PTS = `CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())`，duration/decodeTimeStamp = `.invalid`），attachments 设 `kCMSampleAttachmentKey_DisplayImmediately = true`；`layer.controlTimebase` **保持 nil**（绝不建 rate=1 时基）；调 `displayLayer.sampleBufferRenderer`：先检查 `renderer.requiresFlushToResumeDecoding || renderer.status == .failed` → `renderer.flush()` 并跳过本帧等下一 IDR；`renderer.isReadyForMoreMediaData` 为 false 时直接丢当前非关键帧防积压；否则 `renderer.enqueueSampleBuffer(sb)`。
  - 非 16 倍数高度（如本机 2214）：检查解码输出 `CVPixelBuffer` 的 CleanAperture / `CVPixelBufferGetHeight`（若解码输出高度是 padded 2224，设置 CleanAperture 或按有效高度调整 destination rect / `AVSampleBufferDisplayLayer` 的 `clean aperture` attachment `kCVImageBufferCleanApertureKey` 或直接设 `kCMFormatDescriptionExtension...`——在真机 loopback 自测截图里实测右/下边缘无绿灰杂线！若 `AVSampleBufferDisplayLayer` 直接显示 padded 行导致底部杂边，则改用 Metal 路径按有效 srcW/srcH 采样——两条渲染路径都做上正好互为保底）。
- **P1 Metal 渲染器（`MetalRendererView`）**：`MTKView`（`isPaused=true`、`enableSetNeedsDisplay=false`、`colorPixelFormat=.bgra8Unorm`、`framebufferOnly=true`、`drawableSize=convertToBacking(bounds)`），`view.displayLink` 驱动 draw：原子取最新 `CVPixelBuffer`，`CVMetalTextureCacheCreateTextureFromImage` 取 plane0 `.r8Unorm` / plane1 `.rg8Unorm` Metal 纹理，fragment shader 按 letterbox viewport 用 Mitchell + BT.709 转换上屏，command buffer `addCompletedHandler` 里释放 CVMetalTexture 引用，空闲定期 `CVMetalTextureCacheFlush`。UI 设置中提供「Mac 接收渲染方式：自动（推荐）/ 原生层极速 / Metal 高清缩放」选项（`--renderer layer|metal` 参数也能指定）。
- **全屏、多屏与 HUD**：
  - 接收端设置页可选「接收显示在哪块屏幕」（枚举 `NSScreen.screens` 显示名称与分辨率）。收到合法 `START` 且配置自动全屏后，在该 `NSScreen` 上用 `setFrame(screen.frame, display: true)` 打开 borderless 全屏窗口（`styleMask = [.borderless]`，`level = .normal` 或 `.screenSaver`? 用 `.normal` + `orderFrontRegardless` 或 `toggleFullScreen` 均可，选一种实测稳定、Esc 可退的：推荐 `NSWindow` `styleMask` 支持全屏 `[.titled, .resizable, .fullSizeContentView]` 隐藏 titlebar 用 `toggleFullScreen`，或者直接 borderless `setFrame(screen.frame)` + `collectionBehavior` `.fullScreenAuxiliary` 免 Space 切换动画秒进全屏——选 borderless 指定屏 `setFrame` 最直观且多屏位置确定，不进 Space 无动画延迟）。
  - 快捷键：`Esc` 在接收窗口处于全屏时退出到窗口态 / 呼出 HUD 确认（**不要裸 Esc 直接断开连接**）；`Ctrl+Opt+Esc`（或 HUD 断开按钮）断开本次投屏并回监听页；`Cmd+Q` 退出 App。
  - 鼠标静止 3s：`NSCursor.setHiddenUntilMouseMoves(true)` 隐藏光标、淡出 HUD；鼠标移动：光标恢复，显示悬浮 HUD 小胶囊（`.borderless` `.nonactivatingPanel` `.floating` + `collectionBehavior` `[.canJoinAllSpaces, .fullScreenAuxiliary]` 置顶于全屏接收窗口之上，`.regular` 玻璃胶囊内含 FPS / 码率 / 解码 ms / 当前视口分辨率与缩放比文本 + `.clear.interactive()`「退出全屏/窗口」和「断开」小按钮）。3s 无操作自动隐藏 HUD（HUD 隐藏时避免留在截图里影响像素验收——提供 `--hide-hud` 或测试时确保截图前鼠标静止 >3.2s 并断言 `hudVisible=false`）。
  - 接收窗口背景纯黑 `isOpaque = true, backgroundColor = .black`，**不用玻璃透底**。

## 8. macOS Liquid Glass 主窗口 UI 规格（严格按今天 OneSwitch / `macos-liquid-glass-ui` skill）

**动手前必须先完整阅读** `~/.claude/skills/macos-liquid-glass-ui/SKILL.md`，并参考今天的实现：
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/DesignSystem.swift`（`Theme`、`Squircle`、`GlassSurface`、`VisualEffectView`、`PressScaleStyle` 等直接搬运适配）
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/PanelRootView.swift`（`.glassEffect` 挂在 ZStack 自身的正确结构）
- `~/Documents/GitHub/OneSwitch/OneSwitch/UI/SwitchCell.swift`、`ToastView.swift`
- `~/Documents/GitHub/OneSwitch/OneSwitch/App/PanelController.swift`（`ClearWindowBackground`、`NSAppearance` 锁定）

**窗口与玻璃底板**：
- 主窗口 `NSWindow`：`styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]`，`titleVisibility = .hidden`、`titlebarAppearsTransparent = true`、`isOpaque = false`、`backgroundColor = .clear`，默认尺寸 `760×540`（`minSize` 680×480），可拖动（拖动区设在顶部标题栏空白处或 `isMovableByWindowBackground = true`——注意 `isMovableByWindowBackground` 会干扰文本框选择？设 `true` 并给输入框正常处理，或留顶部拖动区，保证窗口能移动）。强制 `window.appearance = NSAppearance(named: .darkAqua)`（切雾面浅色主题时用 `.aqua`）。
- macOS 26+ 根视图 `GlassEffectContainer(spacing: 16)` 包一个 `ZStack`：`Squircle(radius: 28).fill(theme.panelGradient)`（渐变作为 ZStack 内部内容层）+ 主内容 + 底部 Toast（`.zIndex` 置顶），**在这个 ZStack 容器自身上** `.glassEffect(.regular, in: Squircle(radius: 28))` + `.glassEffectID("slab", in: ns)` + `.clipShape(Squircle(radius: 28))` + `.overlay` 细边高光 + `.shadow(color: theme.panelShadow, radius: 30, y: 14)`，底部挂 `ClearWindowBackground()` 确保 window 与 frameView layer 背景都是 clear。
- macOS 15~25 降级：`VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)` + 同一 `panelGradient` + 42/28 圆角 clipShape（用同一 `Squircle` 半径参数）。
- 配色与控件：
  - 默认 Dark Tinted（`tintStrength` 默认 0.75，提供 Dark Clear / Light Tinted 外观切换可选放设置菜单）：Dark Tinted 顶 `rgb(0.33,0.225,0.13)` α `lerp(0.44,0.72,t)` → 底 `rgb(0.085,0.06,0.04)` α `min(0.86,a+0.08)`；暖琥珀强调色 dark `#FFB04D` / light `#C2660F`；文字白 `0.96 / 0.60 / 0.38`（浅主题深字 `rgb(0.11,0.095,0.08)`）。
  - **字体严格只准 4 档**：`25 Bold`（主标题/大数字配对码）、`21 Bold`（页面/区块标题）、`13.5 Semibold`（主按钮/选项/行标题）、`11.5 Medium`（副标题/状态/说明/统计数字）！禁用其他字号。图标用面性优先 SF Symbols（`.symbolRenderingMode(.monochrome)`），不要彩虹色图标，开启/选中态用琥珀色，普通态主文字 0.78 透明度。
  - 按钮与胶囊控件统一 `GlassSurface`（macOS 26+ 内部 `.glassEffect(.clear.interactive(), in: Capsule(style: .continuous))` 或圆角 16 同心圆角；15~25 降级 `.ultraThinMaterial` + 细描边）；按压 `scale 0.975`（圆按钮 0.92）配 `.spring(response: 0.24, dampingFraction: 0.72)`，尊重 `accessibilityReduceMotion`。
  - **严禁 Bento 卡片**：不要给每个设置项套独立半透明圆角矩形卡片背景！选项行平时完全透明，仅 hover 显示圆角 16 的 `theme.hover`（`white.opacity(0.07)` / 浅色 `black.opacity(0.055)`）底色。分组靠 8 / 18 / 30pt 留白与对齐。
  - **玻璃不套玻璃**：Toast 用实色 `rgb(0.10,0.085,0.07).opacity(0.93)`（浅色米白实色），不要在玻璃上再叠半透玻璃卡片。

**主窗口内容布局（760×540）**：
- 顶部 Header（高 ~56pt，内边距水平 28pt，左起留出红绿灯空间约 72pt 避免标题压住红灯按钮！）：
  - 左：标题 `LanCast`（`25 Bold`）+ 右侧状态小点/文字（`11.5 Medium`，如「未连接」/「投屏中」）。
  - 右：角色切换胶囊 segmented 控件（「投出屏幕」 | 「接收投屏」），用 `.clear.interactive()` 玻璃胶囊底板，选中项琥珀色填充淡底或实心琥珀胶囊+深字，带 `glassEffectID` 平滑滑移。
- **投出屏幕页**（留白分组，无卡片框）：
  1. **目标设备分组**（间距 8/18）：
     - 设备列表（`ScrollView` 限高 ~120pt）：每行 `height 44`：显示器/电脑图标（SF Symbol `display` / `laptopcomputer`）+ 名称（`13.5 Semibold`）+ 副标题 IP 与角色/在线状态（`11.5 Medium` 次级色），右侧选中标记（琥珀色 `checkmark.circle.fill`）。行整行可点（`.contentShape(Rectangle())`），无嵌套 Button。
     - 手动 IP 行：`TextField`（Capsule 玻璃样式或极淡底圆角输入框，占位 `输入接收端 IP，如 192.168.2.106`）+ 「直连」玻璃胶囊按钮。默认预填最近成功 IP，若无记录预填 `192.168.2.106`（用户常用 Windows 机器），旁边小字提示「广播找不到设备时可手动直连」。
  2. **画质与采集分组**（独立区块上方间距 26~30）：
     - 画质档位 segmented 胶囊（「清晰 100M」「均衡 60M」「省流 35M」，默认均衡）+ 编码格式选择（「自动(HEVC优先)」「HEVC」「H.264」菜单或胶囊）。
     - 采集源行：显示器选择（Picker 菜单 `原生内建屏 (3420×2214)` 等）+ 「系统选择器选屏」小玻璃按钮（触发 `SCContentSharingPicker`）。
  3. **底部操作与状态栏**（贴底留白）：
     - 主按钮 `.clear.interactive()` 大号胶囊（宽 ~180 高 40）：「开始投屏」（琥珀色描边/强调字或琥珀渐变底）/ 投屏中变为「停止投屏」。
     - 状态统计单行（`11.5 Medium` 次级色）：实时显示 `60 FPS · 61.2 Mbps · 编码 6.3ms · RTT 5.1ms · 管线延迟 P50 28ms` 或空闲时提示「选择设备后开始投屏」。权限未授予时显示醒目的琥珀色提示 + 「去授权屏幕录制」玻璃按钮（跳系统设置对应面板）。
- **接收投屏页**：
  - 状态标题 `21 Bold`（「正在等待投屏」/「正在接收来自 XXX 的画面」）+ 本机 IP 列表（方便对方手输，点击复制弹 Toast「已复制 IP」）。
  - 目标显示器 Picker（接收全屏落在哪块屏）+ 开关行：「允许已配对设备自动连接」（Toggle，胶囊轨道 42×25 琥珀填充、旋钮 21×21 `GlassSurface(Circle(), interactive: true)`）。
  - 按钮行：「立即进入全屏等待」/「停止接收」玻璃胶囊按钮。
  - 配对码展示：当有待确认配对请求时，在主区以 `25 Bold` 等宽大数字展示 6 位配对码（如 `4 8 2 9 1 6`）与来自哪台设备（`13.5 Semibold`），下方「拒绝」「同意并投屏」两个 `.clear.interactive()` 玻璃按钮（「同意」琥珀强调色），倒计时 `11.5 Medium` 显示剩余秒数（120s）。未配对但收到请求时在 Mac 本地显示确认，不偷偷弹 macOS 原生灰色 alert 破坏玻璃风格——**全部在玻璃窗口内嵌 UI 呈现**。
- **外观/高级设置入口**：右上角齿轮 SF Symbol 小圆玻璃按钮，点开在**同一块玻璃内**切换路由（`glassEffectID` Morph，或简洁切换视图状态），包含：外观（墨镜 Dark Tinted / Dark Clear / 雾面 Light）、缩放与锐化偏好（缩放核固定 Mitchell 说明文案、额外 CAS 锐化开关默认关、Windows 接收端 tearing 开关默认关）、解码器偏好（自动 / MF / FFmpeg）。设置项不用单独开第二个丑窗口（保持同一块玻璃体验）。

**UI 自动化自检参数（方便无头截图验收）**：
支持启动参数：
- `--preview-state sender|receiver|pairing|settings`（无需权限直接展示对应界面假数据态，如设备列表含两台演示设备 + 本机 `win-ai` 风格数据、配对页显示演示 6 位码）
- `--tone dark|light`、`--style tinted|clear`
- `--no-auto-close`
- 可选 `--window-only <pngPath>`：启动延迟 ~0.8s 后对自身窗口用 `SCScreenshotManager.captureImage`（macOS 14+，按窗口 filter 截取，或截取屏幕矩形窗口区域）存 PNG 并退出。配合外部 `screencapture -x` + `sips` 裁剪兜底（`CGWindowListCopyWindowInfo` 找 `kCGWindowOwnerName == "LanCast"` 且 layer=0 的窗口 bounds，注意点×scale 像素换算）。

## 9. Milestone 0：先跑真机微基准再锁默认解码后端（必做，≤1 小时）

在正式铺开全部解码细节前，先写最小基准探针并在真机实测，结果写进 **`docs/BENCHMARK.md`**（贴真实命令与输出数字，不编）：

1. **本机 herdr 环境屏幕录制权限实测**：在 herdr shell 里编译跑 `CGPreflightScreenCaptureAccess()` 输出 true/false。若为 false，测试 `open -na <LanCast.app> --args --self-test-capture ...` 经 LaunchServices 拉起的 TCC 归属，必要时调 `CGRequestScreenCaptureAccess()` 并在给用户的汇报/日志里明确说明需点一次允许；若 Alma 主会话 shell 有权限而 herdr 没有，可以把采集自测 runner 单独提供路径供 Alma 代跑验证。无论如何**不得因为没权限就伪造截图或跳过采集验证**。
2. **SCK → VT 实测编码基准（真实屏幕内容）**：在本机起 SCK 1:1 采集（或全屏展示高细节测试图）→ VT HEVC `PrioritizeEncodingSpeedOverQuality=true`（均衡 60Mbps QP32）连续跑 5 秒，统计实际采集 FPS、编码输出 FPS、每帧 `encodeDoneTime - capturePTS` p50/p95、平均码率、IDR 平均大小。对比 `speedPrio=false` 和 H.264 High `speedPrio=true`（用真实 SCK 采集 PTS，别用假等距 PTS 自造排队假象——见 research 08 §3 警告）。
3. **Windows 解码两条后端基准**（用第 2 步导出的真实 4K HEVC Annex B 码流和 H.264 Annex B 码流，`scp` 到 `win-ai` `%LOCALAPPDATA%\LanCast\bench\` 跑）：
   - FFmpeg `d3d11va` 管道解码 HEVC：测试几组参数（A: `-hwaccel d3d11va -hwaccel_output_format nv12`；B: 加 `-fflags +nobuffer -flags low_delay`；C: 加 `-threads 1`；D: `-vf hwdownload,format=nv12`）：
     - **Lookahead 测试**：只写第 0 帧字节到 ffmpeg stdin 然后停 300ms，检查是否已产出完整 1 帧 NV12 到 stdout；再写第 1 帧看产出。记录「不发第 N+1 帧时第 N 帧能否出来」与初始滞后帧数。
     - **吞吐与逐帧延迟**：模拟 60fps 实时速率喂 10 秒真实码流，并发读取 stdout NV12 帧，统计产出 FPS（≥58 才算达标）、CPU 占用、每帧「写入最后一字节 → 读满该帧 NV12」延迟 p50/p95（ms）。
   - 纯 Go MF H.264 MFT 解码基准：喂同规格 H.264 流，测 `ProcessInput`/`ProcessOutput` 每帧延迟 p50/p95、输出是否为 `IMFDXGIBuffer` GPU 纹理（DXVA）还是 CPU NV12、10 秒持续解码 FPS（≥58 达标）。
   - 根据实测决定 Windows `auto` 默认：`H.264 + MF` vs `HEVC + FFmpeg 管道` 哪个综合延迟更低、4K60 更稳，以及 codec 协商优先顺序。把默认顺序写成明确常量并在 README 解释原因。如果两条都达标，优先选延迟更低且画质更好的那条作默认。

## 10. 测试与端到端验收 SOP（必须真跑、留下证据、清理现场）

### A. 静态与单元测试（Mac 本地全跑）
1. `go test ./...` 与 `go test -race ./internal/...`：覆盖协议头编解码、RS-FEC 单组任意擦除恢复与跨语言向量（生成 `testdata/protocol_vectors.json`）、重组器完整即释放/超时丢帧/抗乱序、NACK 去重与节流、WAIT_IDR/NEED_IDR 状态机、AES-GCM 加解密与 nonce 唯一性（含重发同包密文逐字节相等测试）、Aspect-Fit 几何表（至少 15 种典型源比例）、BT.709 系数测试。
2. `GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./...` 和 `GOOS=windows GOARCH=amd64 go build ./...`（输出到临时目录别污染根目录）通过。
3. `xcodebuild -project mac/LanCast.xcodeproj -scheme LanCast -configuration Debug -derivedDataPath build build` 通过；XCTest 跑通（`xcodebuild test` 注意不要开多个实例或卡 UI 权限，若 XCTest 涉及 App 宿主权限可用 command-line test bundle `TEST_HOST` 配置或纯逻辑 SwiftPM 目标辅助，确保测试真实执行且打印通过数）。

### B. UI Liquid Glass 截图验收（按 skill §7 十条纪律逐条看）
1. 每次重拍前 `pkill -x LanCast || true`（只杀我们自己的 LanCast，别杀别的！）。
2. 用 `--preview-state sender`、`receiver`、`pairing`、`settings` 及 `--tone dark` / `--tone light` 分别启动 `.app`（`open -na ... --args ...`），用 `screencapture -x` 全屏截图后按窗口 rect（点×backingScale 转像素）用 `sips -c <H> <W> --cropOffset <Y> <X>` 裁出窗口区域。
3. 用 **Read 工具亲眼看每张图**：
   - 所有标题、按钮、输入框都在玻璃轮廓之内（尤其左上角不被圆角裁切，红绿灯按钮不压标题文字）；
   - 主文字清晰锐利**无发虚/重影**（发虚先查 `.glassEffect` 是否误放在兄弟背景 Shape 上）；
   - 没有玻璃套玻璃卡片框、没有彩虹色图标、字号不超过 4 档、琥珀色单一强调；
   - 切系统浅色外观下深色墨镜面板仍保持深色且白字清晰（测试完恢复用户原系统外观，**不要留下改动**！可用 `defaults read NSGlobalDomain AppleInterfaceStyle` 记录并在测试脚本里恢复原状，或代码强制 `window.appearance` 本就不随系统变，再用截图验证这一点）；
   - 无残留 tooltip / hover 态入镜。

### C. Mac → Windows（`win-ai`）真机端到端验收（SSH 自动跑，测试完不留孤儿进程）
1. **前置保护断言**：测试前 SSH 记录 `Get-Service LanInputService` 状态必须为 `Running`，记下它的 PID；测试结束后再次断言服务仍 `Running` 且没被重启（PID 不变）。绝不碰 `C:\Program Files\LanInput`、`C:\ProgramData\LanInput`、端口 `42051/5353`。
2. **部署**：在 Mac 交叉编译 `receiver.exe`，`scp` 到远端临时名 `%LOCALAPPDATA%\LanCast\receiver_new.exe`，远端核对 SHA256 后若已有旧进程仅按**精确 Path** 停我们自己的 receiver，再 rename 成 `%LOCALAPPDATA%\LanCast\receiver.exe`（放 `%LOCALAPPDATA%` 下已实测 Session 1 计划任务有权限执行；日志与 stats 放同目录 `data\`）。
3. **防火墙**：以 `LanCast-` 为前缀创建仅限 `Private,Domain` profile、`RemoteAddress 192.168.2.0/24`（或 `LocalSubnet`）的入站规则：TCP 47800、UDP 47801、UDP 47802（用 `New-NetFirewallRule` 前先 `Get-NetFirewallRule -DisplayName "LanCast-*"` 检查是否已存在，存在则复用，避免重复叠加）。保留这三条正式规则并在 README 写明删除命令（方便用户后续直接用 App）。
4. **Session 1 拉起**（用 research 04 §6 / research 08 §2 实测通过的 PowerShell cmdlet 参数分离配方）：注册临时任务 `LanCast-Receiver`（Principal `UserId 'Menma', LogonType Interactive, RunLevel Limited`）→ `Start-ScheduledTask` → 断言 `Get-Process receiver | Where-Object {$_.Path -eq $exe}` 的 `SessionId == 1`，并且接收端 `stats.json` 自检里 `sessionId == 1`、`clientW == 3840`、`clientH == 2160`、`dpiForWindow == 168`。
   - **防多实例**：启动前先确保没有上一个测试残留的 receiver 进程（只杀 Path 等于我们部署路径的进程），否则端口占用或叠窗会干扰测试。测试结束后务必：发送端停止推流 → `Stop-ScheduledTask`（或 TCP 发 `GOODBYE`/停止命令让 receiver 自己优雅退出）→ 检查并停止 Path 匹配本项目的残留 receiver PID → `Unregister-ScheduledTask -TaskName 'LanCast-Receiver' -Confirm:$false` → 断言 `win-ai` 屏幕上已无我们拉起的全屏窗口在跑（`Get-Process` 确认无残留 receiver）。
5. **Mac → Win 推流测试（至少连续 25 秒）**：
   - Mac 发送端用测试画面窗口（内置清晰度测试图案页，依次展示几何/色度/文字/灰阶页或单窗口采集该测试窗口）向 `192.168.2.106` 推流（若首次 TCC 需用户点一次允许，先尝试 `open -na` 触发并用系统已授权状态跑通；如卡 TCC 必须向用户报告并给出一次性授权步骤）。
   - Mac 每 2 秒通过 SSH 拉取一次 `stats.json` 汇总写入 `docs/verification/win_e2e_stats.json`，断言：20 秒稳态段 `decodeFps` 平均 **≥ 55**（报告真实均值与最小值）、`clientW/clientH == 3840/2160`、`dpiForWindow == 168`、无进程重启。
   - 触发 `SNAPSHOT` 命令（TCP 控制发送），把远端生成的 backbuffer BMP `scp` 拉回 Mac `build/verify/snap_win.bmp`，`sips -s format png` 转 `snap_win.png`。
   - **Claude 用 Read 工具亲眼看 `snap_win.png`**（读 4K PNG 视觉确认：画面内容确实是 Mac 的测试画面而不是黑屏/桌面其他内容；没有拉伸变形；文字清晰；黑边位置对称且纯黑；颜色红白蓝不偏）。同时跑 `scripts/verify-win-e2e.py`（Python + Pillow 或纯 Python PNG/BMP 解码——用 BMP 最方便，纯 Python `struct` 就能解析 32 位 BMP 像素，不依赖 Pillow 是否安装！）做像素量化断言（§6 清晰度验收表：黑边 RGB 均值 ≤1/最大 ≤3、黑白位、色块几何宽高比误差 <0.5%、200×200 方块像素尺寸、左右黑边对称差 ≤2px）。
6. **管线延迟测量**：握手/心跳时钟同步后，统计最近窗口内帧的 `capturePtsUs` 到接收端 `decodeDone/present` 的延迟估算 P50/P95 写进 `stats.json` 和报告，明确标注这是软件管线口径；G2G 光延迟在 README 提供手机 240fps 慢动作拍摄 `--latency-clock` 毫秒计时器的标准自测步骤。

### D. Mac → Mac 链路验收（本机 loopback 真跑全链路 + 双实例对等协议）
1. 在 Mac 上通过 `127.0.0.1` 跑完整 TCP 握手 + PIN 配对 + UDP 媒体推流：
   - 发送端采集一个**专用的「延迟时钟 + 清晰度测试」窗口**（`SCContentFilter(desktopIndependentWindow: testWindow)`，避免全屏采集把接收窗口自己也录进去造成套娃）；
   - 网络层强制走真实 1332B 分片 + FEC + 加密 + 重组路径（即使 `127.0.0.1` MTU 16384 也不合并大包！）；
   - 接收端用 `VTDecompressionSession` 硬解并显示在接收窗口（`AVSampleBufferDisplayLayer` 路径必测；Metal 路径若实现也截图验证）。
2. 跑两组测试：
   - 无损基线 10 秒：断言接收 FPS ≥55、解码器硬解（`UsingHardwareAcceleratedVideoDecoder == true`）、解码输出尺寸正确，抓取解码帧/接收窗口截图用 Read 检查文字清晰、无拉伸、色彩正常。
   - 模拟丢包 0.3%（`--simulate-loss 0.003`）15 秒：断言 FEC/NACK 在工作（`fecRecovered` 或 `retxCount` >0），丢参考时能触发 `IDR_REQ` 恢复（`idrRequests` 合理不过载，画面恢复后继续解码出完整帧，无持续卡死绿屏），结束后能继续稳定出帧。
3. 测试结束后清理所有测试进程（`pkill -x LanCast` 仅限测试实例），恢复系统外观与临时窗口。

### E. 文档与交付收尾
- 写 `README.md`（中文，简洁实用）：功能与架构图（ASCII）、Mac App 构建与运行、屏幕录制与本地网络权限说明（TCC 与 SCContentSharingPicker 区别）、Windows 接收端部署/防火墙/命令行参数说明（含手动启动与一键脚本）、Mac→Win 与 Mac→Mac 使用方法与快捷键（Esc、`Ctrl+Opt+Esc` 等）、UI 界面截图（把验收拍的漂亮截图存到 `docs/screenshots/` 并在 README 引用！用真实截图，不造假图）、延迟与清晰度实测数据表（引用 `docs/BENCHMARK.md`）、如何用手机慢动作测 G2G、故障排查（发现不了设备时手输 IP、颜色发灰检查项、防火墙端口）、已知边界（无音频、首版 60fps、无键鼠回传等）。
- 提供一键脚本 `scripts/deploy-win.sh`（安全部署 Windows 端并在物理桌面启动接收监听，不干扰 LanInput）与 `scripts/stop-win.sh`（只停止 LanCast receiver 并清理对应计划任务），用户拿到 Mac 后运行脚本即可把接收器装到 `win-ai`。
- 本地 git：`git init -b main`（若尚未初始化），按里程碑做清晰的本地 commit（不 push、不建远程 GitHub 仓库、不动任何其他仓库分支）。`.gitignore` 忽略 `build/`、`DerivedData/`、`*.xcuserstate`、临时日志/大码流抓包文件等。`docs/screenshots/` 里的验收截图保留并可提交，`build/verify` 临时大图不入库。
- 收尾时复核**工作区没有残留脚手架垃圾文件**，`win-ai` 上无测试残留进程/临时文件（正式安装的 `C:\Users\Menma\AppData\Local\LanCast\` 和防火墙规则可保留并在汇报中说明，或如你测试完默认停掉进程只留已安装文件和脚本），`LanInputService` 全程未受影响。

## 11. 安全与合规红线（必须遵守）
1. 所有原创代码采用 **MIT License**；**严禁复制粘贴 GPL-3.0 代码**（`moonlight-common-c`、`moonlight-qt`、`Sunshine` 都是 GPL-3.0）——可以参考它们理解算法原理（如 chroma siting 偏移概念、AMD 纹理拷贝策略、CAS 算法按 MIT 实现并附许可证声明），但自己独立编写实现。FidelityFX CAS 本身是 MIT，若引用其原始头文件/代码片段必须保留其 MIT 版权头注释；Go 标准库 BSD 许可证无需额外文件。
2. 绝不输出或打印用户凭据、私钥明文、SSH 私钥内容到日志或聊天。
3. 绝不修改 `win-ai` 的显示分辨率、刷新率、DPI 缩放比例或系统电源/防火墙全局策略（只加 `LanCast-*` 特定端口 Private+子网规则）。
4. 测试脚本里的进程清理一律按精确可执行文件路径或我们自己的进程句柄匹配（`Path -eq ...`），**禁止粗暴 `taskkill /IM` 杀通用名**（如 `cmd.exe`、`powershell.exe`、`ffmpeg.exe` 全局乱杀——只杀自己 spawn 出来的 PID 或精确路径的 `receiver.exe`）。

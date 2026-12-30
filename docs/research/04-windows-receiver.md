# Windows 端接收、硬件解码、低延迟全屏渲染与构建部署调研

## 1. 环境实测与路线现实

`win-ai` 实测：
- 交互会话：`Menma` 在 `console`、**Session ID = 1、Active**；Session 0 为 `services`。SSH 直接启动的进程在 **Session 0**，物理屏看不到窗口！
- **Rust 工具链未安装**：`rustup toolchain list` = `no installed toolchains`（`cargo.exe`/`rustc.exe` 只是 rustup shim，运行报错）。
- **无 MSVC/C++ 工具链**：无 `vswhere.exe`，`Program Files` 下未搜到 `cl.exe`/`link.exe`，PATH 无 `cl/link/cmake/ninja`。
- 现有语言/媒体工具：Go（`go.exe`，`go1.22.1`）；FFmpeg `ffmpeg version 6.1.1-full_build-www.gyan.dev`（**static** 静态编译，机器上没有 `avcodec-*.dll` 共享库），`-hwaccels` 含 `dxva2, qsv, d3d11va, opencl, vulkan`，`-decoders` 中现代用法是 `hevc`/`h264` + `-hwaccel d3d11va`（没有独立 `hevc_d3d11va` 解码器名）；`libmpv` 未安装；有 `vlc.exe`。
- **HEVC 系统解码器（Media Foundation MFT）**：
  - 主代理复核（用系统自带 `csc.exe` 编译探针调 `MFTEnumEx`）确认：对 Menma 用户，`MFT_CATEGORY_VIDEO_DECODER` 下 `MFVideoFormat_HEVC`→`NV12` 枚举 `flags=0`（全部）和 `flags=4`（hardware）均 **`count=0`**（`hr=0`）；`MFVideoFormat_H264`→`NV12` 枚举 `flags=0` 为 **`count=1`**，但 `flags=4`（`MFT_ENUM_FLAG_HARDWARE`）为 **`count=0`**（说明找到的是微软注册的非 HARDWARE 标记 MFT，内部可走 DXVA 或软解）。
  - `Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.HEVCVideoExtension_8wekyb3d8bbwe` 在 SSH 会话下实测**失败 `0x80070005` 拒绝访问**（机器上那份包只注册给了 `WsiAccount`）。
  - 但是！**GPU 本身的 HEVC 硬解能力完全正常**：FFmpeg `-hwaccel d3d11va -hwaccel_output_format d3d11` 解 M3 编码的 HEVC Main 4K/60Mbps 实测输出 `d3d11(tv)` 硬解成功、吞吐 **176 fps**（rtime 1.37s 解 240 帧，CPU utime 仅 0.11s）。
- CPU：**AMD Ryzen 5 5600X（6 核 12 线程，Zen3 支持 AES-NI）**。软解 4K60 HEVC 4:2:0 约 154~188 fps 但吃 CPU；H.264 4K 软解更轻松。
- 网络配置：当前 WLAN `NetworkCategory` 为 **Private**。
- 显示器：物理屏 `AOC2710`（4K）+ 已安装但未输出画面的虚拟显示适配器（MuMu、GameViewer）。**在 SSH Session 0 里 `[Screen]::AllScreens` 只能看到 `WinDisc (0,0,1024,768)`**——屏幕坐标必须在 Session 1 GUI 进程里用 Win32 `EnumDisplayMonitors` 枚举（主代理 Session 1 探针实测确认：Session 1 下只有 1 块活动显示器，`rcMonitor=(0,0,3840,2160)`，见 `08-extra-hardware-verification.md`）。

## 2. 路线决策背景（结合 `DESIGN.md` 最终选型）

- 从 Mac 交叉编译 **纯 Go（`CGO_ENABLED=0`）** 是零系统改动、秒级出单文件 exe 的唯一现成路径（`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build`）。
- 若在 `win-ai` 上编译 Rust/C++，必须先装多 GB 的 Rust toolchain + VS Build Tools（用户未授权这种重型安装，不做）。
- 纯 Go 手写 COM 注意点：
  - `go-ole` 面向 IDispatch 自动化不适合 D3D11/MFT；`kirides/go-d3d`（约 44 stars）只覆盖部分 vtable 可借鉴不可直接用。
  - 不要纯 Go `LoadLibrary` 调 FFmpeg `avcodec` DLL：`AVCodecContext` 结构体字段偏移随版本变、`get_format` C 回调在无 cgo 下极脆弱，排除。
  - 纯 Go 直接调底层 `ID3D11VideoDecoder` 手写 `DXVA_PicParams_HEVC` 需自解析 SPS/slice header，复杂度高，作为远期可选而非首版依赖。
  - **WebView2/WebCodecs**：多一层合成调度、HEVC 支持依赖系统链路（Menma 下 MF HEVC 为 0），不作主路线。
  - 因此 Windows 端主路线定为：**纯 Go 单进程（网络/FEC/NACK/重排 + 解码调度 + D3D11 窗口渲染）**，解码层抽象接口支持：
    1. **MF MFT 后端（首选 H.264，兼容有 HEVC MFT 的环境）**：纯 Go COM vtable 调 `IMFTransform`；
    2. **FFmpeg `d3d11va` 子进程管道后端（HEVC 在 `win-ai` 无 MF HEVC MFT 时的现实解，复用机器已有 `ffmpeg.exe`）**：硬解由 FFmpeg 调 D3D11VA 在 GPU 完成，NV12 经管道给 Go 上传 D3D11 纹理。管道吞吐/逐帧延迟/裸流 lookahead 必须在 Milestone 0 实测（`DESIGN.md` 给了完整基准方案）。

## 3. 硬解输出与零拷贝/低拷贝路径

### MF MFT（纯 Go COM）
1. 枚举/激活：用 `MFTEnumEx(MFT_CATEGORY_VIDEO_DECODER, flags=0, input=H264/HEVC, output=NV12, ...)` 拿 `IMFActivate` → `ActivateObject(IID_IMFTransform)`（或直接 `CoCreateInstance` 已知 CLSID，优先枚举法兼容性最好）。若 MFT 是异步硬件 MFT，需设置 `MF_TRANSFORM_ASYNC_UNLOCK` attribute 或 `ProcessMessage` 处理事件模型；用轮询 `ProcessInput`/`ProcessOutput` 最稳，同步 MFT 无需回调。
2. 属性与 D3D11：`GetAttributes()` 读 `MF_SA_D3D11_AWARE`（只读，不要自己 Set）；`MFCreateDXGIDeviceManager` 创建 `IMFDXGIDeviceManager`（C 导出函数在 `mfplat.dll`）；**顺序**：先 `SetInputType` → 发 `ProcessMessage(MFT_MESSAGE_SET_D3D_MANAGER, ULONG_PTR(manager), 0)` → `SetOutputType` 为 `MFVideoFormat_NV12`；渲染用 `ID3D11Device` QI `ID3D10Multithread` → `SetMultithreadProtected(true)`。`ICodecAPI::SetValue` 开 `CODECAPI_AVLowLatencyMode = TRUE`（注意 `PROPVARIANT` x64 布局：vt 在 offset 0，值 union 在 offset 8，`VT_BOOL` 时 `VARIANT_BOOL` 在 offset 8）。处理 `MF_E_TRANSFORM_STREAM_CHANGE` 重新枚举 `GetOutputAvailableType` 并 `SetOutputType`。
3. **输入封装（微软文档明确）**：`MFVideoFormat_H264` / `MFVideoFormat_HEVC` 接收 **Annex B（带 `00 00 01`/`00 00 00 01` start code、参数集内联）**，一帧（access unit）一个 sample！这是相对 FFmpeg 裸流管道的一大优势：**不依赖下一帧到达就能立即吐出当前帧**。
4. **内存所有权大坑（纯 Go 专属）**：不要用 `MFCreateMediaBufferWrapper` 包 Go 堆上的 `[]byte` 交给可能异步持有 sample 的 MFT（GC/生命周期风险）。最干净做法：调 **`MFCreateMemoryBuffer(size)`** 让 MF 分配 native buffer → `IMFMediaBuffer::Lock` 拿指针 → `copy` 写入 Go 切片 → `Unlock` → `SetCurrentLength(len)` → `IMFSample::AddBuffer` → `SetSampleTime`（单位 **100ns = HNS**）→ `ProcessInput(0, sample, 0)`。不跨边界共享 Go 内存，绝对安全。
5. **输出缓冲提供方式**：先 `GetOutputStreamInfo` 看 `dwFlags` 是否含 `MFT_OUTPUT_STREAM_PROVIDES_SAMPLES`（D3D11 解码 MFT 通常自己提供 sample，此时 `MFT_OUTPUT_DATA_BUFFER.pSample` 传 nil 由 MFT 填回）或 `CAN_PROVIDE_SAMPLES`（需自己 `MFCreateSample` 配 output media type 分配 buffer 传入）。`dwStatus` 初值设 0。`ProcessOutput` 返回 `MF_E_TRANSFORM_NEED_MORE_INPUT` 表示需要继续喂输入；输出 sample 用 `ConvertToContiguousBuffer` / `GetBufferByIndex(0)` 取 `IMFMediaBuffer`。
6. **GPU 纹理与 slice**：
   - 若 buffer QI `IMFDXGIBuffer` 成功：`GetResource(IID_ID3D11Texture2D)` 拿 `ID3D11Texture2D` + `GetSubresourceIndex` 拿 slice index。
   - **AMD 上的推荐做法（Moonlight 源码实证 `m_BindDecoderOutputTextures`）**：用 `CopySubresourceRegion` 把 decoder 纹理的 slice 拷到**自己常驻的普通 `NV12 Texture2D`**（GPU 内显存拷贝 12.4MB 仅约 **0.05~0.2ms**），再创建普通 `TEXTURE2D` SRV（`R8_UNORM` Y、`R8G8_UNORM` UV）绘制，避开解码器 texture array 无 `D3D11_BIND_SHADER_RESOURCE` 或 array SRV 驱动坑。Moonlight 源码：`app/streaming/video/ffmpeg-renderers/d3d11va.cpp`。
   - 若 MFT 输出 CPU NV12 buffer（软解或未开 D3D）：`Lock` 拿字节拷入上传纹理（用 `D3D11_USAGE_DYNAMIC` + `Map` 或直接 `UpdateSubresource`），上传 12.4MB 约 1~3ms，5600X 软解 H.264 4K60 也能跑得动——两条分支都要有，在 `stats.json` 中上报实际用的是 `gpuDxva` 还是 `cpuNv12` 路径！

### FFmpeg `d3d11va` 子进程管道（HEVC 备选/主用待 Milestone 0 定）
- 参考命令形态（Milestone 0 用实测调优）：
  `ffmpeg -hide_banner -loglevel warning -fflags +nobuffer -flags low_delay -f hevc -i pipe:0 -hwaccel d3d11va -hwaccel_output_format nv12 -an -sn -dn -f rawvideo pipe:1`
  或 `-hwaccel d3d11va -vf hwdownload,format=nv12`（效果等价于 hwdownload 到 CPU NV12）。
- **风险点**：
  1. 裸 Annex B demuxer（`-f hevc`）可能需读到下一帧起始码判断当前帧边界 → **1 帧 lookahead 延迟（16.7ms）**。Milestone 0 必须做「只写第 0 帧、等 300ms 看是否输出」实验；若有 lookahead，对比 `-fflags +nobuffer -flags low_delay` 及封装帧格式（或换非流式裸 demuxer）寻找零 lookahead 方案。
  2. 4K NV12 每帧 **12.44MB**，60fps = **746MB/s** 管道流量：要确认 Windows 匿名管道吞吐和 Go 读循环（预分配单块 `[]byte` 复用 + `io.ReadFull` 精确读整帧，不要每次 `make` 新切片触发 GC）能稳定跑满 60fps。
  3. Go 必须并发读 stdout（防止管道缓冲区满反压 ffmpeg 卡死）并单独 goroutine 读 stderr 丢弃或限量缓存（防止 stderr 写满管道死锁！），子进程退出/崩溃时自动重启并从下一 IDR 恢复。

### 为什么不把硬解帧 `av_hwframe_transfer_data` 当小事
4K NV12 一帧 **12.4MB**，GPU→CPU 拷回 PCIe + 驱动 map/flush + 同步 stall 常见 **3~10ms**，CPU 再上传纹理又 **1~4ms**；在 16.6ms 帧预算里占比很大。优先 MF D3D11 `IMFDXGIBuffer` + GPU 内 `CopySubresourceRegion` 零 PCIe 路径；管道/CPU 路径作可切换备选，实测数据说话。

## 4. D3D11 交换链 / Present / 窗口参数（可直接照抄）

- 设备：`D3D11CreateDevice`（flags `D3D11_CREATE_DEVICE_BGRA_SUPPORT = 0x20`），`IDXGIFactory2::CreateSwapChainForHwnd`（Win32 HWND 用这个，不用 CoreWindow 版），调 `IDXGIFactory::MakeWindowAssociation(hwnd, DXGI_MWA_NO_ALT_ENTER = 0x1 | ...)`。
- `DXGI_SWAP_CHAIN_DESC1`：
  - `SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD`（值 4，FLIP_SEQUENTIAL=3）
  - `Format = DXGI_FORMAT_B8G8R8A8_UNORM`（87）——**绝对不要选 `_SRGB`**！PS 输出已是非线性 sRGB/BT.709 值，选 `_SRGB` 会被硬件再编码一次导致画面发白灰。
  - `BufferCount = 2`（配合 `SetMaximumFrameLatency(1)` + waitable event；若 AMD 实测 starving 可调 3 靠 latency=1 压队列）
  - `Flags = DXGI_SWAP_CHAIN_FLAG_FRAME_LATENCY_WAITABLE_OBJECT`（需要 tearing 选项时加 `DXGI_SWAP_CHAIN_FLAG_ALLOW_TEARING`）
- 帧延迟：QI `IDXGISwapChain2` → `SetMaximumFrameLatency(1)`，缓存 `GetFrameLatencyWaitableObject()` 句柄，每次画前 `WaitForSingleObject(h, 100)`（超时兜底继续防死锁）。
- **`Present` 档位**（UI 可切换）：
  - 默认 `Present(1, 0)`：垂直同步，文字/代码阅读无撕裂；
  - 极限低延迟开关：`Present(0, DXGI_PRESENT_ALLOW_TEARING)`（文字滚动会有横向撕裂线，默认关）。
- 全屏窗口：`WS_POPUP`，默认**不加** `WS_EX_TOPMOST`（不挡 UAC/通知，提供可选置顶开关）。**必须在 Session 1 进程内** `EnumDisplayMonitors` + `GetMonitorInfoW` 找到目标物理 4K 屏 `rcMonitor`，`SetWindowPos(..., SWP_NOZORDER|SWP_NOACTIVATE)`。启动先设 `SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = -4)`（窗口创建前）+ exe manifest `PerMonitorV2`（用 `goversioninfo` 在 Mac 生成 `.syso` 嵌入，纯 Go 交叉编译自动链接），断言 `GetClientRect` 为 `3840×2160`。
- **Latest-frame-wins 与丢帧**：解码线程跑解码，结果写入容量 1 的最新帧槽位（替换即释放旧帧资源回池）；渲染由 waitable event / 新帧到达驱动只画最新帧。**不能乱丢参考 P 帧**（破坏参考链会花屏直到下个 IDR）：正常靠解码跑快只丢「未上屏的已解码旧帧」；严重积压（>2 帧或 >50ms）时宁可短暂停喂非 IDR 帧、向发送端发 `IDR_REQ`（500ms 防抖）并从 IDR 重新对齐参考链，或只丢 `nal_ref_idc==0` 的非参考帧。

## 5. NV12 → RGB HLSL（含 chroma siting 与 BT.709）

H.264/HEVC 默认 `AVCHROMA_LOC_LEFT`（水平色度与左亮度样本同位、垂直居中）。参照 Moonlight `renderer.h`：LEFT 的水平偏移参数为 `0.5 / lumaWidth`（`center` 为 0）。Y 用 `R8_UNORM`、UV 用 `R8G8_UNORM`（尺寸 `W/2 × H/2`），sampler 用 `MIN_MAG_LINEAR`：

```hlsl
Texture2D<float>  YTex  : register(t0);
Texture2D<float2> UVTex : register(t1);
SamplerState      samp  : register(s0);
cbuffer CSC : register(b0) { float4 chromaAndClamp; }; // x = 0.5/lumaW (或按缩放核语义), y = maxUV_u, z = maxUV_v, w = 0

float3 yuvToRgb(float y, float2 uvSample) {
    float Yn = (y - 16.0/255.0) * (255.0/219.0);
    float U = (uvSample.x - 128.0/255.0) * (255.0/224.0);
    float V = (uvSample.y - 128.0/255.0) * (255.0/224.0);
    return float3(Yn + 1.57480*V,
                  Yn - 0.187324*U - 0.468124*V,
                  Yn + 1.85560*U);
}
```
注意：做 Mitchell/Catmull-Rom 多抽头采样 Y 平面时，UV 平面用 `SampleLevel(samp, min(uv + chromaOffset, chromaMaxUV), 0)` 线性采样一次（chroma 不需要 16-tap 三次卷积），且 `chromaMaxUV` 按纹理对齐 padding clamp（如 `((lumaW/2 - 0.5)/(lumaW/2))` 或有效色度像素宽 `(srcW/2 - 0.5)/(texW/2)`）防采到右侧 padding 列导致边缘花屏。最终以截图纯色块/色线测试验证无偏色、无绿边。

## 6. Session 1 桌面拉起（主代理已真机验证成功的配方）

LanInput 的做法（`internal/service/svc_windows.go:280-505`）是 LocalSystem 服务拿 `winlogon.exe` token `CreateProcessAsUser`（桌面易落 Winlogon、权限是 SYSTEM）。本项目 GUI 全屏投屏不需要 SYSTEM，也不要去改 LanInput 服务——**已实测成功**的方式是：

**计划任务 `Register-ScheduledTask`（PowerShell cmdlet，参数分离传，不用嵌套引号的 `schtasks /TR`）**，且可执行文件放在 **Menma 自己有完全权限的目录**（`C:\Users\Menma\AppData\Local\LanCast\`，实测放 `C:\Windows\Temp` 子目录会 `LastTaskResult=0x80070005` 拒绝访问！）：

```powershell
$exe = 'C:\Users\Menma\AppData\Local\LanCast\receiver.exe'
$action = New-ScheduledTaskAction -Execute $exe -Argument '--listen --port 47801' -WorkingDirectory (Split-Path $exe)
$principal = New-ScheduledTaskPrincipal -UserId 'Menma' -LogonType Interactive -RunLevel Limited
Register-ScheduledTask -TaskName 'LanCast-Receiver' -Action $action -Principal $principal -Force
Start-ScheduledTask -TaskName 'LanCast-Receiver'
# 验证 SessionId 必须为 1：
Get-Process receiver | Select-Object Id, SessionId
# 测试结束清理（只停我们自己的 receiver，不动其他进程）：
Stop-ScheduledTask -TaskName 'LanCast-Receiver' -ErrorAction SilentlyContinue
Get-Process receiver -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq $exe } | Stop-Process -Force
Unregister-ScheduledTask -TaskName 'LanCast-Receiver' -Confirm:$false -ErrorAction SilentlyContinue
```

编译 receiver 时通过 `-ldflags "-H windowsgui"` 生成 GUI subsystem 可执行文件，避免双击/任务拉起时多出一个黑色控制台窗口挂在用户屏幕上（用户讨厌多一个终端窗口！同时日志写文件 `data\receiver.log` + `stats.json`，调试时可加 `--console` 由命令行运行看输出）。

防火墙（Private/Domain profile + 子网范围，规则名统一 `LanCast-` 前缀便于管理）：
- `New-NetFirewallRule -DisplayName "LanCast-TCP-47800" -Direction Inbound -Action Allow -Protocol TCP -LocalPort 47800 -Profile Private,Domain -RemoteAddress 192.168.2.0/24`
- UDP 47801、UDP 47802 同理。

## 参考链接
- MF H.264 解码器（Annex B、Level 5.1、DXVA 说明）：https://learn.microsoft.com/en-us/windows/win32/medfound/h-264-video-decoder
- MF H.265 解码器：https://learn.microsoft.com/en-us/windows/win32/medfound/h-265---hevc-video-decoder
- MF 支持 D3D11 视频解码：https://learn.microsoft.com/en-us/windows/win32/medfound/supporting-direct3d-11-video-decoding-in-media-foundation
- `MF_SA_D3D11_AWARE`：https://learn.microsoft.com/en-us/windows/win32/medfound/mf-sa-d3d11-aware
- Moonlight `d3d11va.cpp`（仅作算法参考，注意其 GPL-3.0 许可证不要整段搬运）：https://github.com/moonlight-stream/moonlight-qt/blob/master/app/streaming/video/ffmpeg-renderers/d3d11va.cpp
- DXGI flip model 最佳实践：https://learn.microsoft.com/en-us/windows/win32/direct3ddxgi/for-best-performance--use-dxgi-flip-model
- `goversioninfo`（在 Mac 纯 Go 生成带 manifest 的 `.syso`）：https://github.com/josephspurrier/goversioninfo

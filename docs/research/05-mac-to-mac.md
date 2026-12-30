# Mac ↔ Mac 接收端解码渲染、码流封装与平台适配调研

## 1. Mac 接收端推荐方案

### 首选：VT 硬解 + `AVSampleBufferDisplayLayer`（DisplayImmediately + `sampleBufferRenderer`）
解码出的 `CVPixelBuffer` 本身是 IOSurface 后备的 NV12 纹理，经 `CMSampleBufferCreateReadyWithImageBuffer` 包一层直接交给系统渲染层，无 CPU YUV→RGB 拷贝、合成上屏由 WindowServer 处理。全屏/等比场景 `videoGravity = .resizeAspect` 自动等比留黑边。

源码事实核查：`moonlight-stream/moonlight-mac` 原仓已移除（Repository not found），可参考两处一手实现：
- 经典 Moonlight Mac fork [`nemero/moonlight-mac`](https://github.com/nemero/moonlight-mac)（`Moonlight macOS/Stream/VideoDecoderRenderer.m`）：缓存 VPS/SPS/PPS 建 `CMVideoFormatDescription`，把 Annex B 改写成 **4 字节大端长度前缀（AVCC）** 塞进 `CMBlockBuffer` 包成压缩 `CMSampleBuffer`，打 `kCMSampleAttachmentKey_DisplayImmediately = true` 交给 `AVSampleBufferDisplayLayer`（内部硬解）；`status == failed` 时重建 layer 并 `DR_NEED_IDR`。
- 现役官方 **`moonlight-qt`**（`app/streaming/video/ffmpeg-renderers/vt_avsamplelayer.mm`，GPL-3.0 仅参考机制不搬代码）：FFmpeg/VT 硬解出 `CVPixelBuffer` 后，`CMSampleBufferCreateReadyWithImageBuffer` 包装，PTS 设 `CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())`、**不设 controlTimebase**。细节：`CVBufferRemoveAttachment(pixBuf, kCVImageBufferPixelAspectRatioKey)`（去 PAR 防拉伸）+ 修 CleanAperture；`kCVImageBufferCGColorSpaceKey = kCGColorSpaceITUR_709`；layer-hosted view **先 `view.layer = m_DisplayLayer;` 再 `view.wantsLayer = YES`**；Apple Silicon 非 10bit 流可设 `shouldRasterize = YES; rasterizationScale = backingScaleFactor`。

清晰度边界：`AVSampleBufferDisplayLayer` 缩放核由 WindowServer/CoreAnimation 决定（Apple 未承诺具体滤波器），1:1 最锐，非整数窗口比缩放小字会略软 → 提供 Metal `MTKView` 备选渲染器（P1 / 可切换）。

### 备选（P1 / 窗口模式清晰缩放选项）：VT 硬解 + Metal (`MTKView`) 自定义 shader
- `CVMetalTextureCacheCreateTextureFromImage` 分 plane 建纹理：plane 0 `.r8Unorm`、plane 1 `.rg8Unorm`，command buffer 完成回调里释放 `CVMetalTexture` 引用，每 120~300 帧空闲 `CVMetalTextureCacheFlush` 防缓存膨胀（底层 IOSurface 零 CPU 拷贝）。
- `MTKView`：`isPaused = true`、`enableSetNeedsDisplay = false`、`framebufferOnly = true`、`colorPixelFormat = .bgra8Unorm`（**非 sRGB**，配合不做二次 gamma 的直出 shader），`drawableSize = view.convertToBacking(view.bounds).size`。用 `view.displayLink`（macOS 14+ `CADisplayLink`，**不要**用 macOS 15 已废弃的 `CVDisplayLink`）每 vsync 取原子交换的最新 `CVPixelBuffer` 画一帧，天然 latest-frame-wins。自定义 shader 可用 Mitchell + CAS 保证非整数窗口缩放文字锐利。
- **MetalFX Spatial Scaler 结论：不推荐。** 头文件里 `supportedInputContentMinScale(device:)` 是 `MTLFXTemporalScalerDescriptor` 的属性（最小 1.0、最大 3.0），Spatial Scaler 输入要 RGB BGRA 且定位游戏放大（≥1.3x），对 ~1.0x 缩放无画质优势还多一趟 Pass；用自定义 bicubic shader 即可。

### 排除 `AVPlayer`/`VideoPlayer`
面向文件/HLS 播放，需 fMP4/预读缓冲，固有数百毫秒~秒级延迟。直接排除。

## 2. SDK 头文件实证与硬解参数

本机基础款 M3 MacBook Air 内建屏 `1710×1107 pt @2x`（backing `3420×2214`）、`maximumFramesPerSecond = 60`（60Hz，非 ProMotion）。`AVSampleBufferDisplayLayer().contentsScale` **默认实测 1.0**（不设 2.0 必糊！）。`deviceDescription[NSDeviceResolution]` 是 DPI（144）不是像素。

- `CMVideoFormatDescriptionCreateFromHEVCParameterSets` 签名（Swift label）：
  `CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault, parameterSetCount: 3, parameterSetPointers: UnsafePointer<UnsafePointer<UInt8>?>, parameterSetSizes: UnsafePointer<Int>, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fmt)`（第 6 参是 `extensions: CFDictionary?`，比 H.264 多一个参数，H.264 是 6 参无 `extensions`！）。
  H.264：`CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator:..., parameterSetCount: 2, parameterSetPointers:..., parameterSetSizes:..., nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)`。
  参数集 bytes 保留防竞争 `00 00 03` 字节、**去掉 start code**；注意 `UnsafePointer` 生命周期必须指向存活的连续存储（用 `[NSData]` 持有 `bytes` 再 `withUnsafeBufferPointer`）。
- 送 `VTDecompressionSessionDecodeFrame` 的压缩 `CMSampleBuffer` 内 blockBuffer 必须是 **4 字节大端长度前缀 AVCC**（不是 `00 00 01` Annex B），`nalUnitHeaderLength = 4`。
- `VTDecodeFrameFlags`：
  - `kVTDecodeFrame_EnableAsynchronousDecompression = 1<<0`（**用这个**）
  - `kVTDecodeFrame_DoNotOutputFrame = 1<<1`
  - `kVTDecodeFrame_1xRealTimePlayback = 1<<2`（可不开）
  - `kVTDecodeFrame_EnableTemporalProcessing = 1<<3`（会允许延迟出帧，低延迟 IPPP 流**不开**）
- `decoderSpecification`：`kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true`（或 `EnableHardwareAcceleratedVideoDecoder`）。
- `VTDecompressionProperties.h` 相关 key：
  - 可写：`RealTime`（保持 true）、`MaximizePowerEfficiency`（保持 false！与 RealTime 同开行为未定义）、`OutputPoolRequestedMinimumBufferCount`、`PixelBufferPool`、`PixelTransferProperties`、`ThreadCount`、`AllowBitstreamToChangeFrameDimensions`（macOS 15+）。
  - 只读监控：`UsingHardwareAcceleratedVideoDecoder`、`NumberOfFramesBeingDecoded`（积压监控神器）、`ContentHasInterframeDependencies`（**只读，别当配置写！**）。
- **解码 Flush 真相**：SDK 里**没有 `VTDecompressionSessionFlush` 函数**；`VTDecompressionSessionWaitForAsynchronousFrames` 是等所有在途帧解码完而不是丢弃！报错/丢参考恢复：丢弃非 IDR 帧 + 请求 IDR + 需要时 `VTDecompressionSessionInvalidate` 并用最新 VPS/SPS/PPS 重建 session（仅参数集 `Data` 内容变化才重建，勿每帧重建）。
- 渲染层用 **`layer.sampleBufferRenderer`**（`AVSampleBufferVideoRenderer`，macOS 14+，支持后台线程安全入队；`layer.enqueueSampleBuffer`/`status`/`flush` 在 macOS 15 起已 deprecated）。`renderer.status == .failed` 或 `renderer.requiresFlushToResumeDecoding` → `renderer.flush()`（**flush 后第一帧必须是 IDR**）。
- macOS 15 起 `AVSampleBufferDisplayLayer` 要求 `CVPixelBuffer` 是 **IOSurface-backed**（output pool `kCVPixelBufferIOSurfacePropertiesKey: [:]`）。

### 低延迟正确入队姿势（防延迟越播越大）
不要用 `controlTimebase` + `SetRate(1.0)`（遇到抖动/卡顿后按 PTS 排队，多余队列深度永久变成端到端延迟）。采用：
1. `controlTimebase` 保持 **`nil`**（头文件警告非空 `controlTimebase` 与 `DisplayImmediately` 不要混用）；
2. 包装 `CMSampleBuffer` 时 PTS = `CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())`（`duration: .invalid, decodeTimeStamp: .invalid`）；
3. 附件设 `kCMSampleAttachmentKey_DisplayImmediately = true`（头文件承诺“尽快显示，**替换所有已入队未显示图像** regardless of their timestamps”，天然覆盖式不积压）；
4. `renderer.isReadyForMoreMediaData` 为 false 或解码 `NumberOfFramesBeingDecoded` 连续 >4 时暂停无上限投喂非关键帧。

## 3. AppKit 容器参考写法

```swift
final class DisplayLayerView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.isOpaque = true
        self.layer = displayLayer       // 先赋 layer
        self.wantsLayer = true          // 再 wantsLayer
        syncScaleAndBounds()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func setFrameSize(_ newSize: NSSize) { super.setFrameSize(newSize); syncScaleAndBounds() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); syncScaleAndBounds() }
    private func syncScaleAndBounds() {
        displayLayer.contentsScale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        displayLayer.bounds = bounds
    }
}
```
SwiftUI 用 `NSViewRepresentable` 包，接收窗口 `backgroundColor = .black`（纯黑不透明，绝不用玻璃透底，避免染色与亮度偏差）。

## 4. 线上码流格式与双端通用性
线上媒体负载统一 **Annex B NAL**（`00 00 00 01` start code 分隔），关键帧前内联 VPS/SPS/PPS（或 SPS/PPS）。
- Windows MF / FFmpeg 直接吃 Annex B（最方便）；
- Mac 接收端拆 NAL 后：参数集缓存建 `CMVideoFormatDescription`，VCL/SEI NAL 改写成 4 字节长度前缀 AVCC 组 block buffer 喂 `VTDecompressionSession`（转换是内存拷贝重排，开销极小）。
- 具体分片/封包头按 `DESIGN.md` 第 4 节的 40B 固定头协议（含 `shardIdx`/FEC 组元数据），不要直接在 UDP 上裸塞一个超大 Annex B 数据报（IP 分片必炸）。

## 5. Mac ↔ Mac 交互与平台差异

- **同一 `.app` 包含发送与接收两种角色，默认角色互斥**（「投出屏幕」 / 「接收投屏」切换），避免两台 Mac 互投形成画面套娃无限嵌套；内置 `--loopback` 自检模式用单窗口采集规避套娃。
- **Mac → Mac 邀请/接收确认**：接收端开启「接收投屏」即在本机监听 TCP 47800 / UDP 47801 并可被局域网发现；发送端选中该 Mac 发起连接 → 接收端显示邀请确认 / 配对码（未配对设备需确认，已配对指纹可直接自动接受或按设置提示）→ 接收端自动进入全屏（落在用户选定的那块 `NSScreen` 上）。
- **ProMotion**：60fps 流在 120Hz 屏上每帧跨 2 个 vsync 节奏均匀；首版锁定 60fps（本机屏幕也是 60Hz），120fps 仅留运行时能力检测开关作后续扩展。
- **全屏与鼠标**：快速无动画全屏可用 `window.setFrame(screen.frame, display: true)` + borderless 窗口覆盖目标 `NSScreen`（或多 Space `.fullScreenPrimary` 的 `toggleFullScreen`，实现时选一种体验稳定的全屏）。`Esc` 不直接断开连接（窗口态退全屏、全屏态呼出 Liquid Glass HUD 确认）；断开快捷键 `Ctrl+Opt+Esc` 或 HUD 上的「断开」按钮；鼠标静止 3s `NSCursor.setHiddenUntilMouseMoves(true)`，鼠标移动恢复光标并显示悬浮 HUD 胶囊，3s 后自动隐藏 HUD。
- **本地网络权限（macOS 15+）**：`Info.plist` 必须加 `NSLocalNetworkUsageDescription`（如“用于发现和连接局域网内的投屏设备”）。TN3179：macOS 本地网络权限从 **macOS 15** 引入（不是 14），主动向本地 IP 发 UDP 单播/广播/组播都受管，对 BSD socket 同样生效；首次未授权时发送可能失败，**socket 首次发送失败需延迟重试**；从 Terminal/SSH 启动的 CLI 自动允许。不需要 multicast entitlement。若只用 UDP 广播发现不使用 Bonjour 服务类型，则不需要 `NSBonjourServices`（如同时提供 Bonjour 再补 `_lancast._tcp`）。
- **纯接收端不需要「屏幕录制」权限**（只有本机采集做发送端才需要）。
- **本机 Loopback 自测**：同一台 Mac 跑 sender 与 receiver 两个角色经 `127.0.0.1` 通信：① 应用层**强制按 ≤1336B payload 切片走真实分包/FEC/重组逻辑**（lo0 MTU 16384 不能偷懒）；② 发送端用 `SCContentFilter(desktopIndependentWindow: testClockWindow)` **只采集延迟时钟/清晰度测试专用窗口**，彻底避免把接收窗口录进去形成无限套娃；③ 支持 `--simulate-loss <0~1>` 概率注入验证 FEC/NACK/IDR 状态机恢复无花屏。

## 参考链接
- `AVSampleBufferVideoRenderer`：https://developer.apple.com/documentation/avfoundation/avsamplebuffervideorenderer
- `CMVideoFormatDescriptionCreateFromHEVCParameterSets`：https://developer.apple.com/documentation/coremedia/cmvideoformatdescriptioncreatefromhevcparametersets
- `VTDecompressionSessionDecodeFrame`：https://developer.apple.com/documentation/videotoolbox/vtdecompressionsessiondecodeframe
- Apple TN3179（本地网络隐私）：https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy

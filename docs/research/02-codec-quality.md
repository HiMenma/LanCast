# 编码/解码、色度采样 4:2:0 vs 4:4:4 与色彩清晰度调研

实证环境：编码端 Mac Apple M3（macOS 27.3.1，SDK `MacOSX27.3.sdk`）；解码端 `win-ai`（Ryzen 5 **5600X 6核12线程**，AMD RX 6750 GRE 12GB / Navi 22，驱动 `32.0.21045.5002`，FFmpeg 6.1.1，3840×2160@60Hz）。本地 Swift 探针直接调用 `VideoToolbox` 并编码真实 3840×2160 帧验证，远端用 `ID3D11VideoDevice` COM 枚举与 `ffmpeg -hwaccel d3d11va` 实测。

## 1) 一句话结论

**HEVC Main（4:2:0 / 8-bit）VideoToolbox 硬编 + RX 6750 GRE D3D11VA 硬解 + BT.709 / video-range 端到端配对**，配 `RealTime=true`、`AllowFrameReordering=false`、`AverageBitRate`（60~100 Mbps）和 `MaxAllowedFrameQP` 上限保文字；**不走 4:4:4 硬链路**（M3 能硬编 4:4:4 但吞吐压线、RX 6750 GRE 硬解不支持会静默退软解），M3 上 LTR 不可用，丢包恢复靠按需 `ForceKeyFrame`。

## 2) M3 VideoToolbox 实测能力与零延迟属性表

`VTIsHardwareDecodeSupported`：H.264 / HEVC / AV1 均为 `true`。`VTCopySupportedPropertyDictionaryForEncoder(3840,2160,…)` 实测：

| 编码配置 | ProfileLevel | 实测编码结果 | 硬编 | 4K 吞吐/延迟实测（子代理探针） |
|---|---|---|---|---|
| HEVC Main | `HEVC_Main_AutoLevel` | `Main`, `yuv420p` | 1 | 流水 120 帧 **87.6 fps**，首帧回调 18.2 ms |
| HEVC Main10 | `HEVC_Main10_AutoLevel` | `Main 10`, `yuv420p10le` | 1 | 流水 **86.3 fps**，首帧 20.4 ms |
| HEVC Main 4:4:4 | `"HEVC_Main444_AutoLevel"`（非公开头文件声明，SupportedValueList 中存在） | `Rext`, `yuv444p` | 1 | 串行 **58.7 fps**（压不稳 60fps） |
| H.264 High | `H264_High_AutoLevel` | `High`, `yuv420p` | 1 | 默认质量优先流水 **56.9 fps**，首帧 31.0 ms |

补充：
- **M3 无 AV1 硬编**：`VTCopySupportedPropertyDictionaryForEncoder` 对 AV1 返回 **-12908**（`kVTCouldNotFindVideoEncoderErr`）。
- **RX 6750 GRE (Navi 22, VCN 3.0) 有 AV1 硬解**（AMF 官方 Wiki 标明 Navi 22 属 VCN 3.0 支持 AV1 硬解，仅 Navi 24 阉割；远端实测 `ffmpeg -hwaccel d3d11va` 解 AV1 输出 `d3d11` 硬解成功），但因 M3 无 AV1 硬编，AV1 不参与本链路。

### 零延迟 Session 属性（头文件 + `VTSessionSetProperty` 实测）

| Key（真实常量名） | 实测结果 | 语义与建议 |
|---|---|---|
| `kVTCompressionPropertyKey_RealTime` | true → 0 | 实时编码模式，显式打开 |
| `kVTCompressionPropertyKey_AllowFrameReordering` | false → 0 | 禁 B 帧，PTS 顺序即编码输出顺序 |
| `kVTCompressionPropertyKey_MaxFrameDelayCount` | 写 `0` 返回 **-12900**，dict 中为 **ReadOnly** | **AVE 硬件编码器不支持写！不要写它**（写失败属正常，忽略或干脆不写）；用 `AllowFrameReordering=false` + `RealTime` 压延迟 |
| `MaxKeyFrameInterval` / `MaxKeyFrameIntervalDuration` | 120 / 2.0 → 均 0 | 自然 IDR 上限；配合按需强制 IDR |
| `AverageBitRate` | 60,000,000 → 0 | 主码控目标（bps），推荐 |
| `DataRateLimits` | `[bytes, seconds]` 数组 → 0 | 滑动窗口**硬**码率上限；窗口太短卡 IDR 会丢帧。要么不设，要么窗口 ≥1s 且上限给均值 1.2~1.5 倍 |
| `ConstantBitRate` | 与 AverageBitRate/DataRateLimits/VariableBitRate 互斥 | 不建议投屏使用 |
| `Quality`（0.0~1.0） | 0.85 → 0 | 优先用 `AverageBitRate` + `MaxAllowedFrameQP` |
| `PrioritizeEncodingSpeedOverQuality` | **存在**（macOS 10.8+），set → 0 | 硬编默认优先质量（`false`）；4K60 建议 **`true`**（主代理补测：3420×2214 下 HEVC `speedPrio=true` 吞吐高于 `false`，而 H.264 High 在 4K 下约 54~57fps 临界，详见 `08-extra-hardware-verification.md`） |
| `MaxAllowedFrameQP` / `MinAllowedFrameQP` | 36 / 16 → 均 0 | 公开且可用；`MaxAllowedFrameQP`（如 28~34）防文字块糊边（头文件提示极端时可能丢帧满足 QP） |
| `kVTCompressionPropertyKey_EnableLTR` | **-12900**，不在 supportedProperties | **M3 硬件编码器不支持 LTR**。`ForceKeyFrame`（FrameOption）可用；LTR 相关 FrameOption 不可用 |
| `kVTVideoEncoderSpecification_EnableLowLatencyRateControl` | 放 **encoderSpecification**（非压缩属性），创建 session 返回 0 | macOS 11.3+；开启后自然 IDR 间隔不再由 2s 控制（无限 GOP + 时域分层），仅 H.264 High。不作为常规默认 |

## 3) 4:2:0 vs 4:4:4 结论与实测

- **4:2:0 表现**：彩色文字（IDE 红/蓝关键字、彩色图标边缘）在亮度 Y 上锐利，但色度按 2×2 共享，颜色边界会有轻微色晕；4:4:4 每像素独立色度所以最锐利。
- **RX 6750 GRE 硬解 4:4:4：不支持。** `ID3D11VideoDevice::GetVideoDecoderProfile` 枚举 24 个 profile，仅有 `HEVC_VLD_MAIN`、`HEVC_VLD_MAIN10`（NV12 / P010）、`H264_VLD_NOFGT`（NV12）等，**没有任何 H.264/HEVC 4:4:4 profile GUID**。喂 M3 编的 HEVC 444 / H.264 444 流，`ffmpeg -hwaccel d3d11va -hwaccel_output_format d3d11` 输出变成 `yuv444p`（CPU 软解）。
- **软解 4:4:4 不值得**：5600X 软解 4K60 HEVC 4:2:0（60Mbps）实测约 154~188 fps 但 240 帧 CPU utime 5.1~6.3s（1.5 核满载），4:4:4 软解在真实高码率内容下更吃 CPU，且 M3 编码 444 本身只有 ~59fps。
- **务实方案**：4:2:0 + 高码率（60~100 Mbps）+ `MaxAllowedFrameQP` 限 28~34，4K 下 2×2 色度粒度对文字影响很小。

## 4) 色彩空间与动态范围防发灰配对清单（实测！）

- 仅给 `CVPixelBuffer` 设 `kCVImageBufferYCbCrMatrixKey` 等 attachment，输出 `CMFormatDescription` 颜色扩展和 `FullRange` **全为 `nil`**，ffprobe 显示 `unknown`（播放端会按 BT.601 猜，画面偏色发暗）。
- **在 Session 上设** `kVTCompressionPropertyKey_ColorPrimaries` / `TransferFunction` / `YCbCrMatrix`（值均为 `ITU_R_709_2`），输出 FormatDescription 与码流 VUI 均正确写入 BT.709。主代理复核 `ffprobe` 实测确认：`profile=Main, pix_fmt=yuv420p, color_range=tv, color_space=bt709`。
- 默认 Range 为 **video range**（`FullRange=0`, `color_range=tv`）。`FullRangeVideo` 不是 VT 压缩属性键，设它返回 -12900。
- **推荐配对（SDR 直通）**：
  - macOS VT Session：`ColorPrimaries = kCVImageBufferColorPrimaries_ITU_R_709_2`、`TransferFunction = kCVImageBufferTransferFunction_ITU_R_709_2`、`YCbCrMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2`。
  - SCK 若用 `420v`：`cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2`（或 `kCVImageBufferYCbCrMatrix_ITU_R_709_2`）；若用 BGRA：VT 内部转 NV12 默认 video range + session 颜色键写 VUI。
  - 接收端（Win D3D11 / Mac Metal）：BT.709 matrix + **TV→PC limited→full**（Y `(y - 16/255) * 255/219`，UV `(u - 128/255) * 255/224`），**不做额外 gamma 转换**直接输出非线性 R'G'B'，swapchain/MTKView 格式选**非 sRGB**（`B8G8R8A8_UNORM` / `.bgra8Unorm`）！Mac `AVSampleBufferDisplayLayer` 路径则设 `kCVImageBufferCGColorSpaceKey = kCGColorSpaceITUR_709` 让系统按 709 处理。

## 5) NAL/SPS/PPS/IDR、码率预设与 Swift 编码骨架

- 输出 `CMBlockBuffer` 是 **4 字节大端长度前缀（AVCC/HVCC）多 NAL 串联**，按长度循环切分（跨块用 `CMBlockBufferCopyDataBytes` 安全拷贝）。
- 参数集提取：
  - H.264：`CMVideoFormatDescriptionGetH264ParameterSetAtIndex`，`count=2`（index 0 SPS，1 PPS）。
  - HEVC：`CMVideoFormatDescriptionGetHEVCParameterSetAtIndex`，**`count=3`：index 0=VPS、1=SPS、2=PPS**。参数均为 `Int`（Swift `size_t` → `Int`；`nalUnitHeaderLengthOut` 是 `Int32`）。重取时机：每次关键帧/编码器重配后。
- 关键帧判断：`kCMSampleAttachmentKey_NotSync` 为 true（或 `DependsOnOthers` 为 true）为非关键帧；无 `NotSync` 为 IDR。
- 无公开“in-band parameter sets”压缩属性 → **每个关键帧在 IDR NAL 前主动内联 VPS/SPS/PPS（Annex B start code `00 00 00 01`）**，彻底解决中途加入/丢参数集问题（参数集合计 <100B）。
- 时间戳：关 B 帧后 PTS==DTS、编码序==显示序。把采集时刻单调时钟作为 `presentationTimeStamp` 传给 `EncodeFrame`（必须严格递增），回调读回同一 PTS 透传 `ptsUs`。
- 码率档位：

| 档位 | `AverageBitRate` | `MaxAllowedFrameQP` | IDR 策略 |
|---|---|---|---|
| 清晰优先 | 100 Mbps | 28~30 | 2s 间隔 + 按需 `ForceKeyFrame`（客户端请求最小间隔 500ms） |
| 均衡（默认） | 60 Mbps | 32 | 2s + 按需 IDR |
| 省流 | 35 Mbps | 36 | 3s + 按需 IDR |

注意：`DataRateLimits` 硬窗口卡太死 + 大 IDR 会导致编码器延迟出帧或丢帧（画面一顿一顿）；默认不设 `DataRateLimits` 或设 1s 宽窗口。M3 无 LTR，丢包恢复靠收 PLI/IDR_REQ 时用 `frameProperties` 传 `kVTEncodeFrameOptionKey_ForceKeyFrame: true` 立即产 IDR（500ms 防抖）。

### 非 16 倍数尺寸注意（本机 3420×2214！）
本机 backing 像素 `3420×2214`（3420%16=12，2214%16=6，且 H.264/HEVC chroma 需偶数——都是偶数但非 16 倍数）。VT 会用内部 padding + SPS conformance crop window 编码。
- Mac VT 解码输出通常按 clean aperture / crop 给出 `CVPixelBuffer`（或 CleanAperture attachment），渲染前移除 PAR 防拉伸。
- Windows 解码器输出纹理可能是 padded 尺寸（如 3424×2224），**shader 采样 UV 必须 clamp 到实际显示宽高比 `[0, srcW/texW]`、`[0, srcH/texH]`（或以实际 SPS crop/解码输出显示宽高为准）**，否则右/下边缘会拉出一条绿线/灰边！必须用本机 3420×2214 实测验证边缘无杂边。

## 参考链接与头文件
- `$(xcrun --sdk macosx --show-sdk-path)/System/Library/Frameworks/VideoToolbox.framework/Headers/VTCompressionProperties.h`、`VTCompressionSession.h`、`VTVideoEncoderList.h`
- CoreMedia `CMFormatDescription.h`（参数集函数）、`CMSampleBuffer.h`（`NotSync`/`DependsOnOthers`）
- AMD AMF HW Features Wiki：https://github.com/GPUOpen-LibrariesAndSDKs/AMF/wiki/GPU-and-APU-HW-Features-and-Support
- `ID3D11VideoDevice::GetVideoDecoderProfile`：https://learn.microsoft.com/en-us/windows/win32/api/d3d11/nf-d3d11-id3d11videodevice-getvideodecoderprofile
- RFC 7798 (HEVC RTP)：https://www.rfc-editor.org/rfc/rfc7798 ；RFC 6184 (H.264 RTP)：https://www.rfc-editor.org/rfc/rfc6184

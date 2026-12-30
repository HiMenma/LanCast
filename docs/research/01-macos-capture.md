# macOS 屏幕采集方案调研报告（ScreenCaptureKit 实证）

实证环境：SDK 为 `MacOSX27.3.sdk`（Xcode，Swift 6.4.4），头文件目录 `.../System/Library/Frameworks/ScreenCaptureKit.framework/Versions/A/Headers/`（下文简称 `SCK/`），CoreVideo/VideoToolbox/CoreGraphics 头文件同版本核验。以下 Swift 代码骨架已通过 `swiftc -typecheck` 实测编译通过，临时探针均已删除，未改工作区文件。

## 1) 核心结论
1. **单位陷阱**：`SCStreamConfiguration.width/height` 是**像素**（默认仅 1920×1080，必须显式设置）；`sourceRect` 是**点（points，display 逻辑坐标系）**；而 `SCDisplay.width/height/frame` 也全是**点**（不是像素！）。像素尺寸 = `SCDisplay.width/height × NSScreen.backingScaleFactor`（或直接用当前 `CGDisplayMode.pixelWidth/pixelHeight`）。
2. **4K 低延迟画质优先配置**：`pixelFormat = '420v'`（NV12 8bit video-range）+ `captureResolution = .best`（macOS 14+）+ `queueDepth = 3`（默认 8）+ `minimumFrameInterval = CMTime(value:1, timescale:60)`（60Hz 屏；ProMotion 120Hz 原生节奏用 `kCMTimeZero` 或 `1/120`）。`420v` 与 VT 硬件 H.264/HEVC 原生输入一致，免 BGRA→NV12 转换。
3. **SCK 静态屏幕不产新帧内容，但回调仍会到**：屏幕不动时收到的是 `status = .idle` 的回调（"new frame was not generated because the display did not change"）。必须只编码 `.complete`（及首帧 `.started`），丢弃 `.idle`，接收端保留上一帧即可实现近零码率待机。
4. **权限与签名现状**：本机测试进程 `CGPreflightScreenCaptureAccess()` 返回 **true**（继承了终端/宿主 App 的 TCC 授权）；但 `security find-identity -v -p codesigning` 为 **0 valid identities found**。当前无代码签名证书，ad-hoc 签名重编译会因 cdhash 变化导致 TCC 失效；开发期应建一枚固定自签名证书，正式版用 Developer ID。交互首选 `SCContentSharingPicker`（macOS 14+），避开持久 TCC 授权与周期性提醒。
5. **零拷贝链路**：SCK 输出的是 **IOSurface-backed CVPixelBuffer**。Swift 中局部 `CVPixelBuffer` 由 ARC 持有；`VTCompressionSessionEncodeFrame` 头文件明确写明 *"The session and/or encoder will retain the image buffer as long as necessary"*，编码器内部自持有，无需手动 `CFRetain` 跨异步编码。`sourcePixelBufferAttributes` 建议传 `nil`，避免强制 VT 自建 pool 引发拷贝。

## 2) SDK 实证关键 API/常量表

| API / 属性 | 版本 | 头文件实证结论 |
|---|---|---|
| `width` / `height` (`size_t`) | 12.3 | `SCStream.h:228/233`："as measured in **pixels**"，macOS 默认 1920 / 1080 |
| `sourceRect` / `destinationRect` | 12.3 | `sourceRect` 单位为 **points**（display 逻辑坐标系）；`destinationRect` 为 pixels |
| `pixelFormat` (`OSType`) | 12.3 | 支持：`'BGRA'`、`'l10r'`(ARGB2101010)、`'420v'`(8bit NV12 video-range)、`'420f'`(8bit full-range NV12)、`'x420'`(**P010** `kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange`，见 `CVPixelBuffer.h:111`)、`'xf44'`(10bit 4:4:4)、`'RGhA'`(RGBA16F)。HDR 用 `x420` 配 HEVC Main10 |
| `minimumFrameInterval` | 12.3 | 默认 `1/60`；`kCMTimeZero` 按显示器原生刷新率采集（120Hz 屏勿误用默认 1/60 或用 0 导致 120fps 过载） |
| `queueDepth` | 12.3 | 默认 **8**，注释原文 "should not exceed 8 frames"。低延迟建议 **3**（1 易因 VT 异步持有 buffer 耗尽池而卡帧） |
| `scalesToFit` / `preservesAspectRatio` | 12.3 / 14.0 | `scalesToFit` 控制是否放大（false 只缩小）；`preservesAspectRatio` 默认 YES（保持纵横比） |
| `showsCursor` / `capturesAudio` | 12.3 / 13.0 | 默认均 YES（`capturesAudio` 默认 NO）。光标进画面会触发光标移动编码，超精简方案可关 cursor 走独立元数据 |
| `captureResolution` | **14.0** | 枚举 `SCCaptureResolutionType`（12.3 定义）：`.automatic`(0，系统按网络等自动选质量)、`.best`(1，最佳分辨率)、`.nominal`(2，标称分辨率)。清晰投屏选 `.best` |
| `ignoreShadowsSingleWindow` / `ignoreShadowsDisplay` | 14.0 | 单窗口 / 整屏去窗口阴影边框（投整屏设 `ignoreShadowsDisplay = true`） |
| `includeChildWindows` | **14.2** | 默认 **YES**（默认包含子窗口） |
| `captureDynamicRange` / `colorSpaceName` / `colorMatrix` | 15.0 / 12.3 / 12.3 | 枚举 `.SDR`（注意 Swift 名是大写 `.SDR`，已实测）、`.HDRLocalDisplay`、`.HDRCanonicalDisplay`（仅 Apple Silicon）。`colorMatrix` 仅对 `420v/420f` 生效，Swift 写法 `CGDisplayStream.yCbCrMatrix_ITU_R_709_2`（旧常量名 `kCGDisplayStream...` 已 renamed 报错） |
| `SCStreamFrameInfo` keys | 见右 | Swift 6.4 导入为静态成员：`SCStreamFrameInfo.status`(12.3)、`.displayTime`(12.3，**mach absolute time** UInt64，非秒！转纳秒用 `mach_timebase_info`，或直接用 `CMSampleBufferGetPresentationTimeStamp` 拿 CMTime)、`.scaleFactor`(12.3，像素/点比例 1~4)、`.contentScale`(12.3)、`.contentRect`(12.3，**points**)、`.dirtyRects`(**12.3 就有**，非 14/15！数组元素 `CGRect` in `NSValue`，单位**像素**)、`.screenRect`(13.1)、`.boundingRect`(14.0，points)、`.presenterOverlayContentRect`(14.2)、`.videoOrientation`(**27.0**)。读取途径：`CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false)` |
| `SCFrameStatus` 枚举 | 12.3 | rawValue：`.complete`=0、`.idle`=1、`.blank`=2、`.suspended`=3、`.started`=4（流启动后首帧）、`.stopped`=5 |
| 其他 | 14.0 / 14.4 / 27.0 | `SCShareableContent.current`（**async 属性**，写 `try await SCShareableContent.current`，加 `()` 编译报错）；`SCShareableContent.excludingDesktopWindows(_:onScreenWindowsOnly:)` 实测可用；`currentProcess`（14.4，免 TCC 但仅脱敏信息）；`SCStream.isCapturing`（**27.0** 新增） |

**已废弃 API 实证**：`CGDisplayStreamCreate` 与 `CGWindowListCreateImage` 均标 `SCREEN_CAPTURE_OBSOLETE(10.8,14.0,15.0)` / `(10.5,14.0,15.0)`，即 **macOS 14 废弃、15 标记 obsoleted**，直接排除（`CGWindowListCreateImage` 每次全屏/窗口同步合成截图、无异步帧率节流与脏矩形复用，延迟和 CPU 开销远高于 SCK）。新 API `SCContentSharingPicker`（14.0）与 `SCStreamConfigurationPreset...`（15.0，含 HDR 预设 `SCStreamConfiguration.streamConfigurationWithPreset`）可用。

## 3) 本机显示器与权限实测结果
临时探针（已删除）实测输出：
- **权限与证书**：`CGPreflightScreenCaptureAccess() = true`（裸脚本由终端/Alma 作为 responsible process 归属授权）；`security find-identity` = `0 valid identities found`。`SCShareableContent.current` 与 `excludingDesktopWindows(false, onScreenWindowsOnly: true)` 均成功返回（displays=1, windows=274）。
- **显示器（仅 1 台内置 Retina 屏，60Hz）**：
  - `displayID = 1`，`SCDisplay.width=1710, height=1107, frame=(0,0,1710,1107)` —— 证实 `SCDisplay` 宽高为**点**。
  - `NSScreen.frame = (0,0,1710,1107)`，`backingScaleFactor = 2.0`，backing 像素 = **3420×2214**，`maximumFramesPerSecond = 60`。
  - 当前 `CGDisplayMode`：`logical=1710×1107`，`pixelWidth/pixelHeight = 3420×2214` @60Hz；注意 `CGDisplayPixelsWide/High()` 实测返回 `1710×1107`（HiDPI 下返回的是点等效值，**不能**用它算 backing 像素！）。
  - 代表性 HiDPI 模式（`kCGDisplayShowDuplicateLowResolutionModes: false`）：`1440×932pt → 2880×1864px`（物理面板原生分辨率，当前用的是放大视图 1710pt 模式）、`1710×1107 → 3420×2214`、`1920×1200 → 3840×2400`、`1710×1068 → 3420×2136`、`1280×800 → 2560×1600`、`1024×640 → 2048×1280`，均 60Hz。
- **TCC 要点**：macOS 15 引入了对持续录屏/截屏 App 的定期再确认提醒（早期为每周 "Allow for One Week"，后续调整为按月周期提醒；该提醒与 TCC 数据库授权层独立）。规避：交互分享用 `SCContentSharingPicker.shared`（14.0+，用户通过系统选择器选屏即获得当次捕获授权，无需写入 Screen Recording 持久列表）；固定后台自启投屏则走传统 `SCContentFilter(display:...)` + 用户手动在系统设置勾选持久授权。只跑 `CGPreflightScreenCaptureAccess()`，仅在 false 时引导用户去设置（`CGRequestScreenCaptureAccess` 对拒绝过的进程不会重复弹窗）。裸 binary 的 TCC 归属是 cdhash（或父宿主进程），`.app` bundle 的归属是 Bundle ID + designated requirement（DR）。稳定 DR 做法：固定 `--identifier dev.menmapro.LanCast` + 固定签名证书（自签名或 Developer ID）；ad-hoc（`codesign -s -`）每次重编译 cdhash 变化，TCC 授权必丢。

## 4) 低延迟采集代码骨架（Swift，已通过 `swiftc -typecheck`）

```swift
import Cocoa
import ScreenCaptureKit
import CoreVideo
import CoreMedia
import VideoToolbox

func pickDisplayPixels(displayID: CGDirectDisplayID) async throws -> (SCDisplay, Int, Int) {
    guard CGPreflightScreenCaptureAccess() else {
        throw NSError(domain: "TCC", code: 1, userInfo: [NSLocalizedDescriptionKey: "Screen Recording not granted"])
    }
    let content = try await SCShareableContent.current
    guard let d = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first
    else { throw NSError(domain: "SCK", code: 2) }
    let screen = NSScreen.screens.first {
        ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == d.displayID
    }
    let scale = screen?.backingScaleFactor ?? 2.0
    return (d, Int(Double(d.width) * scale), Int(Double(d.height) * scale))
}

func makeLowLatencyConfig(w: Int, h: Int) -> SCStreamConfiguration {
    let cfg = SCStreamConfiguration()
    cfg.width = w; cfg.height = h                  // 像素
    cfg.captureResolution = .best                  // macOS 14+
    cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60)
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // '420v' NV12
    cfg.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
    cfg.queueDepth = 3
    cfg.showsCursor = true
    cfg.capturesAudio = false
    cfg.includeChildWindows = true
    cfg.ignoreShadowsDisplay = true
    cfg.preservesAspectRatio = true
    cfg.captureDynamicRange = .SDR
    return cfg
}

final class SCKCaptureHandler: NSObject, SCStreamOutput {
    private let lock = NSLock()
    private var slotPB: CVPixelBuffer?
    private var slotPTS: CMTime = .invalid
    private let encodeQueue = DispatchQueue(label: "vt.encode", qos: .userInteractive)
    var encode: ((CVPixelBuffer, CMTime) -> Void)?

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sb) else { return }
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
              let dict = arr.first,
              let n = dict[SCStreamFrameInfo.status.rawValue] as? NSNumber,
              let status = SCFrameStatus(rawValue: n.intValue) else { return }
        switch status {
        case .complete, .started:
            guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sb)
            lock.lock()
            slotPB = pb; slotPTS = pts
            lock.unlock()
            encodeQueue.async { [weak self] in self?.takeAndEncode() }
        case .idle, .blank, .suspended, .stopped:
            break
        @unknown default: break
        }
    }

    private func takeAndEncode() {
        lock.lock()
        guard let pb = slotPB else { lock.unlock(); return }
        let pts = slotPTS
        slotPB = nil
        lock.unlock()
        encode?(pb, pts)
    }
}
```

## 5) 坑位清单与规避方法
1. **输出默认只有 1080p / 单位混淆**：不设 `width/height` 默认 1920×1080；把 `SCDisplay.width`（points）直接赋给 `cfg.width`（pixels）会二次缩小变糊。
2. **背压与 IOSurface 池耗尽**：`queueDepth` 过大（8）在编码变慢时会积压近 130ms 延迟；过小（1）且 VT 异步持帧会让 SCK 无空闲 surface 可写导致丢帧/卡顿。不要占住串行 `sampleHandlerQueue` 做编码/网络发送——回调只投递到容量为 1 的最新帧槽位（`slotPB` 覆盖式），并用 VT in-flight 计数（建议 ≤2~3）监控拥塞，网络发送走独立队列与有界队列（丢旧帧策略）。
3. **PTS 与 `.idle` 陷阱**：`SCStreamFrameInfo.displayTime` 是 mach absolute ticks；`VTCompressionSession` 要求每次 PTS 严格递增，`.idle` 重编码易触发重复 PTS 或码率虚高，直接丢弃。
4. **颜色**：`pixelFormat='420v'` 时 `colorMatrix` 设 BT.709 且 VT Session 同步设置 `YCbCrMatrix/ColorPrimaries/TransferFunction`（见 `02-codec-quality.md`），避免默认 BT.601 偏色。首版统一 `.SDR` 保稳定，不做 HDR。
5. **权限与签名**：发布 `.app` 避免 ad-hoc 重签名导致 TCC 记录失效；无开发者证书时优先 `SCContentSharingPicker` 交互授权，或尝试固定自签名证书。实现 `stream(_:didStopWithError:)` 处理权限撤销/锁屏。

## 6) 参考链接
- `SCStreamConfiguration`：https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration
- `SCShareableContent`：https://developer.apple.com/documentation/screencapturekit/scshareablecontent
- `SCStreamFrameInfo`：https://developer.apple.com/documentation/screencapturekit/scstreamframeinfo
- `SCContentSharingPicker`：https://developer.apple.com/documentation/screencapturekit/sccontentsharingpicker
- `VTCompressionSession`：https://developer.apple.com/documentation/videotoolbox/vtcompressionsession
- WWDC22 Session 10156：https://developer.apple.com/videos/play/wwdc2022/10156/

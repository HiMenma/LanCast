# 补充硬件验证记录（主代理 Alma 在 swarm 汇总后亲自实测）

以下全部是 2026-12-30 在本机 Mac 与 SSH 到 `win-ai` 上直接跑探针得到的一手结果，用于修正各子报告之间的冲突与假设。所有临时探针、任务与测试文件均已清理，未改系统显示设置、未停任何已有服务（`Add-AppxPackage -RegisterByFamilyName` 尝试失败未产生任何变更）。

## 1. Windows 工具链与系统解码器（硬边界）

1. `win-ai` 上 Rust **只有 rustup shim，没有任何安装的工具链**（`rustup toolchain list` = `no installed toolchains`，`rustc -vV` 直接报错），且无 MSVC `cl.exe`/`link.exe`/`vswhere.exe`/`cmake`。
   → **不要走 Rust/C++ 在 `win-ai` 原生编译**，也不要求用户装几 GB 的 VS Build Tools。Windows 二进制统一在 Mac 上 **`GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build`** 交叉编译（或纯 Go 零 cgo 依赖）。
2. `MFTEnumEx` 精确探测（GUID `MFT_CATEGORY_VIDEO_DECODER = d6c02d4b-6833-45b4-971a-05a4b04bab91`，输入 `MFVideoFormat_*`、输出 `MFVideoFormat_NV12` = `3231564e-0000-0010-8000-00aa00389b71`。**正确 `MFVideoFormat_HEVC` = `43564548-0000-0010-8000-00aa00389b71`**（`FCC('HEVC')` 小端 Data1 是 `0x43564548`；`43455648` 是错的对应 `'HVEC'`）；`MFVideoFormat_H264` = `34363248-0000-0010-8000-00aa00389b71`）：
   - `MFVideoFormat_HEVC` → NV12：用**正确** `43564548` 最终复测 `flags=0`、`flags=4`、`flags=0x3f` 均 **`count=0`**；直接 `CoCreateInstance` 官方 HEVC MFT **`CLSID_MSH265DecoderMFT`**（真实常量名没有 C，GUID **`420a51a3-d605-430c-b4fc-45274fa6c562`**）返回 **`0x80040154`（`REGDB_E_CLASSNOTREG` 类未注册）**——铁证 HEVC MFT 未注册，不是 GUID 笔误。
   - `MFVideoFormat_H264` → NV12：`flags=0` **count=1**、`flags=4`（hardware）**count=0**（内置 `CLSID_CMSH264DecoderMFT = 62ce7e72-4c71-4d20-b15d-452831a87d9d`，`CoCreateInstance` 成功！）。实测输入 available type：0 = `34363248`（Annex B H.264）、1 = `3f40f4f0`（`H264_ES`），2 返回 `0xc00d36b9`（`MF_E_NO_MORE_TYPES`）；未设 `SetInputType` 前 `GetOutputAvailableType` 返回 `0xc00d6d60`（`MF_E_TRANSFORM_TYPE_NOT_SET`）。是否走 DXVA 要用 `MFCreateDXGIDeviceManager` + `MFT_MESSAGE_SET_D3D_MANAGER` 实测输出是否 `IMFDXGIBuffer`。
   - 上述实测同时验证了 `win-com-vtable-ref.md` 程序解析槽位号（`GetGUID=10`、`GetInputAvailableType=13`、`GetOutputAvailableType=14`）准确无误。SSH Session 0 与 Session 1 结果一致。
   - `Add-AppxPackage -RegisterByFamilyName -MainPackage Microsoft.HEVCVideoExtension_8wekyb3d8bbwe` 在 SSH 中失败：`HRESULT 0x80070005` 拒绝访问（包文件虽在 `C:\Program Files\WindowsApps\...` 但只注册给 `WsiAccount`）。
   → **MF HEVC MFT 不能作为 `win-ai` 上的依赖**；GPU 本身 HEVC 硬解正常（子代理 2 实测 FFmpeg `-hwaccel d3d11va` 解 4K60 HEVC Main 输出 `d3d11(tv)` 达 **176 fps**）。HEVC 在 Windows 上走 FFmpeg `d3d11va` 硬解后端（或 Milestone 0 验证其管道延迟）；H.264 走纯 Go MF MFT 后端。

## 2. Windows Session 1 无窗拉起与 DPI / 显示器（实测跑通！）

### 失败的姿势（排雷记录）
- PowerShell 里 `& $exePath ...` 运行 **`winexe`（GUI 子系统）程序时 PowerShell 不会等待它退出**，立即读输出文件会读到不存在 → 等它要用 `Start-Process -Wait` 或直接跑 console exe。
- `C#` 探针在 `EnumDisplayMonitors` 回调内调用 `GetDpiForMonitor`（误标 `[DllImport("user32.dll")]`，实际导出在 **`shcore.dll`**）→ 回调内 `EntryPointNotFoundException` 跨 native 回调边界直接 fastfail，进程退出码 **`0xC000041D` / `-1073740771`**，`try/catch` 抓不住！纯 Go 调 `SyscallN` 不会有异常跨栈问题，但**调任何 Win32 API 前确认所属 DLL**（`GetDpiForMonitor` 在 `shcore.dll`，`SetProcessDpiAwarenessContext`/`GetDpiForWindow` 在 `user32.dll`）。
- 把 exe 放在 `C:\Windows\Temp\<新建目录>` 下用计划任务以普通交互 token（`RunLevel Limited`）启动 → 报 **`LastTaskResult = 0x80070005`（拒绝访问）**（ACL 不允许标准用户执行该新建目录中的文件）。
- 在 PowerShell 中用嵌套转义引号拼 `schtasks.exe /TR` 容易把参数引号搞坏。

### 验证成功的姿势（实测 `LastTaskResult = 0x0`、`session = 1`、`user = Menma`）
- exe 放在 **`C:\Users\Menma\AppData\Local\LanCast\`**（Menma 完全拥有）。
- 用 `winexe`（Go 编译 `-ldflags "-H windowsgui"`）**完全不弹控制台黑窗、屏幕上无任何多余闪烁**。
- PowerShell 脚本（存成 `.ps1` 文件 `scp` 过去执行，参数分离不嵌套引号）：
  ```powershell
  $exe = 'C:\Users\Menma\AppData\Local\LanCast\receiver.exe'
  $action = New-ScheduledTaskAction -Execute $exe -Argument '<args 字符串>' -WorkingDirectory (Split-Path $exe)
  $principal = New-ScheduledTaskPrincipal -UserId 'Menma' -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName 'LanCast-Receiver' -Action $action -Principal $principal -Force | Out-Null
  Start-ScheduledTask -TaskName 'LanCast-Receiver'
  # 验证：Get-Process receiver | Select Id, SessionId  -> SessionId == 1
  ```

### 显示器与 DPI 实测输出（Session 1 内运行，PMv2 设置后）
```
session=1 user=Menma pmv2Set=True dpiSys=168 sysMetrics=3840x2160
mon rect=0,0 3840x2160 flags=1(MONITORINFOF_PRIMARY) dpi=168
```
- `win-ai` 当前**只有 1 块活动显示器**：物理 4K 屏在 `(0,0)`，大小精确 **`3840×2160`**，DPI = **168（175% 缩放）**。
- 不设 PMv2（默认 unaware）时 `sysMetrics` 在 Session 0 是 `1024×768`，Session 1 会被虚拟化成非物理像素值 → **PerMonitorV2 必须在 `CreateWindowEx` 之前生效**（`.syso` manifest + `SetProcessDpiAwarenessContext(-4)` 双保险），窗口直接铺满 `rcMonitor`（`0,0,3840,2160`）。

## 3. M3 VideoToolbox 编码补充实测与两个编码大坑

### 实测流属性确认
用 `VTCompressionSession` 创建 HEVC Main、`pixelFormat = '420v'`（`kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange`）、设 Session 颜色键 `ColorPrimaries/TransferFunction/YCbCrMatrix = ITU_R_709_2` 输出码流，`ffprobe` 实测：
```
codec_name=hevc
profile=Main
width=3840
height=2160
pix_fmt=yuv420p
color_range=tv
color_space=bt709
```
颜色与 range 完全符合设计目标（BT.709 / TV limited）。

### 编码吞吐与 `PrioritizeEncodingSpeedOverQuality` 关系（测试图不同会有差异，供参考）
在 3420×2214 NV12 IOSurface 输入、60Mbps、无 B 帧下喂 120 帧（合成条带图案）：
- `HEVC speedPrio=true`：吞吐 **74.2 fps**
- `HEVC speedPrio=false`（默认质量优先）：吞吐 **45.9 fps**（<60fps，掉帧！）
- `H.264 High speedPrio=true`：吞吐 **56.8 fps**（<60fps 临界）
- `H.264 High speedPrio=false`：吞吐 **54.4 fps**（<60fps）

子代理 2 另一次测试（3840×2160、其他图案/配置）测得 HEVC 流水 87.6 fps、H.264 56.9 fps。
→ **两个重要结论**：
1. **HEVC 必须开 `PrioritizeEncodingSpeedOverQuality = true`**（默认 `false` 在 M3 4K 上可能压不满 60fps！），`RealTime = true`、`AllowFrameReordering = false`。
2. **H.264 在 M3 上编码 3420×2214/3840×2160 很可能顶不住稳定 60fps**（约 54~57fps 临界）。这印证了 **HEVC 优先**的必要性；H.264 作为回退档位（若必须 H.264 且帧率掉，可以提供发送端轻度预缩放或按实测帧率自适应）。

### 测延迟时容易踩的两个 Swift/VT 坑（Milestone 0 别再犯）
1. `CVPixelBufferPoolCreate` 的属性字典必须带 `kCVPixelBufferWidthKey` 和 `kCVPixelBufferHeightKey`，否则报 `Cannot create CVPixelBufferPool with no kCVPixelBufferWidthKey` 并直接 SIGTRAP。
2. 若给 `VTCompressionSessionEncodeFrame` 传**伪造的理想 60fps 等距 PTS（从 0 开始的 i/60）**，而实际喂帧速度没跟上 60fps，编码器会按 `RealTime` 时间轴等待对齐 PTS，测出 **80ms 假延迟**！测真实编码延迟与吞吐时：用 SCK 真实采集 `CMSampleBufferGetPresentationTimeStamp`（或与实际提交一致的单调主机时钟 `CMClockMakeHostTimeFromSystemUnits(mach_absolute_time())`），并且在 CPU 预生成好测试像素缓冲，不要一边跑百万次 `memset` 一边塞帧，统计稳态段（去掉前 30 帧预热）吞吐 fps 与 `callbackTime - submitTime` p50/p95。

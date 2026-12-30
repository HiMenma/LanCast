# 分辨率、HiDPI、缩放与无失真画质专项调研

## 1. 核心结论

1. **采集端按 backing 像素 1:1 采集**：`width = round(pointsW × backingScaleFactor)`，`height` 同理，不让 SCK 做缩放（SCK 缩放滤波核未公开，黑盒不可控）。注意本机默认档：逻辑 `1710×1107 pt @2x`，backing `3420×2214 px`（比例 1.5447），物理面板是 `2880×1864`；SCK 取到的是 backing 帧缓冲。
2. **全链路只做一次几何缩放，放在接收端显示 shader**：SCK 1:1 → 编码 → 解码 → YUV→RGB + 等比缩放/留黑边 → PerMonitorV2 物理像素窗口上屏。**禁止非等比拉伸**，默认禁止 aspect-fill 裁切（会裁掉菜单栏/Dock）。
3. **缩放核默认 Mitchell-Netravali（B=1/3, C=1/3）+ 轻度 CAS 锐化（sharpness 0.15~0.20，仅锐化 `noScaling=true`）**，Catmull-Rom（B=0, C=0.5）作可选更锐档。
4. **首版不做虚拟 16:9 屏 / 不改系统显示模式**：本机没有任何原生 16:9 HiDPI 模式；虚拟屏私有 API 在 macOS 26/27 有稳定性与镜像 UX 陷阱，首版用 Aspect-Fit 纯黑边 + HUD 几何信息显示解决。

## 2. 本机与 win-ai 实测、黑边数学

### 本机 Mac
- `NSScreen.frame = (0,0,1710,1107)`，`backingScaleFactor = 2.0`，backing 像素 `3420×2214`（比例 **1.5447**）；`SCDisplay.width/height = 1710/1107`（points）。
- 注意 `CGDisplayPixelsWide` 在 HiDPI 下实测返回 `1710`（点等效值），真实 backing 像素要用 `CGDisplayMode.pixelWidth` 或 `NSScreen` points × `backingScaleFactor`。
- `CGDisplayCopyAllDisplayModes` 去重共 23 个模式，只有 **16:10 系与刘海比例系**，**没有任何 16:9 模式**（没有 3840×2160 / 2560×1440 / 1920×1080 HiDPI）。

### 典型 Mac 投到 3840×2160 的 Aspect-Fit 计算
`s = min(3840/W, 2160/H)`，有效面积占比 = 画面像素 / (3840×2160)：

| 源配置 | points @倍率 | backing px | 精确宽高比 | 4K 显示画面 px | 黑边位置与各宽 px | 有效面积 |
|---|---|---:|---:|---:|---|---:|
| Air M2/M3 常见默认 scaled | 1470×956 @2x | 2940×1912 | 1.5377 | 3321.3×2160 | 左右各 259.3 | 86.49% |
| Air 13 原生 2x | 1280×832 @2x | 2560×1664 | 1.5385 | 3323.1×2160 | 左右各 258.5 | 86.54% |
| **本机当前默认档** | **1710×1107 @2x** | **3420×2214** | **1.5447** | **3336.6×2160** | **左右各 ~251.7** | **86.89%** |
| MBP 14 原生 | 1512×982 @2x | 3024×1964 | 1.5397 | 3325.8×2160 | 左右各 257.1 | 86.61% |
| MBP 16 原生 | 1728×1117 @2x | 3456×2234 | 1.5470 | 3341.5×2160 | 左右各 249.2 | 87.02% |
| 16:10 Retina | 1440×900 @2x | 2880×1800 | 1.6000 | 3456×2160 | 左右各 192.0 | 90.00% |
| Studio Display / iMac 5K | 2560×1440 @2x | 5120×2880 | 1.7778 | 3840×2160 | 0 | 100% |
| 外接 4K HiDPI | 1920×1080 @2x | 3840×2160 | 1.7778 | 3840×2160 | 0 | 100% |
| 21:9 超宽屏 | 3440×1440 pt | 3440×1440 | 2.3889 | 3840×1607.4 | 上下各 276.3 | 74.42% |

- 非等比拉伸（如 2560×1664 拉满 4K）：横向 1.5x、纵向 1.2981x，横向多放大 **15.56%**，圆变椭圆，**绝对禁止**。
- Aspect-Fill 裁切（2560×1664 铺满）：裁掉上下各 168px（共 13.46% 高度），菜单栏与 Dock 被裁掉，**桌面投屏默认禁用**（可留作显式用户选择的非默认选项，默认必须 Aspect-Fit）。

### win-ai DPI 与坐标实测（结合主代理补充实测）
- 注册表 `AppliedDPI = 168`（**175% 缩放**），主代理在 Session 1 实测确认 `GetDpiForSystem()`/`GetDpiForMonitor()` 均为 **168**，物理显示器 `rcMonitor=(0,0,3840,2160)`（只有 1 块活动显示器，虚拟适配器当前无活动桌面）。
- **PerMonitorV2 是生死线**：Session 0 DPI-unaware 下 `GetSystemMetrics` 只有 `1024×768`；在 Session 1 调 `SetProcessDpiAwarenessContext(-4)` 后 `sysMetrics` 精确变为 `3840×2160`。若窗口进程 DPI-unaware，Windows 会把窗口尺寸按 175% 虚拟化再让 DWM 拉伸到 4K，自研 shader 再锐也全糊，或硬编码 3840×2160 变成 6720×3780 溢出。
- 正确做法：① exe manifest `<dpiAwareness>PerMonitorV2</dpiAwareness>`（用 `goversioninfo` 在 Mac 预生成 `.syso` 嵌入）；② 代码创建窗口前调 `SetProcessDpiAwarenessContext(-4)`；③ `WS_POPUP` 铺满目标 `GetMonitorInfoW.rcMonitor`；④ 启动断言 `GetClientRect` == 3840×2160 并把 `GetDpiForWindow`、`GetClientRect` 写进 `stats.json` 和 HUD。

## 3. SCK 缩放语义实测（本机真跑 SCK 结果！）

来源：`SCStream.h` 头文件 + 本机真跑 SCK（源 `1710×1107 pt`，backing `3420×2214`，BGRA）：

| SCK 配置 | 输出 CVPixelBuffer | `ContentRect` / `ContentScale` | 结论 |
|---|---|---|---|
| `3420×2214`，`best`，`stf=false` | **3420×2214** | `ContentScale=1` | **严格 1:1** |
| `3840×2160`，`stf=false`/`true`，`AR=true` | `3840×2160` | 逻辑表面 `1920×1080pt` 内 `ContentScale=0.97561` | SCK 内部发生了非 1:1 重采样 + 留透明黑边！ |
| `3840×2160`，`AR=false` | `3840×2160` | `ContentRect=1920×1080` | **直接拉伸铺满 16:9**！ |

- `preservesAspectRatio`（默认 YES）决定拉不拉伸，`scalesToFit` 不是等比黑边开关。
- SCK 缩放产生的黑边像素实测为 `BGRA=(0,0,0,0)`（**alpha=0 透明黑**！若编码器预乘或 alpha 处理不当，黑边可能偏灰/异常）。所以我们**永远不让 SCK 缩放留边**：采集设精确 backing 像素 1:1（此时 `ContentScale=1`），黑边在**接收端 RGB 域**用 clear `(0,0,0,1)` 画，最纯最稳。
- `SCStreamFrameInfo` 没有光标位置键。

## 4. 为什么不做虚拟 16:9 / 16:9 HiDPI 模式（结论依据）

- 原生模式：本机 `CGDisplayCopyAllDisplayModes` 已证明无 16:9 模式；BetterDisplay Flexible Scaling 加自定义比例需改显示 override 且内建屏要重启。
- `CGVirtualDisplay` 私有 API：不需要关 SIP，但：
  - **镜像方向极易搞反**：`CGConfigureDisplayMirrorOfDisplay(config, target, master)` 中第一个 display 是被投目标。物理屏做 master + 虚拟 16:9 屏做 target 只是把 16:10 桌面镜像一份到虚拟屏（黑边照旧）；想让虚拟屏成为 16:9 工作桌面，要么用户在 Mac 物理屏上**看不到自己在操作哪个桌面**（鼠标点在虚拟扩展屏上看不见），要么把物理屏镜像到虚拟屏（物理屏布局/matte/主屏被改动，退出必须精确恢复）。
  - macOS 26/27 稳定性问题：`go-macos/virtualdisplay` 实测改模式后释放对象屏不消失直到进程退出、CGDisplay 缓存导致后续枚举异常；BetterDisplay issues #5672（WindowServer 崩溃）、#5954/#5955（macOS 27.2 虚拟屏镜像黑屏/指针消失）。
  - 结论：**首版坚决不碰虚拟屏与镜像，保持系统显示配置 100% 干净**（退出投屏后用户桌面布局零变化）。

## 5. 缩放核、CAS、色度、黑位与光标

- **Mitchell vs Catmull-Rom**：都是 4×4（16 taps）三次卷积核。默认 **Mitchell B=1/3, C=1/3**（B、C 值直接代入标准三次 B 样条基函数公式生成 4 段多项式权重），振铃/白边少；Catmull-Rom 更锐但 halo 明显。做 16 次 `SampleLevel(samp, uv, 0)`（关闭 mip 用 0 级纹理），或用 4-tap bilinear 折叠优化。缩小时注意支撑域（Mitchell 核宽 2 源像素，缩小比例 `s<1` 时采样间隔乘 `max(1, 1/s)` 扩支撑抗摩尔纹）。
- **AMD FidelityFX CAS（MIT 已核实）**：
  - `CasFilter(..., noScaling=true)` 是 **sharpen-only**（更快质量更好），3×3 邻域有效 5 次读取。
  - `ffx_a.h` 只有 `A_CPU/A_GLSL/A_HLSL` **没有 Metal 分支**——Windows HLSL 直接用参考公式（自行实现基于公开 MIT 算法的 shader 并保留版权说明），macOS Metal 路径若做 CAS 需手写 MSL 版本。
  - **Sharpness 参数陷阱**：`CasSetup` 中 `sharp = -1 / lerp(8.0, 5.0, saturate(sharpness))`，传 `0` **不等于关闭锐化**！用户选「关闭锐化」时必须**直接跳过 CAS Pass**；开启时 `sharpness` 建议默认 `0.15`（可 0.15~0.25 调）。
  - CAS 要求**线性光输入**：管线做成 Pass 1（YUV→RGB Mitchell 缩放到 `RGBA16Float` 或线性空间纹理，黑边区域处理）→ Pass 2（CAS sharpen-only 写到 backbuffer，并对 letterbox 区域做 mask/Clamp 保护避免黑边边缘出亮线）；或者直接简化：在 Pass 1 完成缩放并直接输出非线性 RGB 到 backbuffer（Mitchell 自带边缘对比度保持），CAS 作为可开关的额外 Pass（默认轻度 0.15，若发现过冲/白边则默认关 CAS 只留 Mitchell，用清晰度截图对比决定！）。
- **黑位黑边**：黑边在 RGB 域 clear `(0,0,0,1)`，绝不由 limited range YUV 黑（Y=16）错误直通成 RGB `16/255` 深灰。
- **光标**：P0 用 `showsCursor = true`（形状完全正确、零额外协议，光标随画面缩放与编码走）；side-channel 光标坐标独立绘制留作 P1 可选增强，不作为首版阻塞项。

## 6. 可量化清晰度验收 SOP（全部满足才算过）

### 测试画面（发送端内置测试图案模式 / 测试窗口）
生成高分辨率（覆盖源 backing 尺寸或全屏 4 页可切）测试页，按物理 backing 像素绘制：
1. **几何/摩尔纹页**：1px 黑白棋盘格块、1px 竖/横线阵列（间距 2/3/4px）、精确 `200×200` backing 像素黑色实心方块与正圆。
2. **色度页**：黑底 1px 红/绿/蓝细线、白底 1px 彩色细线、彩色文字混排。
3. **文字页**：11pt / 13pt / 16pt 中文黑体与 Menlo 代码（深浅背景 + 红/绿/蓝语法高亮）。
4. **灰阶白位页**：RGB 0/16/128/235/255 灰阶块 + 大面积纯黑 `#000` 与纯白 `#FFF`。

### 抓屏证据（Windows 交互会话内 + 接收器自截图）
- **主证据用接收器自身 backbuffer 截图**（`Present` 前 `CopyResource` 到 `D3D11_USAGE_STAGING` + `D3D11_CPU_ACCESS_READ` 纹理，`Map` 后写 BMP 文件——写 BMP 最零依赖，Go 20 行搞定，传回 Mac 用 `sips` 转 PNG 后用 Read 看图，或用 Python/Pillow 像素统计）。比 SSH 里 `gdigrab` 可靠得多（Session 0 `gdigrab` 实测报 error 5）。
- 同时自检上报 JSON：`dpiAwareness`、`dpiForWindow`、`clientRect`、`windowRect`（`DwmGetWindowAttribute`）、源像素尺寸、目标视口 `dstRect`、黑边矩形、缩放倍率。

### 量化门槛（脚本断言 + Claude Read 看图双重验收）
| 指标 | 通过标准 |
|---|---|
| DPI 与像素 1:1 | `clientRect` == `3840×2160`，`dpiForWindow` == 168，进程 PMv2=true；SCK 输出缓冲尺寸 == 设定 backing 像素 |
| 几何不失真 | 实际显示宽高比与源宽高比相对误差 **< 0.5%**；`200×200` 测试方块在截图中实测宽高差 **≤ 2px** |
| 黑边纯黑且对称 | 黑边区域 RGB 均值 **≤ 1**、最大 **≤ 3**（不能是 `16` 深灰！）；左右黑边宽度对称差 ≤ 2px |
| 黑白位与中性灰 | 纯白块 RGB 均值 **≥ 250**，纯黑块 **≤ 3**，中性灰块 `max(|R-G|,|R-B|) ≤ 4`（无 BT.601/709 混淆偏色、无发灰） |
| 文字清晰度 | 文本 ROI 与离线同源参考缩放图对比 SSIM **≥ 0.95**（有损编码合理阈值），且肉眼检查无明显模糊/重影/绿边 |
| 非 16 倍数边缘干净 | 3420×2214 源编码解码后，画面右边缘与下边缘无绿线/灰线 padding 杂边 |
| 实时性 | 20s 连续投屏接收端 `decodeFps ≥ 55`，渲染队列深度 ≤ 2（不累积延迟） |

参考链接：
- `SCStreamConfiguration`：https://developer.apple.com/documentation/screencapturekit/scstreamconfiguration
- Windows High DPI 指南：https://learn.microsoft.com/en-us/windows/win32/hidpi/high-dpi-desktop-application-development-on-windows
- FidelityFX CAS（MIT）：https://github.com/GPUOpen-Effects/FidelityFX-CAS

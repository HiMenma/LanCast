# LanCast Milestone 0 基准实测（2026-12-30，真机数据）

所有数字均为本机（Apple M3 MacBook Air，macOS 27.3.1，内建屏 backing `3420×2214 @60Hz`）与 `win-ai`
（Ryzen 5 5600X + RX 6750 GRE 12GB，Win11 Pro，3840×2160@60Hz，DPI 168 / 175%）真实运行得到，未做任何修饰。

## 1. 屏幕录制 TCC 权限

```
$ swiftc -O tcc.swift -o tcc && ./tcc
preflight=true
```
本会话 shell（herdr）已继承屏幕录制授权，`CGPreflightScreenCaptureAccess() == true`，SCK 可 1:1 采集。
注意：ad-hoc 签名重编译会改变 cdhash，TCC 授权可能失效；App 交互使用 `SCContentSharingPicker` 作为兜底入口。

## 2. Mac 端 SCK 1:1 采集 → VideoToolbox 硬编（真实屏幕 + 动画测试图，5 秒）

探针：`work/m0/bench.swift`（全屏动画测试图窗口 + `SCStream` `3420×2214` `'420v'` BT.709 + `VTCompressionSession`
`RealTime=true`、`AllowFrameReordering=false`、`AverageBitRate=60_000_000`、`MaxAllowedFrameQP=32`、
`MaxKeyFrameInterval=120` / `2.0s`、颜色三键 BT.709）。PTS 使用 SCK 真实采集时间戳，延迟 = 编码回调时刻 − 提交时刻（mach ticks）。

| 配置 | 采集 FPS | 编码 FPS | 稳态编码延迟 P50 / P95 | 稳态平均 | 平均码率（该测试图） | IDR 平均大小 |
|---|---:|---:|---:|---:|---:|---:|
| HEVC Main `speedPrio=true`（推荐） | 56.5 | 56.5 | 13.1 / 24.6 ms | 16.8 ms | 10.9 Mbps | 195.7 KB |
| HEVC Main `speedPrio=false` | 55.0 | 55.0 | 49.1 / 56.1 ms | 49.5 ms | 9.7 Mbps | 191.3 KB |
| H.264 High `speedPrio=true` | 56.7 | 56.7 | 28.1 / 50.7 ms | 33.5 ms | 4.5 Mbps | 116.7 KB |

命令（每条 5 秒左右）：
```
./bench --codec hevc --speedprio 1 --seconds 5 --out hevc.annexb --label hevc-sp1
./bench --codec h264 --speedprio 1 --seconds 5 --out h264.annexb --label h264-sp1
./bench --codec hevc --speedprio 0 --seconds 4 --label hevc-sp0
```
结论：
- `PrioritizeEncodingSpeedOverQuality=true` 对 HEVC 是必须的（关闭后稳态延迟从 16.8ms 恶化到 49.5ms）。
- HEVC 编码延迟显著低于 H.264（16.8ms vs 33.5ms）。
- 导出码流经 `ffprobe` 校验：`hevc Main / yuv420p / color_range=tv / color_space=bt709 / 3420×2214`，`h264 High` 同规格。
- 采集 FPS 为 56.5 而非 60 的原因是测试图窗口用 60Hz Timer 重绘 + SCK 对无变化帧（.idle）不产帧，并非编码器吞吐上限。

## 3. Windows 端 FFmpeg 管道解码基准（win-ai 真机）

码流：第 2 节导出的真实 `3420×2214` HEVC / H.264 Annex B（180 帧）`scp` 到
`C:\Users\Menma\AppData\Local\LanCast\bench\`。探针 `work/m0/ffbench`（Windows 控制台 exe，60fps 实时喂流，
并发读 stdout NV12 帧，统计 产出 FPS 与「写完一帧 → 读满该帧 NV12」延迟）。

### 3.1 Lookahead 测试（只写第 0 帧等 300ms，再写第 1 帧等 500ms）

所有变体（A/B/C/D/E/F/G/H/I，含 `-fflags +nobuffer -flags low_delay -threads 1`）在写入前 2 帧后
**均未输出任何 NV12 帧**（`outputAfterFrame0Only=0, outputAfterFrame1=0`）。`-fflags +nobuffer` 还会导致
HEVC 参考帧丢失（`Could not find ref with POC`）而无法解码。裸 HEVC 管道**存在帧级 lookahead**。

### 3.2 吞吐与逐帧延迟（420 帧 @60fps，20 秒内）

| 变体 | 参数要点 | 产出 FPS | 延迟 P50 | 延迟 P95 | 说明 |
|---|---|---:|---:|---:|---|
| A | `-hwaccel d3d11va -hwaccel_output_format nv12` | 54.5 | 244.4 ms | 900 ms | 默认帧线程，稳定滞后 ~15 帧 |
| B | A + `-fflags +nobuffer -flags low_delay` | 0.1 | — | — | nobuffer 丢参考帧，不可用 |
| C | B + `-threads 1` | 0.1 | — | — | 同上 |
| E | `-threads 1` | 37.4 | 123.7 ms | 885 ms | 单线程仍滞后 ~7 帧，且管道吞吐不足 |
| F | `-flags low_delay` | 38.0 | 125.5 ms | 900 ms | 无明显改善 |
| G | `-threads 1 -flags low_delay` | 38.9 | 123.7 ms | 862 ms | |
| H | `-threads 2` | 40.3 | 142.4 ms | 826 ms | |
| U | `-threads 1 -probesize 32 -analyzeduration 0` + d3d11va | 37.3 | 123.5 ms | — | 去掉 probe 预读后启动变快，稳态滞后仍 ~7 帧 |
| V | 同上但软件解码（无 hwaccel） | 46.9 | 52.4 ms | — | 吞吐不够 60fps |
| 对照（Mac 本机 ffmpeg 9.1 软解） | `-threads 1 -probesize 32 -analyzeduration 0` | 43.9 | 43.4 ms | — | 说明帧线程与管道本身带来数十 ms 滞后 |

P95 包含测试结束 drain 阶段的等待（1.5s），不具参考意义；稳态 P50 是核心指标。

### 3.3 结论（Milestone 0 定稿）

1. **FFmpeg `d3d11va` 管道后端在 4K60 下不满足低延迟要求**：最佳配置（`-threads 1 -probesize 32 -analyzeduration 0`）
   稳态滞后仍 ~123ms，产出仅 ~37fps（NV12 每帧 11.36MB 经 Windows 匿名管道 + GPU→CPU 拷回成为瓶颈）；
   默认帧线程更是 ~244ms / ~54fps。因此它只作为 **HEVC 可选/兼容后端**保留，不作为默认。
2. **Windows `auto` 默认选择 `H.264 High + MF MFT`**（前提：后续 `internal/win` MF 后端实测吞吐 ≥58fps 且延迟低；
   实测结果见第 4 节）。发送端编码格式协商顺序：`auto` 时优先 `h264`（Windows 目标）→ 不可用再 `hevc`；
   用户可手动切 HEVC（走 FFmpeg 管道，UI 会提示延迟更高）。
3. Mac 端 HEVC 编码延迟更低，但为了 Windows 端 4K60 低延迟闭环，Mac→Windows 默认走 H.264 High；
   Mac→Mac 默认走 HEVC（两端都是 VT 硬解，延迟最低）。

## 4. Windows MF MFT 解码基准（H.264 High，win-ai 真机实测）

实现：`internal/win/decoder_mf.go`（纯 Go COM，`CoCreateInstance(CLSID_CMSH264DecoderMFT)` → `SetInputType` →
`MFCreateDXGIDeviceManager` + `SetD3DManager` → `SetOutputType(NV12)` → `MF_TRANSFORM_ASYNC_UNLOCK` +
`CODECAPI_AVLowLatencyMode`）。测试命令（经 Session 1 计划任务运行）：

```
receiver.exe --self-test-decode C:\Users\Menma\AppData\Local\LanCast\bench\h264.annexb ^
  --selftest-codec h264 --decoder mf --src-w 3420 --src-h 2214 --snapshot-path data\snap_decode.bmp
```

实测输出：
```
stream h264.annexb: 180 access units, codec=h264 decoder=mf
burst: 180 in -> 164 out in 0.480s (341.4 fps)
paced: 300 in -> 298 out in 4.984s (59.8 fps)
DECODE SELFTEST OK path=mf-h264-dxva burstOut=164 pacedOut=298 pacedFps=59.8 decodeMsAvg=2.67 p95=4.63
```

| 指标 | 实测值 |
|---|---:|
| 解码路径 | **`mf-h264-dxva`**（输出 `IMFDXGIBuffer` → `CopySubresourceRegion` 到自有 NV12 纹理池） |
| 突发吞吐（180 帧连喂） | 341 fps（尾部 16 帧仍在 MFT 异步队列中，非实时场景） |
| 60fps 实时喂 300 帧（5s） | 产出 298 帧 = **59.8 fps**（末尾 2 帧在流水线内） |
| 单帧 `Decode` 调用耗时 | 平均 **2.67 ms**，P95 **4.63 ms** |
| 渲染 | `snap_decode.png` 经 Read 看图：颜色/几何/黑边正常，MF DXVA 路径解码正确 |

**Milestone 0 最终定稿**：Windows `auto` 默认 = **H.264 High + MF MFT（DXVA GPU 路径）**；HEVC 仅在用户手动选择
`--codec hevc`/`--decoder ffmpeg` 时走 FFmpeg 管道后端（延迟 ~123ms，见第 3 节，不作为默认）。Mac→Mac 默认 HEVC（两端 VT 硬解）。

### 补充：ICodecAPI 低延迟参数类型与端到端最终验证（实测定稿）
- Windows 自带 H.264 MFT 的 `CODECAPI_AVLowLatencyMode` 不接受 `VT_BOOL`（返回 `0x80070057 E_INVALIDARG`），必须传 **`VARIANT{vt: VT_UI4, ulVal: 1}`**；传对之后 `drainOutput` 才不再按 16 帧 look-ahead 攒批，`decodeFps` 从 ~30 提升到 **58~60 fps**。
- Mac 发送端软件管线最终实测（M3 → win-ai，H.264 High + MF DXVA，Wi-Fi）：
  - 测试图案窗口采集（`--source patternWindow`，25 秒连续推流）：稳态 `decodeFps` 均值 **57.0 fps**，`pipelineP50Ms` **~22 ms**、`pipelineP95Ms` **~25 ms**；1920×1080 / 3840×2160 backbuffer 黑边 RGB 均值 **0.0 / 最大 0**，左右对称误差 **1 px**。
  - 真实桌面 SCK 采集（3420×2214 → 3840×2160）：解码 **58.0 fps**、`pipelineP50Ms` **22.1 ms**（亮屏有内容更新时；静态桌面 SCK 自动降帧到 ~30 fps 属系统行为）。
- 颜色链路踩坑记录（实测根因）：SCK 采集只设 `colorMatrix = ITU_R_709_2` 而不设 `colorSpaceName = CGColorSpace.sRGB` 时，输出的是 **Display P3 原色分量按 709 系数直接编码的 YUV**（纯红实测 YUV `(101,98,205)` 而非 `(63,102,240)`）；必须两者同时设置，红/绿/蓝/灰方块在 4K backbuffer 实测全部回到正确色值。
- `win-ai` 未安装微软 HEVC 视频扩展（MF HEVC `CoCreateInstance` 返回 `0x80040154 REGDB_E_CLASSNOTREG`），故 Windows 端 HEVC 只能走 FFmpeg 管道后端（本机实测解码吞吐 ~4 fps 级别、延迟高），再次印证 Mac→Win 默认 H.264 High + MF MFT 的必要性。

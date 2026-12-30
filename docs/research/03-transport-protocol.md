# 传输协议、抗丢包机制与端到端延迟预算调研

## 0. 核心结论

- 推荐**自研精简 UDP 视频协议 + 分组 RS-FEC + 有界 NACK + IDR 请求节流**；媒体面绝不用 TCP/SCTP 重传；控制面独立通道。
- **`moonlight-common-c` 是 GPL-3.0（不是 MIT）**，且只是 GameStream 客户端接收端库（没有 Mac 发送端）；它的视频恢复是 **RS-FEC + ENet 上的 RFI/IDR**，**没有 RTP NACK 重传**。本项目自研协议，不链接任何 GPL 库。

## 1. 许可证核实表（均核对仓库原文）

| 组件 | 准确许可证 | 说明与链接 |
|---|---|---|
| `moonlight-common-c` | **GPL-3.0** | [LICENSE.txt](https://github.com/moonlight-stream/moonlight-common-c/blob/master/LICENSE.txt)（文件名是 `LICENSE.txt`），`spdx_id=GPL-3.0` |
| Sunshine | **GPL-3.0** | 单独安装官方程序做外部基准测试无碍，但不链接/内嵌其代码：https://github.com/LizardByte/Sunshine/blob/master/LICENSE |
| `moonlight-qt` | **GPL-3.0** | 仅作算法与 shader 思路参考（如 chroma siting 偏移、AMD CopySubresourceRegion 策略），不整段复制 GPL 代码进仓库：https://github.com/moonlight-stream/moonlight-qt/blob/master/LICENSE |
| `libsrt` | **MPL-2.0** | https://github.com/Haivision/srt/blob/master/LICENSE |
| `pion/webrtc` | **MIT** | https://github.com/pion/webrtc/blob/master/LICENSE |
| `quic-go` / `quinn` | MIT / MIT OR Apache-2.0 | 不采用于 v1 视频面 |
| FidelityFX CAS | **MIT** | `ffx_cas.h` 头部明确 MIT，可集成并保留版权头：https://github.com/GPUOpen-Effects/FidelityFX-CAS |
| ENet（原版） / `nanors` | MIT | 仅作机制参考 |

## 2. Moonlight/Sunshine 机制与 `moonlight-common-c` 实证

- 回调接口：`LiInitializeStreamConfiguration()` / `LiInitializeVideoCallbacks()` / `LiStartConnection(...)`；`submitDecodeUnit` 给上层 `PDECODE_UNIT`（Annex B 链表，带 `VPS/SPS/PPS/PICDATA` 类型和整帧 `fullLength`），返回 `DR_OK` 或 `DR_NEED_IDR` 触发 `LiRequestIdrFrame()`。没有 `LiInitialize()` 这个函数。
- 协议栈：HTTPS/NVHTTP 配对 + RTSP SDP + 定制 RTP/NV 头 UDP 视频 + **ENet 控制流**。FEC 用 **Reed-Solomon（`nanors`，GF(2^8)，总片数 ≤255）**，默认 `fec_percentage=20`（`D` 数据片配 `ceil(20%×D)` 校验片，每组最多容忍约 16.7% 总片丢失）。
- **Sunshine 大 IDR 关 FEC 的坑**：`multiFecBlocks` 只有 **2 bit**，一帧最多 4 个 FEC 块，约 `4×212×1404 ≈ 1.19MB` 上限；超过 4 块 Sunshine 对该帧直接 `fecPercentage=0`！自研协议不要有这种小上限（`fecGroup` 1 字节支持最多 255 组/帧，按 12+3×1340B 可保护 ~4MB 单帧）。
- 接收端不等固定定时器：凑齐组内足够分片立即 RS 重建，全部数据片齐立即整帧上交（happy path 零额外缓冲）；下一帧到达而旧组仍不齐才判丢。
- Sunshine macOS 现状：官方有 arm64 DMG / Homebrew，但官方文档标 **experimental**，采集 `src/platform/macos/sc_capture.mm` 用 SCK BGRA（`queueDepth=8`），编码 `vt_encoder.mm` 支持 HEVC/H.264 设 `AllowFrameReordering=false`、`EnableLTR=false`、按需 `ForceKeyFrame`、用 `VTPixelTransferSession` 做颜色转换。可单独安装官方 Sunshine + Moonlight 作为**外部基准参照**（非本项目交付依赖）。

## 3. 自研裸 UDP + FEC + NACK 设计依据

### MTU 与丢包概率
- 到 `192.168.2.106` 走 `en0`，MTU **1500**；到本机自身 `192.168.2.103` 会走 `lo0`（MTU 16384）！所以本机 loopback 自测必须**在应用层强制按线上 MTU 切片**。
- 到 `win-ai` TCP/22 握手实测中位约 **6.5ms**（4.35/5.66/6.50/10.02/11.17ms）——Wi-Fi 有波动，NACK 重传窗口按 ~6–10ms 设计。
- 防 IP 分片：UDP payload 控制在 **≤1392B**（IP 总包 1420B 以内，远低于 1500），设 DF 避免 PMTUD 黑洞。本项目定 `UDP datagram 固定最大 1392B`（40B 头 + ≤1336B 有效负载 + 16B GCM tag = 1392B，详见 `DESIGN.md`）。
- 丢包率 `p=0.001` 时丢 1 包废整帧概率 `P = 1-(1-p)^N`：1MiB 按 1400B 切 749 包 → **52.73%**！100 包 P 帧也有 **9.52%**。所以 FEC + NACK 是刚需。

### 推荐参数（主文档 `DESIGN.md` 定稿以此为基础）
- **FEC**：GF(2^8)（多项式 `0x11d`）系统 Vandermonde Reed-Solomon。分组 `K=12` 数据片 + `M` 校验片（P 帧 `M=2`、IDR 帧 `M=3` 可调，头里带 `fecK/fecM`），组内分片交织发送防连续丢包。**不要用纯 XOR**（只能防每组丢 1 包，抗突发弱）。
- **NACK**：发送端保留最近 **64ms** 已发包环形缓存（4096 槽起步，100Mbps 下绰绰有余）；接收端发现序号空洞立即（或 1ms 合批）发 NACK；单包最多重传 **2 次**、同一 `packetSeq` 重传间隔 ≥8ms 防风暴；**重传直接发缓存里已加密好的完整数据报**（绝不换 nonce 重加密）。
- **帧释放**：无丢包时一旦凑齐该帧 `totalDataShardsInFrame` 全部数据片**立即上交解码器（0 等待窗）**；只有不完整帧才等 NACK/FEC，从首包到达起设 **6ms 软截止（8ms 硬上限）**。超时或参考链断 → 丢整帧（绝不喂半帧给解码器！）→ 进入 `WAIT_IDR`（丢弃所有非 IDR 帧）→ 发 `IDR_REQ`（每 **500ms** 最多一次，带 request ID 去重，连发 2 份间隔 2ms 防丢）。收到完整 IDR 且硬解成功后回 `OK`。
- SLI/RPSI 需要 slice 级控制：VT 对 HEVC 无公开 slice 字节控制且 M3 无 LTR，v1 不做 SLI/RPSI。

## 4. 其他方案排除理由（实证）

- **WebRTC / Pion**：`RegisterDefaultInterceptors` 默认只注册 NACK/RR/TWCC，不挂 GCC（手动挂 `cc.NewSendSideBWE` 才会限速爬坡），但 Pion 默认 NACK generator `interval=100ms`、`size=512`、`maxNacksPerPacket=0` 对 4K 极不友好；`TrackLocalStaticRTP.WriteSample` 只吃 Annex B 不吃 AVCC；SRTP 必加密；Swift 发送端要用 Pion 得加 Go sidecar 跨进程搬流。Pion `TrackRemote.ReadRTP()` 本身无大 jitter buffer，NetEQ 只是音频概念。DataChannel (SCTP) 单 chunk 丢则整条 message 废且有 cwnd 恢复抖动，不适合 4K 主视频。综合集成复杂度，本项目首选自研精简 UDP。
- **SRT (`libsrt`)**：`SRTO_LATENCY` 协商 `max(RCVLATENCY, PEERLATENCY)` 是下限，Wi-Fi 下现实值 40~60ms（20ms 不现实），G2G 直接 50~80ms 起，超过目标；`SRTO_RCVRATE` 不是 setsockopt 选项（带宽用 `SRTO_INPUTBW`/`SRTO_MAXBW`/`SRTO_OHEADBW`）。排除作首选。
- **QUIC Datagram (RFC 9221)**：受连接拥塞控制器约束（RFC 9221 §5.4），`quic-go` 默认 Reno CC + `datagramQueue` 32 帧满时阻塞，不能瞬间射出 1MB IDR；无内建 FEC/NACK，切片恢复仍需全自建。排除。
- **P2P/商业软件延迟参考**：Moonlight/Sunshine 社区口径 decode time ~5–13ms 不等于 G2G；工程上 60Hz LAN 调优游戏串流 G2G 典型约 25~45ms，Parsec 约 20~35ms（估算）；GameViewer 媒体宣传数字口径未公开不宜当可比 G2G。我们要把 G2G 目标定在典型 **25~40ms**（乐观 ~20ms 出头）并用真实测量报告，不虚标。

## 5. 端到端延迟预算参考模型（60Hz 屏、调优后工程估算，需真机实测验证）

| 环节 | Mac→Win Wi-Fi 6E 乐观 / 典型 (ms) | Mac→Mac 局域网 乐观 / 典型 (ms) |
|---|---:|---:|
| 抓帧相位等待/SCK 回调 | 2.5 / 6.0 | 2.5 / 6.0 |
| 像素传递（IOSurface 零拷贝） | 0.5 / 1.0 | 0.5 / 1.0 |
| VT 4K 编码（稳态流水） | 4.5 / 8.0 | 4.5 / 7.0 |
| 封包 + FEC + AEAD + 发送 pacing | 0.5 / 1.5 | 0.4 / 1.0 |
| 网络单程 + 组帧等待（无丢包） | 2.5 / 5.5 | 0.8 / 2.0 |
| 组包整理送解码 | 0.3 / 0.8 | 0.2 / 0.5 |
| 解码排队与执行（GPU 硬解） | 3.5 / 6.0 | 3.0 / 5.5 |
| 渲染合成与 present（队列≤1） | 3.0 / 5.5 | 2.5 / 4.5 |
| 显示扫描均值（屏中） | 4.2 / 4.2 | 4.2 / 4.2 |
| **合计估算（无丢包稳态）** | **21.5 / 38.6 ms** | **18.1 / 32.2 ms** |

注意：
- 若 Windows 解码路径带 CPU 拷回或 FFmpeg 管道开销，会额外增加若干 ms（Milestone 0 必须实测并计入）。
- 触发一次 NACK 重传额外 +5~12ms；进入 IDR 恢复会增加一次画面恢复间隔（+30~80ms 量级，1MB IDR 在 Wi-Fi 实际 400~600Mbps 吞吐下串行化就要 13~20ms，所以必须配 IDR pacing 平滑发送 + 500ms 请求防抖），但**队列深度≤1~2 保证延迟不累积**。

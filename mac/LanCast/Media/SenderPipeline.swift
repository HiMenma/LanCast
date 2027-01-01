// Sender pipeline: ScreenCaptureKit → latest-frame slot → VideoToolbox
// encoder → SenderSession (FEC/encryption/pacing).
import Foundation
import AppKit
import ScreenCaptureKit
import CoreVideo

final class SenderPipeline {
    struct Options {
        var host: String
        var tcpPort: UInt16 = 47800
        var udpPort: UInt16 = 47801
        var localUDPPort: UInt16 = 0
        var codecPref: String = "auto" // auto | hevc | h264
        var quality: String = "balanced"
        var bitrate: Int = 60_000_000
        var maxQP: Int = 32
        var fps: Int = 60
        var captureDisplayID: CGDirectDisplayID?
        var captureWindow: NSWindow?
        var captureFilter: SCContentFilter?
        var sourceRectPoints: CGRect = .zero
        var pixelW: Int
        var pixelH: Int
        var pin: String?
        var simulateLoss: Double = 0
        var deviceName: String? = nil
        var syntheticSource: Bool = false
    }

    let options: Options
    let sender: SenderSession
    let capture = CaptureController()
    // Shared pipeline state (guarded by slotLock): the encoder reference is
    // read from the IDR callback (send/feedback queues), the drain loop and the
    // main thread; `stopped` is read from the synthetic source thread.
    private var _encoder: VideoEncoder?
    private var encoder: VideoEncoder? {
        get { slotLock.lock(); defer { slotLock.unlock() }; return _encoder }
        set { slotLock.lock(); _encoder = newValue; slotLock.unlock() }
    }
    private let encodeQueue = DispatchQueue(label: "lancast.encoder", qos: .userInteractive)
    private let slotLock = NSLock()
    private var slot: (CVPixelBuffer, UInt64)?
    private var draining = false
    private var backpressure = false
    private var droppedFrames: UInt64 = 0
    private var encodeSamples: [Double] = []
    private var encodeMsAvg: Double = 0
    private var encodeLatencySamples: [Double] = []
    private var started = false
    private var synthTimer: DispatchSourceTimer?
    private var synthSourceObj: FastPatternSource?
    private var _stopped = false
    private var stopped: Bool {
        get { slotLock.lock(); defer { slotLock.unlock() }; return _stopped }
        set { slotLock.lock(); _stopped = newValue; slotLock.unlock() }
    }

    var onState: ((SenderState) -> Void)?
    var onSnapshotDone: ((SnapshotDoneMsg) -> Void)?
    var onRemoteStats: ((StatsMsg) -> Void)?
    var onError: ((String) -> Void)?

    init(options: Options, identity: DeviceIdentity) {
        self.options = options
        var codecs = ["hevc", "h264"]
        var want: String? = nil
        switch options.codecPref {
        case "hevc": codecs = ["hevc"]; want = "hevc"
        case "h264": codecs = ["h264"]; want = "h264"
        default: break
        }
        let cfg = SenderConfig(host: options.host, tcpPort: options.tcpPort, udpPort: options.udpPort,
                               localUDPPort: options.localUDPPort, codecs: codecs, wantCodec: want,
                               quality: options.quality, bitrate: options.bitrate, maxQP: options.maxQP,
                               srcW: options.pixelW, srcH: options.pixelH, fps: options.fps,
                               pin: options.pin, simulateLoss: options.simulateLoss, deviceName: options.deviceName)
        self.sender = SenderSession(config: cfg, identity: identity)
        self.sender.onState = { [weak self] s in self?.handleSenderState(s) }
        self.sender.onForceIDR = { [weak self] in self?.encoder?.forceNextKeyFrame() }
        self.sender.onBackpressure = { [weak self] busy in
            guard let self = self else { return }
            var startDrain = false
            self.slotLock.lock()
            self.backpressure = busy
            // Resume through the single drain loop so frames are never encoded
            // out of order and only one drain runs at a time.
            if !busy && !self.draining && self.slot != nil {
                self.draining = true
                startDrain = true
            }
            self.slotLock.unlock()
            if startDrain {
                self.encodeQueue.async { [weak self] in self?.drain() }
            }
        }
        self.sender.onSnapshotDone = { [weak self] d in self?.onSnapshotDone?(d) }
        self.sender.onRemoteStats = { [weak self] st in self?.onRemoteStats?(st) }
    }

    func connect() {
        sender.connect()
    }

    func submitPIN(_ pin: String) {
        sender.submitPIN(pin)
    }

    func requestSnapshot() {
        sender.requestSnapshot()
    }

    private func handleSenderState(_ s: SenderState) {
        onState?(s)
        if case .connected(let codec, _) = s {
            startMedia(codec: codec)
        }
    }

    private func startMedia(codec: String) {
        guard !started, !stopped else { return }
        started = true
        let enc = VideoEncoder(config: VideoEncoder.Config(codec: codec, width: options.pixelW, height: options.pixelH,
                                                          bitrate: options.bitrate, maxQP: options.maxQP, fps: options.fps))
        enc.onEncoded = { [weak self] annexB, ptsUs, isIDR in
            if let self = self {
                let lagMs = Double(nowUs() &- ptsUs) / 1000.0
                self.slotLock.lock()
                self.encodeLatencySamples.append(lagMs)
                if self.encodeLatencySamples.count > 120 { self.encodeLatencySamples.removeFirst() }
                if self.encodeLatencySamples.count % 30 == 0 {
                    let sorted = self.encodeLatencySamples.sorted()
                    logLine("capture->encodeDone lag P50=\(sorted[sorted.count/2])ms P95=\(sorted[Int(Double(sorted.count-1)*0.95)])ms")
                }
                self.slotLock.unlock()
            }
            self?.sender.sendFrame(annexB: annexB, isIDR: isIDR, ptsUs: ptsUs)
        }
        enc.onError = { [weak self] msg in
            logLine("encoder error: \(msg)")
            self?.onError?(msg)
        }
        guard enc.setup() else {
            onError?(String(localized: "Encoder initialization failed"))
            return
        }
        encoder = enc
        capture.onFrame = { [weak self] pb, ptsUs in
            self?.captureFrame(pb, ptsUs: ptsUs)
        }
        capture.onError = { [weak self] msg in self?.onError?(msg) }
        capture.onStop = { [weak self] msg in self?.onError?(msg) }
        if options.syntheticSource {
            let q = DispatchQueue(label: "lancast.synth.tick", qos: .userInteractive)
            q.async { [weak self] in
                guard let self = self else { return }
                let src = FastPatternSource(width: self.options.pixelW, height: self.options.pixelH)
                self.synthSourceObj = src
                var next = DispatchTime.now().uptimeNanoseconds
                let frameNs: UInt64 = 16_666_667
                while !self.stopped {
                    next &+= frameNs
                    let now = nowNs()
                    if next > now {
                        let waitMs = UInt64(Double(next - now) / 1_000_000.0)
                        if waitMs > 0 { usleep(useconds_t(min(waitMs, 2))) }
                        while nowNs() < next { }
                    } else if now - next > 8_000_000 {
                        next = now
                    }
                    autoreleasepool {
                        guard let pb = src.next(), !self.stopped else { return }
                        self.captureFrame(pb, ptsUs: nowUs())
                    }
                }
            }
            logLine("synthetic source started \(options.pixelW)x\(options.pixelH) codec=\(codec)")
            return
        }
        Task { @MainActor in
            do {
                if let filter = options.captureFilter {
                    try self.capture.startFilter(filter, pixelW: options.pixelW, pixelH: options.pixelH,
                                                 sourceRectPoints: options.sourceRectPoints)
                } else if let win = options.captureWindow {
                    try await self.capture.startWindow(win, pixelW: options.pixelW, pixelH: options.pixelH)
                } else {
                    let id = options.captureDisplayID ?? CGMainDisplayID()
                    try await self.capture.startDisplay(displayID: id, pixelW: options.pixelW, pixelH: options.pixelH)
                }
                logLine("capture started \(options.pixelW)x\(options.pixelH) codec=\(codec)")
            } catch {
                logLine("capture start failed: \(error.localizedDescription)")
                self.onError?(String(format: String(localized: "Capture failed to start: %@"), error.localizedDescription))
            }
        }
    }

    private func captureFrame(_ pb: CVPixelBuffer, ptsUs: UInt64) {
        slotLock.lock()
        if slot != nil {
            droppedFrames += 1
        }
        slot = (pb, ptsUs)
        var start = false
        if !draining && !backpressure {
            draining = true
            start = true
        }
        slotLock.unlock()
        if start {
            encodeQueue.async { [weak self] in self?.drain() }
        }
    }

    private func drain() {
        while true {
            slotLock.lock()
            if backpressure {
                // Pause pulling new frames from the capture slot; do not touch
                // encoder input queue. Latest pre-encode frame stays in slot.
                draining = false
                slotLock.unlock()
                return
            }
            guard let item = slot else {
                draining = false
                slotLock.unlock()
                return
            }
            slot = nil
            slotLock.unlock()
            encodeItem(item)
        }
    }

    private func encodeItem(_ item: (CVPixelBuffer, UInt64)) {
        guard let enc = encoder else { return }
        let t0 = nowNs()
        let st = enc.encode(pixelBuffer: item.0, ptsUs: item.1)
        let ms = Double(nowNs() &- t0) / 1_000_000.0
        if st != noErr {
            logLine("encode error \(st)")
        } else {
            slotLock.lock()
            encodeSamples.append(ms)
            if encodeSamples.count > 120 { encodeSamples.removeFirst(encodeSamples.count - 120) }
            encodeMsAvg = encodeSamples.reduce(0, +) / Double(encodeSamples.count)
            slotLock.unlock()
        }
    }

    func stats() -> SenderStatsSnapshot {
        var s = sender.snapshot()
        slotLock.lock()
        s.droppedFrames += droppedFrames
        if encodeMsAvg > 0 { s.encodeMsAvg = encodeMsAvg }
        slotLock.unlock()
        return s
    }

    func stop() {
        slotLock.lock()
        if _stopped {
            slotLock.unlock()
            return
        }
        _stopped = true
        let enc = _encoder
        _encoder = nil
        slot = nil
        slotLock.unlock()
        synthTimer?.cancel(); synthTimer = nil
        capture.stop()
        sender.close()
        enc?.invalidate()
    }
}

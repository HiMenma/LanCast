// Mac receiver: TCP listener + UDP media socket, handshake / PIN pairing /
// ACCEPT, ReceiverCore media state machine, VideoToolbox decode,
// AVSampleBufferDisplayLayer presentation, UDP NACK/IDR feedback, telemetry
// over TCP STATS and SNAPSHOT → PNG.
import Foundation
import AppKit
import Network
import CoreVideo
import CoreImage

struct ReceiverStatsSnapshot {
    var state: String = "idle"
    var deviceName: String = ""
    var codec: String = ""
    var fps: Double = 0
    var rxMbps: Double = 0
    var decodeMsAvg: Double = 0
    var decodeMsP95: Double = 0
    var srcW: Int = 0
    var srcH: Int = 0
    var dstW: Int = 0
    var dstH: Int = 0
    var framesDecoded: UInt64 = 0
    var framesPresented: UInt64 = 0
    var framesDropped: UInt64 = 0
    var framesReceived: UInt64 = 0
    var fecRecovered: UInt64 = 0
    var fecParityPkts: UInt64 = 0
    var nackSentPkts: UInt64 = 0
    var nackBatches: UInt64 = 0
    var duplicateOrRetxPkts: UInt64 = 0
    var authFailPkts: UInt64 = 0
    var idrRequests: UInt64 = 0
    var idrRecoveries: UInt64 = 0
    var waitingForIDR: Bool = false
    var hwAccel: Bool = false
    var pipelineP50Ms: Double = 0
    var pipelineP95Ms: Double = 0
    var rttMs: Double = 0
    var clockOffsetUs: Int64 = 0
    var lastError: String = ""
    var hudVisible: Bool = false
    var enqueueDropped: UInt64 = 0
    var decodeErrors: UInt64 = 0
    var droppedNotReady: UInt64 = 0
    var flushCount: UInt64 = 0
}

enum ReceiverState: Equatable {
    case idle
    case listening
    case pairing(deviceName: String, pin: String, fingerprint: String)
    case receiving(deviceName: String, codec: String)
    case ended
    case failed(String)
}

private func writePNG(pixelBuffer pb: CVPixelBuffer, to path: String) -> Bool {
    let ci = CIImage(cvPixelBuffer: pb)
    let cs = CGColorSpace(name: CGColorSpace.itur_709) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CIContext(options: [.workingColorSpace: cs, .outputColorSpace: cs]) as CIContext?,
          let cg = ctx.createCGImage(ci, from: ci.extent) else { return false }
    let rep = NSBitmapImageRep(cgImage: cg)
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    let dir = (path as NSString).deletingLastPathComponent
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    do {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        return true
    } catch {
        return false
    }
}

private let mediaQueueThreadKey = DispatchSpecificKey<Bool>()

final class ReceiverSession {
    let keys: SessionKeys
    let epoch: UInt32
    let codec: String
    let srcW: Int
    let srcH: Int
    let deviceName: String
    let fingerprint: String
    let channel: TCPChannel
    let udp: UDPSocket
    let window: ReceiverWindowController
    let mediaQueue: DispatchQueue
    let decodeQueue = DispatchQueue(label: "lancast.receiver.decode", qos: .userInteractive)
    let tcpQueue: DispatchQueue

    var onEnded: (() -> Void)?
    var onStats: ((ReceiverStatsSnapshot) -> Void)?

    private var core: ReceiverCore!
    private let decoder: VideoDecoder
    private var ticker: DispatchSourceTimer?
    private var statsTimer: DispatchSourceTimer?
    private var started = Date()
    private var lastPeerAddr: sockaddr_in?
    private var fbSeq: UInt64 = 0
    private var ended = false

    // Stats (guarded by statLock; counters updated on mediaQueue / main).
    private let statLock = NSLock()
    private var hudVisible = false
    private var snap = ReceiverStatsSnapshot()
    private var decodeSamples: [Double] = []
    private var pipelineSamples: [Double] = []
    private var lastStatTime = Date()
    private var lastDecodeFps: Double = 0
    private var lastFramesDecoded: UInt64 = 0
    private var lastFramesPresented: UInt64 = 0
    private var lastRxBytes: UInt64 = 0
    private var rxBytes: UInt64 = 0
    private var framesDecoded: UInt64 = 0
    private var framesPresented: UInt64 = 0
    private var decodeErrors: UInt64 = 0
    private var inFlight = 0
    private var latestPixelBuffer: CVPixelBuffer?
    private var clockOffsetUs: Int64 = 0
    private var rttMs: Double = 0
    private var lastError: String = ""

    init(keys: SessionKeys, epoch: UInt32, codec: String, srcW: Int, srcH: Int, deviceName: String, fingerprint: String,
         channel: TCPChannel, udp: UDPSocket, window: ReceiverWindowController, tcpQueue: DispatchQueue) {
        self.keys = keys
        self.epoch = epoch
        self.codec = codec
        self.srcW = srcW
        self.srcH = srcH
        self.deviceName = deviceName
        self.fingerprint = fingerprint
        self.channel = channel
        self.udp = udp
        self.mediaQueue = udp.queue
        self.window = window
        self.tcpQueue = tcpQueue
        self.decoder = VideoDecoder(codec: codec, width: srcW, height: srcH)
        mediaQueue.setSpecific(key: mediaQueueThreadKey, value: true)
        snap.deviceName = deviceName
        snap.codec = codec
        snap.srcW = srcW
        snap.srcH = srcH
        snap.dstW = srcW
        snap.dstH = srcH
    }

    func start() {
        var cfg = ReceiverConfig(key: keys.kS2R, salt: keys.saltS2R)
        cfg.epoch = epoch
        cfg.frameDeadlineNs = UInt64(Proto.defaultFrameDeadlineMs * 1_000_000)
        cfg.onFrame = { [weak self] frame in self?.submitDecode(frame) }
        cfg.onNack = { [weak self] seqs in self?.sendFeedback(Proto.pktNACK, frameID: 0, payload: encodeNACK(seqs)) }
        cfg.onIDRReq = { [weak self] reqID in
            self?.sendFeedback(Proto.pktIDRReq, frameID: UInt32(truncatingIfNeeded: reqID), payload: encodeU64(reqID))
        }
        core = ReceiverCore(cfg: cfg)
        decoder.onDecoded = { [weak self] pb, frameID, ptsUs, ms, hw in
            self?.handleDecoded(pb: pb, frameID: frameID, ptsUs: ptsUs, decodeMs: ms, hw: hw)
        }
        decoder.onError = { [weak self] frameID, msg in
            self?.handleDecodeError(frameID: frameID, msg: msg)
        }
        let t = DispatchSource.makeTimerSource(queue: mediaQueue)
        t.schedule(deadline: .now(), repeating: .milliseconds(1), leeway: .microseconds(200))
        t.setEventHandler { [weak self] in
            guard let self = self, !self.ended, let core = self.core else { return }
            core.tick(nowNs: nowNs())
        }
        t.resume()
        ticker = t

        let st = DispatchSource.makeTimerSource(queue: tcpQueue)
        st.schedule(deadline: .now() + 1.0, repeating: 1.0)
        st.setEventHandler { [weak self] in self?.emitStats() }
        st.resume()
        statsTimer = st
        started = Date()
        lastStatTime = Date()
    }

    /// Runs synchronously on udpQueue (== mediaQueue), straight from the UDP
    /// socket read handler: exact arrival time and zero per-packet dispatch.
    func handlePacketDirect(_ data: Data, from addr: sockaddr_in) {
        guard !ended, let core = core else { return }
        lastPeerAddr = addr
        let t = nowNs()
        core.handlePacket(data, nowNs: t)
        statLock.lock()
        rxBytes += UInt64(data.count)
        statLock.unlock()

    }

    private func submitDecode(_ frame: ReceivedFrame) {
        if ended { return }
        decodeQueue.async { [weak self] in
            self?.decodeFrameSync(frame)
        }
    }

    private var lastDecodedFrameID: UInt32 = 0
    private var lastFedIDRFrameID: UInt32 = 0
    private var droppedPInDecodeQueue: UInt64 = 0
    private var lastDropFeedbackNs: UInt64 = 0

    private func decodeFrameSync(_ frame: ReceivedFrame) {
        if ended { return }
        // Serialize VT calls on decodeQueue. If VT is backed up (> 3 queued
        // frames), skip non-IDR frames and immediately ask for an IDR (one
        // request per 250ms) so we never decode a broken reference chain.
        if inFlight >= 3 && !frame.isIDR {
            statLock.lock()
            droppedPInDecodeQueue += 1
            snap.enqueueDropped += 1
            statLock.unlock()
            if nowNs() &- lastDropFeedbackNs > 250_000_000 {
                lastDropFeedbackNs = nowNs()
                sendIDRReq(requestID: UInt64(frame.frameID))
                mediaQueue.async { [weak self] in self?.core?.enterNeedIDR(nowNs()) }
            }
            return
        }
        inFlight += 1
        let submitted = decoder.decode(annexB: frame.data, frameID: frame.frameID, ptsUs: frame.ptsUs, isIDR: frame.isIDR)
        if !submitted {
            inFlight = max(0, inFlight - 1)
            if let core = core {
                let t = nowNs()
                mediaQueue.async { core.onDecodeResult(frameID: frame.frameID, ok: false, nowNs: t) }
            }
        }
    }

    private func handleDecoded(pb: CVPixelBuffer, frameID: UInt32, ptsUs: UInt64, decodeMs: Double, hw: Bool) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.inFlight = max(0, self.inFlight - 1)
            self.statLock.lock()
            self.framesDecoded += 1
            self.decodeSamples.append(decodeMs)
            if self.decodeSamples.count > 240 { self.decodeSamples.removeFirst(self.decodeSamples.count - 240) }
            self.snap.hwAccel = hw
            let off = self.clockOffsetUs
            if off != 0 && ptsUs != 0 {
                let latMs = Double(Int64(nowUs()) - (Int64(ptsUs) + off)) / 1000.0
                if latMs > -50 && latMs < 2000 {
                    self.pipelineSamples.append(latMs)
                    if self.pipelineSamples.count > 240 { self.pipelineSamples.removeFirst(self.pipelineSamples.count - 240) }
                }
            }
            self.statLock.unlock()
            self.latestPixelBuffer = pb
            if let core = self.core {
                let t = nowNs()
                self.mediaQueue.async { core.onDecodeResult(frameID: frameID, ok: true, nowNs: t) }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self = self, !self.ended else { return }
                let ok = self.window.displayView.enqueue(pixelBuffer: pb, srcW: self.srcW, srcH: self.srcH)
                self.statLock.lock()
                if ok { self.framesPresented += 1 }
                self.statLock.unlock()
            }
        }
    }

    private func handleDecodeError(frameID: UInt32, msg: String) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            self.inFlight = max(0, self.inFlight - 1)
            self.statLock.lock()
            self.decodeErrors += 1
            self.lastError = msg
            self.statLock.unlock()
            if let core = self.core {
                let t = nowNs()
                self.mediaQueue.async { core.onDecodeResult(frameID: frameID, ok: false, nowNs: t) }
            }
            self.decoder.invalidate()
        }
    }

    private func sendFeedback(_ pktType: UInt8, frameID: UInt32, payload: [UInt8]) {
        guard let peer = lastPeerAddr, let blk = putBlock(payload) else { return }
        mediaQueue.async { [weak self] in
            guard let self = self, !self.ended else { return }
            self.fbSeq += 1
            var h = Header()
            h.version = Proto.version
            h.pktType = pktType
            h.flags = 0
            h.epoch = self.epoch
            h.packetSeq = self.fbSeq
            h.frameID = frameID
            h.payloadLen = UInt16(Proto.shardSize)
            h.ptsUs = nowUs()
            if let wire = try? sealPacket(key: self.keys.kR2S, salt: self.keys.saltR2S, header: h, block: blk) {
                _ = self.udp.send(wire, to: peer)
            }
        }
    }

    func sendIDRReq(requestID: UInt64) {
        sendFeedback(Proto.pktIDRReq, frameID: UInt32(truncatingIfNeeded: requestID), payload: encodeU64(requestID))
    }

    func setHUDVisible(_ v: Bool) {
        statLock.lock()
        hudVisible = v
        snap.hudVisible = v
        statLock.unlock()
    }

    func setClockSync(offsetUs: Int64, rttUs: Int64) {
        statLock.lock()
        clockOffsetUs = offsetUs
        rttMs = Double(rttUs) / 1000.0
        snap.clockOffsetUs = offsetUs
        snap.rttMs = rttMs
        statLock.unlock()
    }

    func snapshot(to path: String, completion: @escaping (SnapshotDoneMsg) -> Void) {
        decodeQueue.async { [weak self] in
            guard let self = self else { return }
            guard let pb = self.latestPixelBuffer else {
                completion(SnapshotDoneMsg(path: nil, width: nil, height: nil, error: "no-frame"))
                return
            }
            let w = CVPixelBufferGetWidth(pb)
            let h = CVPixelBufferGetHeight(pb)
            let ok = writePNG(pixelBuffer: pb, to: path)
            completion(SnapshotDoneMsg(path: ok ? path : nil, width: w, height: h, error: ok ? nil : "write-failed"))
        }
    }

    func emitStats() {
        if ended { return }
        let now = Date()
        let dt = now.timeIntervalSince(lastStatTime)
        var st = snapshot()
        if dt >= 0.4 {
            let dfps = Double(st.framesDecoded &- lastFramesDecoded) / dt
            let pfps = Double(st.framesPresented &- lastFramesPresented) / dt
            let mbps = Double(rxBytes &- lastRxBytes) * 8.0 / dt / 1_000_000.0
            lastFramesDecoded = st.framesDecoded
            lastFramesPresented = st.framesPresented
            lastRxBytes = rxBytes
            lastStatTime = now
            lastDecodeFps = dfps
            statLock.lock()
            snap.fps = pfps
            snap.rxMbps = mbps
            statLock.unlock()
            st = snapshot()
        }
        let msg = StatsMsg(
            timestampMs: Int64(nowMs()), state: "streaming", codec: codec, decoderPath: "videotoolbox",
            sessionId: 1, dpiForWindow: 0, clientW: srcW, clientH: srcH, srcW: srcW, srcH: srcH,
            texW: srcW, texH: srcH, dstX: 0, dstY: 0, dstW: st.dstW, dstH: st.dstH, scale: 1.0,
            fps: st.fps, decodeFps: lastDecodeFps, renderFps: st.fps, rxMbps: st.rxMbps, txMbps: 0,
            bitrateBps: Int64(st.rxMbps * 1_000_000), lostPkts: 0, nackCount: st.nackBatches, nackSentPkts: st.nackSentPkts,
            retxCount: st.duplicateOrRetxPkts, fecRecovered: st.fecRecovered, fecParityPkts: st.fecParityPkts,
            idrRequests: st.idrRequests, idrRecoveries: st.idrRecoveries,
            duplicateOrRetxPkts: st.duplicateOrRetxPkts, authFailPkts: st.authFailPkts,
            framesReceived: st.framesReceived, framesDropped: st.framesDropped,
            framesDecoded: st.framesDecoded, framesPresented: st.framesPresented,
            decodeMsAvg: st.decodeMsAvg, decodeMsP95: st.decodeMsP95, encodeMsAvg: nil,
            pipelineP50Ms: st.pipelineP50Ms, pipelineP95Ms: st.pipelineP95Ms, rttMs: st.rttMs,
            renderQueueDepth: 0, clockOffsetUs: st.clockOffsetUs, uptimeS: now.timeIntervalSince(started),
            waitingForIDR: st.waitingForIDR, hudVisible: st.hudVisible, pinRequired: nil, lastError: st.lastError.isEmpty ? nil : st.lastError, snapshots: nil
        )
        channel.sendJSON(Proto.msgStats, msg)
        onStats?(st)
        let scale = window.isFullscreen ? String(localized: "Fullscreen") : String(localized: "Windowed")
        let hud = ReceiverHUDSnapshot(fps: st.fps, mbps: st.rxMbps, decodeMs: st.decodeMsAvg,
                                      srcW: srcW, srcH: srcH, dstW: st.dstW, dstH: st.dstH,
                                      codec: String(format: "%@ · %@", codec, scale), hudVisible: st.hudVisible)
        DispatchQueue.main.async { [weak window] in window?.updateHUD(hud) }
    }

    func snapshot() -> ReceiverStatsSnapshot {
        // Core state is owned by mediaQueue; read it before taking statLock.
        var coreStats: ReceiverStats?
        if DispatchQueue.getSpecific(key: mediaQueueThreadKey) != nil {
            coreStats = core?.snapshotStats()
        } else {
            // Send a block onto udpQueue and wait for its result.
            let sem = DispatchSemaphore(value: 0)
            var result: ReceiverStats?
            mediaQueue.async {
                result = self.core?.snapshotStats()
                sem.signal()
            }
            if sem.wait(timeout: .now() + 0.1) == .success {
                coreStats = result
            }
        }
        var st = ReceiverStatsSnapshot()
        statLock.lock()
        st = snap
        st.framesDecoded = framesDecoded
        st.framesPresented = framesPresented
        st.decodeErrors = decodeErrors
        st.clockOffsetUs = clockOffsetUs
        st.rttMs = rttMs
        if !decodeSamples.isEmpty {
            st.decodeMsAvg = decodeSamples.reduce(0, +) / Double(decodeSamples.count)
            let sorted = decodeSamples.sorted()
            st.decodeMsP95 = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        }
        if !pipelineSamples.isEmpty {
            let sorted = pipelineSamples.sorted()
            st.pipelineP50Ms = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.5))]
            st.pipelineP95Ms = sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * 0.95))]
        }
        st.lastError = lastError
        statLock.unlock()
        if let cs = coreStats {
            st.framesReceived = cs.framesReceived
            st.framesDropped = cs.framesDropped + snap.enqueueDropped
            st.fecRecovered = cs.fecRecovered
            st.fecParityPkts = cs.fecParityPkts
            st.nackSentPkts = cs.nackSentPkts
            st.nackBatches = cs.nackBatches
            st.duplicateOrRetxPkts = cs.duplicateOrRetxPkts
            st.authFailPkts = cs.authFailPkts
            st.idrRequests = cs.idrRequests
            st.idrRecoveries = cs.idrRecoveries
            st.waitingForIDR = cs.waitingForIDR
        }
        var wInfo: (Int, Int, Bool, UInt64, UInt64) = (srcW, srcH, false, 0, 0)
        let readW = { [window, srcW, srcH] () -> (Int, Int, Bool, UInt64, UInt64) in
            let s = window.window?.backingScaleFactor ?? 2
            return (window.displayView.bounds.width > 0 ? Int(window.displayView.bounds.width * s) : srcW,
                    window.displayView.bounds.height > 0 ? Int(window.displayView.bounds.height * s) : srcH,
                    window.currentHUDVisible, window.displayView.droppedNotReady, window.displayView.flushCount)
        }
        if Thread.isMainThread { wInfo = readW() } else { DispatchQueue.main.sync { wInfo = readW() } }
        st.dstW = wInfo.0
        st.dstH = wInfo.1
        st.hudVisible = wInfo.2 || hudVisible
        st.droppedNotReady = wInfo.3
        st.flushCount = wInfo.4
        st.fps = snap.fps
        st.rxMbps = snap.rxMbps
        st.hwAccel = snap.hwAccel
        return st
    }

    func end() {
        if ended { return }
        ended = true
        ticker?.cancel(); ticker = nil
        statsTimer?.cancel(); statsTimer = nil
        onEnded?()
    }
}


/// Mac receiver orchestrator. Handshake state is confined to controlQueue;
/// all NSWindow/AppKit work is dispatched to the main thread.
final class MacReceiver {
    let identityStore: IdentityStore
    let dataDir: URL
    let tcpPort: UInt16
    let udpPort: UInt16
    let autoAcceptPaired: Bool
    let autoAcceptAll: Bool
    let fixedPIN: String?
    let fullscreenOnStart: Bool
    let hideHUD: Bool
    let windowedOrigin: NSPoint?
    let windowedSize: NSSize?
    let controlQueue = DispatchQueue(label: "lancast.receiver.tcp", qos: .userInitiated)
    let udpQueue = DispatchQueue(label: "lancast.receiver.udp", qos: .userInteractive)

    var onState: ((ReceiverState) -> Void)?
    var onStats: ((ReceiverStatsSnapshot) -> Void)?

    private var listener: TCPListener?
    private var udp: UDPSocket?
    private var session: ReceiverSession? // guarded by sessionLock
    private let sessionLock = NSLock()
    private var pending: PendingConn?     // controlQueue only
    private var currentPIN: String = ""
    private var pinLockUntil: Date?
    private var pinFailures = 0
    private let window = ReceiverWindowController() // created on main via init
    private(set) var state: ReceiverState = .idle
    private var snapshotDir: String

    private final class PendingConn {
        let channel: TCPChannel
        var keys: SessionKeys?
        var hello: Hello?
        var codec: String = ""
        var trusted = false
        var pinRequired = false
        var failures = 0
        var timeoutTimer: DispatchSourceTimer?
        init(channel: TCPChannel) { self.channel = channel }
    }

    init(identityStore: IdentityStore, dataDir: URL, tcpPort: UInt16, udpPort: UInt16,
         fixedPIN: String?, autoAcceptPaired: Bool, autoAcceptAll: Bool, fullscreen: Bool, hideHUD: Bool,
         windowedOrigin: NSPoint? = nil, windowedSize: NSSize? = nil, snapshotDir: String? = nil) {
        self.identityStore = identityStore
        self.dataDir = dataDir
        self.tcpPort = tcpPort
        self.udpPort = udpPort
        self.fixedPIN = fixedPIN
        self.autoAcceptPaired = autoAcceptPaired
        self.autoAcceptAll = autoAcceptAll
        self.fullscreenOnStart = fullscreen
        self.hideHUD = hideHUD
        self.windowedOrigin = windowedOrigin
        self.windowedSize = windowedSize
        self.snapshotDir = snapshotDir ?? NSTemporaryDirectory()
        self.currentPIN = fixedPIN ?? randomPIN()
        self.window.hideHUD = hideHUD
        self.window.onDisconnect = { [weak self] in self?.disconnect() }
    }

    func start() -> Bool {
        do {
            let l = try TCPListener(port: tcpPort, queue: controlQueue)
            l.onConnection = { [weak self] conn in self?.acceptConnection(conn) }
            l.onError = { [weak self] err in self?.fail(String(format: String(localized: "Listen failed: %@"), err.localizedDescription)) }
            l.start()
            listener = l
        } catch {
            fail(String(format: String(localized: "Unable to listen on TCP %d: %@"), Int(tcpPort), error.localizedDescription))
            return false
        }
        guard let sock = UDPSocket(bindPort: udpPort, queue: udpQueue, rcvBuf: 32 << 20, sndBuf: 4 << 20) else {
            fail(String(format: String(localized: "Unable to bind UDP %d"), Int(udpPort)))
            return false
        }
        udp = sock
        sock.onPacket = { [weak self] data, addr in
            guard let self = self else { return }
            self.sessionLock.lock()
            let s = self.session
            self.sessionLock.unlock()
            // Handle directly on udpQueue (the socket's read source queue) so
            // there is zero per-packet queue hopping and arrival timestamps are exact.
            s?.handlePacketDirect(data, from: addr)
        }
        currentPIN = fixedPIN ?? randomPIN()
        emit(.listening)
        logLine("MacReceiver listening tcp=\(tcpPort) udp=\(udpPort)")
        return true
    }

    private func setSession(_ s: ReceiverSession?) {
        sessionLock.lock()
        let old = session
        session = s
        sessionLock.unlock()
        if old !== s { old?.end() }
    }

    private func getSession() -> ReceiverSession? {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return session
    }

    func stop() {
        let old = getSession()
        setSession(nil)
        old?.channel.close()
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            self.pending?.timeoutTimer?.cancel()
            self.pending?.channel.close()
            self.pending = nil
        }
        listener?.stop()
        listener = nil
        udp?.close()
        udp = nil
        onMain { [weak self] in self?.window.close() }
        emit(.idle)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async { work() } }
    }

    func rejectPending() {
        controlQueue.async { [weak self] in
            guard let self = self, let pc = self.pending, self.session == nil else { return }
            pc.timeoutTimer?.cancel()
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "pin-rejected"))
            pc.channel.close()
            self.pending = nil
            self.emit(.listening)
        }
    }

    func disconnect() {
        guard let s = getSession() else { return }
        s.channel.sendJSON(Proto.msgGoodbye, GoodbyeMsg(reason: "receiver-disconnect"))
        setSession(nil)
        s.channel.close()
        onMain { [weak self] in self?.window.close() }
        emit(.listening)
    }

    private func emit(_ s: ReceiverState) {
        state = s
        if Thread.isMainThread { onState?(s) } else { DispatchQueue.main.async { [weak self] in self?.onState?(s) } }
    }

    private func fail(_ msg: String) {
        logLine("MacReceiver error: \(msg)")
        emit(.failed(msg))
    }

    private func acceptConnection(_ conn: NWConnection) {
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            let ch = TCPChannel(connection: conn, queue: self.controlQueue)
            let pc = PendingConn(channel: ch)
            ch.onFrame = { [weak self] t, p in self?.handleFrame(pc, t, p) }
            ch.onClose = { [weak self] _ in self?.pendingClosed(pc) }
            ch.startReceive()
            if let old = self.pending {
                old.timeoutTimer?.cancel()
                old.channel.close()
            }
            self.pending = pc
            let timer = DispatchSource.makeTimerSource(queue: self.controlQueue)
            timer.schedule(deadline: .now() + 120)
            timer.setEventHandler { [weak self, weak pc] in
                guard let self = self, let pc = pc, self.pending === pc, self.session == nil else { return }
                pc.channel.sendJSON(Proto.msgReject, Reject(reason: "pin-timeout"))
                pc.channel.close()
                self.pending = nil
                self.emit(.listening)
            }
            timer.resume()
            pc.timeoutTimer = timer
        }
    }

    private func pendingClosed(_ pc: PendingConn) {
        controlQueue.async { [weak self] in
            guard let self = self else { return }
            pc.timeoutTimer?.cancel()
            if self.pending === pc {
                self.pending = nil
                if let cur = self.getSession(), cur.channel === pc.channel {
                    self.setSession(nil)
                    self.onMain { [weak self] in self?.window.close() }
                    self.emit(.listening)
                }
            }
        }
    }

    private func handleFrame(_ pc: PendingConn, _ msgType: UInt8, _ payload: Data) {
        if pc.hello == nil {
            guard msgType == Proto.msgHello, let hello = try? JSONDecoder().decode(Hello.self, from: payload) else {
                pc.channel.sendJSON(Proto.msgReject, Reject(reason: "expected-hello"))
                pc.channel.close()
                return
            }
            handleHello(pc, hello)
            return
        }
        let dec = JSONDecoder()
        if msgType == Proto.msgAuthPIN && pc.pinRequired && pc.keys != nil && session == nil {
            let ap = try? dec.decode(AuthPIN.self, from: payload)
            if let ap = ap, pc.keys!.verifyPinAuth(ap.mac) {
                pinFailures = 0
                identityStore.addPeer(PairedPeer(fingerprint: pc.hello!.fingerprint, name: pc.hello!.deviceName,
                                                 platform: pc.hello!.platform, pairedAt: Int64(Date().timeIntervalSince1970)))
                logLine("PIN pairing accepted for \(pc.hello!.deviceName)")
                finishAccept(pc)
            } else {
                pc.failures += 1
                pinFailures += 1
                logLine("PIN proof mismatch (\(pc.failures)/5)")
                if pc.failures >= 5 {
                    pinLockUntil = Date().addingTimeInterval(60)
                    pc.channel.sendJSON(Proto.msgReject, Reject(reason: "pin-failed"))
                    pc.channel.close()
                    pending = nil
                    emit(.listening)
                }
            }
            return
        }
        guard let s = getSession(), s.channel === pc.channel else { return }
        switch msgType {
        case Proto.msgPing:
            if let p = try? dec.decode(PingMsg.self, from: payload) {
                let t1 = nowUs()
                s.channel.sendJSON(Proto.msgPong, PongMsg(t0Us: p.t0Us, t1Us: t1, t2Us: nowUs()))
            }
        case Proto.msgClockSync:
            if let cs = try? dec.decode(ClockSyncMsg.self, from: payload) {
                s.setClockSync(offsetUs: cs.offsetUs, rttUs: cs.rttUs)
            }
        case Proto.msgSnapshot:
            let ts = Int(Date().timeIntervalSince1970 * 1000)
            let path = snapshotDir + "/lancast_rx_snap_\(ts).png"
            s.snapshot(to: path) { [weak s] done in
                s?.channel.sendJSON(Proto.msgSnapshotDone, done)
            }
        case Proto.msgIDRReq:
            if let r = try? dec.decode(IDRReqMsg.self, from: payload) {
                s.sendIDRReq(requestID: r.requestId)
            }
        case Proto.msgStart:
            break
        case Proto.msgGoodbye, Proto.msgStop:
            logLine("sender ended session (\(msgType))")
            endSession()
        default:
            break
        }
    }

    private func handleHello(_ pc: PendingConn, _ hello: Hello) {
        if hello.version != Proto.version {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "version"))
            pc.channel.close()
            return
        }
        guard let nonceA = Data(base64Encoded: hello.nonceA), nonceA.count == 32,
              let pubA = Data(base64Encoded: hello.pubKey), pubA.count == 32 else {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "bad-keys"))
            pc.channel.close()
            return
        }
        if getSession() != nil {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "busy"))
            pc.channel.close()
            return
        }
        let offered = hello.codecs
        var chosen = ""
        if let want = hello.wantCodec, offered.contains(want) { chosen = want }
        else if offered.contains("hevc") { chosen = "hevc" }
        else if offered.contains("h264") { chosen = "h264" }
        if chosen.isEmpty {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "no-common-codec"))
            pc.channel.close()
            return
        }
        let kp = X25519KeyPair()
        let nonceB = randomBytes(32)
        guard let shared = try? kp.sharedSecret(with: pubA),
              let keys = try? SessionKeys.derive(shared: shared, nonceA: nonceA, nonceB: nonceB, pubA: pubA, pubB: kp.publicKeyRaw) else {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "ecdh"))
            pc.channel.close()
            return
        }
        pc.keys = keys
        pc.hello = hello
        pc.codec = chosen
        let trusted = identityStore.isTrusted(fingerprint: hello.fingerprint)
        pc.trusted = trusted
        let locked = pinLockUntil.map { Date() < $0 } ?? false
        if locked {
            pc.channel.sendJSON(Proto.msgReject, Reject(reason: "pin-locked"))
            pc.channel.close()
            return
        }
        pc.pinRequired = !trusted && !autoAcceptAll
        let ack = HelloAck(version: 1, deviceName: identityStore.identity.name, fingerprint: identityStore.identity.fingerprint,
                           platform: "macos", codecs: ["hevc", "h264"], decoders: ["videotoolbox"],
                           pinRequired: pc.pinRequired, nonceB: nonceB.base64EncodedString(),
                           pubKey: kp.publicKeyRaw.base64EncodedString())
        pc.channel.sendJSON(Proto.msgHelloAck, ack)
        logLine("HELLO from \(hello.deviceName) src=\(hello.srcW)x\(hello.srcH) codec=\(chosen) trusted=\(trusted) pinRequired=\(pc.pinRequired)")
        if pc.pinRequired {
            if fixedPIN == nil { currentPIN = randomPIN() }
            emit(.pairing(deviceName: hello.deviceName, pin: currentPIN, fingerprint: hello.fingerprint))
        } else {
            finishAccept(pc)
        }
    }

    private func finishAccept(_ pc: PendingConn) {
        guard let hello = pc.hello, let keys = pc.keys, let sock = udp else { return }
        pc.timeoutTimer?.cancel()
        pc.timeoutTimer = nil
        let epoch = UInt32.random(in: 1...UInt32.max)
        let accept = Accept(codec: pc.codec, decoder: "videotoolbox", width: hello.srcW, height: hello.srcH,
                            fps: 60, bitrate: hello.bitrate, epoch: epoch, deviceId: identityStore.identity.deviceId)
        pc.channel.sendJSON(Proto.msgAccept, accept)
        let isFullscreen = fullscreenOnStart
        let windowedOrigin = self.windowedOrigin
        let windowedSize = self.windowedSize
        onMain { [weak self] in
            guard let self = self else { return }
            let screen = NSScreen.main ?? NSScreen.screens[0]
            if isFullscreen { self.window.showFullscreen(on: screen) }
            else { self.window.showWindowed(on: screen, origin: windowedOrigin, size: windowedSize ?? NSSize(width: 800, height: 500)) }
            self.window.onHUDVisibilityChange = { [weak self] vis in
                self?.session?.setHUDVisible(vis)
            }
        }
        let s = ReceiverSession(keys: keys, epoch: epoch, codec: pc.codec, srcW: hello.srcW, srcH: hello.srcH,
                                deviceName: hello.deviceName, fingerprint: hello.fingerprint,
                                channel: pc.channel, udp: sock, window: window, tcpQueue: controlQueue)
        s.onStats = { [weak self] st in self?.onStats?(st) }
        s.onEnded = { [weak self] in
            guard let self = self else { return }
            if self.getSession() === s {
                self.setSession(nil)
                self.onMain { [weak self] in self?.window.close() }
                self.emit(.listening)
            }
        }
        setSession(s)
        pending = nil
        s.start()
        logLine("session started: codec=\(pc.codec) decoder=videotoolbox epoch=\(epoch) \(hello.srcW)x\(hello.srcH)")
        emit(.receiving(deviceName: hello.deviceName, codec: pc.codec))
    }

    private func endSession() {
        let old = getSession()
        setSession(nil)
        old?.channel.close()
        onMain { [weak self] in self?.window.close() }
        emit(.listening)
    }

    var receiverWindow: ReceiverWindowController { window }

    var activeSession: ReceiverSession? { getSession() }

    var pin: String { currentPIN }

    func requestSnapshot(path: String, completion: @escaping (SnapshotDoneMsg) -> Void) {
        guard let s = getSession() else {
            completion(SnapshotDoneMsg(path: nil, width: nil, height: nil, error: "no-session"))
            return
        }
        s.snapshot(to: path, completion: completion)
    }
}

// Sender-side session: TCP handshake (HELLO → HELLO_ACK → [AUTH_PIN] → ACCEPT),
// X25519/HKDF key schedule, UDP media sending with pacing and simulated loss,
// NACK/IDR feedback handling, heartbeat + clock sync and telemetry.
import Foundation

enum SenderState: Equatable {
    case idle
    case connecting
    case needsPIN(deviceName: String)
    case connected(codec: String, decoder: String)
    case failed(String)
    case closed
}

struct SenderConfig {
    var host: String
    var tcpPort: UInt16 = 47800
    var udpPort: UInt16 = 47801
    var localUDPPort: UInt16 = 0 // 0 = try 47801, else ephemeral
    var codecs: [String] = ["hevc", "h264"]
    var wantCodec: String? = nil
    var quality: String = "balanced"
    var bitrate: Int = 60_000_000
    var maxQP: Int = 32
    var srcW: Int
    var srcH: Int
    var fps: Int = 60
    var pin: String? = nil
    var simulateLoss: Double = 0
    var deviceName: String? = nil
}

struct SenderStatsSnapshot {
    var state: String = "idle"
    var host: String = ""
    var codec: String = ""
    var decoder: String = ""
    var txFps: Double = 0
    var txMbps: Double = 0
    var framesSent: UInt64 = 0
    var bytesSent: UInt64 = 0
    var packetsSent: UInt64 = 0
    var retxCount: UInt64 = 0
    var nackReceived: UInt64 = 0
    var idrReqReceived: UInt64 = 0
    var idrForced: UInt64 = 0
    var droppedFrames: UInt64 = 0
    var droppedPackets: UInt64 = 0
    var enobufs: UInt64 = 0
    var rttMs: Double = 0
    var clockOffsetUs: Int64 = 0
    var encodeMsAvg: Double = 0
    var pipelineP50Ms: Double = 0
    var pipelineP95Ms: Double = 0
    var decodeFps: Double = 0
    var remote: StatsMsg? = nil
    var lastError: String = ""
}

final class SenderSession {
    let config: SenderConfig
    let identity: DeviceIdentity
    private let tcpQueue = DispatchQueue(label: "lancast.sender.tcp", qos: .userInitiated)
    private let udpQueue = DispatchQueue(label: "lancast.sender.udp", qos: .userInteractive)
    private let senderQueue = DispatchQueue(label: "lancast.sender.tx", qos: .userInteractive)
    private let feedbackQueue = DispatchQueue(label: "lancast.sender.fb", qos: .userInteractive)
    var onBackpressure: ((Bool) -> Void)?

    var onState: ((SenderState) -> Void)?
    var onForceIDR: (() -> Void)?
    var onSnapshotDone: ((SnapshotDoneMsg) -> Void)?
    var onRemoteStats: ((StatsMsg) -> Void)?

    // Shared session state (guarded by stateLock). The media queues, the TCP
    // control queue and the main thread all touch these fields, so every access
    // goes through the locked computed properties / helpers below.
    private let stateLock = NSLock()
    private var _tcp: TCPChannel?
    private var _udp: UDPSocket?
    private var _keyPair: X25519KeyPair?
    private var _nonceA: Data?
    private var _keys: SessionKeys?
    private var _core: SenderCore?
    private var _pendingPin: String?
    private var _closed = false
    private var _pingTimer: DispatchSourceTimer?
    private var _statsTimer: DispatchSourceTimer?
    private var tcp: TCPChannel? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _tcp }
        set { stateLock.lock(); _tcp = newValue; stateLock.unlock() }
    }
    private var udp: UDPSocket? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _udp }
        set { stateLock.lock(); _udp = newValue; stateLock.unlock() }
    }
    private var keyPair: X25519KeyPair? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _keyPair }
        set { stateLock.lock(); _keyPair = newValue; stateLock.unlock() }
    }
    private var nonceA: Data? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _nonceA }
        set { stateLock.lock(); _nonceA = newValue; stateLock.unlock() }
    }
    private var keys: SessionKeys? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _keys }
        set { stateLock.lock(); _keys = newValue; stateLock.unlock() }
    }
    private var core: SenderCore? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _core }
        set { stateLock.lock(); _core = newValue; stateLock.unlock() }
    }
    private var pendingPin: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _pendingPin }
        set { stateLock.lock(); _pendingPin = newValue; stateLock.unlock() }
    }
    private var closed: Bool {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _closed }
        set { stateLock.lock(); _closed = newValue; stateLock.unlock() }
    }
    private var pingTimer: DispatchSourceTimer? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _pingTimer }
        set { stateLock.lock(); _pingTimer = newValue; stateLock.unlock() }
    }
    private var statsTimer: DispatchSourceTimer? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _statsTimer }
        set { stateLock.lock(); _statsTimer = newValue; stateLock.unlock() }
    }
    private var startedAt = Date()

    // Telemetry (guarded by lock)
    private let lock = NSLock()
    private var snap = SenderStatsSnapshot()
    private var pendingFrames = 0
    private var backpressured = false
    private let bpQueue = DispatchQueue(label: "lancast.sender.bp", qos: .userInteractive)
    private var windowStart = Date()
    private var windowFrames = 0
    private var windowBytes: UInt64 = 0
    private var encodeMsSamples: [Double] = []
    private var bestRTTUs: UInt64 = 0
    private var frameCounterDbg = 0

    init(config: SenderConfig, identity: DeviceIdentity) {
        self.config = config
        self.identity = identity
        self.snap.host = config.host
    }

    func snapshot() -> SenderStatsSnapshot {
        lock.lock()
        defer { lock.unlock() }
        return snap
    }

    func recordEncodeMs(_ ms: Double) {
        lock.lock()
        encodeMsSamples.append(ms)
        if encodeMsSamples.count > 120 { encodeMsSamples.removeFirst(encodeMsSamples.count - 120) }
        lock.unlock()
    }

    func connect() {
        guard !closed else { return }
        emit(.connecting)
        let kp = X25519KeyPair()
        let na = randomBytes(32)
        keyPair = kp
        nonceA = na
        let hello = Hello(
            version: 1,
            deviceName: config.deviceName ?? identity.name,
            fingerprint: identity.fingerprint,
            platform: "macos",
            role: "sender",
            codecs: config.codecs,
            srcW: config.srcW,
            srcH: config.srcH,
            fps: config.fps,
            bitrate: config.bitrate,
            quality: config.quality,
            wantCodec: config.wantCodec,
            wantDecoder: nil,
            nonceA: na.base64EncodedString(),
            pubKey: kp.publicKeyRaw.base64EncodedString()
        )
        TCPChannel.connect(host: config.host, port: config.tcpPort, queue: tcpQueue) { [weak self] result in
            guard let self = self, !self.closed else { return }
            switch result {
            case .success(let ch):
                self.tcp = ch
                ch.onFrame = { [weak self] t, p in self?.handleFrame(t, p) }
                ch.onClose = { [weak self] err in
                    guard let self = self, !self.closed else { return }
                    if let err = err {
                        self.fail(String(format: String(localized: "Control connection closed: %@"), err.localizedDescription))
                    } else {
                        self.fail(String(localized: "Control connection closed"))
                    }
                }
                ch.sendJSON(Proto.msgHello, hello)
            case .failure(let err):
                self.fail(String(format: String(localized: "Connection failed: %@"), err.localizedDescription))
            }
        }
    }

    func submitPIN(_ pin: String) {
        // Serialize with the TCP control queue where keys/tcp are normally used.
        tcpQueue.async { [weak self] in
            guard let self = self, !self.closed else { return }
            self.pendingPin = pin
            self.sendAuthPIN()
        }
    }

    private func sendAuthPIN() {
        guard let keys = keys, let tcp = tcp else { return }
        _ = pendingPin
        emit(.connecting)
        tcp.sendJSON(Proto.msgAuthPIN, AuthPIN(mac: keys.pinAuth()))
    }

    private func handleFrame(_ msgType: UInt8, _ payload: Data) {
        let dec = JSONDecoder()
        switch msgType {
        case Proto.msgHelloAck:
            guard let ack = try? dec.decode(HelloAck.self, from: payload) else { fail(String(localized: "Failed to parse HELLO_ACK")); return }
            guard let kp = keyPair, let na = nonceA,
                  let nonceB = Data(base64Encoded: ack.nonceB),
                  let pubB = Data(base64Encoded: ack.pubKey) else { fail(String(localized: "Invalid HELLO_ACK key")); return }
            do {
                let shared = try kp.sharedSecret(with: pubB)
                keys = try SessionKeys.derive(shared: shared, nonceA: na, nonceB: nonceB, pubA: kp.publicKeyRaw, pubB: pubB)
            } catch {
                fail(String(format: String(localized: "Key negotiation failed: %@"), error.localizedDescription))
                return
            }
            if ack.pinRequired {
                if let pin = config.pin {
                    pendingPin = pin
                    sendAuthPIN()
                } else {
                    emit(.needsPIN(deviceName: ack.deviceName))
                }
            }
        case Proto.msgAccept:
            guard let acc = try? dec.decode(Accept.self, from: payload), let keys = keys else { fail(String(localized: "Failed to parse ACCEPT")); return }
            startMedia(accept: acc, keys: keys)
        case Proto.msgReject:
            let r = (try? dec.decode(Reject.self, from: payload))?.reason ?? "rejected"
            fail(String(format: String(localized: "Receiver rejected: %@"), r))
        case Proto.msgPong:
            guard let p = try? dec.decode(PongMsg.self, from: payload) else { return }
            handlePong(p)
        case Proto.msgClockSync:
            break
        case Proto.msgStats:
            if let st = try? dec.decode(StatsMsg.self, from: payload) {
                lock.lock()
                snap.remote = st
                if let p50 = st.pipelineP50Ms { snap.pipelineP50Ms = p50 }
                if let p95 = st.pipelineP95Ms { snap.pipelineP95Ms = p95 }
                if let df = st.decodeFps { snap.decodeFps = df }
                lock.unlock()
                onRemoteStats?(st)
            }
        case Proto.msgSnapshotDone:
            if let done = try? dec.decode(SnapshotDoneMsg.self, from: payload) {
                onSnapshotDone?(done)
            }
        case Proto.msgIDRReq:
            if let r = try? dec.decode(IDRReqMsg.self, from: payload) {
                senderQueue.async { [weak self] in
                    guard let self = self, let core = self.core else { return }
                    if core.requestIDR(requestID: r.requestId, nowNs: nowNs()) {
                        self.onForceIDR?()
                    }
                }
            }
        case Proto.msgPing:
            if let p = try? dec.decode(PingMsg.self, from: payload) {
                let t1 = nowUs()
                tcp?.sendJSON(Proto.msgPong, PongMsg(t0Us: p.t0Us, t1Us: t1, t2Us: nowUs()))
            }
        case Proto.msgGoodbye:
            emit(.closed)
        default:
            break
        }
    }

    private func startMedia(accept: Accept, keys: SessionKeys) {
        guard !closed else { return }
        let core = SenderCore(keys: keys, epoch: accept.epoch,
                              k: Proto.defaultFECGroupSize, mP: Proto.defaultFECParityP, mIDR: Proto.defaultFECParityIDR)
        self.core = core
        var udp: UDPSocket?
        if config.localUDPPort != 0 {
            udp = UDPSocket(bindPort: config.localUDPPort, queue: udpQueue, sndBuf: 16 << 20)
        } else {
            udp = UDPSocket(bindPort: UInt16(Proto.defaultMediaPort), queue: udpQueue, sndBuf: 16 << 20)
            if udp == nil { udp = UDPSocket(bindPort: 0, queue: udpQueue, sndBuf: 16 << 20) }
        }
        guard let sock = udp else { fail(String(localized: "Unable to bind local UDP port")); return }
        self.udp = sock
        sock.onPacket = { [weak self] data, _ in
            guard let self = self else { return }
            self.feedbackQueue.async {
                guard let core = self.core else { return }
                let res = core.handleFeedback(data, nowNs: nowNs())
                for pkt in res.resendPackets {
                    _ = sock.send(pkt, ip: self.config.host, port: self.config.udpPort)
                }
                if res.forceIDR {
                    self.onForceIDR?()
                }
            }
        }
        lock.lock()
        snap.codec = accept.codec
        snap.decoder = accept.decoder ?? ""
        snap.state = "connected"
        startedAt = Date()
        windowStart = Date()
        lock.unlock()
        emit(.connected(codec: accept.codec, decoder: accept.decoder ?? ""))
        tcp?.send(msgType: Proto.msgStart, payload: Data("{}".utf8))
        startTimers()
    }

    private func startTimers() {
        let pt = DispatchSource.makeTimerSource(queue: tcpQueue)
        pt.schedule(deadline: .now() + 0.2, repeating: 1.0)
        pt.setEventHandler { [weak self] in
            guard let self = self, !self.closed else { return }
            self.tcp?.sendJSON(Proto.msgPing, PingMsg(t0Us: nowUs()))
        }
        pt.resume()
        pingTimer = pt

        let st = DispatchSource.makeTimerSource(queue: senderQueue)
        st.schedule(deadline: .now() + 0.5, repeating: 0.5)
        st.setEventHandler { [weak self] in self?.updateStats() }
        st.resume()
        statsTimer = st
    }

    private func handlePong(_ p: PongMsg) {
        let t3 = nowUs()
        guard t3 >= p.t0Us else { return }
        let rtt = (t3 - p.t0Us) > (p.t2Us > p.t1Us ? p.t2Us - p.t1Us : 0)
            ? (t3 - p.t0Us) - (p.t2Us - p.t1Us) : 0
        let offset = (Int64(p.t1Us) - Int64(p.t0Us) + Int64(p.t2Us) - Int64(t3)) / 2
        lock.lock()
        if bestRTTUs == 0 || rtt < bestRTTUs {
            bestRTTUs = rtt
            snap.clockOffsetUs = offset
        }
        snap.rttMs = Double(rtt) / 1000.0
        let curOffset = snap.clockOffsetUs
        lock.unlock()
        tcp?.sendJSON(Proto.msgClockSync, ClockSyncMsg(offsetUs: curOffset, rttUs: Int64(rtt)))
    }

    /// Called from the encoder callback with one Annex B frame. Encoded
    /// frames are never silently dropped (that breaks P-frame references).
    /// Backpressure signals the capture pipeline to pause sending new frames
    /// into the encoder when > 2 frames are waiting to be transmitted.
    func sendFrame(annexB: Data, isIDR: Bool, ptsUs: UInt64) {
        guard !closed, core != nil else { return }
        lock.lock()
        pendingFrames += 1
        // Edge-triggered: only notify on the transition into backpressure.
        // Enqueue while holding `lock` so notifications stay in transition order.
        if !backpressured && pendingFrames >= 2 {
            backpressured = true
            bpQueue.async { [weak self] in self?.onBackpressure?(true) }
        }
        lock.unlock()
        senderQueue.async { [weak self] in
            guard let self = self else { return }
            self.sendFrameSync(annexB: annexB, isIDR: isIDR, ptsUs: ptsUs)
            self.lock.lock()
            self.pendingFrames -= 1
            if self.backpressured && self.pendingFrames < 2 {
                self.backpressured = false
                self.bpQueue.async { [weak self] in self?.onBackpressure?(false) }
            }
            self.lock.unlock()
        }
    }

    private func sendFrameSync(annexB: Data, isIDR: Bool, ptsUs: UInt64) {
        guard !closed, let core = core, let udp = udp else { return }
        do {
            let (_, packets) = try core.prepareFrame(annexB: annexB, isIDR: isIDR, ptsUs: ptsUs)
            let n = packets.count
            // Micro-burst pacing mirroring internal/stream/pacer.go: rate is
            // max(bitrate*1.3, 5 Mbps) and one frame's packets are spread over
            // at most 4 ms. mach_wait_until sleeps instead of busy-waiting on the
            // send queue; small bursts below 200 µs of schedule are sent back to
            // back so timer granularity never stalls the frame.
            let rateBps = max(Double(config.bitrate) * 1.3, 5_000_000)
            var intervalSec = Double(Proto.packetSize) / (rateBps / 8.0)
            if n > 1 {
                let maxInterval = 0.004 / Double(n - 1)
                if intervalSec > maxInterval { intervalSec = maxInterval }
            }
            let ticksPerNs = Double(machTimebaseDenom) / Double(machTimebaseNumer)
            let startMach = mach_absolute_time()
            let waitThreshold = UInt64(200_000.0 * ticksPerNs)
            for i in 0..<n {
                let pkt = packets[i]
                if config.simulateLoss > 0 && Double.random(in: 0..<1) < config.simulateLoss {
                    lock.lock()
                    snap.droppedPackets += 1
                    lock.unlock()
                    continue
                }
                if !udp.send(pkt, ip: config.host, port: config.udpPort) {
                    lock.lock()
                    snap.enobufs += 1
                    lock.unlock()
                }
                if i + 1 < n && intervalSec > 0 {
                    let target = startMach + UInt64(Double(i + 1) * intervalSec * 1_000_000_000.0 * ticksPerNs)
                    let now = mach_absolute_time()
                    if target > now + waitThreshold {
                        mach_wait_until(target)
                    }
                }
            }
            lock.lock()
            snap.framesSent += 1
            snap.packetsSent += UInt64(n)
            snap.bytesSent += UInt64(n * Proto.packetSize)
            windowFrames += 1
            windowBytes += UInt64(n * Proto.packetSize)
            lock.unlock()
        } catch {
            lock.lock()
            snap.lastError = "packetize failed: \(error)"
            lock.unlock()
        }
    }

    private func updateStats() {
        guard let core = core else { return }
        let cs = core.stats()
        let now = Date()
        let dt = now.timeIntervalSince(windowStart)
        lock.lock()
        if dt >= 0.4 {
            snap.txFps = Double(windowFrames) / dt
            snap.txMbps = Double(windowBytes) * 8.0 / dt / 1_000_000.0
            windowFrames = 0
            windowBytes = 0
            windowStart = now
        }
        snap.framesSent = cs.framesSent
        snap.packetsSent = cs.packetsSent
        snap.bytesSent = cs.bytesSent
        snap.retxCount = cs.retxCount
        snap.nackReceived = cs.nackReceived
        snap.idrReqReceived = cs.idrReqReceived
        snap.idrForced = cs.idrForced
        if !encodeMsSamples.isEmpty {
            snap.encodeMsAvg = encodeMsSamples.reduce(0, +) / Double(encodeMsSamples.count)
        }
        if snap.state == "connected" {
            snap.state = "streaming"
        }
        lock.unlock()
    }

    func requestSnapshot() {
        tcp?.send(msgType: Proto.msgSnapshot, payload: Data("{}".utf8))
    }

    func close(reason: String = "sender-stop") {
        stateLock.lock()
        let alreadyClosed = _closed
        _closed = true
        let pt = _pingTimer; let st = _statsTimer
        _pingTimer = nil; _statsTimer = nil
        let t = _tcp; let u = _udp
        _core = nil
        stateLock.unlock()
        if alreadyClosed { return }
        pt?.cancel(); st?.cancel()
        t?.sendJSON(Proto.msgGoodbye, GoodbyeMsg(reason: reason))
        t?.close()
        u?.close()
        lock.lock()
        snap.state = "closed"
        lock.unlock()
        emit(.closed)
    }

    private func fail(_ msg: String) {
        stateLock.lock()
        if _closed { stateLock.unlock(); return }
        _closed = true
        let pt = _pingTimer; let st = _statsTimer
        _pingTimer = nil; _statsTimer = nil
        let t = _tcp; let u = _udp
        stateLock.unlock()
        lock.lock()
        snap.state = "failed"
        snap.lastError = msg
        lock.unlock()
        emit(.failed(msg))
        t?.close()
        u?.close()
        pt?.cancel(); st?.cancel()
    }

    private func emit(_ s: SenderState) {
        if Thread.isMainThread { onState?(s) } else { DispatchQueue.main.async { [weak self] in self?.onState?(s) } }
    }
}

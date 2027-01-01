// Media-plane receive path mirroring internal/stream/receiver.go:
// replay protection, AES-GCM authentication, per-frame reassembly, immediate
// per-group RS recovery, zero-wait frame release, NACK gap feedback, frame
// deadlines and the NEED_IDR state machine.
//
// The class is not internally synchronized: drive it from one serial queue
// (packets, tick and decode results all on the same queue).
import Foundation

public struct ReceiverStats {
    public var duplicateOrRetxPkts: UInt64 = 0
    public var authFailPkts: UInt64 = 0
    public var fecRecovered: UInt64 = 0
    public var fecParityPkts: UInt64 = 0
    public var framesReceived: UInt64 = 0
    public var framesDropped: UInt64 = 0
    public var idrRequests: UInt64 = 0
    public var idrRecoveries: UInt64 = 0
    public var nackSentPkts: UInt64 = 0
    public var nackBatches: UInt64 = 0
    public var waitingForIDR: Bool = false
    public var lastCompletedFrame: UInt32 = 0
    public init() {}
}

public struct ReceivedFrame {
    public let frameID: UInt32
    public let ptsUs: UInt64
    public let isIDR: Bool
    public let data: Data
    public let completeAtNs: UInt64
}

public final class ReplayWindow {
    private let size: UInt64 = UInt64(Proto.replayWindowSize)
    private var highest: UInt64 = 0
    private var bitmap = [UInt64](repeating: 0, count: Proto.replayWindowSize / 64)

    public init() {}

    public func mark(_ seq: UInt64) -> Bool {
        if seq == 0 { return false }
        if seq > highest {
            if seq - highest >= size {
                for i in 0..<bitmap.count { bitmap[i] = 0 }
            } else {
                var s = highest + 1
                while s <= seq {
                    let idx = s % size
                    bitmap[Int(idx / 64)] &= ~(UInt64(1) << UInt64(idx % 64))
                    s += 1
                }
            }
            highest = seq
            let idx = seq % size
            bitmap[Int(idx / 64)] |= UInt64(1) << UInt64(idx % 64)
            return true
        }
        if highest - seq >= size { return false }
        let idx = seq % size
        let bit = UInt64(1) << UInt64(idx % 64)
        if bitmap[Int(idx / 64)] & bit != 0 { return false }
        bitmap[Int(idx / 64)] |= bit
        return true
    }

    public var highestSeq: UInt64 { highest }
}

public struct ReceiverConfig {
    public var key: Data
    public var salt: Data
    public var epoch: UInt32 = 0
    public var frameDeadlineNs: UInt64 = UInt64(Proto.defaultFrameDeadlineMs * 1_000_000)
    public var idrFrameDeadlineNs: UInt64 = UInt64(Proto.defaultIDRFrameDeadlineMs * 1_000_000)
    public var idrThrottleNs: UInt64 = UInt64(Proto.defaultIDRThrottleMs * 1_000_000)
    public var onFrame: ((ReceivedFrame) -> Void)?
    public var onNack: (([UInt64]) -> Void)?
    public var onIDRReq: ((UInt64) -> Void)?
    public var onFrameDropped: ((UInt32) -> Void)?

    public init(key: Data, salt: Data) {
        self.key = key
        self.salt = salt
        let maxDeadline = UInt64(Proto.maxFrameDeadlineMs * 1_000_000)
        if frameDeadlineNs <= 0 { frameDeadlineNs = UInt64(Proto.defaultFrameDeadlineMs * 1_000_000) }
        if frameDeadlineNs > maxDeadline { frameDeadlineNs = maxDeadline }
    }
}

private final class FrameState {
    let id: UInt32
    let pts: UInt64
    let isIDR: Bool
    let total: Int
    let k: Int
    let m: Int
    let firstArrivalNs: UInt64
    var blocks: [Int: [UInt8]] = [:]
    var parity: [Int: [Int: [UInt8]]] = [:]
    init(id: UInt32, pts: UInt64, isIDR: Bool, total: Int, k: Int, m: Int, firstArrivalNs: UInt64) {
        self.id = id; self.pts = pts; self.isIDR = isIDR; self.total = total
        self.k = k; self.m = m; self.firstArrivalNs = firstArrivalNs
    }
}

private final class MissingEntry {
    let firstMissingNs: UInt64
    var nackTimes: [UInt64] = []
    var count: Int = 0
    let frameID: UInt32
    init(firstMissingNs: UInt64, frameID: UInt32) {
        self.firstMissingNs = firstMissingNs
        self.frameID = frameID
    }
}

public final class ReceiverCore {
    public let cfg: ReceiverConfig
    private let replay = ReplayWindow()
    public private(set) var stats = ReceiverStats()

    private var frames: [UInt32: FrameState] = [:]
    private var dead: [UInt32: Bool] = [:]
    private var waitingIDR = false
    private var lastIDRReqNs: UInt64 = 0
    private var lastIDRReqID: UInt64 = 0
    private var idrReqCounter: UInt64 = 0
    private var lastIDRFrameID: UInt32 = 0
    private var lastHealthyFrameID: UInt32 = 0
    private var pendingCopies = 0
    private var nextCopyAtNs: UInt64 = 0
    private var highest: UInt64 = 0
    private var highestFrameID: UInt32 = 0
    private var missing: [UInt64: MissingEntry] = [:]

    public init(cfg: ReceiverConfig) {
        self.cfg = cfg
    }

    public var waitingForIDR: Bool { waitingIDR }

    public func handlePacket(_ packet: Data, nowNs: UInt64) {
        guard packet.count == Proto.packetSize else { return }
        guard let hdr = Header(data: packet) else { return }
        if cfg.epoch != 0 && hdr.epoch != cfg.epoch { return }
        if !replay.mark(hdr.packetSeq) {
            stats.duplicateOrRetxPkts += 1
            return
        }
        trackSeq(hdr.packetSeq, frameID: hdr.frameID, nowNs: nowNs)
        guard let (h, block) = try? openPacket(key: cfg.key, salt: cfg.salt, packet: packet) else {
            stats.authFailPkts += 1
            return
        }
        switch h.pktType {
        case Proto.pktVideoData:
            handleData(h, block: block, nowNs: nowNs)
        case Proto.pktFECParity:
            stats.fecParityPkts += 1
            handleParity(h, block: block, nowNs: nowNs)
        default:
            break
        }
    }

    private func markDead(_ id: UInt32) {
        dead[id] = true
        if dead.count > 128 {
            for d in dead.keys where d &+ 64 < id {
                dead.removeValue(forKey: d)
            }
        }
    }

    private func getFrame(_ hdr: Header, nowNs: UInt64) -> FrameState? {
        let k = Int(hdr.fecK)
        let s = Int(hdr.totalDataShards)
        let m = Int(hdr.fecM)
        if k < 1 || k > 254 || s < 1 || m > 16 { return nil }
        if dead[hdr.frameID] != nil { return nil }
        if let fs = frames[hdr.frameID] {
            if fs.k != k || fs.total != s || fs.m != m { return nil }
            return fs
        }
        if frames.count >= Proto.maxFramesInFlight {
            if let oldest = frames.keys.min() {
                frames.removeValue(forKey: oldest)
                dropMissingForFrame(oldest)
                markDead(oldest)
                stats.framesDropped += 1
                cfg.onFrameDropped?(oldest)
                enterNeedIDR(nowNs)
            }
        }
        let fs = FrameState(id: hdr.frameID, pts: hdr.ptsUs, isIDR: hdr.isIDR, total: s, k: k, m: m, firstArrivalNs: nowNs)
        frames[hdr.frameID] = fs
        return fs
    }

    private func handleData(_ hdr: Header, block: [UInt8], nowNs: UInt64) {
        guard let fs = getFrame(hdr, nowNs: nowNs) else { return }
        let k = Int(hdr.fecK)
        let g = Int(hdr.fecGroup)
        let start = g * k
        if start >= fs.total { return }
        let kAct = min(fs.total - start, k)
        if Int(hdr.shardIndex) >= kAct { return }
        let pos = start + Int(hdr.shardIndex)
        if fs.blocks[pos] != nil { return }
        fs.blocks[pos] = block
        tryRecoverGroup(fs, g: g)
        checkComplete(fs, nowNs: nowNs)
    }

    private func handleParity(_ hdr: Header, block: [UInt8], nowNs: UInt64) {
        guard let fs = getFrame(hdr, nowNs: nowNs) else { return }
        let k = Int(hdr.fecK)
        let g = Int(hdr.fecGroup)
        let start = g * k
        if start >= fs.total { return }
        let kAct = min(fs.total - start, k)
        let p = Int(hdr.shardIndex) - kAct
        if p < 0 || p >= fs.m { return }
        if fs.parity[g] == nil { fs.parity[g] = [:] }
        if fs.parity[g]?[p] != nil { return }
        fs.parity[g]?[p] = block
        tryRecoverGroup(fs, g: g)
        checkComplete(fs, nowNs: nowNs)
    }

    private func tryRecoverGroup(_ fs: FrameState, g: Int) {
        let start = g * fs.k
        if start >= fs.total { return }
        let kAct = min(fs.total - start, fs.k)
        var missingCount = 0
        for j in 0..<kAct where fs.blocks[start + j] == nil { missingCount += 1 }
        if missingCount == 0 { return }
        var shards: [Int: [UInt8]] = [:]
        for j in 0..<kAct {
            if let b = fs.blocks[start + j] { shards[j] = b }
        }
        if let par = fs.parity[g] {
            for p in 0..<fs.m {
                if let b = par[p] { shards[kAct + p] = b }
            }
        }
        if shards.count < kAct { return }
        guard let gen = try? FECGenerator.get(k: fs.k, m: fs.m) else { return }
        guard let rec = try? gen.recover(kAct: kAct, m: fs.m, shards: shards, shardSize: Proto.shardSize) else { return }
        for j in 0..<kAct where fs.blocks[start + j] == nil {
            fs.blocks[start + j] = rec[j]
            stats.fecRecovered += 1
        }
    }

    private func checkComplete(_ fs: FrameState, nowNs: UInt64) {
        if fs.blocks.count < fs.total { return }
        var frameData = Data()
        for pos in 0..<fs.total {
            guard let blk = fs.blocks[pos], blk.count == Proto.shardSize else { return }
            let n = Int(be16(blk, 0))
            if n > Proto.shardPayload {
                frames.removeValue(forKey: fs.id)
                dropMissingForFrame(fs.id)
                markDead(fs.id)
                stats.framesDropped += 1
                cfg.onFrameDropped?(fs.id)
                enterNeedIDR(nowNs)
                return
            }
            frameData.append(contentsOf: blk[2..<(2 + n)])
        }
        frames.removeValue(forKey: fs.id)
        markDead(fs.id)
        dropMissingForFrame(fs.id)
        stats.framesReceived += 1
        stats.lastCompletedFrame = fs.id

        // Any older incomplete frame can never be used now: drop it and mark
        // the reference chain broken.
        let older = frames.keys.filter { $0 < fs.id }
        for id in older {
            frames.removeValue(forKey: id)
            dropMissingForFrame(id)
            markDead(id)
            stats.framesDropped += 1
            cfg.onFrameDropped?(id)
            enterNeedIDR(nowNs)
        }
        if fs.isIDR { lastIDRFrameID = fs.id }
        if waitingIDR && !fs.isIDR {
            dropMissingForFrame(fs.id)
            stats.framesDropped += 1
            cfg.onFrameDropped?(fs.id)
            // Keep re-requesting the IDR at the throttle interval while
            // non-IDR frames are discarded (mirrors internal/stream/receiver.go).
            enterNeedIDR(nowNs)
            return
        }
        cfg.onFrame?(ReceivedFrame(frameID: fs.id, ptsUs: fs.pts, isIDR: fs.isIDR, data: frameData, completeAtNs: nowNs))
    }

    public func onDecodeResult(frameID: UInt32, ok: Bool, nowNs: UInt64) {
        if ok {
            if !frameLess(frameID, lastHealthyFrameID) { lastHealthyFrameID = frameID }
            if waitingIDR && (frameID == lastIDRFrameID || !frameLess(frameID, lastIDRFrameID)) {
                if frameID == lastIDRFrameID {
                    waitingIDR = false
                    stats.idrRecoveries += 1
                }
            }
            return
        }
        // Stale decode failure from before a newer IDR already succeeded: ignore.
        if lastHealthyFrameID != 0 && frameLess(frameID, lastHealthyFrameID) { return }
        enterNeedIDR(nowNs)
    }

    @inline(__always) private func frameLess(_ a: UInt32, _ b: UInt32) -> Bool {
        (b &- a) < 0x8000_0000 && a != b
    }

    public func enterNeedIDR(_ nowNs: UInt64) {
        waitingIDR = true
        if lastIDRReqNs == 0 || nowNs &- lastIDRReqNs >= cfg.idrThrottleNs {
            lastIDRReqNs = nowNs
            idrReqCounter += 1
            lastIDRReqID = idrReqCounter
            stats.idrRequests += 1
            cfg.onIDRReq?(lastIDRReqID)
            pendingCopies = 1
            nextCopyAtNs = nowNs &+ 2_000_000
        }
    }

    /// Drives time-based logic: frame deadlines, the redundant IDR request copy
    /// and NACK batching. Call every 1-2 ms.
    public func tick(nowNs: UInt64) {
        let expired = frames.compactMap { (id, fs) -> UInt32? in
            let dl = fs.isIDR ? max(cfg.frameDeadlineNs, cfg.idrFrameDeadlineNs) : cfg.frameDeadlineNs
            return nowNs &- fs.firstArrivalNs > dl ? id : nil
        }.sorted()
        for id in expired {
            guard frames[id] != nil else { continue }
            guard frames.removeValue(forKey: id) != nil else { continue }
            dropMissingForFrame(id)
            markDead(id)
            stats.framesDropped += 1
            cfg.onFrameDropped?(id)
            enterNeedIDR(nowNs)
        }
        if pendingCopies > 0 && nowNs >= nextCopyAtNs {
            cfg.onIDRReq?(lastIDRReqID)
            pendingCopies -= 1
            nextCopyAtNs = nowNs &+ 2_000_000
        }
        let seqs = buildNack(nowNs: nowNs)
        if !seqs.isEmpty {
            stats.nackSentPkts += UInt64(seqs.count)
            stats.nackBatches += 1
            cfg.onNack?(seqs)
        }
    }

    private func trackSeq(_ seq: UInt64, frameID: UInt32, nowNs: UInt64) {
        if seq == 0 { return }
        if highest == 0 {
            highest = seq
            highestFrameID = frameID
            return
        }
        if seq > highest {
            let gap = seq - highest
            if gap > 1 && gap <= 512 {
                // Missing packets belong to the frame that owned the last seen
                // seq: a lost frame tail is only noticed when the next frame's
                // first packet arrives.
                let owner = highestFrameID == 0 ? frameID : highestFrameID
                var s = highest + 1
                while s < seq {
                    missing[s] = MissingEntry(firstMissingNs: nowNs, frameID: owner)
                    s += 1
                }
            }
            highest = seq
            highestFrameID = frameID
            return
        }
        missing.removeValue(forKey: seq)
    }

    /// Forgets pending NACK candidates of a completed or dropped frame so
    /// retransmissions are never requested for dead frames.
    private func dropMissingForFrame(_ id: UInt32) {
        missing = missing.filter { $0.value.frameID != id }
    }

    private func buildNack(nowNs: UInt64) -> [UInt64] {
        let minRetryNs: UInt64 = 2_000_000
        let windowNs: UInt64 = 10_000_000
        let maxPerWindow = 2
        let maxTotal = 4
        let giveUpNs: UInt64 = 100_000_000
        let maxBatch = 32
        var seqs = [UInt64]()
        var expiredKeys = [UInt64]()
        for (s, e) in missing {
            if dead[e.frameID] != nil {
                expiredKeys.append(s)
                continue
            }
            if nowNs &- e.firstMissingNs > giveUpNs {
                expiredKeys.append(s)
                continue
            }
            if e.count >= maxTotal { continue }
            let n = e.nackTimes.count
            if n > 0 && nowNs &- e.nackTimes[n - 1] < minRetryNs { continue }
            if n >= maxPerWindow && nowNs &- e.nackTimes[n - maxPerWindow] < windowNs { continue }
            seqs.append(s)
        }
        for k in expiredKeys { missing.removeValue(forKey: k) }
        seqs.sort()
        if seqs.count > maxBatch { seqs = Array(seqs.prefix(maxBatch)) }
        for s in seqs {
            if let e = missing[s] {
                e.nackTimes.append(nowNs)
                e.count += 1
            }
        }
        return seqs
    }

    public func snapshotStats() -> ReceiverStats {
        var s = stats
        s.waitingForIDR = waitingIDR
        return s
    }
}

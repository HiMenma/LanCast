// Media-plane send path mirroring internal/stream/packetizer.go, pacer.go and
// the sender-side retransmission / IDR logic used by the Go receiver's tests.
import Foundation

public struct Packetized {
    public let header: Header
    public let block: [UInt8]
}

public enum SenderError: Error {
    case invalidParams
    case emptyFrame
    case frameTooLarge
    case sealFailed
}

public enum FramePacketizer {
    /// Splits one Annex B frame into fixed 1332-byte shards, pads each into a
    /// 1336-byte block ([validLen u16 BE][data][zero padding]), computes
    /// per-group RS parity shards and returns packets in interleaved
    /// round-robin order across FEC groups.
    public static func buildFramePackets(frameID: UInt32, ptsUs: UInt64, isIDR: Bool, annexB: [UInt8], epoch: UInt32,
                                         k: Int, mP: Int, mIDR: Int, seqStart: UInt64) throws -> [Packetized] {
        if k < 1 || k > 254 || mP < 0 || mIDR < 0 || k + max(mP, mIDR) > GF.maxShards { throw SenderError.invalidParams }
        if annexB.isEmpty { throw SenderError.emptyFrame }
        if annexB.count > Proto.shardPayload * Proto.maxDataShards { throw SenderError.frameTooLarge }
        let s = max(1, (annexB.count + Proto.shardPayload - 1) / Proto.shardPayload)
        if s > Proto.maxDataShards { throw SenderError.frameTooLarge }
        let m = isIDR ? mIDR : mP
        let groups = (s + k - 1) / k

        var dataBlocks = [[UInt8]]()
        dataBlocks.reserveCapacity(s)
        for pos in 0..<s {
            let start = pos * Proto.shardPayload
            let end = min(start + Proto.shardPayload, annexB.count)
            guard let blk = putBlock(Array(annexB[start..<end])) else { throw SenderError.invalidParams }
            dataBlocks.append(blk)
        }
        let gen = try FECGenerator.get(k: k, m: m)
        var groupKAct = [Int]()
        var parity = [[[UInt8]]]()
        for g in 0..<groups {
            let start = g * k
            let kAct = min(s - start, k)
            groupKAct.append(kAct)
            let shards = (0..<kAct).map { dataBlocks[start + $0] }
            parity.append(gen.encodeGroup(shards, shardSize: Proto.shardSize))
        }
        var out = [Packetized]()
        out.reserveCapacity(s + groups * m)
        var seq = seqStart
        let baseFlags: UInt16 = isIDR ? Proto.flagIsIDR : 0
        func make(_ g: Int, _ shardIndex: Int, _ pktType: UInt8, _ flags: UInt16, _ blk: [UInt8]) -> Packetized {
            var h = Header()
            h.version = Proto.version
            h.pktType = pktType
            h.flags = flags
            h.epoch = epoch
            h.packetSeq = seq
            h.frameID = frameID
            h.payloadLen = UInt16(Proto.shardSize)
            h.fecGroup = UInt8(g)
            h.shardIndex = UInt8(shardIndex)
            h.fecK = UInt8(k)
            h.fecM = UInt8(m)
            h.totalDataShards = UInt16(s)
            h.ptsUs = ptsUs
            seq += 1
            return Packetized(header: h, block: blk)
        }
        for r in 0..<(k + m) {
            for g in 0..<groups {
                let kAct = groupKAct[g]
                if r < kAct {
                    let pos = g * k + r
                    var flags = baseFlags
                    if pos == s - 1 { flags |= Proto.flagEndOfFrame }
                    out.append(make(g, r, Proto.pktVideoData, flags, dataBlocks[pos]))
                } else if r - kAct < m {
                    let p = r - kAct
                    out.append(make(g, kAct + p, Proto.pktFECParity, baseFlags, parity[g][p]))
                }
            }
        }
        return out
    }
}

public struct FeedbackResult {
    public var resendPackets: [Data] = []
    public var forceIDR: Bool = false
    public var idrRequestID: UInt64 = 0
    public var nackSeqs: [UInt64] = []
    public var retxCount: Int = 0
}

/// Immutable snapshot of SenderCore counters, safe to read from any thread.
public struct SenderCoreStats {
    public var retxCount: UInt64 = 0
    public var nackReceived: UInt64 = 0
    public var idrReqReceived: UInt64 = 0
    public var idrForced: UInt64 = 0
    public var framesSent: UInt64 = 0
    public var packetsSent: UInt64 = 0
    public var bytesSent: UInt64 = 0
    public var lastFrameID: UInt32 = 0
}

/// Sender-side session core: frame numbering, packet sequence numbering,
/// encryption, the 4096-entry retransmission ring, NACK lookup, IDR request
/// de-duplication / 150 ms debounce and pacing math.
///
/// Threading: `prepareFrame` runs on the send queue while `handleFeedback` and
/// `requestIDR` run on the UDP feedback queue (and the TCP control path). Every
/// mutable field is guarded by `lock`; `prepareLock` serializes packetization
/// and sealing outside `lock` so feedback handling is never blocked behind the
/// heavy FEC/AES work of a frame.
public final class SenderCore {
    public let keys: SessionKeys
    public let epoch: UInt32
    public let k: Int
    public let mP: Int
    public let mIDR: Int

    private let lock = NSLock()
    private let prepareLock = NSLock()

    private var nextFrameID: UInt32 = 1
    private var nextSeq: UInt64 = 1
    private var retxRing: [UInt64: Data] = [:]
    private var retxOrder: [UInt64] = []
    private var retxHead = 0
    private var seenIDRRequestIDs = Set<UInt64>()
    private var lastForceIDRNs: UInt64 = 0
    private var retxCount: UInt64 = 0
    private var nackReceived: UInt64 = 0
    private var idrReqReceived: UInt64 = 0
    private var idrForced: UInt64 = 0
    private var framesSent: UInt64 = 0
    private var packetsSent: UInt64 = 0
    private var bytesSent: UInt64 = 0
    private var lastFrameID: UInt32 = 0

    public init(keys: SessionKeys, epoch: UInt32, k: Int = Proto.defaultFECGroupSize,
                mP: Int = Proto.defaultFECParityP, mIDR: Int = Proto.defaultFECParityIDR) {
        self.keys = keys
        self.epoch = epoch
        self.k = k
        self.mP = mP
        self.mIDR = mIDR
    }

    /// Packetizes and encrypts one frame. Returns the wire packets (1392B each)
    /// in send order; all are stored in the retransmission ring verbatim.
    public func prepareFrame(annexB: Data, isIDR: Bool, ptsUs: UInt64) throws -> (frameID: UInt32, packets: [Data]) {
        prepareLock.lock()
        defer { prepareLock.unlock() }
        lock.lock()
        let frameID = nextFrameID
        let seqStart = nextSeq
        lock.unlock()

        let pkts = try FramePacketizer.buildFramePackets(frameID: frameID, ptsUs: ptsUs, isIDR: isIDR,
                                                    annexB: [UInt8](annexB), epoch: epoch,
                                                    k: k, mP: mP, mIDR: mIDR, seqStart: seqStart)
        var wire = [Data]()
        wire.reserveCapacity(pkts.count)
        for p in pkts {
            wire.append(try sealPacket(key: keys.kS2R, salt: keys.saltS2R, header: p.header, block: p.block))
        }

        lock.lock()
        defer { lock.unlock() }
        for (i, p) in pkts.enumerated() {
            retxRing[p.header.packetSeq] = wire[i]
            retxOrder.append(p.header.packetSeq)
        }
        nextSeq = seqStart + UInt64(pkts.count)
        var nextID = frameID &+ 1
        if nextID == 0 { nextID = 1 }
        nextFrameID = nextID
        lastFrameID = frameID
        framesSent += 1
        packetsSent += UInt64(wire.count)
        bytesSent += UInt64(wire.count * Proto.packetSize)
        trimRetxRing()
        return (frameID, wire)
    }

    /// Caller must hold `lock`.
    private func trimRetxRing() {
        while retxOrder.count - retxHead > Proto.retxRingSize {
            let old = retxOrder[retxHead]
            retxHead += 1
            retxRing.removeValue(forKey: old)
            if retxHead > 8192 && retxHead * 2 > retxOrder.count {
                retxOrder.removeFirst(retxHead)
                retxHead = 0
            }
        }
    }

    /// Process one UDP feedback datagram (NACK or IDR_REQ) from the receiver,
    /// encrypted with K_R2S / SaltR2S.
    public func handleFeedback(_ packet: Data, nowNs: UInt64) -> FeedbackResult {
        var res = FeedbackResult()
        guard packet.count == Proto.packetSize,
              let (hdr, block) = try? openPacket(key: keys.kR2S, salt: keys.saltR2S, packet: packet),
              let payload = blockData(block) else { return res }
        lock.lock()
        defer { lock.unlock() }
        switch hdr.pktType {
        case Proto.pktNACK:
            nackReceived += 1
            let seqs = decodeNACK(payload)
            res.nackSeqs = seqs
            var resend = [Data]()
            for s in seqs {
                if let cached = retxRing[s] {
                    resend.append(cached)
                    retxCount += 1
                    res.retxCount += 1
                }
            }
            res.resendPackets = resend
        case Proto.pktIDRReq:
            idrReqReceived += 1
            let reqID = decodeU64(payload) ?? UInt64(hdr.frameID)
            res.idrRequestID = reqID
            if requestIDRLocked(requestID: reqID, nowNs: nowNs) {
                res.forceIDR = true
            }
        default:
            break
        }
        return res
    }

    /// Handles an IDR request from either UDP or the redundant TCP path.
    /// De-duplicates by requestID and enforces a minimum interval that stays
    /// strictly below the receiver's IDR throttle, so a legitimate retry after
    /// a lost IDR is never swallowed by the debounce.
    public func requestIDR(requestID: UInt64, nowNs: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return requestIDRLocked(requestID: requestID, nowNs: nowNs)
    }

    /// Caller must hold `lock`.
    private func requestIDRLocked(requestID: UInt64, nowNs: UInt64) -> Bool {
        if requestID != 0 {
            if seenIDRRequestIDs.contains(requestID) { return false }
            seenIDRRequestIDs.insert(requestID)
            if seenIDRRequestIDs.count > 512 { seenIDRRequestIDs.removeAll() }
        }
        if lastForceIDRNs != 0 && nowNs &- lastForceIDRNs < 150_000_000 { return false }
        lastForceIDRNs = nowNs
        idrForced += 1
        return true
    }

    /// Thread-safe counter snapshot for telemetry.
    public func stats() -> SenderCoreStats {
        lock.lock()
        defer { lock.unlock() }
        var s = SenderCoreStats()
        s.retxCount = retxCount
        s.nackReceived = nackReceived
        s.idrReqReceived = idrReqReceived
        s.idrForced = idrForced
        s.framesSent = framesSent
        s.packetsSent = packetsSent
        s.bytesSent = bytesSent
        s.lastFrameID = lastFrameID
        return s
    }

    /// Packet spacing in nanoseconds between consecutive packets of one frame,
    /// mirroring internal/stream/pacer.go. The frame is sent at the token-bucket
    /// rate max(bitrateBps*1.3, smoothedBps*1.25, 5 Mbps), but compressed to
    /// finish within a per-frame spread cap (Proto.pacingSpreadPMs for P frames,
    /// Proto.pacingSpreadIDRMs for IDR frames) so a large IDR frame is never
    /// blasted into the Wi-Fi queue at gigabit rate. Both caps stay below the
    /// 16.7 ms frame interval so pacing never builds a sender-side backlog.
    public func pacingIntervalNs(packetCount: Int, isIDR: Bool, bitrateBps: Double, smoothedBps: Double = 0) -> UInt64 {
        if packetCount <= 1 { return 0 }
        var rate = bitrateBps * 1.3
        let s = smoothedBps * 1.25
        if s > rate { rate = s }
        if rate < 5_000_000 { rate = 5_000_000 }
        let bytesPerSec = rate / 8.0
        let natural = Double(Proto.packetSize) / bytesPerSec // seconds per packet at rate
        let spreadCapSec = (isIDR ? Proto.pacingSpreadIDRMs : Proto.pacingSpreadPMs) / 1000.0
        let cap = spreadCapSec / Double(packetCount - 1)
        let chosen = min(natural, cap)
        return UInt64(max(0, chosen * 1_000_000_000.0))
    }
}

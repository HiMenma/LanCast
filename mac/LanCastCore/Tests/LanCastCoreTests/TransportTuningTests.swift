import XCTest
@testable import LanCastCore

/// Regression tests for the transport jitter tuning: pacing spread caps,
/// receiver deadlines, IDR debounce/throttle and dead-frame NACK cleanup.
final class TransportTuningTests: XCTestCase {
    private func makeKeys() throws -> SessionKeys {
        try SessionKeys.derive(shared: randomBytes(32), nonceA: randomBytes(32), nonceB: randomBytes(32),
                               pubA: randomBytes(32), pubB: randomBytes(32))
    }

    private func makeFrame(_ bytes: Int, seed: Int = 1) -> Data {
        var d = Data(count: bytes)
        d.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for j in 0..<bytes { p[j] = UInt8((seed &* 31 &+ j &* 7) & 0xFF) }
        }
        return d
    }

    // MARK: Pacing

    func testPacingIntervalCapsAndNaturalRate() throws {
        let keys = try makeKeys()
        let core = SenderCore(keys: keys, epoch: 1)
        let bitrate = 60_000_000.0
        let naturalNs = Double(Proto.packetSize) / (bitrate * 1.3 / 8.0) * 1_000_000_000.0

        // A small frame is paced at the token-bucket rate (no compression).
        let small = core.pacingIntervalNs(packetCount: 10, isIDR: false, bitrateBps: bitrate)
        XCTAssertEqual(Double(small), naturalNs, accuracy: 1.0)

        // A typical P frame burst spreads over at most Proto.pacingSpreadPMs.
        let pCount = 105
        let pInterval = core.pacingIntervalNs(packetCount: pCount, isIDR: false, bitrateBps: bitrate)
        let pSpreadMs = Double(pInterval) * Double(pCount - 1) / 1_000_000.0
        XCTAssertLessThanOrEqual(pSpreadMs, Proto.pacingSpreadPMs + 0.001)
        XCTAssertGreaterThan(pSpreadMs, Proto.pacingSpreadPMs * 0.9)

        // A large IDR frame spreads over the IDR cap instead of being blasted
        // into a sub-millisecond gigabit burst (the old 4 ms cap compressed
        // 400 packets into 4 ms; the old 3.5 ms floor compressed further).
        let idrCount = 400
        let idrInterval = core.pacingIntervalNs(packetCount: idrCount, isIDR: true, bitrateBps: bitrate)
        let idrSpreadMs = Double(idrInterval) * Double(idrCount - 1) / 1_000_000.0
        XCTAssertLessThanOrEqual(idrSpreadMs, Proto.pacingSpreadIDRMs + 0.001)
        XCTAssertGreaterThan(idrSpreadMs, Proto.pacingSpreadIDRMs * 0.9)
        let idrBurstBps = Double(Proto.packetSize * 8) / (Double(idrInterval) / 1_000_000_000.0)
        XCTAssertLessThan(idrBurstBps, 400_000_000, "IDR burst \(idrBurstBps) bps still overflows Wi-Fi")

        // Caps stay below the 16.7 ms frame interval so pacing never builds a
        // sender-side frame backlog.
        XCTAssertLessThan(Proto.pacingSpreadPMs, 16.6)
        XCTAssertLessThan(Proto.pacingSpreadIDRMs, 16.6)
        // Single packet / degenerate inputs.
        XCTAssertEqual(core.pacingIntervalNs(packetCount: 1, isIDR: false, bitrateBps: bitrate), 0)
        XCTAssertEqual(core.pacingIntervalNs(packetCount: 0, isIDR: true, bitrateBps: bitrate), 0)
    }

    // MARK: IDR request debounce / throttle

    func testIDRDebounceBelowReceiverThrottle() throws {
        let keys = try makeKeys()
        let core = SenderCore(keys: keys, epoch: 1)
        let base: UInt64 = 10_000_000_000
        XCTAssertTrue(core.requestIDR(requestID: 1, nowNs: base))
        // Duplicate requestID is ignored even after the debounce window.
        XCTAssertFalse(core.requestIDR(requestID: 1, nowNs: base + 500_000_000))
        // Different request inside 150 ms debounce is rejected.
        XCTAssertFalse(core.requestIDR(requestID: 2, nowNs: base + 100_000_000))
        // A receiver retry at its 200 ms throttle boundary must not be swallowed
        // by the sender debounce.
        XCTAssertTrue(core.requestIDR(requestID: 3, nowNs: base + UInt64(Proto.defaultIDRThrottleMs * 1_000_000)))
        XCTAssertEqual(core.stats().idrForced, 2)
        XCTAssertLessThan(150.0, Proto.defaultIDRThrottleMs)
    }

    // MARK: Receiver deadlines

    func testReceiverDefaultDeadlines() throws {
        let keys = try makeKeys()
        let cfg = ReceiverConfig(key: keys.kS2R, salt: keys.saltS2R)
        XCTAssertEqual(cfg.frameDeadlineNs, UInt64(Proto.defaultFrameDeadlineMs * 1_000_000))
        XCTAssertEqual(cfg.frameDeadlineNs, 12_000_000)
        XCTAssertEqual(cfg.idrFrameDeadlineNs, 30_000_000)
        XCTAssertEqual(cfg.idrThrottleNs, 200_000_000)
        // Default deadline leaves jitter margin above the P-frame pacing spread.
        let spreadNs = UInt64(Proto.pacingSpreadPMs * 1_000_000)
        XCTAssertGreaterThan(cfg.frameDeadlineNs, spreadNs + 4_000_000)
        XCTAssertLessThanOrEqual(Proto.maxFrameDeadlineMs, 20.0)
        XCTAssertGreaterThanOrEqual(Proto.maxFrameDeadlineMs, Proto.defaultFrameDeadlineMs)
    }

    // MARK: NACK cleanup for dead frames

    func testReceiverNoNackForDeadFrameAndRetriesIDR() throws {
        let keys = try makeKeys()
        let sender = SenderCore(keys: keys, epoch: 1, k: 12, mP: 2, mIDR: 3)
        var nacks: [[UInt64]] = []
        var frames: [ReceivedFrame] = []
        var idrReqs: [UInt64] = []
        var cfg = ReceiverConfig(key: keys.kS2R, salt: keys.saltS2R)
        cfg.epoch = 1
        cfg.onFrame = { frames.append($0) }
        cfg.onNack = { nacks.append($0) }
        cfg.onIDRReq = { idrReqs.append($0) }
        let rcv = ReceiverCore(cfg: cfg)
        var now: UInt64 = 1_000_000_000

        // Frame 1: only the first 5 packets arrive; it expires at the deadline.
        let (_, pkts1) = try sender.prepareFrame(annexB: makeFrame(1332 * 15), isIDR: false, ptsUs: 10)
        for p in pkts1.prefix(5) { rcv.handlePacket(p, nowNs: now) }
        let lastSeq1 = try XCTUnwrap(Header(data: pkts1.last!)).packetSeq
        let lastSeen1 = try XCTUnwrap(Header(data: pkts1[4])).packetSeq
        now += UInt64(Proto.defaultFrameDeadlineMs * 1_000_000) + 1_000_000
        rcv.tick(nowNs: now)
        XCTAssertTrue(rcv.waitingForIDR)
        XCTAssertEqual(rcv.snapshotStats().framesDropped, 1)
        XCTAssertEqual(idrReqs.count, 1)
        // Redundant second copy 2 ms later.
        now += 2_000_000
        rcv.tick(nowNs: now)
        XCTAssertEqual(idrReqs.count, 2)

        // Frame 2 arrives after a seq gap. The gap belongs to dead frame 1 and
        // must not be NACKed.
        let (_, pkts2) = try sender.prepareFrame(annexB: makeFrame(1332 * 3), isIDR: false, ptsUs: 20)
        now += 1_000_000
        for p in pkts2 { rcv.handlePacket(p, nowNs: now) }
        now += 1_000_000
        rcv.tick(nowNs: now)
        for batch in nacks {
            for s in batch {
                XCTAssertFalse(s > lastSeen1 && s <= lastSeq1, "NACKed seq \(s) of dead frame 1")
            }
        }
        // Frame 2 completed while waiting for IDR: dropped, and once the
        // throttle window has elapsed the receiver re-requests an IDR (parity
        // with internal/stream/receiver.go).
        XCTAssertTrue(frames.isEmpty)
        XCTAssertEqual(rcv.snapshotStats().framesDropped, 2)
        now += UInt64(Proto.defaultIDRThrottleMs * 1_000_000) + 10_000_000
        let (_, pkts3) = try sender.prepareFrame(annexB: makeFrame(1332 * 3), isIDR: false, ptsUs: 30)
        for p in pkts3 { rcv.handlePacket(p, nowNs: now) }
        rcv.tick(nowNs: now)
        XCTAssertEqual(idrReqs.count, 3, "IDR not re-requested after throttle while waiting")
        XCTAssertNotEqual(idrReqs[2], idrReqs[0])

        // A live frame missing one data shard (and both parities) is still NACKed.
        let (_, pkts4) = try sender.prepareFrame(annexB: makeFrame(1332 * 3), isIDR: true, ptsUs: 40)
        var dropSeq: UInt64 = 0
        for p in pkts4 {
            let h = try XCTUnwrap(Header(data: p))
            if h.pktType == Proto.pktVideoData && h.shardIndex == 1 {
                dropSeq = h.packetSeq
                continue
            }
            if h.pktType == Proto.pktFECParity { continue }
            rcv.handlePacket(p, nowNs: now)
        }
        now += 2_000_000
        rcv.tick(nowNs: now)
        XCTAssertTrue(nacks.contains { $0.contains(dropSeq) }, "live frame's missing seq not NACKed")
    }
}

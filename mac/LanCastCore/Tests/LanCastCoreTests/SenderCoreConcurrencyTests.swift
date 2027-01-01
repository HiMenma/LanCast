import XCTest
@testable import LanCastCore

final class SenderCoreConcurrencyTests: XCTestCase {
    private func makeKeys() throws -> SessionKeys {
        try SessionKeys.derive(shared: randomBytes(32), nonceA: randomBytes(32), nonceB: randomBytes(32),
                               pubA: randomBytes(32), pubB: randomBytes(32))
    }

    private func makeFeedback(keys: SessionKeys, pktType: UInt8, frameID: UInt32, payload: [UInt8]) throws -> Data {
        var h = Header()
        h.version = Proto.version
        h.pktType = pktType
        h.epoch = 1
        h.packetSeq = 1
        h.frameID = frameID
        h.payloadLen = UInt16(Proto.shardSize)
        var blk = [UInt8](repeating: 0, count: Proto.shardSize)
        for i in 0..<min(payload.count, Proto.shardPayload) { blk[i] = payload[i] }
        return try sealPacket(key: keys.kR2S, salt: keys.saltR2S, header: h, block: blk)
    }

    private func makeFrame(_ i: Int, bytes: Int) -> Data {
        var d = Data(count: bytes)
        d.withUnsafeMutableBytes { raw in
            let p = raw.bindMemory(to: UInt8.self)
            for j in 0..<bytes { p[j] = UInt8((i &* 31 &+ j &* 7) & 0xFF) }
        }
        return d
    }

    /// Mirrors the production race: prepareFrame on the send queue while NACK and
    /// IDR_REQ feedback and counter snapshots arrive on other queues.
    func testConcurrentPrepareFeedbackAndIDR() throws {
        let keys = try makeKeys()
        let core = SenderCore(keys: keys, epoch: 0x01020304, k: 4, mP: 2, mIDR: 3)
        let frameCount = 120
        let frame = makeFrame(1, bytes: 30_000)

        // Pre-build feedback datagrams: NACKs for a spread of sequence numbers
        // and IDR_REQ packets with distinct request IDs.
        var nackPackets: [Data] = []
        var idrPackets: [Data] = []
        for n in 0..<64 {
            let seqs: [UInt64] = [UInt64(n * 13 + 1), UInt64(n * 13 + 2), UInt64(n * 13 + 7)]
            nackPackets.append(try makeFeedback(keys: keys, pktType: Proto.pktNACK, frameID: 0, payload: encodeNACK(seqs)))
            let reqID = UInt64(n + 1)
            idrPackets.append(try makeFeedback(keys: keys, pktType: Proto.pktIDRReq, frameID: 0, payload: encodeU64(reqID)))
        }

        let group = DispatchGroup()
        let q = DispatchQueue(label: "test.sender.core", attributes: .concurrent)
        var failures: [String] = []
        let failLock = NSLock()
        func record(_ msg: String) {
            failLock.lock()
            failures.append(msg)
            failLock.unlock()
        }

        // Producer: packetize + encrypt frames.
        group.enter()
        q.async {
            defer { group.leave() }
            do {
                for i in 0..<frameCount {
                    let (fid, pkts) = try core.prepareFrame(annexB: frame, isIDR: i % 30 == 0, ptsUs: UInt64(i * 16667))
                    if fid != UInt32(i + 1) { record("frameID \(fid) != \(i + 1)") }
                    if pkts.isEmpty { record("empty packets for frame \(i)") }
                }
            } catch {
                record("prepareFrame threw \(error)")
            }
        }

        // Feedback consumers: NACK lookups + IDR requests concurrently.
        for worker in 0..<3 {
            group.enter()
            q.async {
                defer { group.leave() }
                var now: UInt64 = 1_000_000_000 + UInt64(worker) * 500_000_000
                for round in 0..<400 {
                    let np = nackPackets[(round + worker) % nackPackets.count]
                    let res = core.handleFeedback(np, nowNs: now)
                    for pkt in res.resendPackets {
                        // Cached packets must stay decryptable intact.
                        if (try? openPacket(key: keys.kS2R, salt: keys.saltS2R, packet: pkt)) == nil {
                            record("corrupt resend packet")
                        }
                    }
                    let ip = idrPackets[(round + worker) % idrPackets.count]
                    _ = core.handleFeedback(ip, nowNs: now)
                    _ = core.requestIDR(requestID: UInt64(1000 + round), nowNs: now)
                    now &+= 10_000_000
                }
            }
        }

        // Telemetry readers.
        for _ in 0..<2 {
            group.enter()
            q.async {
                defer { group.leave() }
                var last = UInt64(0)
                for _ in 0..<2000 {
                    let s = core.stats()
                    if s.framesSent < last { record("framesSent went backwards") }
                    last = s.framesSent
                }
            }
        }

        group.wait()
        XCTAssertTrue(failures.isEmpty, "concurrency failures: \(failures)")
        let st = core.stats()
        XCTAssertEqual(st.framesSent, UInt64(frameCount))
        XCTAssertEqual(st.lastFrameID, UInt32(frameCount))
        XCTAssertGreaterThan(st.nackReceived, 0)
        XCTAssertGreaterThan(st.idrReqReceived, 0)
        XCTAssertGreaterThan(st.idrForced, 0)
    }

    /// Concurrent duplicate IDR requests for the same requestID must trigger at most one IDR.
    func testRequestIDRDedupeUnderConcurrency() throws {
        let keys = try makeKeys()
        let core = SenderCore(keys: keys, epoch: 1)
        let group = DispatchGroup()
        let q = DispatchQueue(label: "test.idr", attributes: .concurrent)
        let lock = NSLock()
        var trueCount = 0
        let base: UInt64 = 10_000_000_000
        for i in 0..<16 {
            group.enter()
            q.async {
                defer { group.leave() }
                let ok = core.requestIDR(requestID: 7, nowNs: base + UInt64(i) * 1_000_000)
                if ok {
                    lock.lock()
                    trueCount += 1
                    lock.unlock()
                }
            }
        }
        group.wait()
        XCTAssertEqual(trueCount, 1)
        XCTAssertEqual(core.stats().idrForced, 1)
        // Debounce: a new request inside 200 ms is rejected, after it is accepted.
        XCTAssertFalse(core.requestIDR(requestID: 8, nowNs: base + 100_000_000))
        XCTAssertTrue(core.requestIDR(requestID: 9, nowNs: base + 400_000_000))
        XCTAssertEqual(core.stats().idrForced, 2)
    }

    /// Rough throughput guard for the send hot path (packetize + FEC + AES-GCM).
    func testPrepareFrameThroughput() throws {
        let keys = try makeKeys()
        let core = SenderCore(keys: keys, epoch: 1)
        let small = makeFrame(1, bytes: 125_000) // ~94 data shards, typical 60 Mbps 4K P-frame
        let large = makeFrame(2, bytes: 600_000) // IDR-sized frame
        let t0 = DispatchTime.now().uptimeNanoseconds
        for i in 0..<60 {
            _ = try core.prepareFrame(annexB: small, isIDR: i == 0, ptsUs: UInt64(i * 16667))
        }
        let smallAvgMs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000.0 / 60.0
        let t1 = DispatchTime.now().uptimeNanoseconds
        for _ in 0..<5 {
            _ = try core.prepareFrame(annexB: large, isIDR: true, ptsUs: 0)
        }
        let largeAvgMs = Double(DispatchTime.now().uptimeNanoseconds - t1) / 1_000_000.0 / 5.0
        print(String(format: "prepareFrame avg: 125KB=%.2f ms, 600KB=%.2f ms", smallAvgMs, largeAvgMs))
        // Release builds run ~0.3 ms / ~1.8 ms; debug and ThreadSanitizer builds
        // are 50-300x slower, so this only guards against pathological regressions.
        XCTAssertLessThan(smallAvgMs, 1500.0, "prepareFrame took far longer than expected")
        XCTAssertLessThan(largeAvgMs, 8000.0, "IDR packetization took far longer than expected")
    }
}

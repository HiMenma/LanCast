import XCTest
@testable import LanCastCore

final class GoldenVectorTests: XCTestCase {
    private func loadVectors() throws -> [String: Any] {
        guard let url = Bundle.module.url(forResource: "protocol_vectors", withExtension: "json", subdirectory: "Fixtures") else {
            throw XCTSkip("missing protocol_vectors.json fixture")
        }
        let data = try Data(contentsOf: url)
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw XCTSkip("bad vectors json")
        }
        return obj
    }

    func testHeadersRoundTrip() throws {
        let v = try loadVectors()
        let headers = v["headers"] as! [[String: Any]]
        XCTAssertGreaterThanOrEqual(headers.count, 3)
        for h in headers {
            let hex = h["hex"] as! String
            let bytes = try XCTUnwrap(bytesFromHex(hex))
            let hdr = try XCTUnwrap(Header(data: bytes))
            XCTAssertEqual(hexString(hdr.encode()), hex, "header re-encode mismatch for \(h["name"] ?? "")")
        }
    }

    func testBlocks() throws {
        let v = try loadVectors()
        let blocks = v["blocks"] as! [[String: Any]]
        for b in blocks {
            let data = try XCTUnwrap(bytesFromHex(b["dataHex"] as! String))
            let want = b["blockHex"] as! String
            let blk = try XCTUnwrap(putBlock(data))
            XCTAssertEqual(hexString(blk), want)
            let back = try XCTUnwrap(blockData(blk))
            XCTAssertEqual(back, data)
        }
    }

    func testControlFrame() throws {
        let v = try loadVectors()
        let cf = v["controlFrame"] as! [String: Any]
        let payload = Data((cf["payload"] as! String).utf8)
        let msgType = UInt8(cf["msgType"] as! Int)
        let frame = encodeControlFrame(msgType: msgType, payload: payload)
        XCTAssertEqual(hexString(frame), cf["hex"] as! String)
        var parser = ControlFrameParser()
        parser.append(frame)
        let parsed = try XCTUnwrap(parser.next())
        XCTAssertEqual(parsed.0, msgType)
        XCTAssertEqual(parsed.1, payload)
        XCTAssertNil(parser.next())
    }

    func testCryptoVector() throws {
        let v = try loadVectors()
        let c = v["crypto"] as! [String: Any]
        func d(_ key: String) -> Data { Data(bytesFromHex(c[key] as! String)!) }
        let privA = try X25519KeyPair(rawPrivateKey: d("privA"))
        XCTAssertEqual(hexString(privA.publicKeyRaw), c["pubA"] as! String)
        let shared = try privA.sharedSecret(with: d("pubB"))
        XCTAssertEqual(hexString(shared), c["shared"] as! String)

        let keys = try SessionKeys.derive(shared: shared, nonceA: d("nonceA"), nonceB: d("nonceB"), pubA: d("pubA"), pubB: d("pubB"))
        XCTAssertEqual(hexString(keys.master), c["master"] as! String)
        XCTAssertEqual(hexString(keys.kS2R), c["kS2R"] as! String)
        XCTAssertEqual(hexString(keys.kR2S), c["kR2S"] as! String)
        XCTAssertEqual(hexString(keys.saltS2R), c["saltS2R"] as! String)
        XCTAssertEqual(hexString(keys.saltR2S), c["saltR2S"] as! String)
        XCTAssertEqual(hexString(keys.sas), c["sas"] as! String)
        XCTAssertEqual(hexString(keys.pinKey), c["pinKey"] as! String)
        XCTAssertEqual(hexString(keys.transcript), c["transcript"] as! String)
        XCTAssertEqual(keys.pinAuth(), c["pinAuth"] as! String)
        XCTAssertTrue(keys.verifyPinAuth(c["pinAuth"] as! String))
        XCTAssertFalse(keys.verifyPinAuth("00" + (c["pinAuth"] as! String).dropFirst(2)))

        let hdr = try XCTUnwrap(Header(data: d("headerHex")))
        let block = try XCTUnwrap(bytesFromHex(c["blockHex"] as! String))
        let packet = try sealPacket(key: keys.kS2R, salt: keys.saltS2R, header: hdr, block: block)
        XCTAssertEqual(hexString(packet), c["packetHex"] as! String)
        let (oh, ob) = try openPacket(key: keys.kS2R, salt: keys.saltS2R, packet: packet)
        XCTAssertEqual(oh, hdr)
        XCTAssertEqual(ob, block)
        let nonce = makeNonce(salt: keys.saltS2R, seq: hdr.packetSeq)
        XCTAssertEqual(hexString(nonce), c["nonceHex"] as! String)
    }

    func testFECVectors() throws {
        let v = try loadVectors()
        let vectors = v["fec"] as! [[String: Any]]
        for fv in vectors {
            let k = fv["k"] as! Int
            let m = fv["m"] as! Int
            let kAct = fv["kAct"] as! Int
            let shardSize = fv["shardSize"] as! Int
            let dataHex = fv["data"] as! [String]
            let parityHex = fv["parity"] as! [String]
            let data = dataHex.map { bytesFromHex($0)! }
            let parity = parityHex.map { bytesFromHex($0)! }
            let gen = try FECGenerator.get(k: k, m: m)
            let enc = gen.encodeGroup(data, shardSize: shardSize)
            XCTAssertEqual(enc.count, m)
            for p in 0..<m {
                XCTAssertEqual(hexString(enc[p]), parityHex[p], "parity mismatch in \(fv["name"] ?? "") p=\(p)")
            }
            let erase = fv["erase"] as! [Int]
            let recPos = fv["recoveredPos"] as! [Int]
            let recovered = fv["recovered"] as! [String]
            var shards: [Int: [UInt8]] = [:]
            for j in 0..<kAct where !erase.contains(j) {
                shards[j] = data[j]
            }
            for p in 0..<m { shards[kAct + p] = parity[p] }
            let rec = try gen.recover(kAct: kAct, m: m, shards: shards, shardSize: shardSize)
            for (i, pos) in recPos.enumerated() {
                XCTAssertEqual(hexString(rec[pos]), recovered[i], "recovery mismatch in \(fv["name"] ?? "") pos=\(pos)")
                XCTAssertEqual(rec[pos], data[pos])
            }
        }
    }

    func testFramePacketizationVector() throws {
        let v = try loadVectors()
        let f = v["frame"] as! [String: Any]
        let annexB = bytesFromHex(f["annexBHex"] as! String)!
        let pkts = try FramePacketizer.buildFramePackets(
            frameID: UInt32(f["frameID"] as! Int),
            ptsUs: UInt64(f["ptsUs"] as! Int),
            isIDR: f["isIDR"] as! Bool,
            annexB: annexB,
            epoch: UInt32(f["epoch"] as! Int),
            k: f["k"] as! Int,
            mP: f["mP"] as! Int,
            mIDR: f["mIDR"] as! Int,
            seqStart: UInt64(f["seqStart"] as! Int)
        )
        XCTAssertEqual(pkts.count, f["packetCount"] as! Int)
        XCTAssertEqual(hexString(pkts[0].header.encode()), f["firstHeaderHex"] as! String)
        XCTAssertEqual(hexString(pkts[0].block), f["firstBlockHex"] as! String)
        let order = f["order"] as! [[String: Any]]
        for (i, o) in order.enumerated() {
            let p = pkts[i]
            XCTAssertEqual(Int(p.header.packetSeq), o["seq"] as! Int)
            XCTAssertEqual(Int(p.header.pktType), o["type"] as! Int)
            XCTAssertEqual(Int(p.header.fecGroup), o["group"] as! Int)
            XCTAssertEqual(Int(p.header.shardIndex), o["shard"] as! Int)
            XCTAssertEqual(Int(p.header.flags), o["flags"] as! Int)
        }
        XCTAssertEqual(Int(pkts.last!.header.packetSeq), f["lastSeq"] as! Int)
        XCTAssertEqual(Int(pkts[0].header.totalDataShards), f["totalDataShards"] as! Int)
    }

    func testNACKVector() throws {
        let v = try loadVectors()
        let n = v["nack"] as! [String: Any]
        let seqs = (n["seqs"] as! [NSNumber]).map { $0.uint64Value }
        let enc = encodeNACK(seqs)
        XCTAssertEqual(hexString(enc), n["hex"] as! String)
        XCTAssertEqual(decodeNACK(bytesFromHex(n["hex"] as! String)!), seqs)
    }

    func testScaleVectors() throws {
        let v = try loadVectors()
        let cases = v["scale"] as! [[String: Any]]
        for c in cases {
            let r = AspectFit.compute(srcW: c["srcW"] as! Int, srcH: c["srcH"] as! Int,
                                      dstW: c["dstW"] as! Int, dstH: c["dstH"] as! Int)
            XCTAssertEqual(r.x, c["x"] as! Int)
            XCTAssertEqual(r.y, c["y"] as! Int)
            XCTAssertEqual(r.w, c["w"] as! Int)
            XCTAssertEqual(r.h, c["h"] as! Int)
        }
    }

    func testSenderReceiverLoopbackWithFECRecovery() throws {
        let keys = try SessionKeys.derive(shared: randomBytes(32), nonceA: randomBytes(32), nonceB: randomBytes(32),
                                          pubA: randomBytes(32), pubB: randomBytes(32))
        let sender = SenderCore(keys: keys, epoch: 0x01020304, k: 4, mP: 2, mIDR: 3)
        var received: [ReceivedFrame] = []
        var nacks: [[UInt64]] = []
        var idrReqs: [UInt64] = []
        var cfg = ReceiverConfig(key: keys.kS2R, salt: keys.saltS2R)
        cfg.epoch = 0x01020304
        cfg.onFrame = { received.append($0) }
        cfg.onNack = { nacks.append($0) }
        cfg.onIDRReq = { idrReqs.append($0) }
        let rcv = ReceiverCore(cfg: cfg)

        var now: UInt64 = 1_000_000_000
        var sentPayloads = [Data]()
        for i in 0..<12 {
            // ~40 KB frames spanning 3 groups of 4
            var frame = Data()
            for j in 0..<30_000 { frame.append(UInt8((i * 31 + j * 7) & 0xFF)) }
            sentPayloads.append(frame)
            let (_, packets) = try sender.prepareFrame(annexB: frame, isIDR: i == 0, ptsUs: UInt64(1000 + i))
            for (idx, pkt) in packets.enumerated() {
                // Drop 1 of every 20 packets (within FEC capacity: 2 parity per group).
                if idx % 20 == 3 { continue }
                rcv.handlePacket(pkt, nowNs: now + UInt64(idx * 1000))
            }
            rcv.tick(nowNs: now + 5_000_000)
            now += 16_666_667
        }
        XCTAssertEqual(received.count, 12)
        for (i, f) in received.enumerated() {
            XCTAssertEqual(f.frameID, UInt32(i + 1))
            XCTAssertEqual(f.data, sentPayloads[i])
            XCTAssertEqual(f.isIDR, i == 0)
        }
        let st = rcv.snapshotStats()
        XCTAssertGreaterThan(st.fecRecovered, 0)
        XCTAssertEqual(st.framesDropped, 0)
        XCTAssertFalse(st.waitingForIDR)
        _ = nacks
        _ = idrReqs
    }
}

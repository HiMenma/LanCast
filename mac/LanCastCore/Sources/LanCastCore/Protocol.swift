// LanCast wire protocol shared with the Go receiver (internal/protocol).
// All multi-byte integers are big-endian. See DESIGN.md §4.
import Foundation

public enum Proto {
    public static let magic: [UInt8] = [0x4C, 0x43, 0x53, 0x54] // "LCST"
    public static let version: UInt8 = 1
    public static let headerSize = 40
    public static let shardPayload = 1332
    public static let shardSize = 1336
    public static let gcmTagSize = 16
    public static let packetSize = 1392

    public static let defaultControlPort = 47800
    public static let defaultMediaPort = 47801
    public static let defaultDiscoveryPort = 47802

    public static let defaultFECGroupSize = 12
    public static let defaultFECParityP = 2
    public static let defaultFECParityIDR = 3

    // Receiver frame-reassembly deadlines, measured from a frame's first packet
    // arrival to its last data shard. The sender spreads a frame's burst over at
    // most defaultPacingSpreadPMs (P) / defaultPacingSpreadIDRMs (IDR), so the
    // deadline leaves headroom above that spread for Wi-Fi jitter and one NACK
    // round trip. Mirrors internal/protocol/header.go.
    public static let defaultFrameDeadlineMs = 12.0
    public static let maxFrameDeadlineMs = 20.0
    public static let defaultIDRFrameDeadlineMs = 30.0
    public static let defaultIDRThrottleMs = 200.0
    // Sender per-frame burst spread caps (SenderCore.pacingIntervalNs).
    public static let pacingSpreadPMs = 6.0
    public static let pacingSpreadIDRMs = 12.0
    public static let retxRingSize = 4096
    public static let replayWindowSize = 4096
    public static let maxFramesInFlight = 16
    public static let maxDataShards = 65535

    // UDP packet types
    public static let pktVideoData: UInt8 = 1
    public static let pktFECParity: UInt8 = 2
    public static let pktNACK: UInt8 = 3
    public static let pktIDRReq: UInt8 = 4
    public static let pktPing: UInt8 = 5
    public static let pktPong: UInt8 = 6

    // Header flags. bit3 "retransmitted" is intentionally unused: retransmissions
    // resend the cached ciphertext verbatim so the AAD can never change.
    public static let flagIsIDR: UInt16 = 1 << 0
    public static let flagEndOfFrame: UInt16 = 1 << 1

    // TCP control message types
    public static let msgHello: UInt8 = 1
    public static let msgHelloAck: UInt8 = 2
    public static let msgAuthPIN: UInt8 = 3
    public static let msgAccept: UInt8 = 4
    public static let msgReject: UInt8 = 5
    public static let msgPing: UInt8 = 6
    public static let msgPong: UInt8 = 7
    public static let msgStart: UInt8 = 8
    public static let msgStop: UInt8 = 9
    public static let msgIDRReq: UInt8 = 10
    public static let msgSnapshot: UInt8 = 11
    public static let msgSnapshotDone: UInt8 = 12
    public static let msgSetQuality: UInt8 = 13
    public static let msgStats: UInt8 = 14
    public static let msgGoodbye: UInt8 = 15
    public static let msgClockSync: UInt8 = 16

    public static let maxControlFrame = 256 * 1024

    // Discovery
    public static let discoveryProbe: UInt8 = 1
    public static let discoveryBeacon: UInt8 = 2
}

// MARK: - Big-endian helpers

@inline(__always) func be16(_ b: [UInt8], _ o: Int) -> UInt16 {
    (UInt16(b[o]) << 8) | UInt16(b[o + 1])
}
@inline(__always) func be32(_ b: [UInt8], _ o: Int) -> UInt32 {
    (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
}
@inline(__always) func be64(_ b: [UInt8], _ o: Int) -> UInt64 {
    var v: UInt64 = 0
    for i in 0..<8 { v = (v << 8) | UInt64(b[o + i]) }
    return v
}
@inline(__always) func putBE16(_ b: inout [UInt8], _ o: Int, _ v: UInt16) {
    b[o] = UInt8(truncatingIfNeeded: v >> 8)
    b[o + 1] = UInt8(truncatingIfNeeded: v)
}
@inline(__always) func putBE32(_ b: inout [UInt8], _ o: Int, _ v: UInt32) {
    b[o] = UInt8(truncatingIfNeeded: v >> 24)
    b[o + 1] = UInt8(truncatingIfNeeded: v >> 16)
    b[o + 2] = UInt8(truncatingIfNeeded: v >> 8)
    b[o + 3] = UInt8(truncatingIfNeeded: v)
}
@inline(__always) func putBE64(_ b: inout [UInt8], _ o: Int, _ v: UInt64) {
    for i in 0..<8 { b[o + i] = UInt8(truncatingIfNeeded: v >> (56 - 8 * i)) }
}

public func hexString(_ bytes: [UInt8]) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
}
public func hexString(_ data: Data) -> String { hexString([UInt8](data)) }
public func bytesFromHex(_ s: String) -> [UInt8]? {
    let chars = Array(s.utf8)
    if chars.count % 2 != 0 { return nil }
    var out = [UInt8]()
    out.reserveCapacity(chars.count / 2)
    func nib(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 97...102: return c - 97 + 10
        case 65...70: return c - 65 + 10
        default: return nil
        }
    }
    var i = 0
    while i < chars.count {
        guard let hi = nib(chars[i]), let lo = nib(chars[i + 1]) else { return nil }
        out.append((hi << 4) | lo)
        i += 2
    }
    return out
}

// MARK: - UDP header

public struct Header: Equatable {
    public var version: UInt8 = Proto.version
    public var pktType: UInt8 = 0
    public var flags: UInt16 = 0
    public var epoch: UInt32 = 0
    public var packetSeq: UInt64 = 0
    public var frameID: UInt32 = 0
    public var payloadLen: UInt16 = UInt16(Proto.shardSize)
    public var fecGroup: UInt8 = 0
    public var shardIndex: UInt8 = 0
    public var fecK: UInt8 = 0
    public var fecM: UInt8 = 0
    public var totalDataShards: UInt16 = 0
    public var ptsUs: UInt64 = 0

    public init() {}

    public var isIDR: Bool { flags & Proto.flagIsIDR != 0 }
    public var endOfFrame: Bool { flags & Proto.flagEndOfFrame != 0 }
    public var globalDataPos: Int { Int(fecGroup) * Int(fecK) + Int(shardIndex) }

    public func encode() -> [UInt8] {
        var b = [UInt8](repeating: 0, count: Proto.headerSize)
        b[0] = Proto.magic[0]; b[1] = Proto.magic[1]; b[2] = Proto.magic[2]; b[3] = Proto.magic[3]
        b[4] = version
        b[5] = pktType
        putBE16(&b, 6, flags)
        putBE32(&b, 8, epoch)
        putBE64(&b, 12, packetSeq)
        putBE32(&b, 20, frameID)
        putBE16(&b, 24, payloadLen)
        b[26] = fecGroup
        b[27] = shardIndex
        b[28] = fecK
        b[29] = fecM
        putBE16(&b, 30, totalDataShards)
        putBE64(&b, 32, ptsUs)
        return b
    }

    public init?(data: [UInt8]) {
        guard data.count >= Proto.headerSize else { return nil }
        guard data[0] == Proto.magic[0], data[1] == Proto.magic[1], data[2] == Proto.magic[2], data[3] == Proto.magic[3] else { return nil }
        guard data[4] == Proto.version else { return nil }
        pktType = data[5]
        flags = be16(data, 6)
        epoch = be32(data, 8)
        packetSeq = be64(data, 12)
        frameID = be32(data, 20)
        payloadLen = be16(data, 24)
        fecGroup = data[26]
        shardIndex = data[27]
        fecK = data[28]
        fecM = data[29]
        totalDataShards = be16(data, 30)
        ptsUs = be64(data, 32)
        version = data[4]
    }

    public init?(data: Data) { self.init(data: [UInt8](data)) }
}

// MARK: - Fixed 1336-byte encrypted block layout

public func putBlock(_ payload: [UInt8]) -> [UInt8]? {
    guard payload.count <= Proto.shardPayload else { return nil }
    var blk = [UInt8](repeating: 0, count: Proto.shardSize)
    putBE16(&blk, 0, UInt16(payload.count))
    blk.replaceSubrange(2..<(2 + payload.count), with: payload)
    return blk
}

public func blockData(_ blk: [UInt8]) -> [UInt8]? {
    guard blk.count >= Proto.shardSize else { return nil }
    let n = Int(be16(blk, 0))
    guard n <= Proto.shardPayload else { return nil }
    return Array(blk[2..<(2 + n)])
}

public func encodeNACK(_ seqs: [UInt64]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: 8 * seqs.count)
    for (i, s) in seqs.enumerated() { putBE64(&out, i * 8, s) }
    return out
}

public func decodeNACK(_ b: [UInt8]) -> [UInt64] {
    let n = b.count / 8
    var out = [UInt64]()
    out.reserveCapacity(n)
    for i in 0..<n { out.append(be64(b, i * 8)) }
    return out
}

public func encodeU64(_ v: UInt64) -> [UInt8] {
    var b = [UInt8](repeating: 0, count: 8)
    putBE64(&b, 0, v)
    return b
}

public func decodeU64(_ b: [UInt8]) -> UInt64? {
    guard b.count >= 8 else { return nil }
    return be64(b, 0)
}

// MARK: - TCP control framing: uint32 BE length || msgType || JSON

public func encodeControlFrame(msgType: UInt8, payload: Data) -> Data {
    precondition(payload.count + 1 <= Proto.maxControlFrame)
    var out = Data(capacity: 5 + payload.count)
    var len = UInt32(payload.count + 1).bigEndian
    withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
    out.append(msgType)
    out.append(payload)
    return out
}

public func encodeControlJSON<T: Encodable>(_ msgType: UInt8, _ value: T) throws -> Data {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    let payload = try enc.encode(value)
    return encodeControlFrame(msgType: msgType, payload: payload)
}

public struct ControlFrameParser {
    private var buf = Data()
    public init() {}
    public mutating func append(_ data: Data) {
        buf.append(data)
    }
    /// Returns the next complete (msgType, payload) frame, or nil if more bytes are needed.
    public mutating func next() -> (UInt8, Data)? {
        guard buf.count >= 4 else { return nil }
        let len = buf.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        let n = Int(UInt32(bigEndian: len))
        guard n >= 1, n <= Proto.maxControlFrame else {
            buf.removeAll()
            return nil
        }
        guard buf.count >= 4 + n else { return nil }
        let msgType = buf[buf.startIndex + 4]
        let payload = buf.subdata(in: (buf.startIndex + 5)..<(buf.startIndex + 4 + n))
        buf.removeFirst(4 + n)
        return (msgType, payload)
    }
}

// MARK: - Control JSON messages

public struct Hello: Codable {
    public var version: Int = 1
    public var deviceName: String
    public var fingerprint: String
    public var platform: String
    public var role: String
    public var codecs: [String]
    public var srcW: Int
    public var srcH: Int
    public var fps: Int
    public var bitrate: Int
    public var quality: String?
    public var wantCodec: String?
    public var wantDecoder: String?
    public var nonceA: String
    public var pubKey: String
}

public struct HelloAck: Codable {
    public var version: Int
    public var deviceName: String
    public var fingerprint: String
    public var platform: String?
    public var codecs: [String]
    public var decoders: [String]?
    public var pinRequired: Bool
    public var nonceB: String
    public var pubKey: String
}

public struct AuthPIN: Codable {
    public var mac: String
}

public struct Accept: Codable {
    public var codec: String
    public var decoder: String?
    public var width: Int
    public var height: Int
    public var fps: Int
    public var bitrate: Int
    public var epoch: UInt32
    public var deviceId: String?
}

public struct Reject: Codable {
    public var reason: String
}

public struct PingMsg: Codable {
    public var t0Us: UInt64
}

public struct PongMsg: Codable {
    public var t0Us: UInt64
    public var t1Us: UInt64
    public var t2Us: UInt64
}

public struct ClockSyncMsg: Codable {
    public var offsetUs: Int64
    public var rttUs: Int64
}

public struct IDRReqMsg: Codable {
    public var requestId: UInt64
}

public struct SetQualityMsg: Codable {
    public var quality: String?
    public var bitrate: Int
    public var maxQP: Int
}

public struct SnapshotDoneMsg: Codable {
    public var path: String?
    public var width: Int?
    public var height: Int?
    public var error: String?
}

public struct GoodbyeMsg: Codable {
    public var reason: String?
}

public struct EmptyMsg: Codable {}

/// Telemetry snapshot sent by the receiver via MsgStats (field names match Go).
public struct StatsMsg: Codable {
    public var timestampMs: Int64?
    public var state: String?
    public var codec: String?
    public var decoderPath: String?
    public var sessionId: Int?
    public var dpiForWindow: Int?
    public var clientW: Int?
    public var clientH: Int?
    public var srcW: Int?
    public var srcH: Int?
    public var texW: Int?
    public var texH: Int?
    public var dstX: Int?
    public var dstY: Int?
    public var dstW: Int?
    public var dstH: Int?
    public var scale: Double?
    public var fps: Double?
    public var decodeFps: Double?
    public var renderFps: Double?
    public var rxMbps: Double?
    public var txMbps: Double?
    public var bitrateBps: Int64?
    public var lostPkts: UInt64?
    public var nackCount: UInt64?
    public var nackSentPkts: UInt64?
    public var retxCount: UInt64?
    public var fecRecovered: UInt64?
    public var fecParityPkts: UInt64?
    public var idrRequests: UInt64?
    public var idrRecoveries: UInt64?
    public var duplicateOrRetxPkts: UInt64?
    public var authFailPkts: UInt64?
    public var framesReceived: UInt64?
    public var framesDropped: UInt64?
    public var framesDecoded: UInt64?
    public var framesPresented: UInt64?
    public var decodeMsAvg: Double?
    public var decodeMsP95: Double?
    public var encodeMsAvg: Double?
    public var pipelineP50Ms: Double?
    public var completeToPresentP50Ms: Double?
    public var completeToPresentP95Ms: Double?
    public var captureToCompleteP50Ms: Double?
    public var pipelineP95Ms: Double?
    public var rttMs: Double?
    public var renderQueueDepth: Int?
    public var clockOffsetUs: Int64?
    public var uptimeS: Double?
    public var waitingForIDR: Bool?
    public var hudVisible: Bool?
    public var pinRequired: Bool?
    public var lastError: String?
    public var snapshots: [String]?
}

// MARK: - Discovery

public struct DisplayInfo: Codable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var scale: Int?
}

public struct Beacon: Codable {
    public var deviceId: String
    public var name: String
    public var fingerprint: String
    public var role: String
    public var platform: String?
    public var tcpPort: Int
    public var udpPort: Int
    public var displays: [DisplayInfo]?
    public var version: String
}

public func encodeDiscovery(type: UInt8, beacon: Beacon) throws -> Data {
    let js = try JSONEncoder().encode(beacon)
    var out = Data(Proto.magic)
    out.append(Proto.version)
    out.append(type)
    out.append(js)
    return out
}

public func decodeDiscovery(_ data: Data) -> (UInt8, Beacon)? {
    let b = [UInt8](data)
    guard b.count >= 6, b[0] == Proto.magic[0], b[1] == Proto.magic[1], b[2] == Proto.magic[2], b[3] == Proto.magic[3], b[4] == Proto.version else { return nil }
    guard b[5] == Proto.discoveryProbe || b[5] == Proto.discoveryBeacon else { return nil }
    guard let beacon = try? JSONDecoder().decode(Beacon.self, from: Data(b[6...])) else { return nil }
    return (b[5], beacon)
}

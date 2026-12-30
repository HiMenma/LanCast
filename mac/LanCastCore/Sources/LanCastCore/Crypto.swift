// Key agreement and media encryption: X25519 ECDH, HKDF-SHA256 key schedule,
// AES-128-GCM with nonce = 4B saltPrefix || 8B packetSeq and AAD = 40B header,
// plus the PIN proof (HMAC-SHA256 bound to the ECDH session transcript).
// Byte-compatible with internal/crypto/crypto.go.
import Foundation
import CryptoKit

public enum CryptoError: Error {
    case badKeyMaterial
    case sealFailed
    case openFailed
}

public func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
public func hmacSHA256(key: Data, message: Data) -> Data {
    Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
}

public func hkdf(ikm: Data, salt: Data?, info: Data, length: Int) -> Data {
    let key = HKDF<SHA256>.deriveKey(
        inputKeyMaterial: SymmetricKey(data: ikm),
        salt: salt ?? Data(),
        info: info,
        outputByteCount: length
    )
    return key.withUnsafeBytes { Data($0) }
}

public struct X25519KeyPair {
    public let privateKey: Curve25519.KeyAgreement.PrivateKey

    public init() { self.privateKey = Curve25519.KeyAgreement.PrivateKey() }

    public init(rawPrivateKey: Data) throws {
        self.privateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPrivateKey)
    }

    public var publicKeyRaw: Data { privateKey.publicKey.rawRepresentation }
    public var privateKeyRaw: Data { privateKey.rawRepresentation }

    public func sharedSecret(with peerPub: Data) throws -> Data {
        let pub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPub)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: pub)
        return secret.withUnsafeBytes { Data($0) }
    }
}

public func fingerprint(of pub: Data) -> String { hexString(sha256(pub)) }

public struct SessionKeys {
    public let master: Data
    public let kS2R: Data
    public let kR2S: Data
    public let saltS2R: Data
    public let saltR2S: Data
    public let sas: Data
    public let pinKey: Data
    public let transcript: Data

    public static func derive(shared: Data, nonceA: Data, nonceB: Data, pubA: Data, pubB: Data) throws -> SessionKeys {
        guard shared.count == 32, nonceA.count == 32, nonceB.count == 32 else { throw CryptoError.badKeyMaterial }
        let nonces = nonceA + nonceB
        let okm = hkdf(ikm: shared, salt: nonces, info: Data("lancast-v1".utf8), length: 64)
        let master = okm.prefix(32)
        let kS2R = hkdf(ikm: Data(master), salt: nil, info: Data("lancast-v1-key-s2r".utf8), length: 16)
        let kR2S = hkdf(ikm: Data(master), salt: nil, info: Data("lancast-v1-key-r2s".utf8), length: 16)
        let saltS2R = hkdf(ikm: Data(master), salt: nil, info: Data("lancast-v1-salt-s2r".utf8), length: 4)
        let saltR2S = hkdf(ikm: Data(master), salt: nil, info: Data("lancast-v1-salt-r2s".utf8), length: 4)
        let sas = hkdf(ikm: shared, salt: nonces, info: Data("lancast-v1-sas".utf8), length: 32)
        let pinKey = hkdf(ikm: sas, salt: nil, info: Data("lancast-v1-pin-auth".utf8), length: 32)
        var tr = Data()
        tr.append(nonceA); tr.append(nonceB); tr.append(pubA); tr.append(pubB)
        let transcript = sha256(tr)
        return SessionKeys(master: Data(master), kS2R: kS2R, kR2S: kR2S, saltS2R: saltS2R, saltR2S: saltR2S,
                           sas: sas, pinKey: pinKey, transcript: transcript)
    }

    public func pinAuth() -> String {
        hexString(hmacSHA256(key: pinKey, message: transcript))
    }

    public func verifyPinAuth(_ gotHex: String) -> Bool {
        let want = Array(pinAuth().utf8)
        let got = Array(gotHex.utf8)
        guard want.count == got.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<want.count { diff |= want[i] ^ got[i] }
        return diff == 0
    }
}

public func makeNonce(salt: Data, seq: UInt64) -> Data {
    var n = Data(capacity: 12)
    n.append(salt.prefix(4))
    var s = seq.bigEndian
    withUnsafeBytes(of: &s) { n.append(contentsOf: $0) }
    return n
}

/// Seal a 1336-byte block into a fixed 1392-byte UDP packet:
/// 40B header (AAD) || 1336B ciphertext || 16B GCM tag.
public func sealPacket(key: Data, salt: Data, header: Header, block: [UInt8]) throws -> Data {
    precondition(block.count == Proto.shardSize)
    let hdr = header.encode()
    let nonce = try AES.GCM.Nonce(data: makeNonce(salt: salt, seq: header.packetSeq))
    let sealed = try AES.GCM.seal(Data(block), using: SymmetricKey(data: key), nonce: nonce, authenticating: Data(hdr))
    guard let combined = sealed.combined else { throw CryptoError.sealFailed }
    // combined = nonce(12) || ciphertext(1336) || tag(16)
    let ctAndTag = combined.dropFirst(12)
    guard ctAndTag.count == Proto.shardSize + Proto.gcmTagSize else { throw CryptoError.sealFailed }
    var out = Data(capacity: Proto.packetSize)
    out.append(contentsOf: hdr)
    out.append(ctAndTag)
    return out
}

/// Authenticate and decrypt a fixed-size UDP packet. Returns header + 1336-byte block.
public func openPacket(key: Data, salt: Data, packet: Data) throws -> (Header, [UInt8]) {
    guard packet.count == Proto.packetSize else { throw CryptoError.openFailed }
    let bytes = [UInt8](packet)
    guard let hdr = Header(data: bytes) else { throw CryptoError.openFailed }
    let hdrBytes = Array(bytes[0..<Proto.headerSize])
    let ct = Data(bytes[Proto.headerSize..<(Proto.headerSize + Proto.shardSize)])
    let tag = Data(bytes[(Proto.headerSize + Proto.shardSize)..<Proto.packetSize])
    let nonce = try AES.GCM.Nonce(data: makeNonce(salt: salt, seq: hdr.packetSeq))
    let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
    let pt = try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: Data(hdrBytes))
    guard pt.count == Proto.shardSize else { throw CryptoError.openFailed }
    return (hdr, [UInt8](pt))
}

public func randomBytes(_ count: Int) -> Data {
    var d = Data(count: count)
    _ = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
    return d
}

public func randomPIN() -> String {
    let v = UInt32.random(in: 0..<1_000_000)
    return String(format: "%06u", v)
}

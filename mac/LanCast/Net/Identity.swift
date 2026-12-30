// Persistent device identity (X25519 keypair, fingerprint, deviceId) and the
// trusted-peer list, stored as JSON under the app data directory.
import Foundation

struct DeviceIdentity {
    let keyPair: X25519KeyPair
    let fingerprint: String
    let deviceId: String
    let name: String

    var pubB64: String { keyPair.publicKeyRaw.base64EncodedString() }
}

struct PairedPeer: Codable, Equatable {
    var fingerprint: String
    var name: String
    var platform: String
    var pairedAt: Int64
}

final class IdentityStore {
    let dir: URL
    private(set) var identity: DeviceIdentity
    private(set) var peers: [PairedPeer]

    init(dataDir: URL? = nil) {
        let base = dataDir ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("LanCast", isDirectory: true)
        self.dir = base
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        self.identity = IdentityStore.loadOrCreateIdentity(dir: base)
        self.peers = IdentityStore.loadPeers(dir: base)
    }

    private struct StoredIdentity: Codable {
        var privB64: String
        var pubB64: String
        var fingerprint: String
        var deviceId: String
        var name: String
    }

    private static func loadOrCreateIdentity(dir: URL) -> DeviceIdentity {
        let url = dir.appendingPathComponent("identity.json")
        if let data = try? Data(contentsOf: url),
           let s = try? JSONDecoder().decode(StoredIdentity.self, from: data),
           let priv = Data(base64Encoded: s.privB64),
           let kp = try? X25519KeyPair(rawPrivateKey: priv) {
            return DeviceIdentity(keyPair: kp, fingerprint: s.fingerprint, deviceId: s.deviceId, name: s.name)
        }
        let kp = X25519KeyPair()
        let fp = fingerprint(of: kp.publicKeyRaw)
        var idBytes = randomBytes(8)
        let deviceId = hexString(idBytes)
        idBytes.removeAll()
        let name = Host.current().localizedName ?? "Mac"
        let st = StoredIdentity(privB64: kp.privateKeyRaw.base64EncodedString(),
                                pubB64: kp.publicKeyRaw.base64EncodedString(),
                                fingerprint: fp, deviceId: deviceId, name: name)
        if let data = try? JSONEncoder().encode(st) {
            try? data.write(to: url, options: .atomic)
        }
        return DeviceIdentity(keyPair: kp, fingerprint: fp, deviceId: deviceId, name: name)
    }

    private static func loadPeers(dir: URL) -> [PairedPeer] {
        let url = dir.appendingPathComponent("peers.json")
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([PairedPeer].self, from: data) {
            return list
        }
        return []
    }

    func isTrusted(fingerprint fp: String) -> Bool {
        peers.contains { $0.fingerprint == fp }
    }

    func addPeer(_ peer: PairedPeer) {
        peers.removeAll { $0.fingerprint == peer.fingerprint }
        peers.append(peer)
        savePeers()
    }

    func removePeer(fingerprint fp: String) {
        peers.removeAll { $0.fingerprint == fp }
        savePeers()
    }

    private func savePeers() {
        let url = dir.appendingPathComponent("peers.json")
        if let data = try? JSONEncoder().encode(peers) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

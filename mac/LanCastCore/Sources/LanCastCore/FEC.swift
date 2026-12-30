// Systematic Reed-Solomon erasure coding over GF(256), primitive polynomial
// 0x11d, generator 2. Byte-compatible with the Go implementation
// (internal/fec/fec.go) and locked by testdata/protocol_vectors.json.
//
//	V[i][j] = gf_pow(byte(i), j), i in [0, K+M), j in [0, K)
//	G = V * inverse(V[0:K, 0:K])   (first K rows are the identity)
//	parity[p] = XOR_j gf_mul(G[K+p][j], data[j])
//
// A trailing group with kAct < K data shards is treated as zero-padded.
import Foundation

public enum GF {
    public static let primPoly = 0x11d
    public static let maxShards = 255

    static let expTable: [UInt8] = {
        var exp = [UInt8](repeating: 0, count: 512)
        var log = [UInt8](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            exp[i] = UInt8(x)
            log[x] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= primPoly }
        }
        for i in 255..<512 { exp[i] = exp[i - 255] }
        return exp
    }()

    static let logTable: [UInt8] = {
        var log = [UInt8](repeating: 0, count: 256)
        var x = 1
        for i in 0..<255 {
            log[x] = UInt8(i)
            x <<= 1
            if x & 0x100 != 0 { x ^= primPoly }
        }
        return log
    }()

    /// Precomputed 256x256 multiplication table (64 KiB). Multiplication is
    /// a single table lookup — 20x faster than log/exp per byte in Swift.
    static let mulTable: [UInt8] = {
        var t = [UInt8](repeating: 0, count: 65536)
        for a in 1..<256 {
            let la = Int(logTable[a])
            for b in 1..<256 {
                let idx = Int(logTable[b]) + la
                t[(a << 8) | b] = expTable[idx]
            }
        }
        return t
    }()

    @inline(__always) public static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        mulTable[(Int(a) << 8) | Int(b)]
    }

    @inline(__always) public static func div(_ a: UInt8, _ b: UInt8) -> UInt8 {
        if a == 0 || b == 0 { return 0 }
        return expTable[Int(logTable[Int(a)]) + 255 - Int(logTable[Int(b)])]
    }

    @inline(__always) public static func pow(_ x: UInt8, _ n: Int) -> UInt8 {
        if n == 0 { return 1 }
        if x == 0 { return 0 }
        return expTable[(Int(logTable[Int(x)]) * n) % 255]
    }

    @inline(__always) public static func inv(_ a: UInt8) -> UInt8 {
        if a == 0 { return 0 }
        return expTable[255 - Int(logTable[Int(a)])]
    }
}

public struct GFMatrix {
    public var rows: Int
    public var cols: Int
    public var data: [UInt8]

    public init(rows: Int, cols: Int) {
        self.rows = rows
        self.cols = cols
        self.data = [UInt8](repeating: 0, count: rows * cols)
    }

    @inline(__always) public func at(_ r: Int, _ c: Int) -> UInt8 { data[r * cols + c] }
    @inline(__always) public mutating func set(_ r: Int, _ c: Int, _ v: UInt8) { data[r * cols + c] = v }

    public static func vandermonde(k: Int, m: Int) -> GFMatrix {
        var v = GFMatrix(rows: k + m, cols: k)
        for i in 0..<(k + m) {
            for j in 0..<k {
                v.set(i, j, GF.pow(UInt8(truncatingIfNeeded: i), j))
            }
        }
        return v
    }

    public static func invert(_ a: GFMatrix) throws -> GFMatrix {
        guard a.rows == a.cols else { throw FECError.singular }
        let n = a.rows
        var aug = GFMatrix(rows: n, cols: 2 * n)
        for r in 0..<n {
            for c in 0..<n { aug.set(r, c, a.at(r, c)) }
            aug.set(r, n + r, 1)
        }
        for col in 0..<n {
            var pivot = -1
            for r in col..<n where aug.at(r, col) != 0 { pivot = r; break }
            guard pivot >= 0 else { throw FECError.singular }
            if pivot != col {
                for c in 0..<(2 * n) {
                    let x = aug.at(col, c), y = aug.at(pivot, c)
                    aug.set(col, c, y); aug.set(pivot, c, x)
                }
            }
            let iv = GF.inv(aug.at(col, col))
            for c in 0..<(2 * n) { aug.set(col, c, GF.mul(aug.at(col, c), iv)) }
            for r in 0..<n where r != col {
                let f = aug.at(r, col)
                if f == 0 { continue }
                for c in 0..<(2 * n) {
                    aug.set(r, c, aug.at(r, c) ^ GF.mul(f, aug.at(col, c)))
                }
            }
        }
        var out = GFMatrix(rows: n, cols: n)
        for r in 0..<n {
            for c in 0..<n { out.set(r, c, aug.at(r, n + c)) }
        }
        return out
    }

    public static func multiply(_ a: GFMatrix, _ b: GFMatrix) throws -> GFMatrix {
        guard a.cols == b.rows else { throw FECError.singular }
        var out = GFMatrix(rows: a.rows, cols: b.cols)
        for i in 0..<a.rows {
            for j in 0..<b.cols {
                var s: UInt8 = 0
                for k in 0..<a.cols { s ^= GF.mul(a.at(i, k), b.at(k, j)) }
                out.set(i, j, s)
            }
        }
        return out
    }
}

public enum FECError: Error {
    case invalidParams
    case singular
    case notEnoughShards
}

public final class FECGenerator {
    public let k: Int
    public let m: Int
    public let g: GFMatrix // (K+M) x K

    private static var cache: [Int: FECGenerator] = [:]
    private static let lock = NSLock()

    public static func get(k: Int, m: Int) throws -> FECGenerator {
        guard k >= 1, m >= 0, k + m <= GF.maxShards else { throw FECError.invalidParams }
        lock.lock()
        defer { lock.unlock() }
        let key = k * 1000 + m
        if let cached = cache[key] { return cached }
        let v = GFMatrix.vandermonde(k: k, m: m)
        var top = GFMatrix(rows: k, cols: k)
        for r in 0..<k {
            for c in 0..<k { top.set(r, c, v.at(r, c)) }
        }
        let inv = try GFMatrix.invert(top)
        let gen = try GFMatrix.multiply(v, inv)
        let obj = FECGenerator(k: k, m: m, g: gen)
        cache[key] = obj
        return obj
    }

    private init(k: Int, m: Int, g: GFMatrix) {
        self.k = k
        self.m = m
        self.g = g
    }

    /// Encode m parity shards for data shards (each shardSize bytes; shorter
    /// shards are zero-padded).
    public func encodeGroup(_ data: [[UInt8]], shardSize: Int) -> [[UInt8]] {
        var parity = [[UInt8]]()
        parity.reserveCapacity(m)
        for p in 0..<m {
            var out = [UInt8](repeating: 0, count: shardSize)
            let rowBase = (k + p) * k
            let count = min(k, data.count)
            out.withUnsafeMutableBufferPointer { outBuf in
                for j in 0..<count {
                    let coef = g.data[rowBase + j]
                    if coef == 0 { continue }
                    let base = Int(coef) << 8
                    let mt = GF.mulTable
                    data[j].withUnsafeBufferPointer { src in
                        let n = min(src.count, shardSize)
                        for i in 0..<n {
                            outBuf[i] ^= mt[base + Int(src[i])]
                        }
                    }
                }
            }
            parity.append(out)
        }
        return parity
    }

    /// Recover the kAct original data shards of one group from any kAct of its
    /// received shards. shards maps index -> bytes: 0..<kAct data, kAct..<kAct+m
    /// parity (row K+p of G). Returns data shards [0..<kAct].
    public func recover(kAct: Int, m parityM: Int, shards: [Int: [UInt8]], shardSize: Int) throws -> [[UInt8]] {
        guard kAct >= 1, kAct <= k else { throw FECError.invalidParams }
        var allData = true
        for j in 0..<kAct {
            if shards[j] == nil || (shards[j]?.count ?? 0) < shardSize { allData = false; break }
        }
        if allData {
            return (0..<kAct).map { Array(shards[$0]![0..<shardSize]) }
        }
        struct Slot {
            var rowIndex: Int
            var buf: [UInt8]
        }
        var avail = [Slot]()
        avail.reserveCapacity(kAct)
        for j in 0..<kAct {
            if let b = shards[j], b.count >= shardSize {
                avail.append(Slot(rowIndex: j, buf: Array(b[0..<shardSize])))
            }
        }
        for p in 0..<parityM where avail.count < kAct {
            if let b = shards[kAct + p], b.count >= shardSize {
                avail.append(Slot(rowIndex: k + p, buf: Array(b[0..<shardSize])))
            }
        }
        guard avail.count >= kAct else { throw FECError.notEnoughShards }
        let n = kAct
        var a = [[UInt8]]()
        var b = [[UInt8]]()
        for i in 0..<n {
            let rowBase = avail[i].rowIndex * k
            a.append(Array(g.data[rowBase..<(rowBase + n)]))
            b.append(avail[i].buf)
        }
        // Gauss-Jordan on [A | B]; B ends up holding the original data shards.
        for col in 0..<n {
            var pivot = -1
            for r in col..<n where a[r][col] != 0 { pivot = r; break }
            guard pivot >= 0 else { throw FECError.singular }
            if pivot != col {
                a.swapAt(col, pivot)
                b.swapAt(col, pivot)
            }
            let iv = GF.inv(a[col][col])
            if iv != 1 {
                for c in col..<n { a[col][c] = GF.mul(a[col][c], iv) }
                for i in 0..<shardSize { b[col][i] = GF.mul(b[col][i], iv) }
            }
            for r in 0..<n where r != col {
                let f = a[r][col]
                if f == 0 { continue }
                for c in col..<n { a[r][c] ^= GF.mul(f, a[col][c]) }
                let bc = b[col]
                for i in 0..<shardSize { b[r][i] ^= GF.mul(f, bc[i]) }
            }
        }
        return b
    }
}

// Geometry and color helpers mirroring internal/scale/scale.go.
import Foundation

public struct AspectRect: Equatable {
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
}

public enum AspectFit {
    /// Centered, aspect-preserving rectangle inside dst.
    /// scale = min(dstW/srcW, dstH/srcH); vw = round(srcW*scale); vx = (dstW-vw)/2.
    public static func compute(srcW: Int, srcH: Int, dstW: Int, dstH: Int) -> AspectRect {
        if srcW <= 0 || srcH <= 0 || dstW <= 0 || dstH <= 0 {
            return AspectRect(x: 0, y: 0, w: 0, h: 0)
        }
        let s = min(Double(dstW) / Double(srcW), Double(dstH) / Double(srcH))
        // Swift's rounded() is round-half-away-from-zero, matching Go math.Round.
        var vw = Int((Double(srcW) * s).rounded())
        var vh = Int((Double(srcH) * s).rounded())
        if vw > dstW { vw = dstW }
        if vh > dstH { vh = dstH }
        if vw < 1 { vw = 1 }
        if vh < 1 { vh = 1 }
        let vx = (dstW - vw) / 2
        let vy = (dstH - vh) / 2
        return AspectRect(x: vx, y: vy, w: vw, h: vh)
    }
}

public enum BT709 {
    public static let kr = 0.2126
    public static let kb = 0.0722
    public static let kg = 1.0 - kr - kb

    public static func yuvToRGB(y: UInt8, u: UInt8, v: UInt8) -> (r: Double, g: Double, b: Double) {
        let yn = (Double(y) / 255.0 - 16.0 / 255.0) * (255.0 / 219.0)
        let un = (Double(u) / 255.0 - 128.0 / 255.0) * (255.0 / 224.0)
        let vn = (Double(v) / 255.0 - 128.0 / 255.0) * (255.0 / 224.0)
        func clamp01(_ x: Double) -> Double { min(1, max(0, x)) }
        let r = clamp01(yn + 1.57480 * vn)
        let g = clamp01(yn - 0.187324 * un - 0.468124 * vn)
        let b = clamp01(yn + 1.85560 * un)
        return (r, g, b)
    }
}

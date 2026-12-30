// Deterministic 3420×2214 NV12 test pattern generator. Produces CVPixelBuffers
// directly in memory (no ScreenCaptureKit dependency, unaffected by console
// lock shielding) for pixel-exact E2E verification: color bars, six 200×200
// pure squares, 16-step grayscale, text with live clock, moving bar and pure
// white right/bottom edge markers. Also renders identically in TestPatternView.
import Foundation
import CoreVideo
import CoreGraphics
import CoreText
import Accelerate

enum SyntheticPattern {
    static func makePixelBuffer(width: Int, height: Int, tick: Int, pool: CVPixelBufferPool? = nil) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        let st: CVReturn
        if let pool = pool {
            st = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        } else {
            st = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        }
        guard st == kCVReturnSuccess, let buf = pb else { return nil }
        draw(into: buf, width: width, height: height, tick: tick)
        // Convert BGRA -> NV12 via VT hardware color conversion? Instead draw BGRA then run simple BT.709 limited conversion.
        return convertToNV12(bgra: buf, width: width, height: height)
    }

    /// Draws the test pattern in BGRA (top-left origin).
    static func draw(into pb: CVPixelBuffer, width W: Int, height H: Int, tick: Int) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb) else { return }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        func putPx(_ x: Int, _ y: Int, r: UInt8, g: UInt8, b: UInt8) {
            if x < 0 || y < 0 || x >= W || y >= H { return }
            let o = y * bytesPerRow + x * 4
            ptr[o] = b; ptr[o + 1] = g; ptr[o + 2] = r; ptr[o + 3] = 255
        }
        func fill(_ x0: Int, _ y0: Int, _ w: Int, _ h: Int, r: UInt8, g: UInt8, b: UInt8) {
            let xEnd = min(W, x0 + w)
            let yEnd = min(H, y0 + h)
            for y in max(0, y0)..<yEnd {
                var o = y * bytesPerRow + max(0, x0) * 4
                for _ in max(0, x0)..<xEnd {
                    ptr[o] = b; ptr[o + 1] = g; ptr[o + 2] = r; ptr[o + 3] = 255
                    o += 4
                }
            }
        }

        // Background warm light gray (235,235,230).
        fill(0, 0, W, H, r: 235, g: 235, b: 230)
        // 1. Color bars in top 22%: white, yellow, cyan, green, magenta, red, blue, black.
        let bars: [(UInt8, UInt8, UInt8)] = [(255,255,255),(255,255,0),(0,255,255),(0,255,0),(255,0,255),(255,0,0),(0,0,255),(0,0,0)]
        let barH = Int(Double(H) * 0.22)
        let bw = W / bars.count
        for (i, c) in bars.enumerated() {
            fill(i * bw, 0, bw, barH, r: c.0, g: c.1, b: c.2)
        }
        // 2. Six 200×200 squares at known positions (white, black, red, green, blue, gray).
        let sqColors: [(UInt8, UInt8, UInt8)] = [(255,255,255),(0,0,0),(255,0,0),(0,200,0),(0,0,255),(128,128,128)]
        let sqY = barH + 30
        let sqX0 = 40
        let sqStep = 250
        for (i, c) in sqColors.enumerated() {
            fill(sqX0 + i * sqStep, sqY, 200, 200, r: c.0, g: c.1, b: c.2)
        }
        // 3. 16-step grayscale.
        let grayY = sqY + 230
        for i in 0..<16 {
            let g = UInt8((i * 255) / 15)
            fill(sqX0 + i * 80, grayY, 80, 64, r: g, g: g, b: g)
        }
        // 4. Text labels + clock via CoreText on an intermediate CGContext drawn into BGRA? Simpler: use CIFilter/CoreGraphics bitmap overlay.
        drawTextOverlay(bgraBase: ptr, bytesPerRow: bytesPerRow, width: W, height: H,
                        texts: [
                            ("LanCast 0123456789 ABCDEFG abcdefg Text Sharpness Test", sqX0, grayY + 100, 44),
                            (String(format: "%02d:%02d:%02d.%03d  tick %07d", (tick / 36000) % 60, (tick / 600) % 60, (tick / 60) % 60, (tick % 60) * 1000 / 60, tick), sqX0, grayY + 170, 68),
                            ("PURE BLACK WHITE MARKERS RIGHT BOTTOM 4PX", sqX0, grayY + 270, 28)
                        ])
        // 5. Moving red bar (continuous motion for NACK/FEC tests).
        let travel = W - 240
        let mx = sqX0 + (tick * 17) % travel
        fill(mx, grayY + 330, 160, 48, r: 217, g: 38, b: 26)
        // 6. Right & bottom 4px pure white edge markers.
        fill(W - 4, 0, 4, H, r: 255, g: 255, b: 255)
        fill(0, H - 4, W, 4, r: 255, g: 255, b: 255)
        _ = putPx
    }

    private static func drawTextOverlay(bgraBase: UnsafeMutablePointer<UInt8>, bytesPerRow: Int, width: Int, height: Int, texts: [(String, Int, Int, Int)]) {
        // Render text with transparent background into an overlay starting at
        // y = bandTop (derived from the first text's absY minus margin).
        let bandTop = max(0, (texts.first?.1 ?? 40) + 0) // first text x is texts[0].1, use absY
        _ = bandTop
        let firstAbsY = texts.map { $0.2 }.min() ?? 760
        let top = max(0, firstAbsY - 20)
        let ovH = min(height - top, 480)
        guard ovH > 40 else { return }
        let ovBytes = ovH * width * 4
        let raw = UnsafeMutableRawPointer.allocate(byteCount: ovBytes, alignment: 16)
        defer { raw.deallocate() }
        memset(raw, 0, ovBytes)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: raw, width: width, height: ovH, bitsPerComponent: 8, bytesPerRow: width * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        for (text, x, absY, fontSize) in texts {
            let localY = ovH - (absY - top) - fontSize
            let font = CTFontCreateWithName("Menlo-Bold" as CFString, CGFloat(fontSize), nil)
            let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
            let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
            let line = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: CGFloat(x), y: CGFloat(localY))
            CTLineDraw(line, ctx)
        }
        let src = raw.assumingMemoryBound(to: UInt8.self)
        for y in 0..<ovH {
            let dstRow = (top + y) * bytesPerRow
            let srcRow = y * width * 4
            for x in 0..<width {
                let si = srcRow + x * 4
                if src[si + 3] > 0 {
                    let di = dstRow + x * 4
                    bgraBase[di] = src[si]
                    bgraBase[di + 1] = src[si + 1]
                    bgraBase[di + 2] = src[si + 2]
                }
            }
        }
    }

    /// Convert a BGRA buffer to a fresh NV12 CVPixelBuffer using Accelerate's
    /// vImage (SIMD, ~1ms per 4K frame instead of 25ms scalar Swift loops).
    /// Matrix ITU-R 709 (limited range) with BGRA permutation [1,2,3,0].
    static func convertToNV12(bgra: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        CVPixelBufferLockBaseAddress(bgra, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(bgra, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(bgra) else { return nil }
        var out: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &out) == kCVReturnSuccess,
              let dst = out else { return nil }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let yBase = CVPixelBufferGetBaseAddressOfPlane(dst, 0), let uvBase = CVPixelBufferGetBaseAddressOfPlane(dst, 1) else { return nil }
        var srcBuf = vImage_Buffer(data: srcBase, height: vImagePixelCount(height),
                                   width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRow(bgra))
        var yBuf = vImage_Buffer(data: yBase, height: vImagePixelCount(height),
                                 width: vImagePixelCount(width), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 0))
        var uvBuf = vImage_Buffer(data: uvBase, height: vImagePixelCount(height / 2),
                                  width: vImagePixelCount(width / 2), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(dst, 1))
        // Limited range BT.709: Yp = Y*219/255 + 16 -> Yp_bias=16, YpRangeMax=219,
        // YpMax=235, YpMin=16, CbCr_bias=128, CbCrRangeMax=224, CbCrMax=240, CbCrMin=16.
        var pr = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 219, CbCrRangeMax: 224,
                                         YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        var conv = vImage_ARGBToYpCbCr()
        guard vImageConvert_ARGBToYpCbCr_GenerateConversion(kvImage_ARGBToYpCbCrMatrix_ITU_R_709_2, &pr, &conv,
                                                            kvImageARGB8888, kvImage420Yp8_CbCr8, vImage_Flags(kvImageNoFlags)) == kvImageNoError else { return nil }
        let permute: [UInt8] = [3, 2, 1, 0] // BGRA bytes -> [A,R,G,B] = [3,2,1,0]
        let err = vImageConvert_ARGB8888To420Yp8_CbCr8(&srcBuf, &yBuf, &uvBuf, &conv, permute, vImage_Flags(kvImageNoFlags))
        return err == kvImageNoError ? dst : nil
    }
}

/// Fast preallocated synthetic frame producer (~1.5 ms/frame) so the capture
/// -> encode -> send pipeline starts at t=0 with zero conversion backlog.
final class FastPatternSource {
    let width: Int
    let height: Int
    private var pool: CVPixelBufferPool?
    private var staticBGRA: [UInt8]
    private let bgraStride: Int
    private var staticY: [UInt8]?
    private var staticUV: [UInt8]?
    private let clockStart = Date()

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        self.bgraStride = ((width * 4) + 63) & ~63
        self.staticBGRA = [UInt8](repeating: 0, count: bgraStride * height)
        var p: CVPixelBufferPool?
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 8,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary
        ]
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, poolAttrs as CFDictionary, &p)
        self.pool = p
        renderStaticBase()
        buildStaticYUV()
    }

    private func fillRect(_ x0: Int, _ y0: Int, _ w: Int, _ h: Int, _ r: UInt8, _ g: UInt8, _ b: UInt8) {
        let xe = min(width, x0 + w), ye = min(height, y0 + h)
        for y in max(0, y0)..<ye {
            var o = y * bgraStride + max(0, x0) * 4
            for _ in max(0, x0)..<xe {
                staticBGRA[o] = b; staticBGRA[o + 1] = g; staticBGRA[o + 2] = r; staticBGRA[o + 3] = 255
                o += 4
            }
        }
    }

    private func renderStaticBase() {
        let W = width, H = height
        fillRect(0, 0, W, H, 235, 235, 230)
        let bars: [(UInt8, UInt8, UInt8)] = [(255,255,255),(255,255,0),(0,255,255),(0,255,0),(255,0,255),(255,0,0),(0,0,255),(0,0,0)]
        let barH = Int(Double(H) * 0.22)
        let bw = W / bars.count
        for (i, c) in bars.enumerated() { fillRect(i * bw, 0, bw, barH, c.0, c.1, c.2) }
        let sqColors: [(UInt8, UInt8, UInt8)] = [(255,255,255),(0,0,0),(255,0,0),(0,200,0),(0,0,255),(128,128,128)]
        let sqY = barH + 30, sqX0 = 40, sqStep = 250
        for (i, c) in sqColors.enumerated() { fillRect(sqX0 + i * sqStep, sqY, 200, 200, c.0, c.1, c.2) }
        let grayY = sqY + 230
        for i in 0..<16 {
            let g = UInt8((i * 255) / 15)
            fillRect(sqX0 + i * 80, grayY, 80, 64, g, g, g)
        }
        // Static texts at grayY + 100 (y=790..835) and grayY + 270 (y=960)
        drawText("LanCast 0123456789 ABCDEFG abcdefg Text Sharpness Test", into: &staticBGRA, stride: bgraStride,
                 topY: grayY + 170, leftX: 40, height: 60, fontSize: 44, canvasW: W)
        drawText("PURE BLACK WHITE MARKERS RIGHT BOTTOM 4PX", into: &staticBGRA, stride: bgraStride,
                 topY: grayY + 255, leftX: 40, height: 44, fontSize: 28, canvasW: W)
        fillRect(W - 4, 0, 4, H, 255, 255, 255)
        fillRect(0, H - 4, W, 4, 255, 255, 255)
    }

    /// Draws black text with top-left coordinate (leftX, topY) into a top-down BGRA byte array.
    private func drawText(_ text: String, into arr: inout [UInt8], stride: Int, topY: Int, leftX: Int, height: Int, fontSize: Int, canvasW: Int) {
        let w = canvasW - leftX - 20
        guard w > 0, height > 0 else { return }
        let bytes = w * height * 4
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        defer { raw.deallocate() }
        memset(raw, 0, bytes)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: raw, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        // Flip CTM so drawing at (0, top) maps to top-left visually.
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, CGFloat(fontSize), nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        ctx.textPosition = CGPoint(x: 0, y: CGFloat(max(4, height - 6 - fontSize)))
        CTLineDraw(line, ctx)
        let src = raw.assumingMemoryBound(to: UInt8.self)
        arr.withUnsafeMutableBufferPointer { dst in
            for y in 0..<height {
                let ty = topY + y
                if ty >= (dst.count / stride) { break }
                let dstRow = ty * stride + leftX * 4
                let srcRow = y * w * 4
                for x in 0..<w {
                    let si = srcRow + x * 4
                    if src[si + 3] > 0 {
                        let di = dstRow + x * 4
                        dst[di] = src[si]; dst[di + 1] = src[si + 1]; dst[di + 2] = src[si + 2]; dst[di + 3] = 255
                    }
                }
            }
        }
    }

    private func buildStaticYUV() {
        var pb: CVPixelBuffer?
        guard CVPixelBufferCreateWithBytes(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                           UnsafeMutableRawPointer(mutating: staticBGRA), bgraStride, nil, nil, nil, &pb) == kCVReturnSuccess,
              let b = pb, let nv = SyntheticPattern.convertToNV12(bgra: b, width: width, height: height) else { return }
        CVPixelBufferLockBaseAddress(nv, .readOnly)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(nv, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(nv, 1)
        var ys = [UInt8](repeating: 0, count: yStride * height)
        var uvs = [UInt8](repeating: 0, count: uvStride * (height / 2))
        memcpy(&ys, CVPixelBufferGetBaseAddressOfPlane(nv, 0), ys.count)
        memcpy(&uvs, CVPixelBufferGetBaseAddressOfPlane(nv, 1), uvs.count)
        staticY = ys; staticUV = uvs
        self.staticYStride = yStride
        self.staticUVStride = uvStride
        CVPixelBufferUnlockBaseAddress(nv, .readOnly)
    }
    private var staticYStride = 0
    private var staticUVStride = 0

    private var tickCount = 0
    func next() -> CVPixelBuffer? {
        tickCount += 1
        guard let pool = pool, let sy = staticY, let suv = staticUV else { return nil }
        var out: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &out) == kCVReturnSuccess, let dst = out else { return nil }
        CVPixelBufferLockBaseAddress(dst, [])
        defer { CVPixelBufferUnlockBaseAddress(dst, []) }
        guard let yDst = CVPixelBufferGetBaseAddressOfPlane(dst, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvDst = CVPixelBufferGetBaseAddressOfPlane(dst, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 0)
        let uvStride = CVPixelBufferGetBytesPerRowOfPlane(dst, 1)
        let H = height, W = width
        // Copy luma rows accounting for rowBytes differences.
        for y in 0..<H {
            sy.withUnsafeBytes { r in memcpy(yDst + y * yStride, r.baseAddress! + y * staticYStride, min(yStride, staticYStride)) }
        }
        for y in 0..<(H / 2) {
            suv.withUnsafeBytes { r in memcpy(uvDst + y * uvStride, r.baseAddress! + y * staticUVStride, min(uvStride, staticUVStride)) }
        }
        // Clock band: draw clock text into a small band array and convert to Y only.
        let clockY = 850, clockH = 72
        var band = [UInt8](repeating: 0, count: (W - 8) * clockH * 4)
        let elapsed = Date().timeIntervalSince(clockStart)
        let totalMs = Int(elapsed * 1000)
        let clockStr = String(format: "%02d:%02d:%02d.%03d  tick %07d", (totalMs / 3600000) % 100, (totalMs / 60000) % 60, (totalMs / 1000) % 60, totalMs % 1000, tickCount)
        // Render clock text directly into band rows (band's local y = 0..clockH)
        drawTextLocal(clockStr, into: &band, stride: (W - 8) * 4, width: W - 8, height: clockH, topY: 8, fontSize: 54)
        for y in 0..<clockH {
            let dy = clockY + y
            if dy >= H - 4 { break }
            let rowOff = y * (W - 8) * 4
            for x in 0..<(W - 8) {
                let o = rowOff + x * 4
                if band[o + 3] > 0 {
                    yDst[dy * yStride + x] = 16
                }
            }
        }
        // Moving red bar at y=936..976 (x multiple of 2)
        let travel = W - 400
        let mx = ((40 + (tickCount * 23) % travel) & ~1)
        for y in 936..<976 {
            if y >= H - 4 { break }
            for x in mx..<(mx + 160) {
                if x >= W - 8 { break }
                yDst[y * yStride + x] = 76
                uvDst[(y / 2) * uvStride + (x / 2) * 2] = 91
                uvDst[(y / 2) * uvStride + (x / 2) * 2 + 1] = 237
            }
        }
        return dst
    }

    private func drawTextLocal(_ text: String, into arr: inout [UInt8], stride: Int, width: Int, height: Int, topY: Int, fontSize: Int) {
        let w = width - 40
        let bytes = w * height * 4
        let raw = UnsafeMutableRawPointer.allocate(byteCount: bytes, alignment: 16)
        defer { raw.deallocate() }
        memset(raw, 0, bytes)
        let space = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: raw, width: w, height: height, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, CGFloat(fontSize), nil)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrStr)
        // CoreGraphics context is bottom-up: baseline = height - topY - fontSize
        ctx.textPosition = CGPoint(x: 0, y: CGFloat(max(4, height - topY - fontSize)))
        CTLineDraw(line, ctx)
        let src = raw.assumingMemoryBound(to: UInt8.self)
        arr.withUnsafeMutableBufferPointer { dst in
            for y in 0..<height {
                let ty = topY + y
                if ty >= dst.count / stride { break }
                let dstRow = ty * stride + 40 * 4
                let srcRow = y * w * 4
                for x in 0..<w {
                    let si = srcRow + x * 4
                    if src[si + 3] > 40 {
                        let di = dstRow + x * 4
                        dst[di] = 0; dst[di + 1] = 0; dst[di + 2] = 0; dst[di + 3] = 255
                    }
                }
            }
        }
    }
}


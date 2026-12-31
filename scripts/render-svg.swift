// Rasterizes an SVG file with CoreGraphics (NSImage/CoreSVG) to PNG or raw RGBA.
// Usage: swift scripts/render-svg.swift <in.svg> <out.png|out.raw> <size_px> [--bg RRGGBB]
import AppKit
import CoreGraphics

let args = CommandLine.arguments
guard args.count >= 4 else {
    FileHandle.standardError.write("usage: render-svg.swift <in.svg> <out.png|out.raw> <size_px> [--bg RRGGBB]\n".data(using: .utf8)!)
    exit(2)
}
let inURL = URL(fileURLWithPath: args[1])
let outURL = URL(fileURLWithPath: args[2])
guard let size = Int(args[3]), size > 0, size <= 4096 else {
    FileHandle.standardError.write("invalid size\n".data(using: .utf8)!)
    exit(2)
}
var bg: (CGFloat, CGFloat, CGFloat, CGFloat)? = nil
if args.count >= 6, args[4] == "--bg", args[5].count == 6, let v = Int(args[5], radix: 16) {
    bg = (CGFloat((v >> 16) & 0xff) / 255.0, CGFloat((v >> 8) & 0xff) / 255.0, CGFloat(v & 0xff) / 255.0, 1.0)
}

guard let img = NSImage(contentsOf: inURL) else {
    FileHandle.standardError.write("failed to load SVG: \(inURL.path)\n".data(using: .utf8)!)
    exit(3)
}

guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                 pixelsWide: size, pixelsHigh: size,
                                 bitsPerSample: 8, samplesPerPixel: 4,
                                 hasAlpha: true, isPlanar: false,
                                 colorSpaceName: .deviceRGB,
                                 bitmapFormat: [],
                                 bytesPerRow: size * 4, bitsPerPixel: 32) else {
    FileHandle.standardError.write("failed to allocate bitmap\n".data(using: .utf8)!)
    exit(4)
}
rep.size = NSSize(width: size, height: size)

NSGraphicsContext.saveGraphicsState()
guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { exit(5) }
NSGraphicsContext.current = ctx
ctx.imageInterpolation = .high
if let b = bg {
    NSColor(deviceRed: b.0, green: b.1, blue: b.2, alpha: b.3).setFill()
    NSRect(x: 0, y: 0, width: size, height: size).fill()
}
img.draw(in: NSRect(x: 0, y: 0, width: size, height: size),
         from: .zero, operation: .sourceOver, fraction: 1.0,
         respectFlipped: false, hints: nil)
NSGraphicsContext.restoreGraphicsState()

if outURL.pathExtension.lowercased() == "raw" {
    // Raw RGBA8, top-down, straight alpha.
    var data = Data(capacity: size * size * 4)
    guard let src = rep.bitmapData else { exit(6) }
    let bpr = rep.bytesPerRow
    for y in 0..<size {
        let row = src + y * bpr
        for x in 0..<size {
            let p = row + x * 4
            let a = UInt32(p[3])
            if a == 0 || a == 255 {
                data.append(p, count: 4)
            } else {
                // Unpremultiply RGBA (NSBitmapImageRep stores premultiplied alpha).
                var px = [UInt8](repeating: 0, count: 4)
                px[0] = UInt8(min(255, (UInt32(p[0]) * 255 + a / 2) / a))
                px[1] = UInt8(min(255, (UInt32(p[1]) * 255 + a / 2) / a))
                px[2] = UInt8(min(255, (UInt32(p[2]) * 255 + a / 2) / a))
                px[3] = UInt8(a)
                data.append(px, count: 4)
            }
        }
    }
    try data.write(to: outURL)
} else {
    guard let png = rep.representation(using: .png, properties: [:]) else { exit(7) }
    try png.write(to: outURL)
}
print("rendered \(inURL.lastPathComponent) -> \(outURL.lastPathComponent) \(size)x\(size)")

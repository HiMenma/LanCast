// Built-in clarity test pattern + live latency clock window. Captured either
// through SCContentFilter(desktopIndependentWindow:) (loopback / deterministic
// content) or shown full screen for Mac → Windows end-to-end runs.
import AppKit
import QuartzCore

final class TestPatternView: NSView {
    var tick: Int = 0
    private var timer: Timer?
    private let startedAt = Date()
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if timer == nil {
            let t = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.tick += 1
                self.needsDisplay = true
            }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
    }

    deinit { timer?.invalidate() }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        let W = bounds.width
        let H = bounds.height
        let scale = window?.backingScaleFactor ?? 2.0
        // Background: light warm gray (not pure white so white markers/squares pop).
        ctx.setFillColor(CGColor(red: 0.93, green: 0.93, blue: 0.90, alpha: 1))
        ctx.fill(bounds)

        // 1. Color bars across the top 22%.
        let bars: [(CGFloat, CGFloat, CGFloat)] = [
            (1, 1, 1), (1, 1, 0), (0, 1, 1), (0, 1, 0),
            (1, 0, 1), (1, 0, 0), (0, 0, 1), (0, 0, 0)
        ]
        let barH = H * 0.22
        let bw = W / CGFloat(bars.count)
        for (i, c) in bars.enumerated() {
            ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
            ctx.fill(CGRect(x: CGFloat(i) * bw, y: 0, width: bw.rounded(.up), height: barH))
        }

        // 2. Six 200×200 px squares (sized in points via backing scale).
        let sqPx: CGFloat = 200
        let gapPx: CGFloat = 24
        let sq = sqPx / scale
        let gap = gapPx / scale
        let sqY = barH + 28 / scale
        let sqColors: [(CGFloat, CGFloat, CGFloat)] = [
            (1, 1, 1), (0, 0, 0), (1, 0, 0), (0, 200.0 / 255.0, 0), (0, 0, 1), (0.5, 0.5, 0.5)
        ]
        var sx: CGFloat = 36 / scale
        for c in sqColors {
            ctx.setFillColor(CGColor(red: c.0, green: c.1, blue: c.2, alpha: 1))
            ctx.fill(CGRect(x: sx, y: sqY, width: sq, height: sq))
            sx += sq + gap
        }

        // 3. 16-step grayscale strip.
        let grayY = sqY + sq + 28 / scale
        let grayStepPx: CGFloat = 56
        let grayW = grayStepPx / scale
        let grayH = 64 / scale
        let grayX0 = 36 / scale
        for i in 0..<16 {
            let g = CGFloat(i) / 15.0
            ctx.setFillColor(CGColor(red: g, green: g, blue: g, alpha: 1))
            ctx.fill(CGRect(x: grayX0 + CGFloat(i) * grayW, y: grayY, width: grayW.rounded(.up), height: grayH))
        }

        // 4. 1 px checkerboard and 1 px vertical line pairs for sharpness checks.
        let chkX = grayX0 + 16 * grayW + 24 / scale
        let chkY = grayY
        let chkW: CGFloat = 240 / scale
        let chkH: CGFloat = 64 / scale
        let cell = 1.0 / scale
        let cols = Int(chkW / cell)
        let rows = Int(chkH / cell)
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: chkX, y: chkY, width: chkW, height: chkH))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        for r in 0..<rows {
            for c in 0..<cols where (r + c) % 2 == 0 {
                ctx.fill(CGRect(x: chkX + CGFloat(c) * cell, y: chkY + CGFloat(r) * cell, width: cell, height: cell))
            }
        }

        // 5. Text block + live clock.
        let textY = grayY + grayH + 26 / scale
        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .bold),
            .foregroundColor: NSColor.black
        ]
        ("LanCast 0123456789 ABCDEFG abcdefg 中文清晰度测试" as NSString).draw(at: NSPoint(x: 36 / scale, y: textY), withAttributes: titleAttrs)

        let elapsed = Date().timeIntervalSince(startedAt)
        let totalMs = Int(elapsed * 1000)
        let clockStr = String(format: "%02d:%02d.%03d", (totalMs / 60000) % 60, (totalMs / 1000) % 60, totalMs % 1000)
        let clockAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 44, weight: .bold),
            .foregroundColor: NSColor.black
        ]
        (clockStr as NSString).draw(at: NSPoint(x: 36 / scale, y: textY + 28 / scale), withAttributes: clockAttrs)

        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 20, weight: .semibold),
            .foregroundColor: NSColor(calibratedWhite: 0.15, alpha: 1)
        ]
        let sub = String(format: "tick %06d · elapsed %.3fs · %.0f×%.0f pt @%.0fx", tick, elapsed, W, H, scale)
        (sub as NSString).draw(at: NSPoint(x: 36 / scale, y: textY + 104 / scale), withAttributes: subAttrs)

        // 6. Moving red bar to guarantee continuous screen updates.
        let barW: CGFloat = 140 / scale
        let barH2: CGFloat = 36 / scale
        let travel = max(1, W - barW - 72 / scale)
        let mx = 36 / scale + CGFloat((tick * 9) % Int(travel * scale)) / scale
        let my = textY + 138 / scale
        ctx.setFillColor(CGColor(red: 0.85, green: 0.15, blue: 0.10, alpha: 1))
        ctx.fill(CGRect(x: mx, y: my, width: barW, height: barH2))

        // 7. Right and bottom 4 px pure white edge markers (detect cropping / padding).
        let mark = 4.0 / scale
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: W - mark, y: 0, width: mark, height: H))
        ctx.fill(CGRect(x: 0, y: H - mark, width: W, height: mark))
    }
}

final class TestPatternWindowController {
    private(set) var window: NSWindow?
    private var view: TestPatternView?

    func show(frame: NSRect, screen: NSScreen? = nil) {
        close()
        let w = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = true
        w.backgroundColor = .white
        w.hasShadow = false
        w.level = .statusBar
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.isReleasedWhenClosed = false
        w.animationBehavior = .none
        let v = TestPatternView(frame: NSRect(origin: .zero, size: frame.size))
        w.contentView = v
        w.setFrame(frame, display: true)
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
        v.needsDisplay = true
        v.display()
        window = w
        view = v
    }

    func showFullScreen(on screen: NSScreen) {
        show(frame: screen.frame, screen: screen)
    }

    func close() {
        window?.orderOut(nil)
        window = nil
        view = nil
    }
}

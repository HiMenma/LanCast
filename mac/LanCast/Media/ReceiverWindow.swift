// Receiver display window: borderless fullscreen (or windowed for tests),
// black opaque background, DisplayLayerView filling content, floating HUD
// that appears on mouse move and fades after 3 s of inactivity.
// Esc exits fullscreen to windowed; Ctrl+Opt+Esc disconnects.
import AppKit
import QuartzCore

struct ReceiverHUDSnapshot {
    var fps: Double = 0
    var mbps: Double = 0
    var decodeMs: Double = 0
    var srcW: Int = 0
    var srcH: Int = 0
    var dstW: Int = 0
    var dstH: Int = 0
    var codec: String = ""
    var hudVisible: Bool = false
}

private final class ReceiverContentView: NSView {
    var onMouseMoved: (() -> Void)?
    private var tracking: NSTrackingArea?
    override var acceptsFirstResponder: Bool { true }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let t = tracking { removeTrackingArea(t) }
        let t = NSTrackingArea(rect: bounds, options: [.mouseMoved, .activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self, userInfo: nil)
        addTrackingArea(t)
        tracking = t
    }
    override func mouseMoved(with event: NSEvent) { onMouseMoved?() }
    override func mouseEntered(with event: NSEvent) { onMouseMoved?() }
    override func mouseDown(with event: NSEvent) { onMouseMoved?() }
}

final class ReceiverWindowController: NSObject {
    let displayView = DisplayLayerView()
    private(set) var window: NSWindow?
    private var content: ReceiverContentView?
    private var hud: NSPanel?
    private var hudLabel: NSTextField?
    private var hudFullscreenButton: NSButton?
    private var idleTimer: Timer?
    private var lastActivity = Date()
    var hideHUD = false
    var onDisconnect: (() -> Void)?
    var onExitFullscreen: (() -> Void)?
    var onHUDVisibilityChange: ((Bool) -> Void)?
    private(set) var isFullscreen = false
    private(set) var hudVisible = false
    private var keyMonitor: Any?
    private var snapshot = ReceiverHUDSnapshot()

    deinit {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
    }

    private func makeWindow(style: NSWindow.StyleMask, frame: NSRect, title: String) -> NSWindow {
        let w = NSWindow(contentRect: frame, styleMask: style, backing: .buffered, defer: false)
        w.isOpaque = true
        w.backgroundColor = .black
        w.title = title
        w.isReleasedWhenClosed = false
        w.acceptsMouseMovedEvents = true
        w.animationBehavior = .none
        let cv = ReceiverContentView(frame: NSRect(origin: .zero, size: frame.size))
        cv.wantsLayer = true
        cv.layer?.backgroundColor = NSColor.black.cgColor
        cv.autoresizingMask = [.width, .height]
        cv.onMouseMoved = { [weak self] in self?.activity() }
        displayView.frame = cv.bounds
        displayView.autoresizingMask = [.width, .height]
        cv.addSubview(displayView)
        w.contentView = cv
        content = cv
        return w
    }

    func showFullscreen(on screen: NSScreen) {
        close()
        let w = makeWindow(style: [.borderless], frame: screen.frame, title: "LanCast")
        w.setFrame(screen.frame, display: true)
        w.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces, .stationary]
        w.level = .normal
        window = w
        isFullscreen = true
        w.makeKeyAndOrderFront(nil)
        w.orderFrontRegardless()
        w.makeFirstResponder(content)
        installKeyMonitor()
        installHUD()
        activity()
    }

    func showWindowed(on screen: NSScreen, origin: NSPoint? = nil, size: NSSize = NSSize(width: 960, height: 540)) {
        close()
        let sz = NSSize(width: min(size.width, screen.visibleFrame.width), height: min(size.height, screen.visibleFrame.height))
        let org = origin ?? NSPoint(x: screen.visibleFrame.midX - sz.width / 2, y: screen.visibleFrame.midY - sz.height / 2)
        let w = makeWindow(style: [.titled, .closable, .resizable, .miniaturizable], frame: NSRect(origin: org, size: sz), title: String(localized: "LanCast Receiver"))
        w.minSize = NSSize(width: 480, height: 270)
        window = w
        isFullscreen = false
        w.makeKeyAndOrderFront(nil)
        installKeyMonitor()
        installHUD()
    }

    private func installKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m) }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self = self, let w = self.window, event.window === w || event.window === self.hud else { return event }
            let flags = event.modifierFlags.intersection([.control, .option, .command])
            if event.keyCode == 53 { // Esc
                if flags.contains(.control) && flags.contains(.option) {
                    self.onDisconnect?()
                } else {
                    if self.isFullscreen { self.exitFullscreenToWindowed() } else { self.showHUD() }
                }
                return nil
            }
            return event
        }
    }

    func exitFullscreenToWindowed() {
        guard let w = window else { return }
        let screen = w.screen ?? NSScreen.main ?? NSScreen.screens[0]
        w.styleMask = [.titled, .closable, .resizable, .miniaturizable]
        w.title = String(localized: "LanCast Receiver")
        let sz = NSSize(width: min(960, screen.visibleFrame.width), height: min(540, screen.visibleFrame.height))
        let frame = NSRect(x: screen.visibleFrame.midX - sz.width / 2, y: screen.visibleFrame.midY - sz.height / 2, width: sz.width, height: sz.height)
        w.setFrame(frame, display: true)
        w.collectionBehavior = [.fullScreenAuxiliary]
        isFullscreen = false
        w.makeKeyAndOrderFront(nil)
        onExitFullscreen?()
    }

    private func installHUD() {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 560, height: 44), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.ignoresMouseEvents = false
        panel.alphaValue = 0
        let effect = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: 560, height: 44))
        effect.material = .hudWindow
        effect.blendingMode = .withinWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 22
        effect.layer?.masksToBounds = true
        let label = NSTextField(labelWithString: "—")
        label.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        label.textColor = NSColor.white.withAlphaComponent(0.92)
        label.frame = NSRect(x: 18, y: 12, width: 390, height: 20)
        label.lineBreakMode = .byTruncatingTail
        effect.addSubview(label)
        let fsBtn = NSButton(title: String(localized: "Exit Fullscreen"), target: self, action: #selector(toggleFullscreenAction))
        fsBtn.isBordered = false
        fsBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        fsBtn.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.69, blue: 0.30, alpha: 1)
        fsBtn.frame = NSRect(x: 420, y: 10, width: 70, height: 24)
        effect.addSubview(fsBtn)
        let dcBtn = NSButton(title: String(localized: "Disconnect"), target: self, action: #selector(disconnectAction))
        dcBtn.isBordered = false
        dcBtn.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        dcBtn.contentTintColor = NSColor(calibratedRed: 1.0, green: 0.54, blue: 0.46, alpha: 1)
        dcBtn.frame = NSRect(x: 496, y: 10, width: 48, height: 24)
        effect.addSubview(dcBtn)
        panel.contentView = effect
        hud = panel
        hudLabel = label
        hudFullscreenButton = fsBtn
        if let w = window {
            w.addChildWindow(panel, ordered: .above)
            positionHUD()
        }
        panel.orderFront(nil)
        panel.alphaValue = 0
    }

    @objc private func toggleFullscreenAction() {
        if isFullscreen { exitFullscreenToWindowed() } else if let w = window, let screen = w.screen { showFullscreen(on: screen) }
    }

    @objc private func disconnectAction() {
        onDisconnect?()
    }

    private func positionHUD() {
        guard let w = window, let panel = hud else { return }
        let frame = w.frame
        let size = panel.frame.size
        let x = frame.midX - size.width / 2
        let y = frame.maxY - size.height - 28
        panel.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
    }

    func activity() {
        lastActivity = Date()
        if !hideHUD { showHUD() }
        scheduleIdle()
    }

    private func scheduleIdle() {
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: false) { [weak self] _ in
            self?.idleHide()
        }
        RunLoop.main.add(idleTimer!, forMode: .common)
    }

    private func showHUD() {
        guard let panel = hud, !hideHUD else { return }
        if !hudVisible {
            hudVisible = true
            onHUDVisibilityChange?(true)
        }
        panel.alphaValue = 1
    }

    private func idleHide() {
        guard let panel = hud else { return }
        if Date().timeIntervalSince(lastActivity) < 2.9 { scheduleIdle(); return }
        if hudVisible {
            hudVisible = false
            onHUDVisibilityChange?(false)
        }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            panel.animator().alphaValue = 0
        }
        if isFullscreen {
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }

    func updateHUD(_ s: ReceiverHUDSnapshot) {
        snapshot = s
        guard let label = hudLabel else { return }
        let scale = s.srcW > 0 ? Double(s.dstW) / Double(s.srcW) : 0
        let text = String(format: String(localized: "%.1f FPS · %.1f Mbps · Decode %.1f ms · %d×%d → %d×%d (%.2fx) · %@"),
                          s.fps, s.mbps, s.decodeMs, s.srcW, s.srcH, s.dstW, s.dstH, scale, s.codec)
        label.stringValue = text
    }

    var currentHUDVisible: Bool { hudVisible }

    func close() {
        idleTimer?.invalidate()
        idleTimer = nil
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let h = hud {
            window?.removeChildWindow(h)
            h.orderOut(nil)
        }
        hud = nil
        hudLabel = nil
        window?.orderOut(nil)
        window = nil
        content = nil
        hudVisible = false
        isFullscreen = false
    }
}

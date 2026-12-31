import SwiftUI
import AppKit
import Combine

struct LaunchOptions {
    var previewState: String?
    var tone: AppearanceTone?
    var style: AppearanceStyle?
    var windowOnly: String?
    var noAutoClose = false
    var loopback = false
    var e2eHost: String?
    var duration: Double = 10
    var snapshotAt: Double = 0
    var pin: String?
    var statsOut: String?
    var snapshotOut: String?
    var codec: String = "auto"
    var quality: String = "balanced"
    var loss: Double = 0
    var dataDir: String?
    var tcpPort: UInt16 = 47800
    var udpPort: UInt16 = 47801
    var localUDPPort: UInt16 = 0
    var hideHUD = false
    var deviceName: String? = nil
    var autoSend: Bool = false
    var source: String = "patternWindow"
    var noTray = false
    var selfTestTray = false
    var selfTestCloseQuit = false

    static func parse(_ args: [String]) -> LaunchOptions {
        var o = LaunchOptions()
        o.previewState = ArgParser.value(args, "--preview-state")
        if let t = ArgParser.value(args, "--tone") { o.tone = AppearanceTone(rawValue: t) }
        if let s = ArgParser.value(args, "--style") { o.style = AppearanceStyle(rawValue: s) }
        o.windowOnly = ArgParser.value(args, "--window-only")
        o.noAutoClose = ArgParser.has(args, "--no-auto-close")
        o.loopback = ArgParser.has(args, "--loopback")
        o.e2eHost = ArgParser.value(args, "--e2e-send")
        if let d = ArgParser.value(args, "--duration"), let v = Double(d) { o.duration = v }
        if let s = ArgParser.value(args, "--snapshot-at"), let v = Double(s) { o.snapshotAt = v }
        o.pin = ArgParser.value(args, "--pin")
        o.statsOut = ArgParser.value(args, "--stats-out")
        o.snapshotOut = ArgParser.value(args, "--snapshot-out")
        if let c = ArgParser.value(args, "--codec") { o.codec = c }
        if let s = ArgParser.value(args, "--source") { o.source = s }
        if let q = ArgParser.value(args, "--quality") { o.quality = q }
        if let l = ArgParser.value(args, "--simulate-loss"), let v = Double(l) {
            // Accept either a fraction (0.003) or a percentage (0.3).
            o.loss = v > 0.5 ? v / 100.0 : v
        }
        o.dataDir = ArgParser.value(args, "--data-dir")
        if let p = ArgParser.value(args, "--tcp-port"), let v = UInt16(p) { o.tcpPort = v }
        if let p = ArgParser.value(args, "--udp-port"), let v = UInt16(p) { o.udpPort = v }
        if let p = ArgParser.value(args, "--local-udp-port"), let v = UInt16(p) { o.localUDPPort = v }
        o.hideHUD = ArgParser.has(args, "--hide-hud")
        o.deviceName = ArgParser.value(args, "--device-name")
        o.noTray = ArgParser.has(args, "--no-tray")
        o.selfTestTray = ArgParser.has(args, "--self-test-tray")
        o.selfTestCloseQuit = ArgParser.has(args, "--self-test-close-quit")
        return o
    }
}

final class MainWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class MainWindowController {
    let model: AppModel
    let window: MainWindow
    private var cancellables = Set<AnyCancellable>()

    init(model: AppModel) {
        self.model = model
        let size = NSSize(width: PanelMetrics.windowWidth, height: PanelMetrics.windowHeight)
        let w = MainWindow(contentRect: NSRect(origin: .zero, size: size),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        w.title = "LanCast"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.isMovableByWindowBackground = true
        w.setContentSize(size)
        w.animationBehavior = .none
        w.isReleasedWhenClosed = false
        w.minSize = NSSize(width: PanelMetrics.minWidth, height: PanelMetrics.minHeight)
        w.collectionBehavior = [.fullScreenAuxiliary]
        w.appearance = NSAppearance(named: model.appearance.tone == .dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: MainView().environmentObject(model))
        hosting.frame = w.contentView?.bounds ?? NSRect(origin: .zero, size: size)
        hosting.autoresizingMask = [.width, .height]
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        w.contentView = hosting
        w.center()
        self.window = w
        model.$appearance
            .map { $0.tone }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak w] tone in
                w?.appearance = NSAppearance(named: tone == .dark ? .darkAqua : .aqua)
            }
            .store(in: &cancellables)
    }

    func show() {
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    var windowController: MainWindowController?
    var tray: MenuBarTray?
    var launchOptions = LaunchOptions()

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { return false }

    func applicationShouldSaveApplicationState(_ app: NSApplication) -> Bool { return false }

    func applicationShouldRestoreApplicationState(_ app: NSApplication) -> Bool { return false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        let opts = LaunchOptions.parse(args)
        launchOptions = opts
        let dataDir: URL
        if let d = opts.dataDir {
            dataDir = URL(fileURLWithPath: d)
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        } else {
            dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("LanCast", isDirectory: true)
        }
        NSApp.setActivationPolicy(opts.loopback || opts.e2eHost != nil ? .accessory : .regular)
        NSWindow.allowsAutomaticWindowTabbing = false
        UserDefaults.standard.set(false, forKey: "ApplePersistenceIgnoreState")

        if opts.loopback || opts.e2eHost != nil {
            runAutomation(opts: opts, dataDir: dataDir)
            return
        }

        let preview = opts.previewState.map { PreviewConfig(state: $0) }
        let model = AppModel(dataDir: dataDir, preview: preview)
        if let t = opts.tone { model.appearance.tone = t }
        if let s = opts.style { model.appearance.style = s }
        model.noAutoClose = opts.noAutoClose
        self.model = model
        let wc = MainWindowController(model: model)
        windowController = wc
        wc.show()

        if !opts.noTray && opts.previewState == nil && opts.windowOnly == nil {
            tray = MenuBarTray(model: model) { [weak wc] in
                wc?.show()
            }
        }
        if opts.selfTestTray {
            runTraySelfTest(model: model, wc: wc)
        }
        if opts.selfTestCloseQuit {
            model.closeToTray = false
            logLine("close-quit self-test: closeToTray=\(model.closeToTray) tray=\(tray != nil) — closing window in 1.5s, expecting process to quit")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                wc.window.close()
                logLine("close-quit self-test: window closed (visible=\(wc.window.isVisible))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) {
                logLine("close-quit self-test: FAIL process still alive 4s after closing window")
                exit(99)
            }
        }

        if CommandLine.arguments.contains("--self-test-appearance") {
            // Simulate system light appearance on NSApplication while window stays dark.
            NSApp.appearance = NSAppearance(named: .aqua)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 900_000_000)
                let isDark = wc.window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                logLine("appearance self-test: app=light windowDark=\(isDark) appearance=\(wc.window.effectiveAppearance.name.rawValue)")
                let runner = AutomationRunner(opts: LaunchOptions.parse(Array(CommandLine.arguments.dropFirst()) + ["--window-only", opts.windowOnly ?? "/tmp/appearance_check.png"]))
                _ = await runner.runWindowOnly(window: wc.window, path: opts.windowOnly ?? "/tmp/appearance_check.png")
                exit(isDark ? 0 : 9)
            }
            return
        }

        if let path = opts.windowOnly {
            Task { @MainActor in
                let runner = AutomationRunner(opts: opts)
                let res = await runner.runWindowOnly(window: wc.window, path: path)
                exit(res.code)
            }
        }
    }

    private func runAutomation(opts: LaunchOptions, dataDir: URL) {
        let store = IdentityStore(dataDir: dataDir.appendingPathComponent("automation-id"))
        let runner = AutomationRunner(opts: opts)
        Task { @MainActor in
            let res: AutomationResult
            if opts.loopback {
                res = await runner.runLoopback(identityStore: store, dataDir: dataDir)
            } else if let host = opts.e2eHost {
                res = await runner.runE2ESend(host: host, identityStore: store, dataDir: dataDir)
            } else {
                res = AutomationResult(code: 1)
            }
            exit(res.code)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        if launchOptions.noAutoClose || launchOptions.previewState != nil { return false }
        if tray != nil && (model?.closeToTray ?? true) { return false }
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { windowController?.show() }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The close-to-quit self-test flips the persisted preference; restore the default.
        if launchOptions.selfTestCloseQuit {
            UserDefaults.standard.set(true, forKey: "lancast.closeToTray")
        }
    }

    // MARK: - Tray self-test (--self-test-tray)

    private func runTraySelfTest(model: AppModel, wc: MainWindowController) {
        let log: (String) -> Void = { logLine("tray self-test: \($0)") }
        let after = { (delay: Double, _ body: @escaping () -> Void) in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
        }
        guard let tray = tray else {
            log("FAIL tray not created")
            exit(20)
        }
        log("launch pid=\(ProcessInfo.processInfo.processIdentifier) trayCreated=true")
        after(1.2) {
            let img = tray.statusItem.button?.image
            let frame = tray.statusItem.button?.window?.frame ?? .zero
            log("statusItem button=\(tray.statusItem.button != nil) imageSize=\(img?.size ?? .zero) template=\(img?.isTemplate ?? false) scale=\(img?.representations.first?.pixelsWide ?? 0)px buttonWindowFrame=\(frame) permission=\(model.permissionGranted)")
            tray.refresh()
            let titles = tray.menu.items.filter { !$0.isSeparatorItem }.map { $0.title }
            log("menu items=\(titles)")
            log("statusTitle=\(tray.statusTitle)")
        }
        after(1.8) {
            // Inject a connected sending state so the open menu shows 状态：投屏中 / 停止投屏
            // in the external screenshot. Reset right after the menu closes so the
            // 开始投屏 / 停止投屏 checks below still run against an idle model.
            model.senderState = .connected(codec: "hevc", decoder: "mf")
            model.isSending = true
            tray.refresh()
            let sendingTitles = tray.menu.items.filter { !$0.isSeparatorItem }.map { $0.title }
            log("sending-state injected: statusTitle=\(tray.statusTitle) menu items=\(sendingTitles)")
            log("opening menu (will stay open ~3s for external screenshot)")
            let closeTimer = Timer(timeInterval: 3.0, repeats: false) { _ in
                tray.menu.cancelTracking()
            }
            RunLoop.main.add(closeTimer, forMode: .common)
            tray.openMenuForTest()
            log("menu closed")
            model.isSending = false
            model.senderState = .idle
            tray.refresh()
            log("sending-state reset: statusTitle=\(tray.statusTitle)")
            self.continueTraySelfTest(model: model, wc: wc, tray: tray)
        }
    }

    private func continueTraySelfTest(model: AppModel, wc: MainWindowController, tray: MenuBarTray) {
        let log: (String) -> Void = { logLine("tray self-test: \($0)") }
        let after = { (delay: Double, _ body: @escaping () -> Void) in
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: body)
        }
        after(0.5) {
            wc.window.close()
            let shouldTerm = self.applicationShouldTerminateAfterLastWindowClosed(NSApp)
            log("windowClosed visible=\(wc.window.isVisible) shouldTerminateAfterLastWindowClosed=\(shouldTerm) closeToTray=\(model.closeToTray) processAlive=true pid=\(ProcessInfo.processInfo.processIdentifier)")
        }
        after(2.0) {
            // External screenshot window: window hidden, tray still present.
            log("invoking menu item 显示主窗口 (window hidden state)")
            let ok = tray.performItemForTest(titled: String(localized: "Show Main Window"))
            after(0.6) {
                log("showMainWindow actionReturned=\(ok) visible=\(wc.window.isVisible) key=\(wc.window.isKeyWindow)")
            }
        }
        after(3.4) {
            model.manualIP = "10.255.255.1" // blackhole target so the connecting state persists briefly
            let ok = tray.performItemForTest(titled: String(localized: "Start Casting"))
            log("invoking menu item 开始投屏 actionReturned=\(ok)")
            after(0.7) {
                log("afterStart isSending=\(model.isSending) state=\(model.senderState) toggleTitle=\(tray.menu.items.first { $0.action == #selector(MenuBarTray.toggleSending(_:)) }?.title ?? "?")")
                let ok2 = tray.performItemForTest(titled: String(localized: "Stop Casting"))
                after(0.5) {
                    log("invoking menu item 停止投屏 actionReturned=\(ok2) isSending=\(model.isSending) state=\(model.senderState) statusTitle=\(tray.statusTitle)")
                }
            }
        }
        after(5.4) {
            let saved = model.closeToTray
            model.closeToTray = false
            let termWhenFalse = self.applicationShouldTerminateAfterLastWindowClosed(NSApp)
            model.closeToTray = true
            let termWhenTrue = self.applicationShouldTerminateAfterLastWindowClosed(NSApp)
            log("closeToTray configurable: false->shouldTerminate=\(termWhenFalse) true->shouldTerminate=\(termWhenTrue) restored=\(saved)")
        }
        after(6.4) {
            log("invoking menu item 退出 LanCast")
            let ok = tray.performItemForTest(titled: String(localized: "Quit LanCast"))
            log("quit actionReturned=\(ok) (process should exit now)")
            exit(ok ? 0 : 21)
        }
    }
}

@main
struct LanCastMain {
    static func main() {
        UserDefaults.standard.set(true, forKey: "ApplePersistenceIgnoreState")
        UserDefaults.standard.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        UserDefaults.standard.set(true, forKey: "NSPersistentUIIgnoreCrashHistory")
        UserDefaults.standard.synchronize()
        NSWindow.allowsAutomaticWindowTabbing = false
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

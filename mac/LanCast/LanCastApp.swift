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
        return true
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

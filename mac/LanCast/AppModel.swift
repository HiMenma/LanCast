// App state and orchestration for the LanCast window: role switching,
// sender pipeline, Mac receiver, discovery, preview fixtures and toasts.
import Foundation
import AppKit
import SwiftUI
import Combine
import CoreGraphics
import ScreenCaptureKit

enum AppRoute: Equatable {
    case sender, receiver, settings
}

enum Role: String, CaseIterable {
    case send, receive
}

enum QualityTier: String, CaseIterable {
    case clear, balanced, saver
    var title: String {
        switch self {
        case .clear: return String(localized: "Clear 100M")
        case .balanced: return String(localized: "Balanced 60M")
        case .saver: return String(localized: "Saver 35M")
        }
    }
    var bitrate: Int {
        switch self {
        case .clear: return 100_000_000
        case .balanced: return 60_000_000
        case .saver: return 35_000_000
        }
    }
    var maxQP: Int {
        switch self {
        case .clear: return 30
        case .balanced: return 32
        case .saver: return 36
        }
    }
    var wire: String {
        switch self {
        case .clear: return "clear"
        case .balanced: return "balanced"
        case .saver: return "saver"
        }
    }
}

enum CaptureMode: Equatable {
    case display
    case testWindow
    case picker
}

struct DisplayOption: Identifiable, Equatable {
    let id: CGDirectDisplayID
    let name: String
    let pointW: Int
    let pointH: Int
    let pixelW: Int
    let pixelH: Int
    var title: String { "\(name) (\(pixelW)×\(pixelH))" }
}

struct DiscoveredDevice: Identifiable, Equatable {
    let id: String
    var name: String
    var ip: String
    var role: String
    var platform: String
    var fingerprint: String
    var tcpPort: Int
    var udpPort: Int
    var lastSeen: Date
    var subtitle: String {
        let kind = platform == "windows" ? String(localized: "Windows Receiver")
            : (role == "receiver" ? String(localized: "Mac Receiver") : String(localized: "Sender"))
        return String(format: "%@ · %@", ip, kind)
    }
}

struct PreviewConfig {
    var state: String
}

@MainActor
final class AppModel: ObservableObject {
    // Navigation / appearance
    @Published var route: AppRoute = .sender
    @Published var role: Role = .send
    @Published var appearance = PanelAppearance()
    @Published var toast: String?
    @Published var settingsReturnRoute: AppRoute = .sender

    // Sender
    @Published var devices: [DiscoveredDevice] = []
    @Published var selectedDeviceID: String?
    @Published var manualIP: String = "192.168.2.106"
    @Published var quality: QualityTier = .balanced
    @Published var codecPref: String = "auto"
    @Published var displays: [DisplayOption] = []
    @Published var selectedDisplayID: CGDirectDisplayID?
    @Published var captureMode: CaptureMode = .display
    @Published var permissionGranted: Bool = CaptureController.hasScreenRecordingPermission()
    @Published var senderState: SenderState = .idle
    @Published var senderStats = SenderStatsSnapshot()
    @Published var pinPromptVisible = false
    @Published var pinEntry: String = ""
    @Published var pinPromptDevice: String = ""
    @Published var isSending = false

    // Receiver
    @Published var receiverState: ReceiverState = .idle
    @Published var receiverStats = ReceiverStatsSnapshot()
    @Published var autoAcceptPaired: Bool = true
    @Published var receiverScreenID: CGDirectDisplayID?
    @Published var pairedPeers: [PairedPeer] = []
    @Published var pairingSecondsLeft: Int = 120

    // Settings
    @Published var casEnabled = false
    @Published var tearingEnabled = false
    @Published var decoderPref = "auto"
    @Published var rendererPref = "layer"
    @Published var simulateLossPercent: Double = 0
    /// Closing the main window hides it to the menu bar instead of quitting (default on).
    @Published var closeToTray: Bool = {
        if let v = UserDefaults.standard.object(forKey: "lancast.closeToTray") as? Bool { return v }
        return true
    }() {
        didSet { UserDefaults.standard.set(closeToTray, forKey: "lancast.closeToTray") }
    }

    let dataDir: URL
    let identityStore: IdentityStore
    private var pipeline: SenderPipeline?
    private var testPattern: TestPatternWindowController?
    private var macReceiver: MacReceiver?
    private var pickerFilter: SCContentFilter?
    private var pickerPixelW = 0
    private var pickerPixelH = 0
    private var statsTimer: Timer?
    private var pairingTimer: Timer?
    private var toastWork: DispatchWorkItem?
    private var discoverySocket: UDPSocket?
    private let discoveryQueue = DispatchQueue(label: "lancast.discovery", qos: .utility)
    private var discoveryTimer: Timer?
    private var isPreview = false
    var noAutoClose = false

    init(dataDir: URL, preview: PreviewConfig? = nil) {
        self.dataDir = dataDir
        self.identityStore = IdentityStore(dataDir: dataDir)
        self.pairedPeers = identityStore.peers
        loadDisplays()
        PickerCoordinator.shared.onFilter = { [weak self] filter in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.pickerFilter = filter
                self.captureMode = .picker
                let scale: CGFloat = filter.pointPixelScale > 0 ? CGFloat(filter.pointPixelScale) : 2.0
                self.pickerPixelW = max(2, Int(filter.contentRect.width * scale) & ~1)
                self.pickerPixelH = max(2, Int(filter.contentRect.height * scale) & ~1)
                self.showToast(String(format: String(localized: "Selected system content %d×%d"), self.pickerPixelW, self.pickerPixelH))
            }
        }
        PickerCoordinator.shared.onError = { [weak self] msg in
            DispatchQueue.main.async { self?.showToast(String(format: String(localized: "Picker failed: %@"), msg)) }
        }
        if let p = preview {
            isPreview = true
            applyPreview(p)
        } else {
            startDiscovery()
        }
    }

    deinit {
        statsTimer?.invalidate()
        pairingTimer?.invalidate()
        discoveryTimer?.invalidate()
    }

    // MARK: - Displays

    private func loadDisplays() {
        var opts: [DisplayOption] = []
        for s in NSScreen.screens {
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            let scale = s.backingScaleFactor
            let pw = max(2, Int((s.frame.width * scale).rounded()) & ~1)
            let ph = max(2, Int((s.frame.height * scale).rounded()) & ~1)
            opts.append(DisplayOption(id: id, name: s.localizedName, pointW: Int(s.frame.width), pointH: Int(s.frame.height), pixelW: pw, pixelH: ph))
        }
        displays = opts
        if selectedDisplayID == nil { selectedDisplayID = opts.first?.id }
        if receiverScreenID == nil { receiverScreenID = opts.first?.id }
    }

    var selectedDisplay: DisplayOption? {
        displays.first { $0.id == selectedDisplayID } ?? displays.first
    }

    var targetHost: String {
        if let id = selectedDeviceID, let d = devices.first(where: { $0.id == id }) {
            return d.ip
        }
        return manualIP.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Toast

    func showToast(_ text: String) {
        toastWork?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { toast = text }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(.easeIn(duration: 0.18)) { self?.toast = nil }
        }
        toastWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.4, execute: work)
    }

    // MARK: - Role / routing

    func setRole(_ newRole: Role) {
        guard newRole != role else { return }
        role = newRole
        if newRole == .send {
            stopReceiving()
            route = .sender
        } else {
            stopSending()
            route = .receiver
            startReceiving()
        }
    }

    func openSettings() {
        settingsReturnRoute = route == .settings ? settingsReturnRoute : route
        route = .settings
    }

    func closeSettings() {
        route = settingsReturnRoute
    }

    func refreshPermission() {
        permissionGranted = CaptureController.hasScreenRecordingPermission()
    }

    // MARK: - Sender

    func startSending() {
        if isSending { return }
        refreshPermission()
        guard let host = Optional(targetHost), !host.isEmpty else {
            showToast(String(localized: "Enter the receiver IP"))
            return
        }
        var pixelW = 0
        var pixelH = 0
        var displayID: CGDirectDisplayID? = nil
        var captureWindow: NSWindow? = nil
        var captureFilter: SCContentFilter? = nil
        var rectPoints = CGRect.zero
        switch captureMode {
        case .picker:
            guard let f = pickerFilter else {
                showToast(String(localized: "Choose a screen or window with the system picker first"))
                return
            }
            captureFilter = f
            pixelW = pickerPixelW
            pixelH = pickerPixelH
            rectPoints = CGRect(origin: .zero, size: f.contentRect.size)
            if pixelW < 2 || pixelH < 2 {
                showToast(String(localized: "The system picker did not return a valid size"))
                return
            }
        case .testWindow:
            let screen = NSScreen.main ?? NSScreen.screens[0]
            let tp = TestPatternWindowController()
            tp.showFullScreen(on: screen)
            testPattern = tp
            let scale = screen.backingScaleFactor
            pixelW = max(2, Int((screen.frame.width * scale).rounded()) & ~1)
            pixelH = max(2, Int((screen.frame.height * scale).rounded()) & ~1)
            captureWindow = tp.window
        case .display:
            guard CaptureController.hasScreenRecordingPermission() else {
                permissionGranted = false
                showToast(String(localized: "Screen Recording not authorized: click Grant Screen Recording and allow LanCast in System Settings"))
                return
            }
            guard let d = selectedDisplay else { showToast(String(localized: "No display available")); return }
            displayID = d.id
            pixelW = d.pixelW
            pixelH = d.pixelH
        }
        if captureMode != .picker && captureMode != .testWindow && !CaptureController.hasScreenRecordingPermission() {
            permissionGranted = false
            showToast(String(localized: "Screen Recording not authorized: please grant permission first"))
            return
        }
        let opts = SenderPipeline.Options(
            host: host, tcpPort: 47800, udpPort: 47801, localUDPPort: 0,
            codecPref: codecPref, quality: quality.wire, bitrate: quality.bitrate, maxQP: quality.maxQP,
            fps: 60, captureDisplayID: displayID, captureWindow: captureWindow, captureFilter: captureFilter,
            sourceRectPoints: rectPoints, pixelW: pixelW, pixelH: pixelH,
            pin: nil, simulateLoss: simulateLossPercent / 100.0, deviceName: nil
        )
        let p = SenderPipeline(options: opts, identity: identityStore.identity)
        p.onState = { [weak self] s in self?.handleSenderState(s) }
        p.onSnapshotDone = { [weak self] (d: SnapshotDoneMsg) in self?.showToast(d.path ?? String(format: String(localized: "Snapshot failed: %@"), d.error ?? "")) }
        p.onRemoteStats = { [weak self] (st: StatsMsg) in
            guard let self = self else { return }
            if let p50 = st.pipelineP50Ms { self.senderStats.pipelineP50Ms = p50 }
            if let p95 = st.pipelineP95Ms { self.senderStats.pipelineP95Ms = p95 }
            if let df = st.decodeFps { self.senderStats.decodeFps = df }
            self.senderStats.remote = st
        }
        p.onError = { [weak self] msg in self?.showToast(msg) }
        pipeline = p
        isSending = true
        senderState = .connecting
        p.connect()
        statsTimer?.invalidate()
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self = self, let p = self.pipeline else { return }
                let snap = p.stats()
                var merged = snap
                if let r = self.senderStats.remote {
                    merged.remote = r
                    if let p50 = r.pipelineP50Ms { merged.pipelineP50Ms = p50 }
                    if let p95 = r.pipelineP95Ms { merged.pipelineP95Ms = p95 }
                    if let df = r.decodeFps { merged.decodeFps = df }
                }
                self.senderStats = merged
            }
        }
        RunLoop.main.add(t, forMode: .common)
        statsTimer = t
    }

    private func handleSenderState(_ s: SenderState) {
        senderState = s
        switch s {
        case .needsPIN(let name):
            pinPromptDevice = name
            pinEntry = ""
            pinPromptVisible = true
        case .connected:
            pinPromptVisible = false
        case .failed(let msg):
            pinPromptVisible = false
            showToast(msg)
            stopSendingInternal()
        case .closed:
            stopSendingInternal()
        default:
            break
        }
    }

    func submitPIN() {
        let pin = pinEntry.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pin.count == 6 else { showToast(String(localized: "Enter the 6-digit pairing code")); return }
        pinPromptVisible = false
        pipeline?.submitPIN(pin)
    }

    func cancelPIN() {
        pinPromptVisible = false
        stopSending()
    }

    func stopSending() {
        pipeline?.stop()
        stopSendingInternal()
    }

    private func stopSendingInternal() {
        pipeline = nil
        testPattern?.close()
        testPattern = nil
        isSending = false
        senderState = .idle
        statsTimer?.invalidate()
        statsTimer = nil
    }

    func requestSnapshot() {
        pipeline?.requestSnapshot()
    }

    func connectManual() {
        selectedDeviceID = nil
        startSending()
    }

    func selectDevice(_ d: DiscoveredDevice) {
        selectedDeviceID = d.id
        manualIP = d.ip
    }

    // MARK: - Receiver

    func startReceiving() {
        if macReceiver != nil { return }
        let r = MacReceiver(identityStore: identityStore, dataDir: dataDir, tcpPort: 47800, udpPort: 47801,
                            fixedPIN: nil, autoAcceptPaired: autoAcceptPaired, autoAcceptAll: false,
                            fullscreen: true, hideHUD: false, snapshotDir: dataDir.appendingPathComponent("snapshots").path)
        r.onState = { [weak self] s in self?.handleReceiverState(s) }
        r.onStats = { [weak self] st in self?.receiverStats = st }
        macReceiver = r
        if !r.start() {
            showToast(String(localized: "Unable to start the receiver listener (port may be in use)"))
            macReceiver = nil
        }
    }

    func stopReceiving() {
        macReceiver?.stop()
        macReceiver = nil
        receiverState = .idle
        pairingTimer?.invalidate()
    }

    private func handleReceiverState(_ s: ReceiverState) {
        receiverState = s
        switch s {
        case .pairing:
            pairingSecondsLeft = 120
            pairingTimer?.invalidate()
            let t = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self = self else { return }
                    if self.pairingSecondsLeft > 0 { self.pairingSecondsLeft -= 1 }
                }
            }
            RunLoop.main.add(t, forMode: .common)
            pairingTimer = t
        case .receiving:
            pairingTimer?.invalidate()
            pairedPeers = identityStore.peers
        case .listening:
            pairingTimer?.invalidate()
            pairedPeers = identityStore.peers
        default:
            break
        }
    }

    var macReceiverIsRunning: Bool { macReceiver != nil }

    func receiverDisconnect() {
        macReceiver?.disconnect()
    }

    func rejectPairing() {
        macReceiver?.rejectPending()
    }

    func confirmPairing() {
        showToast(String(localized: "Enter the 6-digit pairing code shown above on the sender"))
    }

    func enterFullscreenWaiting() {
        guard let r = macReceiver else { return }
        let screen = NSScreen.screens.first { s in
            let id = (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
            return id == receiverScreenID
        } ?? NSScreen.main ?? NSScreen.screens[0]
        r.receiverWindow.showFullscreen(on: screen)
    }

    func copyLocalIPs() {
        let ips = localIPv4Addresses()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(ips.joined(separator: ", "), forType: .string)
        showToast(String(format: String(localized: "Copied IP: %@"), ips.joined(separator: ", ")))
    }

    func localIPv4Addresses() -> [String] {
        var addrs: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return addrs }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET), (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: host)
                    if !addrs.contains(ip) { addrs.append(ip) }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        freeifaddrs(ifaddr)
        return addrs
    }

    // MARK: - Discovery (UDP 47802)

    private func startDiscovery() {
        guard let sock = UDPSocket(bindPort: UInt16(Proto.defaultDiscoveryPort), queue: discoveryQueue, broadcast: true, rcvBuf: 1 << 20, sndBuf: 1 << 20) else {
            logLine("discovery bind failed")
            return
        }
        discoverySocket = sock
        sock.onPacket = { [weak self] data, addr in
            guard let self = self else { return }
            guard let (typ, beacon) = decodeDiscovery(data) else { return }
            let ip = sockaddrIP(addr)
            if typ == Proto.discoveryProbe {
                let b = Beacon(deviceId: self.identityStore.identity.deviceId, name: self.identityStore.identity.name,
                               fingerprint: self.identityStore.identity.fingerprint, role: "receiver", platform: "macos",
                               tcpPort: 47800, udpPort: 47801,
                               displays: self.displays.map { DisplayInfo(id: $0.id, name: $0.name, width: $0.pixelW, height: $0.pixelH, scale: 2) },
                               version: "1.0")
                if let pkt = try? encodeDiscovery(type: Proto.discoveryBeacon, beacon: b) {
                    _ = sock.send(pkt, to: addr)
                }
                return
            }
            if typ == Proto.discoveryBeacon {
                DispatchQueue.main.async {
                    self.mergeDevice(beacon, ip: ip)
                }
            }
        }
        let timer = Timer(timeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.sendProbe()
        }
        RunLoop.main.add(timer, forMode: .common)
        discoveryTimer = timer
        sendProbe()
    }

    private func sendProbe() {
        let b = Beacon(deviceId: identityStore.identity.deviceId, name: identityStore.identity.name,
                       fingerprint: identityStore.identity.fingerprint, role: "sender", platform: "macos",
                       tcpPort: 47800, udpPort: 47801, displays: nil, version: "1.0")
        guard let pkt = try? encodeDiscovery(type: Proto.discoveryProbe, beacon: b) else { return }
        discoverySocket?.send(pkt, ip: "255.255.255.255", port: UInt16(Proto.defaultDiscoveryPort))
        discoverySocket?.send(pkt, ip: "127.0.0.1", port: UInt16(Proto.defaultDiscoveryPort))
        let cutoff = Date().addingTimeInterval(-8)
        devices.removeAll { $0.lastSeen < cutoff }
    }

    private func mergeDevice(_ b: Beacon, ip: String) {
        guard b.fingerprint != identityStore.identity.fingerprint else { return }
        let id = "\(ip)|\(b.deviceId)"
        let d = DiscoveredDevice(id: id, name: b.name, ip: ip, role: b.role, platform: b.platform ?? "",
                                 fingerprint: b.fingerprint, tcpPort: b.tcpPort, udpPort: b.udpPort, lastSeen: Date())
        if let idx = devices.firstIndex(where: { $0.id == id }) {
            devices[idx] = d
        } else {
            devices.append(d)
        }
    }

    // MARK: - Preview fixtures

    private func applyPreview(_ p: PreviewConfig) {
        switch p.state {
        case "receiver":
            role = .receive
            route = .receiver
            receiverState = .listening
            receiverStats = ReceiverStatsSnapshot(state: "listening", deviceName: "", codec: "hevc", fps: 59.8, rxMbps: 61.2,
                                                   decodeMsAvg: 3.2, srcW: 3420, srcH: 2214, dstW: 3420, dstH: 2214,
                                                   framesDecoded: 1794, framesPresented: 1794, framesDropped: 0, framesReceived: 1800,
                                                   fecRecovered: 3, nackSentPkts: 2, duplicateOrRetxPkts: 1, hwAccel: true,
                                                   pipelineP50Ms: 28.4, pipelineP95Ms: 41.2, rttMs: 5.1)
        case "pairing":
            role = .receive
            route = .receiver
            receiverState = .pairing(deviceName: "Menma 的 MacBook Pro", pin: "482916", fingerprint: "a1b2c3d4e5f6a7b8")
            pairingSecondsLeft = 97
            receiverStats = ReceiverStatsSnapshot(state: "pairing")
        case "sending":
            role = .send
            route = .sender
            populateSenderPreview(previewState: "sending")
        case "settings":
            route = .settings
            settingsReturnRoute = .sender
            populateSenderPreview()
        default:
            role = .send
            route = .sender
            populateSenderPreview()
            senderState = .idle
        }
    }

    private func populateSenderPreview(previewState: String = "") {
        let now = Date()
        devices = [
            DiscoveredDevice(id: "192.168.2.106|win", name: "win-ai", ip: "192.168.2.106", role: "receiver", platform: "windows",
                             fingerprint: "d468a355d20ec6bf", tcpPort: 47800, udpPort: 47801, lastSeen: now),
            DiscoveredDevice(id: "192.168.2.31|mac", name: "Menma 的 MacBook Pro", ip: "192.168.2.31", role: "receiver", platform: "macos",
                             fingerprint: "9f3c2a71b8d4e650", tcpPort: 47800, udpPort: 47801, lastSeen: now)
        ]
        selectedDeviceID = devices.first?.id
        manualIP = "192.168.2.106"
        permissionGranted = true
        if previewState == "sending" {
            senderState = .connected(codec: "hevc", decoder: "mf")
            isSending = true
        } else {
            senderState = .idle
            isSending = false
        }
        var st = SenderStatsSnapshot()
        st.state = "streaming"
        st.host = "192.168.2.106"
        st.codec = "hevc"
        st.decoder = "mf"
        st.txFps = 59.8
        st.txMbps = 61.2
        st.framesSent = 1802
        st.bytesSent = 1_842_000_000
        st.packetsSent = 1_380_000
        st.retxCount = 2
        st.nackReceived = 1
        st.idrForced = 1
        st.rttMs = 5.1
        st.encodeMsAvg = 6.3
        st.pipelineP50Ms = 28.4
        st.pipelineP95Ms = 41.2
        st.decodeFps = 59.6
        senderStats = st
    }
}

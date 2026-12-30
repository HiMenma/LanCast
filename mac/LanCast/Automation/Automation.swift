// Headless automation modes:
//   --window-only <png>     capture the preview window itself and exit
//   --loopback              full Mac → Mac loopback (capture → encode → UDP/FEC/
//                           crypto → decode → layer) with stats + snapshot
//   --e2e-send <host>       send the full-screen test pattern to a receiver
//                           (Windows win-ai or another Mac) and collect stats
import Foundation
import AppKit
import ScreenCaptureKit
import CoreGraphics
import ImageIO

struct AutomationResult {
    var code: Int32
}

func jsonDict(_ s: SenderStatsSnapshot) -> [String: Any] {
    var d: [String: Any] = [
        "state": s.state, "host": s.host, "codec": s.codec, "decoder": s.decoder,
        "txFps": s.txFps, "txMbps": s.txMbps, "framesSent": s.framesSent, "bytesSent": s.bytesSent,
        "packetsSent": s.packetsSent, "retxCount": s.retxCount, "nackReceived": s.nackReceived,
        "idrReqReceived": s.idrReqReceived, "idrForced": s.idrForced, "droppedFrames": s.droppedFrames,
        "droppedPackets": s.droppedPackets, "enobufs": s.enobufs, "rttMs": s.rttMs, "clockOffsetUs": s.clockOffsetUs,
        "encodeMsAvg": s.encodeMsAvg, "pipelineP50Ms": s.pipelineP50Ms, "pipelineP95Ms": s.pipelineP95Ms,
        "decodeFps": s.decodeFps, "lastError": s.lastError
    ]
    if let r = s.remote {
        d["remote"] = [
            "decodeFps": r.decodeFps ?? 0, "pipelineP50Ms": r.pipelineP50Ms ?? 0, "pipelineP95Ms": r.pipelineP95Ms ?? 0,
            "fps": r.fps ?? 0, "rxMbps": r.rxMbps ?? 0, "decodeMsAvg": r.decodeMsAvg ?? 0,
            "framesDecoded": r.framesDecoded ?? 0, "framesPresented": r.framesPresented ?? 0,
            "framesDropped": r.framesDropped ?? 0, "fecRecovered": r.fecRecovered ?? 0,
            "nackSentPkts": r.nackSentPkts ?? 0, "retxCount": r.retxCount ?? 0,
            "idrRequests": r.idrRequests ?? 0, "idrRecoveries": r.idrRecoveries ?? 0,
            "duplicateOrRetxPkts": r.duplicateOrRetxPkts ?? 0, "waitingForIDR": r.waitingForIDR ?? false,
            "clientW": r.clientW ?? 0, "clientH": r.clientH ?? 0, "dpiForWindow": r.dpiForWindow ?? 0,
            "decoderPath": r.decoderPath ?? "", "srcW": r.srcW ?? 0, "srcH": r.srcH ?? 0,
            "state": r.state ?? "", "rttMs": r.rttMs ?? 0
        ]
    }
    return d
}

func jsonDict(_ r: StatsMsg) -> [String: Any] {
    var d: [String: Any] = [:]
    d["decodeFps"] = r.decodeFps ?? 0
    d["pipelineP50Ms"] = r.pipelineP50Ms ?? 0
    d["pipelineP95Ms"] = r.pipelineP95Ms ?? 0
    d["completeToPresentP50Ms"] = r.completeToPresentP50Ms ?? 0
    d["completeToPresentP95Ms"] = r.completeToPresentP95Ms ?? 0
    d["captureToCompleteP50Ms"] = r.captureToCompleteP50Ms ?? 0
    d["fps"] = r.fps ?? 0
    d["rxMbps"] = r.rxMbps ?? 0
    d["decodeMsAvg"] = r.decodeMsAvg ?? 0
    d["framesDecoded"] = r.framesDecoded ?? 0
    d["framesReceived"] = r.framesReceived ?? 0
    d["framesPresented"] = r.framesPresented ?? 0
    d["framesDropped"] = r.framesDropped ?? 0
    d["fecRecovered"] = r.fecRecovered ?? 0
    d["nackSentPkts"] = r.nackSentPkts ?? 0
    d["retxCount"] = r.retxCount ?? 0
    d["idrRequests"] = r.idrRequests ?? 0
    d["idrRecoveries"] = r.idrRecoveries ?? 0
    d["duplicateOrRetxPkts"] = r.duplicateOrRetxPkts ?? 0
    d["waitingForIDR"] = r.waitingForIDR ?? false
    d["clientW"] = r.clientW ?? 0
    d["clientH"] = r.clientH ?? 0
    d["dpiForWindow"] = r.dpiForWindow ?? 0
    d["decoderPath"] = r.decoderPath ?? ""
    d["srcW"] = r.srcW ?? 0
    d["srcH"] = r.srcH ?? 0
    d["state"] = r.state ?? ""
    d["rttMs"] = r.rttMs ?? 0
    d["lostPkts"] = r.lostPkts ?? 0
    d["nackCount"] = r.nackCount ?? 0
    d["fecParityPkts"] = r.fecParityPkts ?? 0
    d["authFailPkts"] = r.authFailPkts ?? 0
    d["lastError"] = r.lastError ?? ""
    return d
}

func jsonDict(_ s: ReceiverStatsSnapshot) -> [String: Any] {
    [
        "state": s.state, "deviceName": s.deviceName, "codec": s.codec, "fps": s.fps, "rxMbps": s.rxMbps,
        "decodeMsAvg": s.decodeMsAvg, "decodeMsP95": s.decodeMsP95, "srcW": s.srcW, "srcH": s.srcH,
        "dstW": s.dstW, "dstH": s.dstH, "framesDecoded": s.framesDecoded, "framesPresented": s.framesPresented,
        "framesDropped": s.framesDropped, "framesReceived": s.framesReceived, "fecRecovered": s.fecRecovered,
        "fecParityPkts": s.fecParityPkts, "nackSentPkts": s.nackSentPkts, "nackBatches": s.nackBatches,
        "duplicateOrRetxPkts": s.duplicateOrRetxPkts, "authFailPkts": s.authFailPkts,
        "idrRequests": s.idrRequests, "idrRecoveries": s.idrRecoveries, "waitingForIDR": s.waitingForIDR,
        "hwAccel": s.hwAccel, "pipelineP50Ms": s.pipelineP50Ms, "pipelineP95Ms": s.pipelineP95Ms,
        "rttMs": s.rttMs, "clockOffsetUs": s.clockOffsetUs, "lastError": s.lastError,
        "hudVisible": s.hudVisible, "enqueueDropped": s.enqueueDropped, "decodeErrors": s.decodeErrors,
        "droppedNotReady": s.droppedNotReady, "flushCount": s.flushCount
    ]
}

func writeJSON(_ obj: Any, to path: String) {
    let dir = (path as NSString).deletingLastPathComponent
    if !dir.isEmpty { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

func savePNG(_ image: CGImage, to path: String) -> Bool {
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { return false }
    let dir = (path as NSString).deletingLastPathComponent
    if !dir.isEmpty { try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true) }
    do { try data.write(to: URL(fileURLWithPath: path), options: .atomic); return true } catch { return false }
}

@MainActor
final class AutomationRunner {
    let opts: LaunchOptions
    private var senderState: SenderState = .idle
    private var receiverState: ReceiverState = .idle
    private var snapshotDone: SnapshotDoneMsg?
    private var loopbackSnapshot: SnapshotDoneMsg?
    private var remoteStats: StatsMsg?
    private var startedAt = Date()

    init(opts: LaunchOptions) { self.opts = opts }

    func waitUntil(_ timeout: Double, _ cond: @escaping () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return cond()
    }

    // MARK: - Window-only screenshot (UI preview verification)

    func runWindowOnly(window: NSWindow, path: String) async -> AutomationResult {
        try? await Task.sleep(nanoseconds: 900_000_000)
        do {
            guard let scWin = await CaptureController.shareableWindow(for: window) else {
                logLine("window-only: window not found in SCShareableContent")
                return AutomationResult(code: 3)
            }
            let filter = SCContentFilter(desktopIndependentWindow: scWin)
            let cfg = SCStreamConfiguration()
            let scale = window.backingScaleFactor
            cfg.width = Int(window.frame.width * scale)
            cfg.height = Int(window.frame.height * scale)
            cfg.showsCursor = false
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            let ok = savePNG(img, to: path)
            logLine("window-only capture \(img.width)x\(img.height) -> \(path) ok=\(ok)")
            return AutomationResult(code: ok ? 0 : 3)
        } catch {
            logLine("window-only capture failed: \(error)")
            return AutomationResult(code: 3)
        }
    }

    // MARK: - Mac → Mac loopback

    func runLoopback(identityStore: IdentityStore, dataDir: URL) async -> AutomationResult {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let scale = screen.backingScaleFactor
        let testSize = NSSize(width: 800, height: 500)
        let testOrigin = NSPoint(x: screen.frame.minX + 30, y: screen.frame.minY + 80)
        let testPattern = TestPatternWindowController()
        testPattern.show(frame: NSRect(origin: testOrigin, size: testSize))
        try? await Task.sleep(nanoseconds: 500_000_000)

        let pixelW = max(2, Int(testSize.width * scale) & ~1)
        let pixelH = max(2, Int(testSize.height * scale) & ~1)
        let pin = opts.pin ?? "246810"
        let rxSize = NSSize(width: 800, height: 500)
        let rxOrigin = NSPoint(x: screen.frame.minX + screen.frame.width - rxSize.width - 30, y: screen.frame.minY + 80)
        let receiver = MacReceiver(identityStore: identityStore, dataDir: dataDir, tcpPort: opts.tcpPort, udpPort: opts.udpPort,
                                   fixedPIN: pin, autoAcceptPaired: true, autoAcceptAll: false,
                                   fullscreen: false, hideHUD: true,
                                   windowedOrigin: rxOrigin, windowedSize: rxSize,
                                   snapshotDir: dataDir.appendingPathComponent("snapshots").path)
        receiver.onState = { [weak self] s in
            self?.receiverState = s
            logLine("loopback receiver state: \(s)")
        }
        guard receiver.start() else {
            logLine("loopback: receiver failed to start")
            testPattern.close()
            return AutomationResult(code: 2)
        }
        try? await Task.sleep(nanoseconds: 200_000_000)

        let bitrate: Int
        let maxQP: Int
        let qualityWire: String
        switch opts.quality {
        case "clear": bitrate = 100_000_000; maxQP = 30; qualityWire = "clear"
        case "saver": bitrate = 35_000_000; maxQP = 36; qualityWire = "saver"
        default: bitrate = 60_000_000; maxQP = 32; qualityWire = "balanced"
        }
        let popts = SenderPipeline.Options(host: "127.0.0.1", tcpPort: opts.tcpPort, udpPort: opts.udpPort,
                                           localUDPPort: opts.localUDPPort != 0 ? opts.localUDPPort : 47811,
                                           codecPref: opts.codec, quality: qualityWire, bitrate: bitrate, maxQP: maxQP, fps: 60,
                                           captureDisplayID: nil, captureWindow: testPattern.window, captureFilter: nil,
                                           sourceRectPoints: .zero, pixelW: pixelW, pixelH: pixelH,
                                           pin: pin, simulateLoss: opts.loss, deviceName: "LanCast Loopback Sender")
        let pipeline = SenderPipeline(options: popts, identity: identityStore.identity)
        pipeline.onState = { [weak self] s in
            self?.senderState = s
            logLine("loopback sender state: \(s)")
        }
        pipeline.onError = { msg in logLine("loopback sender error: \(msg)") }
        pipeline.onSnapshotDone = { [weak self] d in self?.snapshotDone = d }
        pipeline.onRemoteStats = { [weak self] st in self?.remoteStats = st }
        pipeline.connect()

        let connected = await waitUntil(12.0) {
            if case .connected = self.senderState, case .receiving = self.receiverState { return true }
            if case .failed = self.senderState { return true }
            return false
        }
        if !connected {
            logLine("loopback: handshake did not complete (sender=\(senderState) receiver=\(receiverState))")
        }
        let duration = max(3.0, opts.duration)
        let snapshotAt = opts.snapshotAt > 0 ? min(opts.snapshotAt, duration - 1.0) : max(2.0, duration - 2.5)
        startedAt = Date()
        var samples: [[String: Any]] = []
        var snapshotMsg: SnapshotDoneMsg? = nil
        var snapshotTaken = false
        let sampleInterval = 1.0
        var nextSample = 0.0
        while Date().timeIntervalSince(startedAt) < duration {
            let t = Date().timeIntervalSince(startedAt)
            if !snapshotTaken && t >= snapshotAt {
                snapshotTaken = true
                let path = opts.snapshotOut ?? (dataDir.path + "/loopback_snap.png")
                self.loopbackSnapshot = nil
                receiver.requestSnapshot(path: path) { [weak self] d in
                    DispatchQueue.main.async { self?.loopbackSnapshot = d }
                }
                let got = await waitUntil(3.0) { self.loopbackSnapshot != nil }
                if got, let done = self.loopbackSnapshot {
                    snapshotMsg = done
                    logLine("loopback snapshot: \(String(describing: done))")
                } else {
                    logLine("loopback snapshot timed out")
                }
            }
            if t >= nextSample {
                nextSample += sampleInterval
                let sSnap = pipeline.stats()
                let rSnap = receiver.activeSession?.snapshot() ?? ReceiverStatsSnapshot()
                samples.append(["t": t, "sender": jsonDict(sSnap), "receiver": jsonDict(rSnap)])
            }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let senderFinal = pipeline.stats()
        let receiverFinal = receiver.activeSession?.snapshot() ?? (samples.last.map { jsonToReceiverSnap($0["receiver"] as? [String: Any] ?? [:]) } ?? ReceiverStatsSnapshot())
        pipeline.stop()
        try? await Task.sleep(nanoseconds: 300_000_000)
        let receiverAfter = receiver.activeSession?.snapshot() ?? receiverFinal
        receiver.stop()
        testPattern.close()

        var result: [String: Any] = [
            "mode": "loopback", "loss": opts.loss, "durationS": duration, "codecPref": opts.codec,
            "quality": qualityWire, "bitrate": bitrate, "pin": pin, "pixelW": pixelW, "pixelH": pixelH,
            "senderState": "\(senderState)", "receiverState": "\(receiverState)",
            "sender": jsonDict(senderFinal), "receiver": jsonDict(receiverFinal),
            "receiverAfterStop": jsonDict(receiverAfter), "samples": samples
        ]
        if let snap = snapshotMsg {
            result["snapshot"] = ["path": snap.path ?? "", "width": snap.width ?? 0, "height": snap.height ?? 0, "error": snap.error ?? ""]
        } else {
            result["snapshot"] = ["error": "not-taken"]
        }
        if let out = opts.statsOut { writeJSON(result, to: out) }
        let ok = receiverFinal.framesDecoded > 0 && snapshotMsg?.path != nil
        logLine("loopback done: framesDecoded=\(receiverFinal.framesDecoded) presented=\(receiverFinal.framesPresented) dropped=\(receiverFinal.framesDropped) fecRecovered=\(receiverFinal.fecRecovered) retxPkts=\(receiverFinal.duplicateOrRetxPkts) idrReq=\(receiverFinal.idrRequests) ok=\(ok)")
        return AutomationResult(code: ok ? 0 : 2)
    }

    // MARK: - Sender-only end-to-end (Mac → win-ai / remote receiver)

    private var retainedTestPattern: TestPatternWindowController?

    func runE2ESend(host: String, identityStore: IdentityStore, dataDir: URL) async -> AutomationResult {
        let screen = NSScreen.main ?? NSScreen.screens[0]
        let scale = screen.backingScaleFactor
        var testPattern: TestPatternWindowController? = nil
        var e2eFilter: SCContentFilter? = nil
        var e2eSourceRect = CGRect.zero
        var pixelW = 3420, pixelH = 2214
        if opts.source == "synthetic" {
            pixelW = 3420; pixelH = 2214
        } else if opts.source == "patternWindow" {
            let tp = TestPatternWindowController()
            NSApp.setActivationPolicy(.accessory)
            tp.showFullScreen(on: screen)
            testPattern = tp
            retainedTestPattern = tp
            try? await Task.sleep(nanoseconds: 900_000_000)
            // Verify test window is on-screen in CGWindowList
            if let wl = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
                let found = wl.contains { ($0["kCGWindowOwnerPID"] as? Int32) == getpid() && (($0["kCGWindowBounds"] as? [String: Any])?["Width"] as? Double ?? 0) > 1000 }
                logLine("test window onScreen=\(found)")
            }
            let dID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            if let content = try? await SCShareableContent.current, let disp = content.displays.first(where: { $0.displayID == dID }) {
                e2eFilter = SCContentFilter(display: disp, excludingWindows: [])
                e2eSourceRect = CGRect(x: 0, y: 0, width: CGFloat(disp.width), height: CGFloat(disp.height))
            }
            pixelW = max(2, Int((screen.frame.width * scale).rounded()) & ~1)
            pixelH = max(2, Int((screen.frame.height * scale).rounded()) & ~1)
        } else {
            pixelW = max(2, Int((screen.frame.width * scale).rounded()) & ~1)
            pixelH = max(2, Int((screen.frame.height * scale).rounded()) & ~1)
        }
        let bitrate: Int
        let maxQP: Int
        let qualityWire: String
        switch opts.quality {
        case "clear": bitrate = 100_000_000; maxQP = 30; qualityWire = "clear"
        case "saver": bitrate = 35_000_000; maxQP = 36; qualityWire = "saver"
        default: bitrate = 60_000_000; maxQP = 32; qualityWire = "balanced"
        }
        let popts = SenderPipeline.Options(host: host, tcpPort: opts.tcpPort, udpPort: opts.udpPort,
                                           localUDPPort: opts.localUDPPort,
                                           codecPref: opts.codec, quality: qualityWire, bitrate: bitrate, maxQP: maxQP, fps: 60,
                                           captureDisplayID: testPattern == nil && opts.source != "synthetic" ? (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value : nil,
                                           captureWindow: nil, captureFilter: e2eFilter,
                                           sourceRectPoints: e2eSourceRect, pixelW: pixelW, pixelH: pixelH,
                                           pin: opts.pin, simulateLoss: opts.loss, deviceName: opts.deviceName,
                                           syntheticSource: opts.source == "synthetic")
        let pipeline = SenderPipeline(options: popts, identity: identityStore.identity)
        pipeline.onState = { [weak self] s in
            self?.senderState = s
            logLine("e2e sender state: \(s)")
        }
        pipeline.onError = { msg in logLine("e2e sender error: \(msg)") }
        pipeline.onSnapshotDone = { [weak self] d in
            self?.snapshotDone = d
            logLine("e2e snapshot done: path=\(d.path ?? "") error=\(d.error ?? "")")
        }
        pipeline.onRemoteStats = { [weak self] st in
            self?.remoteStats = st
            if let out = self?.opts.statsOut {
                let obj: [String: Any] = ["mode": "e2e-send", "host": host, "t": Date().timeIntervalSince1970,
                                          "sender": jsonDict(pipeline.stats()), "remote": jsonDict(st)]
                writeJSON(obj, to: out)
            }
        }
        pipeline.connect()
        let connected = await waitUntil(8.0) {
            if case .connected = self.senderState { return true }
            if case .failed = self.senderState { return true }
            return false
        }
        logLine("e2e initial connect result=\(connected)")
        var snapPath = ""
        var snapError = ""
        if connected {
            let duration = max(4.0, opts.duration)
            let snapshotAt = opts.snapshotAt > 0 ? opts.snapshotAt : max(2.0, duration - 5.0)
            startedAt = Date()
            var snapshotRequested = false
            while Date().timeIntervalSince(startedAt) < duration {
                let t = Date().timeIntervalSince(startedAt)
                if !snapshotRequested && t >= snapshotAt {
                    snapshotRequested = true
                    pipeline.requestSnapshot()
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            if snapshotRequested && snapshotDone == nil {
                // Give the snapshot reply a moment before shutting down.
                _ = await waitUntil(2.0) { self.snapshotDone != nil }
            }
            if let d = snapshotDone { snapPath = d.path ?? ""; snapError = d.error ?? "" }
        }
        let final = pipeline.stats()
        let wasConnected: Bool = { if case .connected = senderState { return true }; return false }()
        pipeline.stop()
        try? await Task.sleep(nanoseconds: 250_000_000)
        testPattern?.close()
        var result: [String: Any] = [
            "mode": "e2e-send", "host": host, "durationS": opts.duration, "codecPref": opts.codec,
            "quality": qualityWire, "bitrate": bitrate, "pixelW": pixelW, "pixelH": pixelH,
            "senderState": "\(senderState)", "sender": jsonDict(final),
            "snapshotPath": snapPath, "snapshotError": snapError
        ]
        if let r = remoteStats { result["remote"] = jsonDict(r) }
        if let out = opts.statsOut { writeJSON(result, to: out) }
        let ok: Bool
        if wasConnected { ok = final.framesSent > 0 } else { ok = false }
        logLine("e2e done: connected=\(connected) framesSent=\(final.framesSent) txFps=\(final.txFps) txMbps=\(final.txMbps) snapshot=\(snapPath) ok=\(ok)")
        return AutomationResult(code: ok ? 0 : 2)
    }
}

func jsonToReceiverSnap(_ d: [String: Any]) -> ReceiverStatsSnapshot {
    var s = ReceiverStatsSnapshot()
    s.framesDecoded = UInt64(d["framesDecoded"] as? Int ?? 0)
    s.framesPresented = UInt64(d["framesPresented"] as? Int ?? 0)
    s.framesDropped = UInt64(d["framesDropped"] as? Int ?? 0)
    s.framesReceived = UInt64(d["framesReceived"] as? Int ?? 0)
    s.fecRecovered = UInt64(d["fecRecovered"] as? Int ?? 0)
    s.nackSentPkts = UInt64(d["nackSentPkts"] as? Int ?? 0)
    s.duplicateOrRetxPkts = UInt64(d["duplicateOrRetxPkts"] as? Int ?? 0)
    s.idrRequests = UInt64(d["idrRequests"] as? Int ?? 0)
    s.idrRecoveries = UInt64(d["idrRecoveries"] as? Int ?? 0)
    s.fps = d["fps"] as? Double ?? 0
    s.rxMbps = d["rxMbps"] as? Double ?? 0
    s.decodeMsAvg = d["decodeMsAvg"] as? Double ?? 0
    s.pipelineP50Ms = d["pipelineP50Ms"] as? Double ?? 0
    s.pipelineP95Ms = d["pipelineP95Ms"] as? Double ?? 0
    s.hwAccel = d["hwAccel"] as? Bool ?? false
    s.waitingForIDR = d["waitingForIDR"] as? Bool ?? false
    s.srcW = d["srcW"] as? Int ?? 0
    s.srcH = d["srcH"] as? Int ?? 0
    return s
}

// ScreenCaptureKit capture controller: 1:1 pixel capture of a display, a
// specific window (test pattern / system picker), BGRA/YUV 420v, 60 fps.
import Foundation
import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo

final class CaptureController: NSObject, SCStreamOutput, SCStreamDelegate {
    var onFrame: ((CVPixelBuffer, UInt64) -> Void)?
    var onError: ((String) -> Void)?
    var onStop: ((String) -> Void)?

    private var stream: SCStream?
    private var loggedStatus = false
    private let sampleQueue = DispatchQueue(label: "lancast.sck", qos: .userInteractive)
    private(set) var pixelW = 0
    private(set) var pixelH = 0
    private(set) var contentScale: Double = 0
    private var loggedFirst = false
    private var stopped = false

    static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    private func makeConfig(pixelW: Int, pixelH: Int, sourceRectPoints: CGRect, showCursor: Bool) -> SCStreamConfiguration {
        let sc = SCStreamConfiguration()
        sc.width = pixelW
        sc.height = pixelH
        sc.sourceRect = sourceRectPoints
        sc.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        // CRITICAL: without sRGB colorSpaceName, SCK converts P3 display primaries
        // into YUV with 709 matrix coefficients directly, skewing colors
        // (pure red becomes YUV(101,98,205)). Setting sRGB + BT.709 yields exact
        // ITU-R BT.709 (pure red -> YUV(63,102,240), verified on M3).
        sc.colorSpaceName = CGColorSpace.sRGB
        sc.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        sc.captureResolution = .best
        sc.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        sc.queueDepth = 3
        sc.showsCursor = showCursor
        sc.capturesAudio = false
        sc.captureDynamicRange = .SDR
        sc.ignoreShadowsDisplay = true
        sc.preservesAspectRatio = true
        return sc
    }

    private func attach(filter: SCContentFilter, config: SCStreamConfiguration) throws {
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: sampleQueue)
        self.stream = s
        self.pixelW = config.width
        self.pixelH = config.height
        self.stopped = false
        self.loggedFirst = false
    }

    func startDisplay(displayID: CGDirectDisplayID, pixelW: Int, pixelH: Int) async throws {
        stop()
        let content = try await SCShareableContent.current
        guard let display = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "LanCast", code: 10, userInfo: [NSLocalizedDescriptionKey: "no display available"])
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let rect = CGRect(x: 0, y: 0, width: CGFloat(display.width), height: CGFloat(display.height))
        let sc = makeConfig(pixelW: pixelW, pixelH: pixelH, sourceRectPoints: rect, showCursor: true)
        try attach(filter: filter, config: sc)
        try await stream?.startCapture()
    }

    static func shareableWindow(for window: NSWindow) async -> SCWindow? {
        guard let content = try? await SCShareableContent.current else { return nil }
        let wid = CGWindowID(window.windowNumber)
        return content.windows.first(where: { $0.windowID == wid })
    }

    /// Capture an NSWindow's screen rectangle using a display filter (or
    /// window filter when the console is unlocked).
    /// Note: on macOS with the console screen locked, SCK delivers
    /// SCFrameStatusSuspended (status 3) for desktopIndependentWindow filters,
    /// whereas a display-content filter + sourceRect still delivers real
    /// composited frames of our own non-shielded window region. Using the
    /// display filter + sourceRect also works unlocked and is faster to start.
    func startWindow(_ window: NSWindow, pixelW: Int, pixelH: Int) async throws {
        stop()
        guard let content = try? await SCShareableContent.current else {
            throw NSError(domain: "LanCast", code: 11, userInfo: [NSLocalizedDescriptionKey: "SCShareableContent unavailable"])
        }
        guard let scWin = content.windows.first(where: { $0.windowID == window.windowNumber }) else {
            // Fallback to display sourceRect if window not yet in SCShareableContent
            guard let display = content.displays.first else {
                throw NSError(domain: "LanCast", code: 12, userInfo: [NSLocalizedDescriptionKey: "no window/display in SCShareableContent"])
            }
            let screenFrame = window.screen?.frame ?? NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: display.width, height: display.height)
            let wf = window.frame
            let srcRect = CGRect(x: wf.origin.x - screenFrame.origin.x, y: screenFrame.origin.y + screenFrame.height - (wf.origin.y + wf.height), width: wf.width, height: wf.height)
            try attach(filter: SCContentFilter(display: display, excludingWindows: []), config: makeConfig(pixelW: pixelW, pixelH: pixelH, sourceRectPoints: srcRect, showCursor: false))
            try await stream?.startCapture()
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: scWin)
        let sc = makeConfig(pixelW: pixelW, pixelH: pixelH, sourceRectPoints: .zero, showCursor: false)
        try attach(filter: filter, config: sc)
        try await stream?.startCapture()
    }

    func startFilter(_ filter: SCContentFilter, pixelW: Int, pixelH: Int, sourceRectPoints: CGRect) throws {
        stop()
        let sc = makeConfig(pixelW: pixelW, pixelH: pixelH, sourceRectPoints: sourceRectPoints, showCursor: true)
        try attach(filter: filter, config: sc)
        let sem = DispatchSemaphore(value: 0)
        var startErr: Error?
        stream?.startCapture { err in
            startErr = err
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 5)
        if let e = startErr { throw e }
    }

    func stop() {
        stopped = true
        if let s = stream {
            let sem = DispatchSemaphore(value: 0)
            s.stopCapture { _ in sem.signal() }
            _ = sem.wait(timeout: .now() + 2)
        }
        stream = nil
    }

    // MARK: SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        if stopped || type != .screen || !CMSampleBufferIsValid(sb) { return }
        guard let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
              let dict = arr.first,
              let n = dict[SCStreamFrameInfo.status.rawValue] as? NSNumber,
              let status = SCFrameStatus(rawValue: n.intValue) else { return }
        if !loggedStatus {
            loggedStatus = true
            logLine("SCK first sample status=\(status.rawValue)")
        }
        guard status == .complete || status == .started else { return }
        guard let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        if !loggedFirst {
            loggedFirst = true
            if let cs = dict[SCStreamFrameInfo.contentScale.rawValue] as? NSNumber {
                contentScale = cs.doubleValue
            }
            if w != pixelW || h != pixelH {
                logLine("capture warn: buffer \(w)x\(h) != configured \(pixelW)x\(pixelH)")
            }
        }
        onFrame?(pb, nowUs())
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        if stopped { return }
        let msg = "SCStream stopped: \(error.localizedDescription)"
        logLine(msg)
        onStop?(msg)
    }
}

/// System content-sharing picker wrapper (macOS 14+). Selecting content via
/// the system picker grants capture consent for the chosen display/window.
final class PickerCoordinator: NSObject, SCContentSharingPickerObserver {
    static let shared = PickerCoordinator()
    var onFilter: ((SCContentFilter) -> Void)?
    var onError: ((String) -> Void)?

    func present() {
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        logLine("picker cancelled")
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        picker.isActive = false
        onFilter?(filter)
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        SCContentSharingPicker.shared.isActive = false
        onError?(error.localizedDescription)
    }
}

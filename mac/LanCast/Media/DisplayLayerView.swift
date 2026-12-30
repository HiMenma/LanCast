// AVSampleBufferDisplayLayer-backed renderer for decoded frames.
// layer-hosted, opaque black, aspect-fit, no control timebase,
// DisplayImmediately, flush on failure, drop when not ready for more data.
import Foundation
import AppKit
import AVFoundation
import CoreMedia
import CoreVideo

final class DisplayLayerView: NSView {
    let displayLayer = AVSampleBufferDisplayLayer()
    private var formatCache: [String: CMVideoFormatDescription] = [:]
    private(set) var enqueuedCount: UInt64 = 0
    private(set) var droppedNotReady: UInt64 = 0
    private(set) var flushCount: UInt64 = 0
    private var lastEnqueuedPTS: UInt64 = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = displayLayer
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        displayLayer.isOpaque = true
        displayLayer.contentsScale = NSScreen.main?.backingScaleFactor ?? 2.0
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not supported") }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { false }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        if let scale = window?.backingScaleFactor {
            displayLayer.contentsScale = scale
        }
        CATransaction.commit()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if let scale = window?.backingScaleFactor {
            displayLayer.contentsScale = scale
        }
    }

    private func formatDescription(for pb: CVPixelBuffer) -> CMVideoFormatDescription? {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        let key = "\(w)x\(h)"
        if let cached = formatCache[key] { return cached }
        var fd: CMVideoFormatDescription?
        let st = CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fd)
        guard st == noErr, let desc = fd else { return nil }
        if formatCache.count > 8 { formatCache.removeAll() }
        formatCache[key] = desc
        return desc
    }

    /// Enqueue one decoded NV12 pixel buffer. srcW/srcH describe the visible
    /// picture; if the decoder returned padded dimensions a clean aperture
    /// attachment trims the padding so no green/gray edge lines show.
    @discardableResult
    func enqueue(pixelBuffer pb: CVPixelBuffer, srcW: Int, srcH: Int) -> Bool {
        let renderer = displayLayer.sampleBufferRenderer
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed {
            renderer.flush()
            flushCount += 1
            return false
        }
        if !renderer.isReadyForMoreMediaData {
            droppedNotReady += 1
            return false
        }
        CVBufferRemoveAttachment(pb, kCVImageBufferPixelAspectRatioKey as CFString)
        if let cs = CGColorSpace(name: CGColorSpace.itur_709) {
            CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey as CFString, cs, .shouldPropagate)
        }
        let pw = CVPixelBufferGetWidth(pb)
        let ph = CVPixelBufferGetHeight(pb)
        if pw != srcW || ph != srcH, srcW > 0, srcH > 0 {
            let ca: [CFString: Any] = [
                kCVImageBufferCleanApertureWidthKey: srcW,
                kCVImageBufferCleanApertureHeightKey: srcH,
                kCVImageBufferCleanApertureHorizontalOffsetKey: 0,
                kCVImageBufferCleanApertureVerticalOffsetKey: 0
            ]
            CVBufferSetAttachment(pb, kCVImageBufferCleanApertureKey as CFString, ca as CFDictionary, .shouldPropagate)
        }
        guard let fd = formatDescription(for: pb) else { return false }
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMClockMakeHostTimeFromSystemUnits(mach_absolute_time()),
            decodeTimeStamp: .invalid
        )
        var sb: CMSampleBuffer?
        let st = CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                          formatDescription: fd, sampleTiming: &timing, sampleBufferOut: &sb)
        guard st == noErr, let sample = sb else { return false }
        CMSetAttachment(sample, key: kCMSampleAttachmentKey_DisplayImmediately as CFString, value: kCFBooleanTrue, attachmentMode: kCMAttachmentMode_ShouldPropagate)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        renderer.enqueue(sample)
        CATransaction.commit()
        enqueuedCount += 1
        lastEnqueuedPTS = nowUs()
        return true
    }

    func flush() {
        displayLayer.sampleBufferRenderer.flush()
        flushCount += 1
    }
}

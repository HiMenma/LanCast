// VideoToolbox hardware decoder: Annex B → parameter-set cache → AVCC sample
// buffers → VTDecompressionSession (hardware required) with async output.
import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

final class VideoDecoder {
    var onDecoded: ((CVPixelBuffer, UInt32, UInt64, Double, Bool) -> Void)?
    var onError: ((UInt32, String) -> Void)?

    private(set) var codec: String
    private(set) var width: Int
    private(set) var height: Int
    private var codecType: CMVideoCodecType
    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var paramSets: [Int: Data] = [:]
    private var formatDirty = true
    private var waitingForIDR = false
    private(set) var hardwareSupported = false
    private var framesDecoded: UInt64 = 0

    init(codec: String, width: Int, height: Int) {
        self.codec = codec
        self.width = width
        self.height = height
        self.codecType = codec == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        self.hardwareSupported = VTIsHardwareDecodeSupported(codecType)
    }

    func reconfigure(codec: String, width: Int, height: Int) {
        if self.codec == codec && self.width == width && self.height == height && session != nil { return }
        invalidate()
        self.codec = codec
        self.width = width
        self.height = height
        self.codecType = codec == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
        self.hardwareSupported = VTIsHardwareDecodeSupported(codecType)
        self.paramSets.removeAll()
        self.formatDirty = true
        self.waitingForIDR = false
    }

    func invalidate() {
        if let s = session {
            VTDecompressionSessionInvalidate(s)
        }
        session = nil
        formatDesc = nil
        formatDirty = true
    }

    /// Splits an Annex B byte stream into NAL units (without start codes).
    static func splitAnnexB(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var nals: [Data] = []
        var starts: [Int] = []
        var i = 0
        let n = bytes.count
        while i + 3 <= n {
            if bytes[i] == 0 && bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 {
                    starts.append(i)
                    i += 3
                    continue
                }
                if i + 4 <= n && bytes[i + 2] == 0 && bytes[i + 3] == 1 {
                    starts.append(i)
                    i += 4
                    continue
                }
            }
            i += 1
        }
        for (idx, s) in starts.enumerated() {
            let startLen: Int = (bytes[s + 2] == 1) ? 3 : 4
            let nalStart = s + startLen
            let nalEnd = idx + 1 < starts.count ? starts[idx + 1] : n
            if nalEnd > nalStart {
                nals.append(Data(bytes[nalStart..<nalEnd]))
            }
        }
        return nals
    }

    private func nalType(_ nal: Data) -> Int {
        guard let first = nal.first else { return -1 }
        if codecType == kCMVideoCodecType_HEVC {
            return Int((first >> 1) & 0x3F)
        }
        return Int(first & 0x1F)
    }

    private func isParamSet(_ type: Int) -> Bool {
        if codecType == kCMVideoCodecType_HEVC {
            return type == 32 || type == 33 || type == 34
        }
        return type == 7 || type == 8
    }

    private func buildFormatDescription() -> Bool {
        let ps: [Data]
        if codecType == kCMVideoCodecType_HEVC {
            guard let vps = paramSets[32], let sps = paramSets[33], let pps = paramSets[34] else { return false }
            ps = [vps, sps, pps]
        } else {
            guard let sps = paramSets[7], let pps = paramSets[8] else { return false }
            ps = [sps, pps]
        }
        var ptrs: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        let nsData = ps.map { $0 as NSData }
        for d in nsData {
            ptrs.append(d.bytes.assumingMemoryBound(to: UInt8.self))
            sizes.append(d.length)
        }
        var fd: CMVideoFormatDescription?
        let st: OSStatus = ptrs.withUnsafeBufferPointer { pp in
            sizes.withUnsafeBufferPointer { sp in
                if codecType == kCMVideoCodecType_HEVC {
                    return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: pp.count, parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                        nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &fd)
                } else {
                    return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                        parameterSetCount: pp.count, parameterSetPointers: pp.baseAddress!, parameterSetSizes: sp.baseAddress!,
                        nalUnitHeaderLength: 4, formatDescriptionOut: &fd)
                }
            }
        }
        guard st == noErr, let desc = fd else {
            onError?(0, "format description failed \(st)")
            return false
        }
        formatDesc = desc
        formatDirty = false
        return true
    }

    private func createSessionIfNeeded() -> Bool {
        if session != nil && !formatDirty { return true }
        if let s = session {
            VTDecompressionSessionInvalidate(s)
            session = nil
        }
        if formatDirty || formatDesc == nil {
            guard buildFormatDescription(), let fd = formatDesc else { return false }
            let _ = fd
        }
        guard let fd = formatDesc else { return false }
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        let imageAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferMetalCompatibilityKey: true
        ]
        var sess: VTDecompressionSession?
        let st = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fd,
                                              decoderSpecification: spec as CFDictionary,
                                              imageBufferAttributes: imageAttrs as CFDictionary,
                                              outputCallback: nil, decompressionSessionOut: &sess)
        guard st == noErr, let s = sess else {
            onError?(0, "VTDecompressionSessionCreate failed \(st)")
            return false
        }
        VTSessionSetProperty(s, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        session = s
        return true
    }

    /// Submit one complete Annex B access unit. Returns true when it was
    /// submitted to the decoder.
    @discardableResult
    func decode(annexB: Data, frameID: UInt32, ptsUs: UInt64, isIDR: Bool) -> Bool {
        let nals = VideoDecoder.splitAnnexB(annexB)
        if nals.isEmpty { return false }
        var payloadNals: [Data] = []
        var sawParamChange = false
        for nal in nals {
            let t = nalType(nal)
            if isParamSet(t) {
                if paramSets[t] != nal {
                    paramSets[t] = nal
                    formatDirty = true
                    sawParamChange = true
                }
            } else {
                // Skip AUD (HEVC 35 / H.264 9) and filler data.
                if codecType == kCMVideoCodecType_HEVC && (t == 35 || t == 38) { continue }
                if codecType == kCMVideoCodecType_H264 && t == 9 { continue }
                payloadNals.append(nal)
            }
        }
        if waitingForIDR {
            if !isIDR { return false }
            waitingForIDR = false
            invalidate()
        }
        if isIDR && sawParamChange { formatDirty = true }
        guard !payloadNals.isEmpty else { return false }
        guard createSessionIfNeeded(), let session = session else { return false }

        // Build AVCC block buffer in one contiguous allocation.
        var total = 0
        for nal in payloadNals { total += 4 + nal.count }
        var avcc = [UInt8](repeating: 0, count: total)
        var off = 0
        for nal in payloadNals {
            let n = nal.count
            avcc[off] = UInt8((n >> 24) & 0xFF)
            avcc[off + 1] = UInt8((n >> 16) & 0xFF)
            avcc[off + 2] = UInt8((n >> 8) & 0xFF)
            avcc[off + 3] = UInt8(n & 0xFF)
            avcc.replaceSubrange((off + 4)..<(off + 4 + n), with: nal)
            off += 4 + n
        }
        var bb: CMBlockBuffer?
        var st = CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
                                                    blockLength: total, blockAllocator: kCFAllocatorDefault,
                                                    customBlockSource: nil, offsetToData: 0, dataLength: total,
                                                    flags: 0, blockBufferOut: &bb)
        guard st == noErr, let blockBuffer = bb else {
            onError?(frameID, "CMBlockBufferCreate failed \(st)")
            return false
        }
        st = avcc.withUnsafeBytes { raw in
            CMBlockBufferReplaceDataBytes(with: raw.baseAddress!, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: total)
        }
        guard st == noErr else {
            onError?(frameID, "CMBlockBufferReplace failed \(st)")
            return false
        }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
                                        decodeTimeStamp: .invalid)
        var sampleSize = total
        var sb: CMSampleBuffer?
        st = withUnsafePointer(to: &timing) { tp in
            withUnsafePointer(to: &sampleSize) { sp in
                CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: blockBuffer, dataReady: true,
                                     makeDataReadyCallback: nil, refcon: nil, formatDescription: formatDesc,
                                     sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: tp,
                                     sampleSizeEntryCount: 1, sampleSizeArray: sp, sampleBufferOut: &sb)
            }
        }
        guard st == noErr, let sampleBuffer = sb else {
            onError?(frameID, "CMSampleBufferCreate failed \(st)")
            return false
        }
        let startNs = nowNs()
        var infoFlags = VTDecodeInfoFlags()
        let flags = VTDecodeFrameFlags(rawValue: 1 << 0) // _EnableAsynchronousDecompression
        st = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: flags, infoFlagsOut: &infoFlags) { [weak self] status, _, imageBuffer, _, _ in
            guard let self = self else { return }
            let ms = Double(nowNs() &- startNs) / 1_000_000.0
            if status != noErr || imageBuffer == nil {
                self.waitingForIDR = true
                self.onError?(frameID, "decode status \(status)")
                return
            }
            guard let img = imageBuffer else { return }
            let pb = img as CVPixelBuffer
            self.framesDecoded += 1
            self.onDecoded?(pb, frameID, ptsUs, ms, self.hardwareSupported)
        }
        let callMs = Double(nowNs() &- startNs) / 1_000_000.0
        if callMs > 8 {
            logLine("VT decode call blocked \(String(format: "%.1f", callMs)) ms for frame \(frameID)")
        }
        if st != noErr {
            onError?(frameID, "VTDecompressionSessionDecodeFrame failed \(st)")
            return false
        }
        return true
    }

    var isWaitingForIDR: Bool { waitingForIDR }
    var decodedCount: UInt64 { framesDecoded }
}

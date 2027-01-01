// VideoToolbox hardware encoder (HEVC Main / H.264 High) producing Annex B
// access units with inline parameter sets on every IDR frame.
import Foundation
import VideoToolbox
import CoreMedia
import CoreVideo

private let encoderOutputCallback: VTCompressionOutputCallback = { refcon, _, status, _, sampleBuffer in
    guard let refcon = refcon else { return }
    let enc = Unmanaged<VideoEncoder>.fromOpaque(refcon).takeUnretainedValue()
    enc.handleOutput(status: status, sampleBuffer: sampleBuffer)
}

final class VideoEncoder {
    struct Config {
        var codec: String // "hevc" | "h264"
        var width: Int
        var height: Int
        var bitrate: Int
        var maxQP: Int
        var fps: Int
    }

    let config: Config
    var onEncoded: ((Data, UInt64, Bool) -> Void)?
    var onError: ((String) -> Void)?

    private var session: VTCompressionSession?
    private let lock = NSLock()
    private var forceIDRFlag = false
    private var paramSets: [Data] = []
    private var didDumpIDR = false
    private var codecType: CMVideoCodecType
    private(set) var isHardware: Bool = false

    init(config: Config) {
        self.config = config
        self.codecType = config.codec == "h264" ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC
    }

    @discardableResult
    func setup() -> Bool {
        let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        var sess: VTCompressionSession?
        let st = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(config.width),
            height: Int32(config.height),
            codecType: codecType,
            encoderSpecification: spec as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: encoderOutputCallback,
            refcon: Unmanaged.passUnretained(self).toOpaque(),
            compressionSessionOut: &sess
        )
        guard st == noErr, let session = sess else {
            onError?("VTCompressionSessionCreate failed \(st)")
            return false
        }
        self.session = session
        func set(_ k: CFString, _ v: CFTypeRef) {
            let r = VTSessionSetProperty(session, key: k, value: v)
            if r != noErr { logLine("encoder warn set \(k) -> \(r)") }
        }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AverageBitRate, config.bitrate as CFNumber)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, config.fps as CFNumber)
        // IMPORTANT (macOS 27 / M3 AVE): do NOT set
        // kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration. With that key
        // set, the hardware encoder turns every frame into an IDR
        // (HEVCSyncSampleNALUnitType=20, NotSync absent) — measured 3420x2214
        // HEVC on real desktop content: encode lag P50 142 ms / ~49 fps /
        // 1.1 Gbps vs 13 ms / 60 fps / 142 Mbps with MaxKeyFrameInterval alone.
        // MaxKeyFrameInterval counts frames, so fps*2 gives a 2 s natural IDR
        // cadence at the configured frame rate; on-demand IDR still goes
        // through ForceKeyFrame.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, max(1, config.fps * 2) as CFNumber)
        set(kVTCompressionPropertyKey_MaxAllowedFrameQP, config.maxQP as CFNumber)
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        if codecType == kCMVideoCodecType_HEVC {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel)
        } else {
            set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel)
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        isHardware = true
        return true
    }

    func forceNextKeyFrame() {
        lock.lock()
        forceIDRFlag = true
        lock.unlock()
    }

    func encode(pixelBuffer: CVPixelBuffer, ptsUs: UInt64) -> OSStatus {
        // Hold `lock` across the encode call so invalidate() can never tear the
        // session down while VideoToolbox is using it.
        lock.lock()
        defer { lock.unlock() }
        guard let session = session else { return -1 }
        let force = forceIDRFlag
        forceIDRFlag = false
        var props: CFDictionary? = nil
        if force {
            props = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
        }
        let pts = CMTime(value: Int64(ptsUs), timescale: 1_000_000)
        var flags: VTEncodeInfoFlags = []
        return VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts,
                                               duration: .invalid, frameProperties: props, sourceFrameRefcon: nil,
                                               infoFlagsOut: &flags)
    }

    func invalidate() {
        lock.lock()
        let s = session
        session = nil
        lock.unlock()
        if let s = s {
            VTCompressionSessionCompleteFrames(s, untilPresentationTimeStamp: .invalid)
            VTCompressionSessionInvalidate(s)
        }
    }

    func handleOutput(status: OSStatus, sampleBuffer: CMSampleBuffer?) {
        guard status == noErr, let sb = sampleBuffer else {
            onError?("encode callback status \(status)")
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sb)
        let ptsUs = UInt64(max(0, pts.value))
        var isKey = true
        if let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [NSDictionary],
           let d = arr.first, let ns = d[kCMSampleAttachmentKey_NotSync] as? NSNumber {
            isKey = !ns.boolValue
        }
        guard let bb = CMSampleBufferGetDataBuffer(sb) else { return }
        let len = CMBlockBufferGetDataLength(bb)
        var data = Data(count: len)
        data.withUnsafeMutableBytes { ptr in
            _ = CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: len, destination: ptr.baseAddress!)
        }
        var annex = Data()
        let sc: [UInt8] = [0, 0, 0, 1]
        if isKey, let fd = CMSampleBufferGetFormatDescription(sb) {
            var ps: [Data] = []
            if codecType == kCMVideoCodecType_HEVC {
                var count = 0
                CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?; var sz = 0
                    if CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &sz, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = p {
                        ps.append(Data(bytes: p, count: sz))
                    }
                }
            } else {
                var count = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                for i in 0..<count {
                    var p: UnsafePointer<UInt8>?; var sz = 0
                    if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fd, parameterSetIndex: i, parameterSetPointerOut: &p, parameterSetSizeOut: &sz, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let p = p {
                        ps.append(Data(bytes: p, count: sz))
                    }
                }
            }
            paramSets = ps
            for p in ps { annex.append(contentsOf: sc); annex.append(p) }
        } else if isKey {
            for p in paramSets { annex.append(contentsOf: sc); annex.append(p) }
        }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            var off = 0
            let b = raw.bindMemory(to: UInt8.self)
            while off + 4 <= len {
                let n = (Int(b[off]) << 24) | (Int(b[off + 1]) << 16) | (Int(b[off + 2]) << 8) | Int(b[off + 3])
                off += 4
                if n <= 0 || off + n > len { break }
                annex.append(contentsOf: sc)
                annex.append(contentsOf: b[off..<(off + n)])
                off += n
            }
        }
        if isKey, !didDumpIDR {
            didDumpIDR = true
            let dbgPath = ProcessInfo.processInfo.environment["LANCAST_DEBUG_IDR"]
            if let p = dbgPath {
                try? annex.write(to: URL(fileURLWithPath: p))
            }
            let ns = VideoEncoderNalDebug.list(annex, hevc: codecType == kCMVideoCodecType_HEVC)
            logLine("IDR paramSets count=\(paramSets.count) annexBytes=\(annex.count) nals=\(ns)")
        }
        onEncoded?(annex, ptsUs, isKey)
    }
}

enum VideoEncoderNalDebug {
    static func list(_ d: Data, hevc: Bool) -> [String] {
        let b = [UInt8](d)
        var out: [String] = []
        var i = 0
        while i + 4 < b.count {
            var sc = 0
            if b[i] == 0 && b[i+1] == 0 && b[i+2] == 1 { sc = 3 }
            else if i + 5 < b.count && b[i] == 0 && b[i+1] == 0 && b[i+2] == 0 && b[i+3] == 1 { sc = 4 }
            if sc == 0 { i += 1; continue }
            let start = i + sc
            var end = b.count
            var j = start
            while j + 3 < b.count {
                if b[j] == 0 && b[j+1] == 0 && (b[j+2] == 1 || (b[j+2] == 0 && j + 4 < b.count && b[j+3] == 1)) { end = j; break }
                j += 1
            }
            if end > start {
                let t = hevc ? Int((b[start] >> 1) & 0x3F) : Int(b[start] & 0x1F)
                out.append("\(t):\(end - start)")
            }
            i = end
        }
        return out
    }
}

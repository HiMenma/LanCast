import Foundation

@inline(__always) func nowUs() -> UInt64 { UInt64(Date().timeIntervalSince1970 * 1_000_000.0) }
@inline(__always) func nowNs() -> UInt64 { DispatchTime.now().uptimeNanoseconds }
@inline(__always) func nowMs() -> Double { Date().timeIntervalSince1970 * 1000.0 }

func logLine(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] \(msg)\n"
    if let data = line.data(using: .utf8) {
        FileHandle.standardError.write(data)
    }
}

enum ArgParser {
    static func value(_ args: [String], _ key: String) -> String? {
        if let i = args.firstIndex(of: key), i + 1 < args.count { return args[i + 1] }
        return nil
    }
    static func has(_ args: [String], _ key: String) -> Bool {
        args.contains(key)
    }
}

let machTimebaseNumer: UInt64 = {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return UInt64(tb.numer)
}()
let machTimebaseDenom: UInt64 = {
    var tb = mach_timebase_info_data_t(); mach_timebase_info(&tb); return UInt64(tb.denom)
}()

internal import CQuickScreenCore
import Foundation

public enum QualityFFI {
    public static func run(_ request: String, frames: Data = Data(), elapsed: UInt64 = 0) throws -> Data {
        var output = [CChar](repeating: 0, count: 8192)
        let count = output.count
        let status = frames.withUnsafeBytes { raw in
            qs_quality_run(request, raw.bindMemory(to: UInt8.self).baseAddress, raw.count,
                           elapsed, &output, count)
        }
        guard status == 0 else { throw CoreFFIError.status(status) }
        return Data(output.prefix(while: { $0 != 0 }).map(UInt8.init(bitPattern:)))
    }
}

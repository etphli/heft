import Darwin
import Foundation

struct VolumeReading: Codable, Sendable {
    let date: Date
    let total: Int64
    let free: Int64
    let important: Int64?
    let device: UInt64

    static func read(at path: String) throws -> Self {
        let values = try URL(fileURLWithPath: path).resourceValues(
            forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                      .volumeAvailableCapacityForImportantUsageKey]
        )
        guard let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacity,
              total > 0, free >= 0 else {
            throw OperationError("macOS did not report volume capacity.")
        }
        return .init(date: .now, total: Int64(total), free: Int64(free),
                     important: values.volumeAvailableCapacityForImportantUsage,
                     device: try PathIdentity.read(path).device)
    }
}

struct OperationError: LocalizedError, Sendable {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

func sizeLabel(_ bytes: UInt64) -> String {
    bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: Int64(clamping: bytes), countStyle: .file)
}

func totalBytes<S: Sequence>(_ values: S) -> UInt64 where S.Element == UInt64 {
    values.reduce(0) { current, next in
        let result = current.addingReportingOverflow(next)
        return result.overflow ? UInt64.max : result.partialValue
    }
}

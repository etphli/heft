import Foundation

enum TimeMachine {
    static func localSnapshots() async -> [String] {
        await withCheckedContinuation { continuation in
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tmutil")
            process.arguments = ["listlocalsnapshots", "/"]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { terminated in
                guard terminated.terminationStatus == 0 else {
                    continuation.resume(returning: [])
                    return
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                continuation.resume(returning: snapshotDates(in: String(decoding: data, as: UTF8.self)))
            }
            do {
                try process.run()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { process.terminate() }
                }
            } catch {
                continuation.resume(returning: [])
            }
        }
    }

    static func snapshotDates(in output: String) -> [String] {
        let prefix = "com.apple.TimeMachine."
        let suffix = ".local"
        return output.split(whereSeparator: \.isNewline).compactMap { line in
            guard line.hasPrefix(prefix), line.hasSuffix(suffix) else { return nil }
            return String(line.dropFirst(prefix.count).dropLast(suffix.count))
        }.sorted(by: >)
    }
}

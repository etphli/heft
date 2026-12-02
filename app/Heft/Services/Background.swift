import Foundation
import CoreServices
import IOKit.ps
import UserNotifications

struct LowSpaceGate: Codable {
    private(set) var lastNotification: Date?
    private var notifiedDuringCrossing = false

    mutating func permits(_ volume: VolumeReading, gigabytes: Int, percent: Int, now: Date) -> Bool {
        let bytes = Int64(gigabytes) * 1_000_000_000
        let fraction = Double(volume.free) / Double(volume.total)
        guard volume.free < bytes || fraction < Double(percent) / 100 else {
            notifiedDuringCrossing = false
            return false
        }
        return !notifiedDuringCrossing && (lastNotification.map { now.timeIntervalSince($0) >= 6 * 3600 } ?? true)
    }

    mutating func recordDelivery(at date: Date) {
        lastNotification = date
        notifiedDuringCrossing = true
    }
}

@MainActor
final class LowSpaceNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let identifier = "heft-low-space"
    static let category = "heft-low-space-actions"
    nonisolated static let pathKey = "recommendationPath"
    private let open: @MainActor @Sendable (String?) -> Void

    init(open: @escaping @MainActor @Sendable (String?) -> Void) {
        self.open = open
        super.init()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let action = UNNotificationAction(identifier: "heft-open-cleanup", title: "Open Cleanup", options: .foreground)
        let category = UNNotificationCategory(identifier: Self.category, actions: [action], intentIdentifiers: [])
        center.setNotificationCategories([category])
    }

    func requestPermission() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
    }

    func post(volume: VolumeReading, path: String?) async throws {
        try await UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: Self.identifier, content: Self.content(volume: volume, path: path), trigger: nil)
        )
    }

    static func content(volume: VolumeReading, path: String?) -> UNNotificationContent {
        let notification = UNMutableNotificationContent()
        notification.title = "Disk space is low"
        notification.body = "Free now: " + sizeLabel(UInt64(clamping: volume.free))
        notification.categoryIdentifier = Self.category
        if let path {
            notification.body += ". Top suggestion: " + URL(fileURLWithPath: path).lastPathComponent
            notification.userInfo = [Self.pathKey: path]
        }
        return notification
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier != UNNotificationDismissActionIdentifier else { return }
        let path = response.notification.request.content.userInfo[Self.pathKey] as? String
        await open(path)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }
}

final class DirectoryWatcher {
    private let stream: FSEventStreamRef
    private let queue = DispatchQueue(label: "heft.directory-watcher", qos: .utility)

    init(roots: [String], onChange: @escaping @Sendable ([String]) -> Void) throws {
        var context = FSEventStreamContext(
            version: 0,
            info: nil,
            retain: { pointer in
                guard let pointer else { return nil }
                _ = Unmanaged<Handler>.fromOpaque(pointer).retain()
                return pointer
            },
            release: { pointer in
                guard let pointer else { return }
                Unmanaged<Handler>.fromOpaque(pointer).release()
            },
            copyDescription: nil
        )
        let handler = Handler(onChange)
        context.info = Unmanaged.passUnretained(handler).toOpaque()
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot)
        let source = withExtendedLifetime(handler) {
            FSEventStreamCreate(nil, { _, context, count, eventPaths, _, _ in
                guard let context, count > 0 else { return }
                let handler = Unmanaged<Handler>.fromOpaque(context).takeUnretainedValue()
                let paths = eventPaths.assumingMemoryBound(to: UnsafePointer<CChar>?.self)
                handler.onChange((0..<count).compactMap { index in paths[index].map { String(cString: $0) } })
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1, flags)
        }
        guard let source else { throw OperationError("Could not watch the scanned folders.") }
        FSEventStreamSetDispatchQueue(source, queue)
        guard FSEventStreamStart(source) else {
            FSEventStreamInvalidate(source)
            FSEventStreamRelease(source)
            throw OperationError("Could not start watching the scanned folders.")
        }
        stream = source
    }

    deinit {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }

    private final class Handler {
        let onChange: @Sendable ([String]) -> Void
        init(_ onChange: @escaping @Sendable ([String]) -> Void) { self.onChange = onChange }
    }
}

enum BackgroundPower {
    static var canRefresh: Bool {
        guard !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              (IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?) == kIOPSBatteryPowerValue,
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return true }
        return !sources.contains { source in
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  let current = description[kIOPSCurrentCapacityKey] as? Double,
                  let maximum = description[kIOPSMaxCapacityKey] as? Double, maximum > 0 else { return false }
            return current / maximum <= 0.2
        }
    }
}

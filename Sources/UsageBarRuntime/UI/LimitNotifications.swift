import AppKit
import Foundation
import UserNotifications

/// What macOS allows for Quota Finch's notifications. Only `allowed` lets the reset notification tell.
public enum LimitNotificationPermission: Equatable, Sendable {
    /// `.authorized` or `.provisional`. `.ephemeral` is unavailable on macOS (`UNNotificationSettings.h:26`).
    case allowed
    /// `.denied`: turned off for Quota Finch in System Settings.
    case refused
    /// `.notDetermined`: macOS has not asked yet.
    case notAnswered
    /// A status this build does not know, with its raw value for the log.
    case unknown(Int)

    var logText: String {
        switch self {
        case .allowed: return "allowed"
        case .refused: return "refused"
        case .notAnswered: return "not answered"
        case .unknown(let raw): return "unknown \(raw)"
        }
    }
}

/// The seam between the reset notification and macOS (plan `docs/superpowers/plans/2026-12-12-reset-notification.md`,
/// "The build" step 5). Each completion runs on the main actor. Tests and the render probe pass no poster, so they
/// never touch `UNUserNotificationCenter`, which needs a bundled app.
@MainActor
public protocol LimitNotificationPosting: AnyObject {
    func requestPermission(_ done: @escaping @MainActor @Sendable (Result<Bool, any Error>) -> Void)
    func readPermission(_ done: @escaping @MainActor @Sendable (LimitNotificationPermission) -> Void)
    /// `done` gets nil when macOS accepted the request. That is scheduling, not proof of delivery.
    func schedule(identifier: String, title: String, body: String, _ done: @escaping @MainActor @Sendable ((any Error)?) -> Void)
    /// Opens Quota Finch's page in System Settings → Notifications. False when macOS did not open it.
    func openSettings() -> Bool
}

/// The app's poster. It is the notification centre's delegate, so a notification that arrives while the popover is
/// open still shows as a banner. Create it before `NSApplication.run()`: the centre holds its delegate weakly, so the
/// status item keeps this object for the app's life.
@MainActor
public final class SystemLimitNotifications: NSObject, LimitNotificationPosting, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter

    public override init() {
        center = UNUserNotificationCenter.current()
        super.init()
        center.delegate = self
    }

    public func requestPermission(_ done: @escaping @MainActor @Sendable (Result<Bool, any Error>) -> Void) {
        center.requestAuthorization(options: [.alert]) { granted, error in
            let result: Result<Bool, any Error> = error.map { .failure($0) } ?? .success(granted)
            Task { @MainActor in done(result) }
        }
    }

    public func readPermission(_ done: @escaping @MainActor @Sendable (LimitNotificationPermission) -> Void) {
        center.getNotificationSettings { settings in
            let permission = Self.permission(settings.authorizationStatus)
            Task { @MainActor in done(permission) }
        }
    }

    public func schedule(
        identifier: String,
        title: String,
        body: String,
        _ done: @escaping @MainActor @Sendable ((any Error)?) -> Void
    ) {
        // The permission is read again here, because `add` reports no error while notifications are off: Task 0 on
        // macOS 27.2.1 (`scratch/reset-notification-2026-12-12/probe/TASK0.md`, run 2). Off, the request is not added,
        // and the caller gets the "not allowed" error, which releases the cycle's record (Codex stage review S1).
        center.getNotificationSettings { settings in
            let center = UNUserNotificationCenter.current()
            guard Self.permission(settings.authorizationStatus) == .allowed else {
                let error = NSError(domain: UNErrorDomain, code: UNError.Code.notificationsNotAllowed.rawValue)
                Task { @MainActor in done(error) }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            // No sound: a banner only (Mark's default 4, 12 Dec 2026).
            center.add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil)) { error in
                Task { @MainActor in done(error) }
            }
        }
    }

    /// The one workspace call this file makes. `ForbiddenOperationTests` allows `NSWorkspace` here and nowhere else in the
    /// UI, because this object is built by the composition root, `main.swift` (the worker's suite, 12 Dec 2026: the
    /// call first sat in `CoordinatorStatusItem`, and that test failed).
    public func openSettings() -> Bool {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!)
    }

    /// macOS refused the request because Quota Finch may not post notifications.
    nonisolated static func isNotAllowed(_ error: any Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == UNErrorDomain && nsError.code == UNError.Code.notificationsNotAllowed.rawValue
    }

    nonisolated static func permission(_ status: UNAuthorizationStatus) -> LimitNotificationPermission {
        switch status {
        case .authorized, .provisional: return .allowed
        case .denied: return .refused
        case .notDetermined: return .notAnswered
        @unknown default: return .unknown(status.rawValue)
        }
    }

    public nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list])
    }
}

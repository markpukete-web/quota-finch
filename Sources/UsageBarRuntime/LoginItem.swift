import Foundation
import ServiceManagement

/// SMAppService.Status in this app's own words, so no other file needs ServiceManagement.
public enum LoginItemStatus: Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case unknown(Int)
}

/// The login item's operations as closures, so tests and the render probe use fakes. Only `main.swift` may use
/// the live value: registering from a test would register the test runner.
public struct LoginItemControl: Sendable {
    public var status: @Sendable () -> LoginItemStatus
    public var register: @Sendable () throws -> Void
    public var unregister: @Sendable () throws -> Void
    public var openSystemSettings: @Sendable () -> Void

    public init(
        status: @escaping @Sendable () -> LoginItemStatus,
        register: @escaping @Sendable () throws -> Void,
        unregister: @escaping @Sendable () throws -> Void,
        openSystemSettings: @escaping @Sendable () -> Void
    ) {
        self.status = status
        self.register = register
        self.unregister = unregister
        self.openSystemSettings = openSystemSettings
    }

    public static let mainApp = LoginItemControl(
        status: { LoginItemStatus(SMAppService.mainApp.status) },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() },
        openSystemSettings: { SMAppService.openSystemSettingsLoginItems() }
    )
}

extension LoginItemStatus {
    init(_ status: SMAppService.Status) {
        switch status {
        case .notRegistered:
            self = .notRegistered
        case .enabled:
            self = .enabled
        case .requiresApproval:
            self = .requiresApproval
        case .notFound:
            self = .notFound
        @unknown default:
            self = .unknown(status.rawValue)
        }
    }

    var logName: String {
        switch self {
        case .enabled:
            return "enabled"
        case .requiresApproval:
            return "requires-approval"
        case .notRegistered:
            return "not-registered"
        case .notFound:
            return "not-found"
        case .unknown(let n):
            return "unknown(\(n))"
        }
    }
}

enum LoginItemError {
    static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
    }

    static func failureLine(action: String, detail: String) -> String {
        if let sanitized = RuntimeLogSink.sanitizeLogDetail(detail) {
            return "login-item action=\(action) outcome=failed detail=\"\(sanitized)\""
        } else {
            return "login-item action=\(action) outcome=failed"
        }
    }
}

public enum LoginItemFirstLaunch {
    static let offeredKey = "loginItemOffered"

    /// Registers the main app as a login item on first launch.
    /// It acts once so a removal in System Settings sticks (CodexBar reconciles at every launch and would re-add it).
    /// An unknown status leaves the key unset so a later launch can act.
    @discardableResult
    public static func registerOnce(
        control: LoginItemControl,
        defaults: UserDefaults,
        diagnostics: any RuntimeDiagnostics
    ) -> String? {
        guard defaults.object(forKey: offeredKey) == nil else {
            return nil
        }

        let initialStatus = control.status()
        switch initialStatus {
        case .enabled:
            defaults.set(true, forKey: offeredKey)
            diagnostics.logInfo("login-item action=first-launch outcome=already-enabled")
            return nil

        case .requiresApproval:
            defaults.set(true, forKey: offeredKey)
            diagnostics.logInfo("login-item action=first-launch outcome=requires-approval")
            return nil

        case .notRegistered, .notFound:
            do {
                try control.register()
                defaults.set(true, forKey: offeredKey)
                let statusAfter = control.status()
                diagnostics.logInfo("login-item action=first-launch outcome=registered status=\(statusAfter.logName)")
                return nil
            } catch {
                let description = LoginItemError.describe(error)
                diagnostics.logInfo(LoginItemError.failureLine(action: "first-launch", detail: description))
                return description
            }

        case .unknown(let n):
            diagnostics.logInfo("login-item action=first-launch outcome=unknown-status raw=\(n)")
            return nil
        }
    }
}

public struct LoginItemCommandOutput: Equatable, Sendable {
    public let message: String
    public let exitCode: Int32

    public init(message: String, exitCode: Int32) {
        self.message = message
        self.exitCode = exitCode
    }
}

extension LoginItemControl {
    /// Unregisters the login item before uninstall deletes the app bundle.
    /// SMAppService.h:15-17 defines notRegistered as confirmed absence; notFound is an error (SMAppService.h:27-28).
    public func unregisterForUninstall() -> LoginItemCommandOutput {
        let currentStatus = status()
        switch currentStatus {
        case .notRegistered:
            return LoginItemCommandOutput(
                message: "quota-finch: not registered as a login item",
                exitCode: 0
            )
        case .enabled, .requiresApproval, .notFound, .unknown:
            do {
                try unregister()
                return LoginItemCommandOutput(
                    message: "quota-finch: removed the login item (it was \(currentStatus.logName))",
                    exitCode: 0
                )
            } catch {
                let detail = LoginItemError.describe(error)
                return LoginItemCommandOutput(
                    message: "quota-finch: could not remove the login item (it was \(currentStatus.logName)): \(detail)",
                    exitCode: 1
                )
            }
        }
    }
}


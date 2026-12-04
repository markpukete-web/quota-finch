import AppKit
import Foundation

public final class UsageBarAppDelegate: NSObject, NSApplicationDelegate {
    private let supervisor: AgyChildSupervisor

    public init(supervisor: AgyChildSupervisor) {
        self.supervisor = supervisor
        super.init()
    }

    public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await self.supervisor.shutdown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

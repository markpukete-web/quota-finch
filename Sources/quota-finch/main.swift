import AppKit
import UsageBarRuntime

switch RuntimeLaunch.decide(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment) {
case .refuse(let message, let code):
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)

case .unregisterLoginItem:
    // uninstall.sh runs this before it deletes the bundle: a deleted app's registration stays enabled (probe row 8).
    // It returns before the graph is built, so no provider is read.
    let output = LoginItemControl.mainApp.unregisterForUninstall()
    let stream = output.exitCode == 0 ? FileHandle.standardOutput : FileHandle.standardError
    stream.write(Data((output.message + "\n").utf8))
    exit(output.exitCode)

case .runApp:
    RuntimeLaunch.registerLaunchDefaults(into: .standard)
    MainActor.assumeIsolated {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        let graph = try! ProductionGraph.live()
        let firstLaunchError = LoginItemFirstLaunch.registerOnce(control: .mainApp, defaults: .standard, diagnostics: graph.diagnostics)
        let statusItem = CoordinatorStatusItem(
            coordinator: graph.coordinator,
            registry: graph.registry,
            systemSleepState: graph.systemSleepState,
            userDefaults: .standard,
            claudeDesktopSetup: ClaudeDesktopSetup(),
            historyReader: graph.historyReader,
            loginItem: .mainApp,
            diagnostics: graph.diagnostics,
            // Made before `application.run()`, so it is the notification centre's delegate from the start.
            limitNotifications: SystemLimitNotifications(),
            loginItemFirstLaunchError: firstLaunchError,
            providerSwitched: { [graph] provider, on in await graph.providerSwitched(provider, on: on) },
            switchLog: graph.switchLog,
            switchReader: graph.switchReader,
            tokenLedger: graph.tokenLedger
        )
        // The first read of Mark's logs takes about 31 s (CHECKPOINT-TIMING.md), so it starts now, in the
        // background, and the Tokens view later reads only the files that changed.
        if let ledger = graph.tokenLedger {
            Task.detached(priority: .utility) { _ = await ledger.read(calendar: .current) }
        }
        let delegate = UsageBarAppDelegate(supervisor: graph.agySupervisor)
        application.delegate = delegate
        withExtendedLifetime((statusItem, delegate)) {
            application.run()
        }
    }
}

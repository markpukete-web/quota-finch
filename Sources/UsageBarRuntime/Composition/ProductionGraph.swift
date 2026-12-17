import Foundation
import UsageBarDomain
import UsageBarProviders

public enum AntigravityComposition: Sendable {
    case disabled
    case custom(sources: [any AntigravitySource], supervisor: AgyChildSupervisor)
    case components(
        resolver: AgyBinaryResolver,
        launcher: any AgyProcessLaunching,
        ownershipStore: any AgyChildOwnershipStoring,
        discoveryFileReader: AntigravityDiscoveryFileReader,
        supervisor: AgyChildSupervisor? = nil,
        sources: [any AntigravitySource]? = nil
    )
}

private struct DisabledProcessLauncher: AgyProcessLaunching {
    func launch(
        request: AgyLaunchRequest,
        resolver: AgyBinaryResolver,
        processEnumerator: any ProcessEnumerator
    ) throws -> AgyLaunchedChild {
        throw ReadFailure.unavailable(.providerNotRunning)
    }
}

public final class ProductionGraph: Sendable {
    public let coordinator: UsageCoordinator
    public let registry: ProviderRegistry
    public let clock: any WallClock
    public let agySupervisor: AgyChildSupervisor
    public let systemSleepState: SystemSleepState?
    public let historyReader: (any UsageHistoryReading)?
    /// Reads `~/.claude`, `~/.codex` and `~/.gemini` for the Tokens view. Built only by `live()`, so a test graph never
    /// reads the real home folder.
    public let tokenLedger: TokenLedger?
    public let diagnostics: any RuntimeDiagnostics
    /// `provider-switches.jsonl`, the off and on transitions slice 2 of v1.3 Settings draws in History.
    public let switchLog: any ProviderSwitchRecording
    /// The same file as `switchLog`, read by History (v1.3 slice 2).
    public let switchReader: any ProviderSwitchReading

    /// The data folder under Application Support: the bundle id, and the LaunchAgent label, so each install has
    /// one name. install.sh moves the pre-rename folder, dev.markma.claude-usage-bar, here once.
    public static let dataDirectoryName = "dev.markma.quota-finch"

    /// The folder used when no storage directory is injected. Tests read its path; they never construct the graph
    /// without a storage directory, which would write here (see `live`).
    static func defaultDataDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(dataDirectoryName)
    }

    /// The sole production composition entry point.
    ///
    /// Constructs live system components (DarwinProcessEnumerator, AgyProcessLauncher,
    /// AgyChildOwnershipStore, AgyBinaryResolver) and assembles the production graph. The init builds both
    /// Antigravity loopback clients, so their schemes have one source that tests reach. Tests must NEVER invoke
    /// this entry point; tests must supply explicit Antigravity composition with no live defaults.
    public static func live(
        storageDirectory: URL? = nil,
        logDirectory: URL? = nil,
        credentialSource: (any ReadOnlyCredentialSource)? = nil,
        transport: (any ClaudeUsageTransport)? = nil,
        codexCredentialSource: (any CodexCredentialSource)? = nil,
        codexTransport: (any CodexUsageTransport)? = nil,
        wallClock: (any WallClock)? = nil,
        sleeper: (any Sleeper)? = nil,
        diagnostics: (any RuntimeDiagnostics)? = nil,
        userDefaults: UserDefaults = .standard
    ) throws -> ProductionGraph {
        let clock = wallClock ?? SystemWallClock()

        let baseAppSupport = storageDirectory ?? Self.defaultDataDirectory()

        let stateDir = baseAppSupport.appendingPathComponent("state")

        let actualDiagnostics: any RuntimeDiagnostics
        if let diagnostics {
            actualDiagnostics = diagnostics
        } else {
            let logDir = logDirectory ?? baseAppSupport
            let logURL = logDir.appendingPathComponent("agent.log")
            actualDiagnostics = RuntimeLogSink(logFileURL: logURL, clock: clock)
        }

        let claudeSource = ClaudeSourceSetting.resolve(userDefaults, diagnostics: actualDiagnostics)

        let procEnum = DarwinProcessEnumerator()
        let launcher = AgyProcessLauncher()
        let ownershipStore = AgyChildOwnershipStore(directory: stateDir)
        let resolver = AgyBinaryResolver()
        let sleepState = SystemSleepState()
        let historyDir = baseAppSupport.appendingPathComponent("history")
        let sampleLog = FileUsageSampleLog(directory: historyDir)
        let historyReader = FileUsageHistoryReader(directory: historyDir)

        // The width depends on an allocator setting that only a launch through LaunchServices carries (build.sh), so the
        // log says which one this launch got.
        let tokenFileWidth = TokenLedger.fileWidth(environment: ProcessInfo.processInfo.environment)
        actualDiagnostics.logInfo(tokenFileWidth > 1
            ? "tokens: reading \(tokenFileWidth) files at once"
            : "tokens: MallocLargeCache is not 0 in this launch, so reading one file at a time")

        return try ProductionGraph(
            userDefaults: userDefaults,
            storageDirectory: storageDirectory,
            logDirectory: logDirectory,
            credentialSource: credentialSource,
            transport: transport,
            claudeSource: claudeSource,
            codexCredentialSource: codexCredentialSource,
            codexTransport: codexTransport,
            antigravityProcessEnumerator: procEnum,
            antigravityPortEnumerator: nil,
            agyComposition: .components(
                resolver: resolver,
                launcher: launcher,
                ownershipStore: ownershipStore,
                discoveryFileReader: AntigravityDiscoveryFileReader()
            ),
            systemSleepState: sleepState,
            sampleLog: sampleLog,
            historyReader: historyReader,
            tokenLedger: TokenLedger(home: FileManager.default.homeDirectoryForCurrentUser, diagnostics: actualDiagnostics,
                                     fileWidth: tokenFileWidth),
            wallClock: clock,
            sleeper: sleeper,
            diagnostics: actualDiagnostics
        )
    }

    /// General initializer requiring explicit Antigravity composition with NO live defaults.
    ///
    /// Tests that omit Antigravity composition fail at compile-time rather than falling through
    /// to the machine's live `agy` CLI binary or launcher, upholding the billable-session invariant.
    /// `userDefaults` carries the provider selection. Nil means every provider on, with no cutoffs.
    public init(
        userDefaults: UserDefaults? = nil,
        storageDirectory: URL? = nil,
        logDirectory: URL? = nil,
        credentialSource: (any ReadOnlyCredentialSource)? = nil,
        transport: (any ClaudeUsageTransport)? = nil,
        claudeSource: ClaudeSource = .cli,
        claudeDesktopCollector: (any ClaudeDesktopCollecting)? = nil,
        codexCredentialSource: (any CodexCredentialSource)? = nil,
        codexTransport: (any CodexUsageTransport)? = nil,
        antigravityProcessEnumerator: (any ProcessEnumerator)? = nil,
        antigravityPortEnumerator: (any ListeningPortEnumerator)? = nil,
        antigravityLoopbackClient: (any AntigravityLoopbackClient)? = nil,
        agyChildLoopbackClient: (any AntigravityLoopbackClient)? = nil,
        agyComposition: AntigravityComposition,
        systemSleepState: SystemSleepState? = nil,
        stateStore: (any ProviderStateStore)? = nil,
        snapshotCache: (any ProviderSnapshotStore)? = nil,
        sampleLog: any UsageSampleLog,
        historyReader: (any UsageHistoryReading)? = nil,
        tokenLedger: TokenLedger? = nil,
        wallClock: (any WallClock)? = nil,
        sleeper: (any Sleeper)? = nil,
        diagnostics: (any RuntimeDiagnostics)? = nil
    ) throws {
        self.systemSleepState = systemSleepState
        self.tokenLedger = tokenLedger
        self.historyReader = historyReader
        let clock = wallClock ?? SystemWallClock()
        self.clock = clock

        let baseAppSupport = storageDirectory ?? Self.defaultDataDirectory()
        let switchLog = FileProviderSwitchLog(directory: baseAppSupport)
        self.switchLog = switchLog
        self.switchReader = switchLog

        let stateDir = baseAppSupport.appendingPathComponent("state")
        let cacheDir = baseAppSupport.appendingPathComponent("cache")

        let actualStateStore = try stateStore ?? FileProviderStateStore(directory: stateDir)
        let actualSnapshotCache = try snapshotCache ?? FileSnapshotCache(directory: cacheDir)

        let actualDiagnostics: any RuntimeDiagnostics
        if let diagnostics {
            actualDiagnostics = diagnostics
        } else {
            let logDir = logDirectory ?? baseAppSupport
            let logURL = logDir.appendingPathComponent("agent.log")
            actualDiagnostics = RuntimeLogSink(logFileURL: logURL, clock: clock)
        }
        self.diagnostics = actualDiagnostics

        let claudeReader: any UsageReader
        switch claudeSource {
        case .cli:
            let cliFallback = SecurityCLICredentialSource(clock: clock)
            let credSource = credentialSource ?? KeychainReadOnlyCredentialSource(fallbackSource: cliFallback)
            let clientTransport = transport ?? ClaudeUsageHTTPClient(clock: clock)
            claudeReader = ClaudeUsageReader(credentialSource: credSource, transport: clientTransport, clock: clock)
        case .desktop:
            // Each source's defaults stay inside its own branch so the graph never instantiates the
            // unselected source's credential or helper machinery. An injected argument for the other
            // source already exists before entry and is simply unused (Codex 3a review, check 1).
            claudeReader = ClaudeDesktopUsageReader(collector: claudeDesktopCollector ?? ClaudeDesktopCollector())
        }

        let procEnum = antigravityProcessEnumerator ?? DarwinProcessEnumerator()
        let portEnum: any ListeningPortEnumerator
        if let antigravityPortEnumerator {
            portEnum = antigravityPortEnumerator
        } else {
            portEnum = DarwinListeningPortEnumerator(processEnumerator: procEnum, observer: { process, outcome in
                switch outcome {
                case .completedWithNoListeningSockets:
                    // The pid and name are on the line because three of these lines on 6 Oct 2026 were read as
                    // Antigravity.app's server missing. The likeliest cause was a new agy not yet listening, and
                    // the line could not tell. Basename only, so the home directory stays out of agent.log.
                    let name = URL(fileURLWithPath: process.executablePath).lastPathComponent
                    actualDiagnostics.logInfo(
                        "Antigravity process inspection: completed scan with zero listening sockets for pid \(process.pid) (\(name))"
                    )
                case .ignoredListeners(let found, let ignored):
                    let name = URL(fileURLWithPath: process.executablePath).lastPathComponent
                    actualDiagnostics.logInfo(
                        "Antigravity process inspection: \(found) listener(s) on 127.0.0.1, \(ignored) ignored on other addresses, for pid \(process.pid) (\(name))"
                    )
                case .foundPorts:
                    break
                }
            })
        }

        let actualSleeper = sleeper ?? SystemSleeper()
        // The editor's servers (Antigravity.app and the `--hub` server) speak HTTPS.
        let editorLoopback = antigravityLoopbackClient ?? AntigravityLoopbackHTTPClient(scheme: .https)
        // Quota Finch's own `agy` child speaks plain HTTP from 1.5.32 on, and its HTTP port answers on older versions
        // too. Its client has a parameter of its own. Before 17 Dec 2026 one injected client served both paths, so an
        // editor client would have reached the child and failed every read. `live()` passes neither client.
        // Plan 2026-12-17-agy-child-plain-http.md.
        let agyChildLoopback = agyChildLoopbackClient ?? AntigravityLoopbackHTTPClient(scheme: .http)

        let supervisor: AgyChildSupervisor
        let antigravityReader: AntigravityUsageReader

        switch agyComposition {
        case .disabled:
            let disabledResolver = AgyBinaryResolver(injectedExecutablePath: "/dev/null/disabled", searchPaths: [])
            let disabledStore = AgyChildOwnershipStore(directory: stateDir)
            supervisor = AgyChildSupervisor(
                resolver: disabledResolver,
                launcher: DisabledProcessLauncher(),
                ownershipStore: disabledStore,
                processEnumerator: procEnum,
                portEnumerator: portEnum,
                loopbackClient: agyChildLoopback,
                wallClock: clock,
                sleeper: actualSleeper,
                onCleanupFailure: { message in
                    // In the .disabled configuration, no Antigravity sources are read so the startup
                    // no-record audit is never triggered (onUnrecordedProcess is unreachable).
                    // However, a persisted ownership record from an earlier enabled run may exist in
                    // stateDir; if cleaning it up fails during shutdown(), the failure must be recorded.
                    actualDiagnostics.record(
                        .failure(.antigravity, reason: .cleanupFailed, detail: message)
                    )
                }
            )
            antigravityReader = AntigravityUsageReader(sources: [])

        case .custom(let sources, let sup):
            supervisor = sup
            antigravityReader = AntigravityUsageReader(sources: sources)

        case .components(let resolver, let launcher, let ownershipStore, let discoveryFileReader, let sup, let sources):
            let actualSupervisor = sup ?? AgyChildSupervisor(
                resolver: resolver,
                launcher: launcher,
                ownershipStore: ownershipStore,
                processEnumerator: procEnum,
                portEnumerator: portEnum,
                loopbackClient: agyChildLoopback,
                wallClock: clock,
                sleeper: actualSleeper,
                onCleanupFailure: { message in
                    actualDiagnostics.record(
                        .failure(.antigravity, reason: .cleanupFailed, detail: message)
                    )
                },
                onUnrecordedProcess: { message in
                    actualDiagnostics.record(
                        .failure(.antigravity, reason: .unrecordedProcessDetected, detail: message)
                    )
                },
                onPortDiagnostic: { summary in
                    actualDiagnostics.logInfo(summary)
                }
            )
            supervisor = actualSupervisor
            let loopbackSource = AntigravityLoopbackSource(
                processEnumerator: procEnum,
                portEnumerator: portEnum,
                loopbackClient: editorLoopback,
                discoveryFileReader: discoveryFileReader,
                sleeper: actualSleeper,
                wallClock: clock,
                onDiagnostic: { summary in
                    actualDiagnostics.logInfo(summary)
                }
            )
            let agyChildSource = AgyChildSource(supervisor: actualSupervisor)
            antigravityReader = AntigravityUsageReader(
                sources: sources ?? [loopbackSource, agyChildSource]
            )
        }

        self.agySupervisor = supervisor

        let actualCodexCredSource = codexCredentialSource ?? CodexAuthFileCredentialSource()
        let actualCodexTransport = codexTransport ?? CodexUsageHTTPClient(clock: clock)
        let codexReader = CodexUsageReader(
            credentialSource: actualCodexCredSource,
            transport: actualCodexTransport,
            clock: clock,
            onDiagnostic: { summary in
                actualDiagnostics.logInfo(summary)
            }
        )

        let registry = try ProviderRegistry(
            readers: [claudeReader, codexReader, antigravityReader],
            // Order set 21 September 2026 (Claude, Codex, Antigravity); also decides menu bar slot order and headline tie-break
            pinned: [.claude, .codex, .antigravity]
        )
        self.registry = registry

        // Resolved once, before the coordinator exists, so a pending On from the last run gets its cutoff
        // before any snapshot is restored. The status item then reads the updated map.
        let registered = CoordinatorStatusItem.orderedProviderIDs(for: registry)
        let initiallyOff = userDefaults.map { ProviderSelectionSetting.read($0, registered: registered).off } ?? []
        let snapshotsValidFrom = userDefaults.map {
            ProviderSelectionSetting.resolveLaunchCutoffs($0, registered: registered, now: clock.now)
        } ?? [:]
        // The status item's first refresh fires from inside its init, before main.swift could act. At launch
        // there is no warm child to end, so setting the flag is all `suspend()` would do.
        if initiallyOff.contains(.antigravity) {
            supervisor.beginSuspension()
        }

        self.coordinator = try UsageCoordinator(
            registry: registry,
            stateStore: actualStateStore,
            snapshotStore: actualSnapshotCache,
            sampleLog: sampleLog,
            wallClock: clock,
            sleeper: actualSleeper,
            diagnostics: actualDiagnostics,
            automaticReadsAllowed: systemSleepState.map { state in { state.automaticReadsAllowed } },
            initiallyOff: initiallyOff,
            snapshotsValidFrom: snapshotsValidFrom
        )
    }

    /// Passed to the status item as `providerSwitched`. Polarity: **on**. Only Antigravity owns a process.
    public func providerSwitched(_ provider: ProviderID, on: Bool) async {
        guard provider == .antigravity else { return }
        if on {
            agySupervisor.resume()
        } else {
            await agySupervisor.suspend()
        }
    }
}

import XCTest
import AppKit
import SwiftUI
import UsageBarDomain
import UsageBarProviders
@testable import UsageBarRuntime

final class RenderProbeTests: XCTestCase {

    /// The README and portfolio image must show three healthy providers with every pool folded, so all three cards
    /// fit and none carries a warning (probe-image plan, 23 Nov 2026).
    @MainActor
    func testShowcasePopoverShowsThreeHealthyProviders() {
        let (_, item) = RenderProbe.makeShowcasePopover()
        XCTAssertEqual(item.popoverProviders().map(\.provider), [.claude, .codex, .antigravity])
        XCTAssertEqual(CoordinatorStatusItem.capacitySummary(for: item.popoverProviders()), "3 available")
        XCTAssertTrue(item.expandedPools.isEmpty, "every pool must stay folded so all three cards fit")
    }

    @MainActor
    func testRenderProbeGeneratesAllExpectedScenarios() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("usage-bar-render-probe-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        RenderProbe.run(directory: tempDir.path)

        let iconFiles = [
            "icon_finch_template-dark-1x.png",
            "icon_finch_template-dark-2x.png",
            "icon_finch_template-light-1x.png",
            "icon_finch_template-light-2x.png"
        ] + ["low", "exhausted", "dimmed"].flatMap { state in
            ["dark", "light"].flatMap { appearance in
                ["1x", "2x"].map { "icon_attention_\(state)-\(appearance)-\($0).png" }
            }
        }
        let aboutFiles = [
            "about-dark.png",
            "about-light.png"
        ]
        let popoverBaseNames = [
            "popover_two_pools",
            "popover_no_live_snapshot",
            "popover_rate_limited",
            "popover_reading_expired",
            "popover_lapsed_session",
            "popover_idle_rolling",
            "popover_authorise_access",
            "popover_legacy_unknown",
            "popover_stale_diagnostic",
            "popover_antigravity_failed_after_read",
            "popover_claude_helper_missing",
            "popover_claude_helper_spawn_failed",
            "popover_claude_credential_unreadable",
            "popover_claude_access_denied",
            "popover_codex_multiple_pools",
            "popover_codex_credits",
            "popover_codex_credits_failed",
            "popover_codex_free_reset",
            "popover_claude_cloud_credit",
            "popover_claude_cloud_credit_locked",
            "popover_claude_free_reset",
            "popover_claude_purchased_credit",
            "popover_claude_cloud_credit_spent",
            "popover_three_providers_many_pools",
            "popover_three_providers_many_pools_top",
            "popover_three_providers_many_pools_bottom",
            "popover_showcase",
            "popover_resetting",
            "popover_resetting_week",
            "popover_resetting_side_only",
            "popover_claude_fable",
            "popover_antigravity_argon_folded",
            "popover_antigravity_argon_idle",
            "popover_antigravity_argon_idle_details",
            "popover_antigravity_argon_used",
            "popover_antigravity_chained_beside_rolling",
            "popover_antigravity_chained_beside_rolling_details",
            "popover_antigravity_all_unused",
            "popover_antigravity_untouched_3p",
            "popover_antigravity_untouched_3p_details",
            "popover_antigravity_free", "popover_antigravity_free_details",
            "popover_antigravity_free_untouched", "popover_antigravity_free_untouched_details",
            "popover_antigravity_free_unknown_reset", "popover_antigravity_both_weekly",
            "popover_antigravity_5h_blocked", "popover_antigravity_3p_5h_blocked",
            "popover_antigravity_weekly_unavailable",
            "popover_codex_unused_session", "popover_codex_unused_session_details", "popover_pace_tick_ends",
            "popover_pace_tick_over_warning_fills",
            "popover_showcase_high_contrast_light", "popover_showcase_high_contrast_dark",
            "popover_history_24h", "popover_history_7d", "popover_history_30d",
            "popover_history_30d_all_lines", "popover_history_recording_since",
            "popover_history_empty_provider", "popover_history_five_providers_top",
            "popover_history_five_providers_bottom", "popover_history_equal_times",
            "popover_history_unknown_provider", "popover_history_no_history",
            "popover_history_unreadable", "popover_history_partial", "popover_history_loading",
            "popover_history_off_stretch", "popover_history_off_whole_span",
            "popover_history_off_session_only_7d", "popover_history_off_partial_no_samples",
            "popover_history_switch_not_recorded",
            "popover_tokens", "popover_tokens_hover", "popover_tokens_loading", "popover_tokens_notes",
            "popover_tokens_no_logs", "popover_tokens_unreadable_folder", "popover_tokens_unwired",
            "field_notes_everyday", "field_notes_zero_one", "field_notes_hidden_exhaustion",
            "field_notes_low_and_exhausted",
            "field_notes_refreshing_values", "field_notes_refreshing_empty", "field_notes_retained_failure",
            "field_notes_partial_expiry", "field_notes_unsupported", "field_notes_long_remedy",
            "field_notes_header_gear", "field_notes_appearance_light", "field_notes_appearance_dark",
            "field_notes_details_open", "field_notes_all_off"
        ]
        let settingsBaseNames = [
            "settings_general",
            "settings_claude",
            "settings_claude_cloud_credit",
            "settings_claude_free_resets",
            "settings_claude_free_resets_unreadable",
            "settings_claude_purchased_credit",
            "settings_claude_purchased_credit_skipped",
            "settings_claude_pending",
            "settings_codex",
            "settings_codex_credits",
            "settings_codex_free_resets",
            "settings_antigravity",
            "settings_antigravity_failed_after_read",
            "settings_codex_off",
            "settings_reordered_antigravity_failed"
        ]
        let popoverFiles = popoverBaseNames.flatMap { ["\($0)-dark.png", "\($0)-light.png"] }
        let settingsFiles = settingsBaseNames.flatMap { ["\($0)-dark.png", "\($0)-light.png"] }
        let expectedFiles = iconFiles + aboutFiles + popoverFiles + settingsFiles

        XCTAssertEqual(expectedFiles.count, 240)
        for file in expectedFiles {
            let fileURL = tempDir.appendingPathComponent(file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Expected \(file) to exist")
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let size = attributes[.size] as? Int ?? 0
            XCTAssertGreaterThan(size, 100, "\(file) must be a non-empty image file")

            // Must be decodable as valid NSImage
            let image = NSImage(contentsOf: fileURL)
            XCTAssertNotNil(image, "\(file) must be a valid PNG image")
        }
        // Six scenarios from one helper. Two alike means one was registered with the wrong shape, or its Details did
        // not open. The untouched pair also proves the view shows Details on a card with no reset rows.
        let weeklyOnlyNames = ["free", "free_details", "free_untouched", "free_untouched_details", "free_unknown_reset", "both_weekly"]
        let weeklyOnlyImages = try weeklyOnlyNames.map {
            try Data(contentsOf: tempDir.appendingPathComponent("popover_antigravity_\($0)-light.png"))
        }
        XCTAssertEqual(Set(weeklyOnlyImages).count, weeklyOnlyNames.count, "each weekly-only render must differ")
        // The same check for the three withheld-limit scenarios, which also share one helper.
        let withheldNames = ["5h_blocked", "3p_5h_blocked", "weekly_unavailable"]
        let withheldImages = try withheldNames.map {
            try Data(contentsOf: tempDir.appendingPathComponent("popover_antigravity_\($0)-light.png"))
        }
        XCTAssertEqual(Set(withheldImages).count, withheldNames.count, "each withheld-limit render must differ")
        let removed = ["app_icon.png"] + ["16x16", "32x32", "128x128", "256x256", "512x512"].flatMap { ["icon_\($0).png", "icon_\($0)@2x.png"] }
        XCTAssertEqual(removed.count, 11)
        for file in removed {
            XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(file).path),
                           "\(file) was the code-drawn app icon, removed on 21 Nov 2026")
        }

        // Verify dark and light variants produce distinct image data
        let darkIcon = try Data(contentsOf: tempDir.appendingPathComponent("icon_finch_template-dark-1x.png"))
        let lightIcon = try Data(contentsOf: tempDir.appendingPathComponent("icon_finch_template-light-1x.png"))
        XCTAssertNotEqual(darkIcon, lightIcon, "Dark and light icon renders must produce distinct pixel data")

        // Each icon attention render differs from the plain finch at the same appearance and scale (plan 2026-12-12).
        for state in ["low", "exhausted", "dimmed"] {
            for variant in ["dark-1x", "dark-2x", "light-1x", "light-2x"] {
                let plain = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: tempDir.appendingPathComponent("icon_finch_template-\(variant).png"))))
                let marked = try XCTUnwrap(NSBitmapImageRep(data: try Data(contentsOf: tempDir.appendingPathComponent("icon_attention_\(state)-\(variant).png"))))
                XCTAssertEqual(plain.pixelsWide, marked.pixelsWide)
                var differing = 0
                for y in 0..<plain.pixelsHigh {
                    for x in 0..<plain.pixelsWide where plain.colorAt(x: x, y: y) != marked.colorAt(x: x, y: y) {
                        differing += 1
                    }
                }
                XCTAssertGreaterThan(differing, 0, "icon_attention_\(state)-\(variant) must differ from the plain finch")
            }
        }

        let darkAbout = try Data(contentsOf: tempDir.appendingPathComponent("about-dark.png"))
        let lightAbout = try Data(contentsOf: tempDir.appendingPathComponent("about-light.png"))
        XCTAssertNotEqual(darkAbout, lightAbout, "Dark and light about renders must produce distinct pixel data")

        let darkPopover = try Data(contentsOf: tempDir.appendingPathComponent("popover_two_pools-dark.png"))
        let lightPopover = try Data(contentsOf: tempDir.appendingPathComponent("popover_two_pools-light.png"))
        XCTAssertNotEqual(darkPopover, lightPopover, "Dark and light popover renders must produce distinct pixel data")

        let darkSettingsGeneral = try Data(contentsOf: tempDir.appendingPathComponent("settings_general-dark.png"))
        let lightSettingsGeneral = try Data(contentsOf: tempDir.appendingPathComponent("settings_general-light.png"))
        XCTAssertNotEqual(darkSettingsGeneral, lightSettingsGeneral, "Dark and light settings_general renders must produce distinct pixel data")
    }

    /// v1.3 Settings slice 2, Task 6: the History window's off scenarios are built.
    @MainActor
    func testHistoryWindowOffScenariosExist() {
        let names = RenderProbe.buildHistoryWindowScenarios().map(\.filename)
        XCTAssertTrue(names.contains("history_window_off_stretch.png"))
        XCTAssertTrue(names.contains("history_window_off_hover.png"))
    }

    @MainActor
    func testHistoryPopoverScenariosHaveExpectedNamesAndReuseTheBuiltFixtures() throws {
        let expected = [
            "popover_history_24h.png", "popover_history_7d.png", "popover_history_30d.png",
            "popover_history_30d_all_lines.png", "popover_history_recording_since.png",
            "popover_history_empty_provider.png", "popover_history_five_providers_top.png",
            "popover_history_five_providers_bottom.png", "popover_history_equal_times.png",
            "popover_history_unknown_provider.png", "popover_history_no_history.png",
            "popover_history_unreadable.png", "popover_history_partial.png", "popover_history_loading.png",
            "popover_history_off_stretch.png", "popover_history_off_whole_span.png",
            "popover_history_off_session_only_7d.png", "popover_history_off_partial_no_samples.png",
            "popover_history_switch_not_recorded.png"
        ]
        let built = RenderProbe.makeHistoryPopoverScenarios()
        let reused = RenderProbe.makeHistoryPopoverScenarios()

        XCTAssertEqual(built.map(\.filename), expected)
        XCTAssertEqual(reused.map(\.filename), expected)
        let firstBuilt = try XCTUnwrap(built.first)
        let firstReused = try XCTUnwrap(reused.first)
        XCTAssertTrue(firstBuilt.view.model === firstReused.view.model, "History test calls reuse the one per-process fixture build")
    }

    @MainActor
    func testCodexHistoryProbeUsesOnlyItsWeeklyWindow() throws {
        let scenarios = RenderProbe.makeHistoryPopoverScenarios()
        for filename in ["popover_history_24h.png", "popover_history_7d.png", "popover_history_30d.png"] {
            let scenario = try XCTUnwrap(scenarios.first { $0.filename == filename })
            guard case .loaded(let history) = scenario.view.model.popoverHistory.state else {
                XCTFail("Expected loaded History for \(filename)")
                continue
            }
            let codex = try XCTUnwrap(history.providers.first { $0.provider == .codex })
            XCTAssertFalse(codex.lines.isEmpty, "Expected the Codex weekly line in \(filename)")
            XCTAssertTrue(codex.lines.allSatisfy { $0.period == .weekly }, "Codex reports only its weekly window in \(filename)")
        }
    }

    @MainActor
    func testHistoryFixturePlacesFailureAndCancelledEventsAtExpectedTimes() throws {
        let scenarios = RenderProbe.makeHistoryPopoverScenarios()
        let capturedAt = RenderProbe.fixtureCapturedAt.timeIntervalSince1970
        let utcDayStart = floor(capturedAt / 86_400) * 86_400
        let samplePhase = capturedAt.truncatingRemainder(dividingBy: 3_600)
        func fixtureTime(hour: Int, daysAgo: Int = 0) -> Date {
            Date(timeIntervalSince1970: utcDayStart - Double(daysAgo * 86_400) + Double(hour * 3_600) + samplePhase)
        }

        guard let dayScenario = scenarios.first(where: { $0.filename == "popover_history_24h.png" }),
              case .loaded(let day) = dayScenario.view.model.popoverHistory.state else {
            XCTFail("Expected loaded 24h History")
            return
        }
        let codex = try XCTUnwrap(day.providers.first { $0.provider == .codex })
        XCTAssertEqual(codex.failures.count, 2)
        XCTAssertTrue(codex.failures.allSatisfy { $0.outcome == "transport" })
        let codexFailureTimes = codex.failures.map(\.t).sorted()
        let expectedCodexFailureTimes = [fixtureTime(hour: 18, daysAgo: 1), fixtureTime(hour: 11)].sorted()
        for (actual, expected) in zip(codexFailureTimes, expectedCodexFailureTimes) {
            XCTAssertEqual(actual.timeIntervalSince(expected), 0, accuracy: 0.001)
        }

        let claude = try XCTUnwrap(day.providers.first { $0.provider == .claude })
        XCTAssertTrue(claude.failures.isEmpty)
        XCTAssertFalse(claude.lines.isEmpty)
        let cancelledAt = fixtureTime(hour: 10)
        let expectedSegmentEnd = cancelledAt.addingTimeInterval(-300)
        let expectedSegmentStart = cancelledAt.addingTimeInterval(300)
        for line in claude.lines {
            let endingSegments = line.segments.filter { segment in
                guard let last = segment.last else { return false }
                return abs(last.t.timeIntervalSince(expectedSegmentEnd)) < 0.001
            }
            let startingSegments = line.segments.filter { segment in
                guard let first = segment.first else { return false }
                return abs(first.t.timeIntervalSince(expectedSegmentStart)) < 0.001
            }
            XCTAssertEqual(endingSegments.count, 1, "Each Claude line ends a segment at 09:55 around cancellation")
            XCTAssertEqual(startingSegments.count, 1, "Each Claude line starts a segment at 10:05 after cancellation")
        }

        guard let weekScenario = scenarios.first(where: { $0.filename == "popover_history_7d.png" }),
              case .loaded(let week) = weekScenario.view.model.popoverHistory.state else {
            XCTFail("Expected loaded 7d History")
            return
        }
        let antigravity = try XCTUnwrap(week.providers.first { $0.provider == .antigravity })
        XCTAssertEqual(antigravity.failures.count, 1)
        XCTAssertEqual(antigravity.failures.first?.outcome, "timedOut")
        if let failure = antigravity.failures.first {
            XCTAssertEqual(failure.t.timeIntervalSince(fixtureTime(hour: 16, daysAgo: 2)), 0, accuracy: 0.001)
        }
    }

    @MainActor
    func testSettingsProbeArtifactsExistAndDiffer() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("probe-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        RenderProbe.run(directory: tempDir.path, includeHistory: false)

        let settingsBaseNames = [
            "settings_general",
            "settings_claude",
            "settings_claude_cloud_credit",
            "settings_claude_free_resets",
            "settings_claude_free_resets_unreadable",
            "settings_claude_purchased_credit",
            "settings_claude_purchased_credit_skipped",
            "settings_claude_pending",
            "settings_codex",
            "settings_codex_credits",
            "settings_codex_free_resets",
            "settings_antigravity",
            "settings_antigravity_failed_after_read",
            "settings_codex_off",
            "settings_reordered_antigravity_failed"
        ]
        let settingsFiles = settingsBaseNames.flatMap { ["\($0)-dark.png", "\($0)-light.png"] }
        XCTAssertEqual(settingsFiles.count, 30)
        for file in settingsFiles {
            let fileURL = tempDir.appendingPathComponent(file)
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Expected \(file) to exist")
        }

        let darkSettingsGeneral = try Data(contentsOf: tempDir.appendingPathComponent("settings_general-dark.png"))
        let lightSettingsGeneral = try Data(contentsOf: tempDir.appendingPathComponent("settings_general-light.png"))
        XCTAssertNotEqual(darkSettingsGeneral, lightSettingsGeneral, "Dark and light settings_general renders must produce distinct pixel data")
    }

    @MainActor
    func testSettingsClaudeProbeScenariosConfiguration() throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        let (claudeItem, _, _) = RenderProbe.makeHarness(
            now: now,
            pinned: [.claude, .codex, .antigravity],
            claudeDescriptor: ClaudeDesktopUsageReader.defaultDescriptor
        )
        XCTAssertEqual(claudeItem.loadedClaudeSource, .desktop)
        XCTAssertEqual(claudeItem.savedClaudeSource, .desktop)
        XCTAssertFalse(claudeItem.claudeSourceAppliesNextLaunch)
        XCTAssertEqual(claudeItem.claudeSourceStatusText(), "Active: Claude Desktop")

        claudeItem.selectClaudeSource(.cli)
        XCTAssertEqual(claudeItem.savedClaudeSource, .cli)
        XCTAssertTrue(claudeItem.claudeSourceAppliesNextLaunch)
        XCTAssertEqual(claudeItem.claudeSourceStatusText(), "Active: Claude Desktop · Claude Code CLI applies next launch")

        claudeItem.setClaudeDesktopSetupResultTextForProbe("Claude Desktop helper ready")
        XCTAssertEqual(claudeItem.claudeDesktopSetupResultText, "Claude Desktop helper ready")

        let claudeDesktopSnapshot = try ProviderSnapshot(
            provider: .claude,
            reading: ProviderReading(windows: [], pools: []),
            source: try SourceID(validating: "desktop"),
            sourceDisplayName: "Claude Desktop",
            readAt: now
        )
        claudeItem.updateUI(states: [.claude: ProviderState(lastGood: claudeDesktopSnapshot, status: .live)])
        let vm = claudeItem.settingsConnection(for: .claude, now: now)
        XCTAssertEqual(vm.lastSuccessfulSource, "Claude Desktop")
    }

    @MainActor
    func testNotConnectedBesideLiveZeroScenarioDistinction() {
        let (statusItem, _, clock) = RenderProbe.makeHarness(now: Date(timeIntervalSince1970: RenderProbe.fixedTimestamp), pinned: [.claude, .antigravity])
        let liveZeroClaude = RenderProbe.makeClaudeSnapshot(now: clock.now, sessionUsed: 0.0, weeklyUsed: 0.0)
        statusItem.updateUI(states: [
            .claude: ProviderState(lastGood: liveZeroClaude, status: .live),
            .antigravity: ProviderState(lastGood: nil, status: .unavailable(.providerNotRunning))
        ])

        let providers = statusItem.popoverProviders()
        XCTAssertGreaterThanOrEqual(providers.count, 2)

        // Provider 0: Claude (live at 0%)
        let claude = providers[0]
        XCTAssertEqual(claude.provider, .claude)
        XCTAssertEqual(claude.state.status, .live)
        XCTAssertNotNil(claude.state.lastGood)
        let claudeRows = CoordinatorStatusItem.makeDisplayRows(
            windows: claude.eligibleWindows,
            pools: claude.pools,
            showsInactiveSessionWhenAbsent: claude.showsInactiveSessionWhenAbsent,
            now: clock.now
        )
        guard case .active(let win) = claudeRows.first else {
            return XCTFail("Expected active window row for live provider at 0%")
        }
        XCTAssertEqual(win.used.used, 0.0)

        // Provider 1: Antigravity (not connected)
        let ag = providers[1]
        XCTAssertEqual(ag.provider, .antigravity)
        XCTAssertEqual(ag.state.status, .unavailable(.providerNotRunning))
        XCTAssertNil(ag.state.lastGood)
        let agRows = CoordinatorStatusItem.makeDisplayRows(
            windows: ag.eligibleWindows,
            pools: ag.pools,
            showsInactiveSessionWhenAbsent: ag.showsInactiveSessionWhenAbsent,
            now: clock.now
        )
        XCTAssertTrue(agRows.isEmpty, "Not connected provider must have no active quota rows")
    }

    @MainActor
    func testPopoverTwoPoolsScenarioStructure() {
        let popoverScenarios = RenderProbe.makePopoverScenarios()
        guard let (_, popoverView) = popoverScenarios.first(where: { $0.0 == "popover_two_pools.png" }) else {
            return XCTFail("Missing popover_two_pools.png scenario")
        }

        let providers = popoverView.model.popoverProviders()
        XCTAssertEqual(providers.count, 3)

        // Provider 0: Claude (1 pool -> header is just provider name, row unprefixed)
        XCTAssertEqual(providers[0].displayName, "Claude")
        XCTAssertEqual(providers[0].pools.count, 1)
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[0].eligibleWindows[0], pools: providers[0].pools), "Session · 5h")

        // Provider 1: Antigravity (2 pools -> header is just provider name, rows prefixed)
        XCTAssertEqual(providers[1].displayName, "Antigravity")
        XCTAssertEqual(providers[1].subtitle, "Gemini models")
        XCTAssertEqual(providers[1].pools.count, 2)
        XCTAssertEqual(providers[1].eligibleWindows.count, 4)
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[0], pools: providers[1].pools), "Gemini Models · Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[1], pools: providers[1].pools), "Gemini Models · Week")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[2], pools: providers[1].pools), "Claude and GPT models · Session · 5h")
        XCTAssertEqual(CoordinatorStatusItem.rowWindowLabel(for: providers[1].eligibleWindows[3], pools: providers[1].pools), "Claude and GPT models · Week")

        // Provider 2: Codex (unpinned)
        XCTAssertEqual(providers[2].displayName, "Codex")
    }

    @MainActor
    func testArgonProbeScenarioShowsAntigravityOnlyWithArgonLast() {
        let (_, statusItem) = RenderProbe.makeAntigravityArgonPopover(
            now: Date(timeIntervalSince1970: RenderProbe.fixedTimestamp),
            gemini5hUsed: 0,
            geminiWeeklyUsed: 8.57208,
            threeP5hUsed: 0,
            threePWeeklyUsed: 0,
            argonWeeklyUsed: 0,
            expandedPools: [],
            expandsDetails: false
        )

        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.map(\.provider), [.antigravity], "The scenario must draw Antigravity alone")
        XCTAssertEqual(providers.first?.secondaryPools.map(\.displayName), ["Claude / GPT models", "Gemini 4 Argon"])
    }

    // T10 (plan 2026-11-25-antigravity-untouched-window.md). Mark chose on 25 Nov 2026 to leave the reset row out for an
    // untouched window. The idle row stays, and the Gemini rows keep their shared zone label.
    @MainActor
    func testUntouched3pProbeScenarioDrawsTheIdleRowAndNoResetRow() throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        let (_, statusItem) = RenderProbe.makeAntigravityUntouched3pPopover(now: now, expandsDetails: true)

        let provider = try XCTUnwrap(statusItem.popoverProviders().first)
        XCTAssertEqual(provider.provider, .antigravity)
        XCTAssertEqual(provider.secondaryPools.map(\.displayName), ["Claude / GPT models"])

        let idleRows = provider.eligibleWindows.filter { $0.semantics == .idleRolling }.map(\.id.rawValue)
        XCTAssertEqual(Set(idleRows), ["antigravity.gemini-5h", "antigravity.3p-5h", "antigravity.3p-weekly"],
                       "each untouched window keeps its idle row in Details")

        XCTAssertEqual(provider.resetItems.map(\.id), [
            "gemini/session/antigravity.gemini-5h", "gemini/weekly/antigravity.gemini-weekly",
        ], "an untouched window has no reset row")
        XCTAssertNotNil(provider.sharedResetZoneLabel)

        let threePWindows = try XCTUnwrap(provider.secondaryPools.first).windows
        for window in threePWindows {
            XCTAssertNil(window.resetsAt)
            XCTAssertEqual(CoordinatorStatusItem.formatConciseReset(window: window, now: now),
                           "No usage reported; window rolls while idle")
            XCTAssertNil(CoordinatorStatusItem.formatResetClock(window: window, now: now))
        }
    }

    // T5 (plan 2026-12-31-antigravity-weekly-only.md). A plan with no 5h limit must not read as "No active session".
    @MainActor
    func testWeeklyOnlyProbeScenariosReportNoSessionLimit() throws {
        try assertWeeklyOnlyCard(includes3p: false, secondaryNames: [], secondaryWindows: [])
        try assertWeeklyOnlyCard(includes3p: true, secondaryNames: ["Claude / GPT models"], secondaryWindows: ["antigravity.3p-weekly"])
    }

    @MainActor
    private func assertWeeklyOnlyCard(includes3p: Bool, secondaryNames: [String], secondaryWindows: [String]) throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        let (_, statusItem) = RenderProbe.makeAntigravityWeeklyOnlyPopover(now: now, includes3p: includes3p, expandsDetails: true)

        let provider = try XCTUnwrap(statusItem.popoverProviders().first)
        XCTAssertEqual(provider.provider, .antigravity)
        XCTAssertNil(provider.statusBlock, "a weekly-only reading is a live reading, not a failure")

        let slots = CoordinatorStatusItem.coreSlots(rows: provider.coreWindows, sessionReported: provider.coreSessionReported)
        XCTAssertEqual(slots.session, .notReported)
        guard case .row(.active(let week)) = slots.week else {
            return XCTFail("Expected the Gemini weekly row, got \(slots.week)")
        }
        XCTAssertEqual(week.id.rawValue, "antigravity.gemini-weekly")
        XCTAssertEqual(week.used.used, 35, accuracy: 1e-9)
        XCTAssertEqual(slots.rest, [])
        XCTAssertTrue(statusItem.isResetTimesExpanded(provider: .antigravity))
        for pool in provider.secondaryPools {
            XCTAssertTrue(statusItem.isPoolExpanded(provider: .antigravity, pool: pool.pool), pool.displayName)
        }

        XCTAssertEqual(provider.secondaryPools.map(\.displayName), secondaryNames)
        XCTAssertEqual(provider.secondaryPools.flatMap(\.windows).map(\.id.rawValue), secondaryWindows)
    }

    // T8. No window has a reset here, and Details still holds the source and why the session is missing.
    @MainActor
    func testUntouchedWeeklyOnlyCardKeepsItsDetails() throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        for includes3p in [false, true] {
            let (_, statusItem) = RenderProbe.makeAntigravityWeeklyOnlyPopover(
                now: now, includes3p: includes3p, expandsDetails: true, gemini: .untouched)
            let provider = try XCTUnwrap(statusItem.popoverProviders().first)
            XCTAssertNil(provider.statusBlock)
            XCTAssertEqual(provider.resetItems, [], "the case under test is a card with no reset rows")
            XCTAssertTrue(provider.hasDetails)
            XCTAssertEqual(provider.sourceDisplayName, "Antigravity Language Server")
        }
    }

    // T9. A lone unused weekly window with a reset: the card must not claim that it rolls, nor give a clock.
    @MainActor
    func testLoneUnusedWeeklyCardClaimsNoReset() throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        let (_, statusItem) = RenderProbe.makeAntigravityWeeklyOnlyPopover(
            now: now, includes3p: false, expandsDetails: true, gemini: .unusedWithReset)
        let provider = try XCTUnwrap(statusItem.popoverProviders().first)
        let week = try XCTUnwrap(provider.eligibleWindows.first)
        XCTAssertEqual(week.used.used, 0)
        XCTAssertNil(CoordinatorStatusItem.resetLine(window: week, now: now))
        XCTAssertEqual(provider.resetItems.map(\.exactDateString), ["Unknown reset"])
    }

    @MainActor
    func testChainedBesideRollingProbeScenarioGivesTheChainedUnusedWindowAClock() throws {
        let now = Date(timeIntervalSince1970: RenderProbe.fixedTimestamp)
        let (_, statusItem) = RenderProbe.makeAntigravityChainedBesideRollingPopover(now: now)

        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.count, 1)
        let provider = try XCTUnwrap(providers.first)
        XCTAssertEqual(provider.provider, .antigravity)
        XCTAssertEqual(provider.secondaryPools.map(\.displayName), ["Claude / GPT models"])

        let coreWindows: [UsageWindow] = provider.coreWindows.compactMap { row in
            guard case .active(let window) = row else { return nil }
            return window
        }
        XCTAssertEqual(coreWindows.count, 2)
        let gemini5h = try XCTUnwrap(coreWindows.first { $0.id.rawValue == "antigravity.gemini-5h" })
        let geminiWeekly = try XCTUnwrap(coreWindows.first { $0.id.rawValue == "antigravity.gemini-weekly" })
        XCTAssertEqual(gemini5h.semantics, .idleRolling)
        XCTAssertEqual(geminiWeekly.semantics, .fixedBoundary)

        let threePWindows = try XCTUnwrap(provider.secondaryPools.first).windows
        XCTAssertEqual(threePWindows.count, 2)
        let threePWeekly = try XCTUnwrap(threePWindows.first { $0.id.rawValue == "antigravity.3p-weekly" })
        let threeP5h = try XCTUnwrap(threePWindows.first { $0.id.rawValue == "antigravity.3p-5h" })
        XCTAssertEqual(threePWeekly.semantics, .fixedBoundary)
        XCTAssertTrue(
            CoordinatorStatusItem.formatConciseReset(window: threePWeekly, now: now)?.hasPrefix("Resets in ") == true,
            "The chained 3p weekly window must draw a clock"
        )
        XCTAssertEqual(threeP5h.semantics, .idleRolling)
        XCTAssertEqual(
            CoordinatorStatusItem.formatConciseReset(window: threeP5h, now: now),
            "No usage reported; window rolls while idle"
        )
    }

    @MainActor
    func testAllUnusedProbeScenarioRollsEveryWindow() {
        let (_, statusItem) = RenderProbe.makeAntigravityArgonPopover(
            now: Date(timeIntervalSince1970: RenderProbe.fixedTimestamp),
            gemini5hUsed: 0,
            geminiWeeklyUsed: 0,
            threeP5hUsed: 0,
            threePWeeklyUsed: 0,
            argonWeeklyUsed: 0,
            expandedPools: [],
            expandsDetails: false
        )

        let providers = statusItem.popoverProviders()
        XCTAssertEqual(providers.map(\.provider), [.antigravity])
        guard let provider = providers.first else { return }
        let coreWindows: [UsageWindow] = provider.coreWindows.compactMap { row in
            guard case .active(let window) = row else { return nil }
            return window
        }
        // A folded pool still carries its windows.
        let windows = coreWindows + provider.secondaryPools.flatMap(\.windows)
        XCTAssertEqual(windows.count, 5)
        for window in windows {
            XCTAssertEqual(window.semantics, .idleRolling, "\(window.id.rawValue) must roll while every window is unused")
        }
    }

    @MainActor
    func testPopoverNoLiveSnapshotUsesAntigravityProviderNotRunningAndReaderDescriptors() {
        let popoverScenarios = RenderProbe.makePopoverScenarios()
        guard let (_, popoverView) = popoverScenarios.first(where: { $0.0 == "popover_no_live_snapshot.png" }) else {
            return XCTFail("Missing popover_no_live_snapshot.png scenario")
        }

        let providers = popoverView.model.popoverProviders()
        XCTAssertEqual(providers.count, 3)
        XCTAssertEqual(providers[0].provider, .antigravity)
        XCTAssertEqual(providers[0].state.status, .unavailable(.providerNotRunning))

        // Check descriptors used in probe match production readers
        XCTAssertEqual(AntigravityUsageReader.defaultDescriptor.source.rawValue, "antigravity.local.quota-summary")
        XCTAssertEqual(AntigravityUsageReader.defaultDescriptor.sourceDisplayName, "Antigravity Language Server")
        XCTAssertEqual(ClaudeUsageReader.defaultDescriptor.source.rawValue, "claude.oauth.usage")
        XCTAssertEqual(ClaudeUsageReader.defaultDescriptor.sourceDisplayName, "Claude OAuth")
    }

    @MainActor
    func testClaudeErrorScenariosConfigureProviderAwareState() {
        let popoverScenarios = RenderProbe.makePopoverScenarios()

        // 1. Helper missing
        guard let (_, missingView) = popoverScenarios.first(where: { $0.0 == "popover_claude_helper_missing.png" }) else {
            return XCTFail("Missing popover_claude_helper_missing.png scenario")
        }
        let missingProviders = missingView.model.popoverProviders()
        XCTAssertEqual(missingProviders.count, 3)
        XCTAssertEqual(missingProviders[0].provider, .claude)
        XCTAssertEqual(missingProviders[0].state.status, .unavailable(.providerBinaryMissing))

        // 2. Helper spawn failed
        guard let (_, spawnView) = popoverScenarios.first(where: { $0.0 == "popover_claude_helper_spawn_failed.png" }) else {
            return XCTFail("Missing popover_claude_helper_spawn_failed.png scenario")
        }
        let spawnProviders = spawnView.model.popoverProviders()
        XCTAssertEqual(spawnProviders.count, 3)
        XCTAssertEqual(spawnProviders[0].provider, .claude)
        XCTAssertEqual(spawnProviders[0].state.status, .unavailable(.providerSpawnFailed("spawn failed with errno 13")))

        // 3. Credential unreadable
        guard let (_, unreadableView) = popoverScenarios.first(where: { $0.0 == "popover_claude_credential_unreadable.png" }) else {
            return XCTFail("Missing popover_claude_credential_unreadable.png scenario")
        }
        let unreadableProviders = unreadableView.model.popoverProviders()
        XCTAssertEqual(unreadableProviders.count, 3)
        XCTAssertEqual(unreadableProviders[0].provider, .claude)
        XCTAssertEqual(unreadableProviders[0].state.status, .unavailable(.credentialUnreadable))

        // 4. Access denied
        guard let (_, accessDeniedView) = popoverScenarios.first(where: { $0.0 == "popover_claude_access_denied.png" }) else {
            return XCTFail("Missing popover_claude_access_denied.png scenario")
        }
        let accessDeniedProviders = accessDeniedView.model.popoverProviders()
        XCTAssertEqual(accessDeniedProviders.count, 3)
        XCTAssertEqual(accessDeniedProviders[0].provider, .claude)
        XCTAssertEqual(accessDeniedProviders[0].state.status, .unavailable(.authorizationDeclined))
    }

    @MainActor
    func testPopoverCodexMultiplePoolsReachesProductionDisplayRows() {
        let popoverScenarios = RenderProbe.makePopoverScenarios()
        guard let (_, popoverView) = popoverScenarios.first(where: { $0.0 == "popover_codex_multiple_pools.png" }) else {
            return XCTFail("Missing popover_codex_multiple_pools.png scenario")
        }

        let providers = popoverView.model.popoverProviders()
        XCTAssertEqual(providers.count, 3)

        let codex = providers[0]
        XCTAssertEqual(codex.provider, .codex)
        XCTAssertEqual(codex.displayName, "Codex")
        XCTAssertEqual(codex.pools.count, 3)
        XCTAssertEqual(codex.eligibleWindows.count, 4)
        XCTAssertFalse(codex.showsInactiveSessionWhenAbsent)

        let rows = CoordinatorStatusItem.makeDisplayRows(
            windows: codex.eligibleWindows,
            pools: codex.pools,
            showsInactiveSessionWhenAbsent: codex.showsInactiveSessionWhenAbsent,
            now: popoverView.model.clock.now
        )
        // Exactly all 4 fixture windows reach production display rows; no phantom session row
        XCTAssertEqual(rows.count, 4)
        XCTAssertFalse(rows.contains { if case .inactiveSession = $0 { return true } else { return false } })

        let labels = rows.compactMap { row -> String? in
            guard case .active(let win) = row else { return nil }
            return CoordinatorStatusItem.rowWindowLabel(for: win, pools: codex.pools)
        }
        XCTAssertEqual(labels, [
            "Codex subscription · Week",
            "gpt-reserve · Week",
            "GPT-5.3-Codex-Spark · Session · 5h",
            "GPT-5.3-Codex-Spark · Week"
        ])
    }

    @MainActor
    func testEmbeddedCodexFixtureByteAndDecodedEquivalence() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests/UsageBarDomainTests
            .deletingLastPathComponent() // Tests
            .appendingPathComponent("Fixtures/codex-oauth-usage-multiple-limits.json")
        let diskData = try Data(contentsOf: url)
        let embeddedData = Data(RenderProbe.codexMultipleLimitsFixtureJSON.utf8)

        // Verify decoded ProviderReading equivalence through production decoder
        let defaultScope = CredentialFingerprint(of: SecretString("acc-test"))
        let diskReading = try CodexUsageDecoder.decode(diskData, expectedAccountScope: defaultScope)
        let embeddedReading = try CodexUsageDecoder.decode(embeddedData, expectedAccountScope: defaultScope)

        XCTAssertEqual(diskReading.windows.count, embeddedReading.windows.count)
        XCTAssertEqual(diskReading.pools.count, embeddedReading.pools.count)
        XCTAssertEqual(diskReading.windows, embeddedReading.windows)
        XCTAssertEqual(diskReading.pools, embeddedReading.pools)

        // Verify JSON semantic equivalence
        let diskJSON = try JSONSerialization.jsonObject(with: diskData) as! NSDictionary
        let embeddedJSON = try JSONSerialization.jsonObject(with: embeddedData) as! NSDictionary
        XCTAssertEqual(diskJSON, embeddedJSON)
    }

    @MainActor
    func testTallPopoverScrollerMountsAndScrollsToReachFinalSparkWeeklyRowWhileFooterRemainsOutside() async throws {
        let (popoverView, model) = RenderProbe.makeThreeProvidersManyPoolsPopover(
            now: RenderProbe.fixtureCapturedAt,
            maxPopoverHeight: 600
        )

        // Mount inside real AppKit hosting view and window
        let themedView = popoverView
            .background(Color(red: 0.14, green: 0.14, blue: 0.16))
            .environment(\.colorScheme, .dark)
        let hostingView = NSHostingView(rootView: themedView)
        hostingView.appearance = NSAppearance(named: .darkAqua)
        let targetSize = hostingView.fittingSize
        let width = max(264, targetSize.width)
        let height = max(100, targetSize.height)
        hostingView.frame = NSRect(x: 0, y: 0, width: width, height: height)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hostingView
        hostingView.layoutSubtreeIfNeeded()
        window.displayIfNeeded()

        // 1. Locate NSScrollView
        let scrollView = try XCTUnwrap(RenderProbe.findScrollView(in: hostingView))
        let docView = try XCTUnwrap(scrollView.documentView)
        let clipView = scrollView.contentView

        // 2. Confirm document height exceeds clip view bounds (scrolling is active)
        docView.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(docView.frame.height, clipView.bounds.height, "Content must exceed maxPopoverHeight so scrolling is active")

        // 3. Confirm top position
        let topY: CGFloat = 0
        clipView.scroll(to: NSPoint(x: 0, y: topY))
        scrollView.reflectScrolledClipView(clipView)
        window.displayIfNeeded()
        XCTAssertEqual(clipView.bounds.origin.y, 0, accuracy: 0.1)

        // 4. Scroll to bottom and confirm reachability
        let maxY = max(0, docView.frame.height - clipView.bounds.height)
        XCTAssertGreaterThan(maxY, 0, "Max scroll offset must be positive")
        clipView.scroll(to: NSPoint(x: 0, y: maxY))
        scrollView.reflectScrolledClipView(clipView)
        window.displayIfNeeded()
        XCTAssertEqual(clipView.bounds.origin.y, maxY, accuracy: 0.1, "Scroller must be able to scroll to bottom")

        // 5. Confirm footer remains outside the scroller and below the scroll frame
        func isDescendant(of ancestor: NSView, view: NSView) -> Bool {
            var current: NSView? = view.superview
            while let c = current {
                if c === ancestor { return true }
                current = c.superview
            }
            return false
        }

        func findAllPlainButtons(in root: NSView) -> [NSButton] {
            var result: [NSButton] = []
            for sub in root.subviews {
                if let b = sub as? NSButton, !(sub is NSPopUpButton) {
                    result.append(b)
                }
                result.append(contentsOf: findAllPlainButtons(in: sub))
            }
            return result
        }

        let buttonsInsideScroller = findAllPlainButtons(in: scrollView)
        // Measured on macOS 14+ (arm64): SwiftUI .buttonStyle(.plain) controls do not instantiate AppKit NSButton
        // instances in the scroll view hierarchy. Disclosure click proof is exercised via the native probe.
        XCTAssertEqual(buttonsInsideScroller.count, 0, "Plain SwiftUI buttons inside scroller do not instantiate AppKit NSButton instances")

        let allPlainButtons = findAllPlainButtons(in: hostingView)
        let scrollFrameInHosting = scrollView.convert(scrollView.bounds, to: hostingView)
        let footerButtons = allPlainButtons.filter { btn in
            !isDescendant(of: scrollView, view: btn) &&
            btn.convert(btn.bounds, to: hostingView).minY >= scrollFrameInHosting.maxY - 2
        }
        XCTAssertEqual(footerButtons.count, 1, "Footer must have exactly Refresh as plain button outside the scroller and below the scroll frame")
        guard footerButtons.count == 1 else {
            XCTFail("Footer buttons count \(footerButtons.count) != 1; aborting index access")
            return
        }

        let refreshButton = footerButtons[0]
        XCTAssertEqual(refreshButton.title, "Refresh")

        let preClickStatus = await model.coordinator.states()[.claude]?.status
        XCTAssertEqual(preClickStatus, .idle, "Initial coordinator status for Claude in probe harness must be .idle")

        refreshButton.performClick(nil)
        let exp = expectation(description: "Refresh dispatches to coordinator")
        Task {
            for _ in 0..<100 {
                let currentStatus = await model.coordinator.states()[.claude]?.status
                if currentStatus != preClickStatus {
                    exp.fulfill()
                    return
                }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        await fulfillment(of: [exp], timeout: 2.0)

        // 6. Confirm compact scenario preserves natural height
        let compactScenario = try XCTUnwrap(RenderProbe.makeConfiguredPopoverScenarios().first { $0.filename == "popover_no_live_snapshot.png" })
        let compactHosting = NSHostingView(rootView: compactScenario.view)
        let compactHeight = compactHosting.fittingSize.height
        XCTAssertLessThan(compactHeight, 400, "Compact scenario must preserve small natural height, not expand to 600")

        // 7. Verify rendering top and bottom PNGs produces valid distinct images
        let topPNGDark = try XCTUnwrap(RenderProbe.renderPopoverViewToPNG(popoverView, appearance: NSAppearance(named: .darkAqua)!, colorScheme: .dark, scrollToBottom: false))
        let bottomPNGDark = try XCTUnwrap(RenderProbe.renderPopoverViewToPNG(popoverView, appearance: NSAppearance(named: .darkAqua)!, colorScheme: .dark, scrollToBottom: true))
        let topPNGLight = try XCTUnwrap(RenderProbe.renderPopoverViewToPNG(popoverView, appearance: NSAppearance(named: .aqua)!, colorScheme: .light, scrollToBottom: false))
        let bottomPNGLight = try XCTUnwrap(RenderProbe.renderPopoverViewToPNG(popoverView, appearance: NSAppearance(named: .aqua)!, colorScheme: .light, scrollToBottom: true))

        XCTAssertNotEqual(topPNGDark, bottomPNGDark, "Top and bottom dark renders must produce distinct pixel data")
        XCTAssertNotEqual(topPNGLight, bottomPNGLight, "Top and bottom light renders must produce distinct pixel data")
    }

    @MainActor
    func testThreeProviderProbeFollowsProductionOrder() {
        XCTAssertEqual(
            RenderProbe.makeThreeProvidersManyPoolsPopover(now: RenderProbe.fixtureCapturedAt).1.popoverProviders().map(\.provider),
            [.claude, .codex, .antigravity]
        )
    }

    @MainActor
    func testClaudeFreeResetsUnreadableLiteralMatchesTransportDetailAndIsAccepted() {
        let snapshot = RenderProbe.makeClaudeFreeResetsUnreadableSnapshot()
        let expectedDetail = UsageHTTPTransportMechanics.transportDetail(for: NSError(domain: NSOSStatusErrorDomain, code: Int.min))
        XCTAssertEqual(snapshot.freeResets, .unreadable(expectedDetail))
        XCTAssertTrue(UsageHTTPTransportMechanics.isLoadDataFailureDetail(expectedDetail))
    }
}

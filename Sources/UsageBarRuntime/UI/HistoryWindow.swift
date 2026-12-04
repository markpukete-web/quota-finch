import AppKit
import SwiftUI
import UsageBarDomain

// An AppKit window like SettingsWindowController (SettingsWindow.swift:256-333): accessory app, no SwiftUI App
// lifecycle, so ⌘W, the Space behaviour and reuse are handled here. Unlike Settings it is resizable, because a
// chart benefits from room (Mark, 28 Sep).
@MainActor
public final class HistoryWindowController: NSWindowController, NSWindowDelegate {
    private weak var model: CoordinatorStatusItem?

    public init(model: CoordinatorStatusItem, appearance: NSAppearance?) {
        self.model = model
        // Without .fullSizeContentView, AppKit puts the detail column's scroll-edge pocket
        // (NSTitlebarBackgroundView holding NSScrollPocket) inside the content area, a 52 pt translucent
        // band over the legend and the chart's top label at every size; with it the pocket sits under the
        // toolbar (probe round 6, 2 Oct 2026, scratch/history-window-chrome-2026-10-02/PROBE-FINDINGS.md).
        let window = CommandWClosingWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 500),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.appearance = appearance
        // The hosting controller replaces a minimum set on the window and enforces one declared on its root
        // (probe round 5, PROBE-FINDINGS.md); with full-size content that minimum is measured below the toolbar
        // (round 6). H = 420 chosen from the Task 5 renders on 2 Oct 2026 (H-CHOICE.md, same folder).
        window.contentViewController = NSHostingController(
            rootView: HistoryWindowView(model: model, history: model.windowHistory)
                .frame(minWidth: 640, maxWidth: .infinity, minHeight: 420, maxHeight: .infinity)
        )
        // The first layout installs SwiftUI's toolbar, so its height can be read from the window here; without
        // it the area below the toolbar opens at 760 x 449 (mutation M4, 2 Oct 2026). With full-size content the
        // content view includes the toolbar, so 760 x 500 is the area below it, and the toolbar's height is read,
        // never written as 52 (window spec decision 9).
        window.layoutIfNeeded()
        let toolbarHeight = (window.contentView?.frame.height ?? 0) - window.contentLayoutRect.height
        window.setContentSize(NSSize(width: 760, height: 500 + toolbarHeight))
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public func windowWillClose(_ notification: Notification) {
        model?.historyWindowDidClose()
    }
}

public struct HistoryWindowView: View {
    @ObservedObject public var model: CoordinatorStatusItem
    @ObservedObject public var history: HistoryLoader
    private let initialHover: Date?

    public init(model: CoordinatorStatusItem, history: HistoryLoader) {
        self.model = model
        self.history = history
        self.initialHover = nil
    }

    init(model: CoordinatorStatusItem, history: HistoryLoader, initialHover: Date?) {
        self.model = model
        self.history = history
        self.initialHover = initialHover
    }

    public var body: some View {
        let sidebar = HistoryWindowPresentation.sidebar(registered: model.orderedProviderIDs(), state: history.state)
        let effective = HistoryWindowPresentation.effectiveSelection(model.historyWindowProvider, in: sidebar)
        let selectionBinding = Binding<ProviderID?>(
            get: { effective },
            set: { newProvider in
                if let p = newProvider {
                    model.selectHistoryWindowProvider(p)
                }
            }
        )

        NavigationSplitView {
            List(sidebar, id: \.self, selection: selectionBinding) { provider in
                Text(model.providerDisplayName(provider))
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 180)
        } detail: {
            HistoryWindowDetail(model: model, history: history, provider: effective, initialHover: initialHover)
                .navigationTitle(HistoryWindowPresentation.windowTitle(providerName: effective.map { model.providerDisplayName($0) }))
                .toolbar {
                    ToolbarItem(placement: .principal) {
                        Picker(
                            "History span",
                            selection: Binding(
                                get: { model.historyWindowChoice },
                                set: { model.selectHistoryWindowChoice($0) }
                            )
                        ) {
                            Text("24h").tag(HistoryWindowChoice.span(.day))
                            Text("7d").tag(HistoryWindowChoice.span(.week))
                            Text("30d").tag(HistoryWindowChoice.span(.month))
                            Text("Days").tag(HistoryWindowChoice.days)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }
                .navigationSplitViewColumnWidth(min: 460, ideal: 580)
        }
    }
}

public struct HistoryWindowDetail: View {
    @ObservedObject public var model: CoordinatorStatusItem
    @ObservedObject public var history: HistoryLoader
    public let provider: ProviderID?
    @State private var hover: Date?

    init(model: CoordinatorStatusItem, history: HistoryLoader, provider: ProviderID?, initialHover: Date? = nil) {
        self.model = model
        self.history = history
        self.provider = provider
        self._hover = State(initialValue: initialHover)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch history.state {
            case .loading:
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading history")
                    .padding(.vertical, 8)
                Spacer()

            case .noHistory:
                Text("No history yet")
                    .font(.system(size: 12))
                    .foregroundColor(.secondary)
                    .padding(.vertical, 8)
                Spacer()

            case .unreadable:
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(UsageColorBand.warning.color)
                    Text("History could not be read")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.primary)
                }
                .padding(.vertical, 8)
                Spacer()

            case .loaded(let h):
                loadedDetail(h)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    @ViewBuilder
    private func loadedDetail(_ h: UsageHistory) -> some View {
        if let prov = provider,
           let provHist = h.providers.first(where: { $0.provider == prov }) {
            let chartLines = HistoryPresentation.chartLines(for: provHist, span: h.span)
            if !model.historyWindowShowsDays {
                HistoryLegend(chartLines: chartLines)
            }

            ForEach(HistoryPresentation.notes(for: h), id: \.self) { note in
                Text(note)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            let name = model.providerDisplayName(prov)

            if !provHist.canChart {
                Text("This version of Quota Finch cannot chart this provider.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }

            if model.historyWindowShowsDays {
                // A provider History cannot chart keeps the message above and gets no grid (design call 10).
                if provHist.canChart {
                    HistoryDaysView(
                        windows: DailyUsage.providerDays(provHist, history: h, calendar: .current),
                        providerName: name,
                        calendar: .current,
                        initialHover: hover
                    )
                } else {
                    Spacer()
                }
            } else {
                spanDetail(h, provHist: provHist, chartLines: chartLines, name: name)
            }
        } else {
            Spacer()
        }
    }

    @ViewBuilder
    private func spanDetail(_ h: UsageHistory, provHist: ProviderHistory, chartLines: HistoryChartLines, name: String) -> some View {
        HistoryChart(
            provider: provHist,
            chartLines: chartLines,
            history: h,
            name: name,
            height: nil,
            hover: $hover
        )
        .frame(minHeight: 100, maxHeight: .infinity)

        Text(HistoryWindowPresentation.readout(for: provHist, name: name, span: h.span, hover: hover, timeZone: .current, spanStart: h.start))
            .font(.system(size: 13).monospacedDigit())
            .textSelection(.enabled)

        Text("Explanations")
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(.primary)

        let visible = HistoryWindowPresentation.visibleExplanations(for: provHist, span: h.span)
        if visible.isEmpty {
            Text(HistoryWindowPresentation.emptyExplanationsText(for: h, provider: provHist))
                .font(.system(size: 12))
                .foregroundColor(.secondary)
                .textSelection(.enabled)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(visible.enumerated()), id: \.offset) { _, item in
                        Text(HistoryWindowPresentation.explanationText(item, provider: provHist.provider, name: name, span: h.span, timeZone: .current, spanStart: h.start))
                            .font(.system(size: 12))
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 48, maxHeight: 120)
        }

        if provHist.canChart {
            Text(HistoryWindowPresentation.resetBreakNote)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }
}

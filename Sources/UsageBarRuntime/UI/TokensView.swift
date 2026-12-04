import SwiftUI
import UsageBarDomain

/// The day under the pointer: which log, which local day.
struct TokensHover: Hashable {
    let provider: ProviderID
    let start: Date
}

/// One provider's part of the Tokens view.
struct TokensBlock: Identifiable, Equatable {
    let provider: ProviderID
    let name: String
    let help: String
    let read: TokenLogRead
    let days: [TokenDay]?   // the 30 local days, oldest first; nil when the log was not read
    var id: ProviderID { provider }

    /// A block for each provider that is on and has logs, in the user's order. A provider the ledger did not read
    /// has no block: the ledger reads every provider with a log name, so that would be a bug, not a state to show.
    static func blocks(_ reads: [ProviderID: TokenLogRead], active: [ProviderID], now: Date,
                       calendar: Calendar) -> [TokensBlock] {
        active.compactMap { provider in
            guard let name = TokensPresentation.logName(provider), let help = TokensPresentation.help(provider),
                  let read = reads[provider] else { return nil }
            var days: [TokenDay]?
            if case .read(let log) = read { days = TokenDays.days(log.days, now: now, calendar: calendar) }
            return TokensBlock(provider: provider, name: name, help: help, read: read, days: days)
        }
    }
}

/// The popover's Tokens choice (tokens view plan, Task 7): a strip of 30 local days per provider, coloured on the Days
/// ramp so a level reads the same in both views. Every string comes from `TokensPresentation`.
struct TokensView: View {
    @ObservedObject var model: CoordinatorStatusItem
    @ObservedObject var tokens: TokensLoader
    @Environment(\.colorScheme) private var colorScheme
    @State private var hovered: TokensHover?

    init(model: CoordinatorStatusItem, tokens: TokensLoader, initialHover: TokensHover? = nil) {
        self.model = model
        self.tokens = tokens
        self._hovered = State(initialValue: initialHover)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TokensPresentation.caption)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
            legend
            switch tokens.state {
            case .unwired:
                note(TokensPresentation.unwiredText)
            case .loading:
                reading
            case .loaded(let reads, let calendar):
                loaded(TokensBlock.blocks(reads, active: model.activeProviderIDs(), now: model.clock.now,
                                          calendar: calendar), calendar: calendar)
            }
        }
        // Without this the column is only as wide as its widest text, and a short state sat off to one side.
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func loaded(_ blocks: [TokensBlock], calendar: Calendar) -> some View {
        if blocks.isEmpty {
            note(TokensPresentation.noLogsOnText)
        } else {
            // The dates go under the last strip only: the strips share their columns, so one row labels them all.
            let axisBlock = blocks.last(where: { $0.days != nil })?.provider
            ForEach(blocks) { block($0, axis: $0.provider == axisBlock, calendar: calendar) }
            // Three lines are reserved so the popover keeps its height as the pointer moves between days. With no
            // strip there is no day to hover over, so no readout.
            if axisBlock != nil {
                Text(readout(blocks, calendar: calendar))
                    .font(.system(size: 12).monospacedDigit())
                    .lineLimit(3, reservesSpace: true)
                    .textSelection(.enabled)
            }
        }
    }

    // The reading state keeps the loaded view's height. It lays out the loaded view for empty logs, hidden, under the
    // reading text. Before this the popover grew 163 pt when a read ended (98 pt to 261 pt, live check, 14 Nov). The
    // height matches only when the result has no notes: each note line still adds its height when the rows arrive.
    // The empty logs are never shown, and the hidden copy is kept out of the accessibility tree and the pointer's way.
    private var reading: some View {
        let empty = TokenLogRead.read(TokenLog(days: [:], failures: [], undatedTokens: 0))
        let active = model.activeProviderIDs()
        let calendar = Calendar.current
        return VStack(alignment: .leading, spacing: 10) {
            loaded(TokensBlock.blocks(Dictionary(uniqueKeysWithValues: active.map { ($0, empty) }), active: active,
                                      now: model.clock.now, calendar: calendar), calendar: calendar)
        }
        .hidden()
        .accessibilityHidden(true)
        .allowsHitTesting(false)
        .overlay {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                note(TokensPresentation.loadingText)
            }
        }
    }

    private func block(_ block: TokensBlock, axis: Bool, calendar: Calendar) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(block.name)
                    .font(.system(size: 12, weight: .semibold))
                    .help(block.help)
                Spacer()
                if let days = block.days {
                    Text(TokensPresentation.sums(days))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            if let days = block.days, case .read(let log) = block.read {
                HStack(spacing: 0) {
                    ForEach(days, id: \.start) { cell($0, block: block, calendar: calendar) }
                }
                if axis, let first = days.first {
                    HStack {
                        Text(TokensPresentation.dayText(first, calendar: calendar))
                        Spacer()
                        Text("Today")
                    }
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .frame(width: Self.cellWidth * CGFloat(days.count))
                    .accessibilityHidden(true)
                }
                ForEach(TokensPresentation.notes(log), id: \.self) { note($0) }
            } else if let text = TokensPresentation.readText(block.read, logName: block.name) {
                note(text)
            }
        }
    }

    // Each cell is padded out to its share of the gap, so the pointer never falls between two days and the readout
    // does not flick back to its idle text on the way across.
    private func cell(_ day: TokenDay, block: TokensBlock, calendar: Calendar) -> some View {
        let key = TokensHover(provider: block.provider, start: day.start)
        let shape = RoundedRectangle(cornerRadius: 2)
        return shape
            .fill(fill(level: TokensPresentation.level(total: day.counts.total)))
            .overlay {
                if day.isToday { shape.strokeBorder(Color.primary, lineWidth: 1) }
            }
            .frame(width: Self.side, height: Self.side)
            .padding(.horizontal, (Self.cellWidth - Self.side) / 2)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside {
                    hovered = key
                } else if hovered == key {
                    hovered = nil
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(TokensPresentation.dayReadout(day, logName: block.name, calendar: calendar))
    }

    // One row when it fits the popover, which it does at the default text size with about 6 pt to spare. Two rows
    // otherwise: a key entry wrapped inside itself read as two entries (first render, 13 Nov).
    private var legend: some View {
        ViewThatFits(in: .horizontal) {
            legendRow(0..<5)
            VStack(alignment: .leading, spacing: 4) {
                legendRow(0..<3)
                legendRow(3..<5)
            }
        }
    }

    private func legendRow(_ levels: Range<Int>) -> some View {
        HStack(spacing: 8) {
            ForEach(levels, id: \.self) { level in
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(fill(level: level))
                        .frame(width: Self.side, height: Self.side)
                    Text(TokensPresentation.legend[level])
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .fixedSize()
                }
            }
        }
    }

    private func readout(_ blocks: [TokensBlock], calendar: Calendar) -> String {
        guard let hovered,
              let block = blocks.first(where: { $0.provider == hovered.provider }),
              let day = block.days?.first(where: { $0.start == hovered.start })
        else { return TokensPresentation.idleReadout }
        return TokensPresentation.dayReadout(day, logName: block.name, calendar: calendar)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
    }

    // No clamp: levels come only from `TokensPresentation.level(total:)` and the legend, both 0...4 (as in the Days view).
    private func fill(level: Int) -> Color {
        HistoryDaysView.color((colorScheme == .dark ? HistoryDaysView.darkRamp : HistoryDaysView.lightRamp)[level])
    }

    // Thirty cells of 12.8 pt fill the popover's 384 pt inner width (420 less 18 each side): a 10 pt square and
    // a 2.8 pt gap each (plan Task 7, "Layout").
    private static let side: CGFloat = 10
    private static let cellWidth: CGFloat = 12.8
}

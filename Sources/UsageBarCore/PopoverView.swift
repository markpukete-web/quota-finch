import SwiftUI

struct PopoverView: View {
    @ObservedObject var model: UsageModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
            Divider().padding(.vertical, 10)
            footer
        }
        .padding(14)
        .frame(width: 264)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Claude")
                .font(.system(size: 13, weight: .medium))
            Spacer()
            if let plan = planLabel {
                Text(plan)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.bottom, 14)
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            Text("Reading usage…")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)

        case .ok(let snapshot):
            windows(snapshot.usage, dimmed: false)

        case .rateLimited(let until, let last):
            notice(
                icon: "clock.arrow.circlepath",
                tint: .secondary,
                title: "Rate limited",
                detail: last.map { "showing the reading from \(describeAge($0.at))" }
                    ?? "no reading yet",
                hint: "Backing off, retrying in \(describeRemaining(until))."
            )
            if let last { windows(last.usage, dimmed: true) }

        case .authProblem(let problem, let last):
            // Each problem carries its own headline and remedy. These used to be one
            // hard-coded "Token expired — 401 / Run claude in any terminal", which was
            // a precise instruction that was usually wrong — running claude clears
            // neither a throttle, a circuit breaker, nor a failed keychain write.
            notice(
                icon: problem.isActionable ? "exclamationmark.triangle" : "clock.arrow.circlepath",
                tint: problem.isActionable ? .orange : .secondary,
                title: problem.headline,
                detail: last.map { "showing the reading from \(describeAge($0.at))" }
                    ?? "no reading yet",
                hint: problem.remedy
            )
            if let last { windows(last.usage, dimmed: true) }

        case .noCredentials:
            notice(
                icon: "key.slash",
                tint: .orange,
                title: "No credentials found",
                detail: "Nothing in the login keychain for Claude Code",
                hint: "Run claude auth login in a terminal, then click Refresh."
            )

        case .failed(let message, let last):
            notice(
                icon: "wifi.slash",
                tint: .secondary,
                title: "Couldn't reach the API",
                detail: message,
                hint: last.map { "showing the reading from \(describeAge($0.at))" } ?? ""
            )
            if let last { windows(last.usage, dimmed: true) }
        }
    }

    @ViewBuilder
    private func windows(_ usage: Usage, dimmed: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if let fiveHour = usage.fiveHour {
                WindowRow(label: "5-hour", window: fiveHour)
            }
            if let sevenDay = usage.sevenDay {
                WindowRow(label: "Weekly · all models", window: sevenDay)
            }
        }
        .opacity(dimmed ? 0.45 : 1)
        .padding(.top, dimmed ? 12 : 0)
    }

    private func notice(
        icon: String,
        tint: Color,
        title: String,
        detail: String,
        hint: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
            if !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 3)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var footer: some View {
        HStack {
            Text(updatedLabel)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Spacer()
            // The documented way to close an open renewal circuit. It cannot clear a
            // lock-out, and it does not override the usage endpoint's Retry-After.
            Button("Refresh") { model.refresh(.userInitiated) }
                .buttonStyle(.link)
                .font(.system(size: 11))
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.link)
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    private var planLabel: String? {
        model.latest?.usage.plan?.capitalized
    }

    private var updatedLabel: String {
        switch model.state {
        case .ok(let snapshot):
            return "updated \(describeAge(snapshot.at))"
        case .loading:
            return "loading"
        default:
            // Say when the number on screen is from, rather than "not updating",
            // which described the fetcher instead of the reading you're reading.
            guard let latest = model.latest else { return "no reading yet" }
            return "reading from \(describeAge(latest.at))"
        }
    }
}

private struct WindowRow: View {
    let label: String
    let window: UsageWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(label)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Int(window.utilisation.rounded()))%")
                    .font(.system(size: 12, design: .monospaced))
            }

            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(Severity.of(window.utilisation).color)
                        .frame(width: geometry.size.width * min(1, max(0, window.utilisation) / 100))
                }
            }
            .frame(height: 6)

            if let resets = window.resetsAt {
                Text(describeReset(resets))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

import Foundation

/// One off or on transition, as the user clicked it, written by the status item's serial switch chain
/// (v1.3 Settings, slice 1). History draws "off" from these, so an off stretch is never mistaken for missing
/// readings (slice 2, 6 Nov 2026).
public struct ProviderSwitchRecord: Codable, Equatable, Sendable {
    public let t: Date
    public let provider: ProviderID
    /// Polarity: **on**, the checkbox's meaning.
    public let on: Bool
    /// Per-provider count, reserved and saved at the click before the stored setting changes. A number with no
    /// record proves a lost write or a quit, even after a relaunch. Nil on the records written between the slice 1
    /// and slice 2 installs. Synthesised coding omits nil, so those lines still decode.
    ///
    /// Limit: the proof holds only while the UserDefaults domain is not rolled back or partly deleted. A count
    /// rolled back to the file's last number, raised back to it by failed writes, or deleted, hides a hole after it
    /// (Codex re-review F1 C and re-check, 6 Nov 2026).
    public let seq: Int?

    public init(t: Date, provider: ProviderID, on: Bool, seq: Int? = nil) {
        self.t = t
        self.provider = provider
        self.on = on
        self.seq = seq
    }
}

/// A stretch the switch log proves the provider was off, clipped to a History span. `until == nil`: still off at
/// the span's end.
public struct ProviderOffStretch: Equatable, Sendable {
    public let from: Date
    public let until: Date?

    public init(from: Date, until: Date?) {
        self.from = from
        self.until = until
    }
}

/// The proven stretches for one provider, sorted by `from`, disjoint, positive in length and clipped to the span.
/// `incomplete` is true whenever something was left out or the log is in doubt. History then says it is partly
/// unreadable rather than drawing a stretch it cannot prove.
public struct ProviderOffStretches: Equatable, Sendable {
    public let stretches: [ProviderOffStretch]
    public let incomplete: Bool

    public init(stretches: [ProviderOffStretch], incomplete: Bool) {
        self.stretches = stretches
        self.incomplete = incomplete
    }
}

/// What reading the switch log found. A missing log is an empty, clean read: off has never been used.
public struct ProviderSwitchRead: Equatable, Sendable {
    public let records: [ProviderSwitchRecord]
    public let skippedLines: Int
    public let unreadable: Bool

    public init(records: [ProviderSwitchRecord], skippedLines: Int, unreadable: Bool) {
        self.records = records
        self.skippedLines = skippedLines
        self.unreadable = unreadable
    }
}

/// Synchronous and non-throwing, like `UsageHistoryReading`: every failure is in the result.
public protocol ProviderSwitchReading: Sendable {
    func readSwitches() -> ProviderSwitchRead
}

public enum ProviderSwitchHistory {
    /// The rules are numbered as in the slice 2 plan (`docs/superpowers/plans/2026-11-06-v1.3-settings-slice-2.md`,
    /// "Rules for turning records into off stretches"). Records are read in file order, which is click order. They
    /// are never sorted by time: a clock moved back between two clicks would reorder them and invent a stretch.
    public static func offStretches(
        records: [ProviderSwitchRecord],
        provider: ProviderID,
        currentlyOff: Bool,
        expectedSeq: Int?,
        start: Date,
        end: Date
    ) -> ProviderOffStretches {
        var incomplete = false
        var closed: [ProviderOffStretch] = []
        var openFrom: Date?
        var previousOn = true                                        // rule 3: on before the first record
        var previousT: Date?
        var lastSeq: Int?

        for record in records where record.provider == provider {   // rule 1
            if record.t > end {                                      // rule 6: the clock moved back since
                incomplete = true
                continue
            }
            if let previousT, record.t < previousT {                // rule 5: cut everything so far at the new time
                incomplete = true
                closed = closed.compactMap { stretch in
                    guard let until = stretch.until else { return nil }
                    let cut = min(until, record.t)
                    return cut > stretch.from ? ProviderOffStretch(from: stretch.from, until: cut) : nil
                }
                if let from = openFrom {
                    if record.t > from { closed.append(ProviderOffStretch(from: from, until: record.t)) }
                    openFrom = nil
                }
            }

            var gap = false                                          // rule 2
            if let seq = record.seq {
                if let lastSeq {
                    // Nothing can follow Int.max, so a record after it is a gap, not a trap (Codex P2, PR #19).
                    let (next, overflow) = lastSeq.addingReportingOverflow(1)
                    gap = overflow || seq != next
                } else {
                    gap = seq > 1
                }
                lastSeq = seq
            }
            if previousOn == record.on { gap = true }
            if gap {
                // The state between the previous record and this one is unknown, so a stretch open across the
                // gap has an unknown end and is dropped whole.
                incomplete = true
                openFrom = nil
            }

            if record.on {                                           // rule 4
                if let from = openFrom, record.t > from {
                    closed.append(ProviderOffStretch(from: from, until: record.t))
                }
                openFrom = nil
            } else {
                openFrom = record.t
            }
            previousOn = record.on
            previousT = record.t
        }

        // Rule 10: the file against the count of finished steps. Future records count: they exist in the file.
        if let expectedSeq {
            let last = records.last { $0.provider == provider && $0.seq != nil }?.seq ?? 0
            if expectedSeq > last {
                incomplete = true
                openFrom = nil
            } else if expectedSeq < last {
                incomplete = true
            }
        }

        // Rule 8: the last state against the current setting.
        let logEndsOff = !previousOn
        if logEndsOff && !currentlyOff {
            incomplete = true
            openFrom = nil
        } else if !logEndsOff && currentlyOff {
            incomplete = true
        }

        var all = closed
        if let openFrom { all.append(ProviderOffStretch(from: openFrom, until: nil)) }

        // Rule 7: clip to the span. Every record after `end` was skipped, so only an open stretch reaches it.
        let clipped = all.compactMap { stretch -> ProviderOffStretch? in
            let from = max(stretch.from, start)
            if let until = stretch.until {
                let cut = min(until, end)
                return cut > from ? ProviderOffStretch(from: from, until: cut) : nil
            }
            return from < end ? ProviderOffStretch(from: from, until: nil) : nil
        }
        return ProviderOffStretches(stretches: clipped, incomplete: incomplete)
    }
}

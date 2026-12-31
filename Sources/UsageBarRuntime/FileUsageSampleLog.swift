import Foundation
import Darwin
import UsageBarDomain

// Concurrency: its only caller is the UsageCoordinator actor, so appends are serialised. It holds only let properties: no lock, no @unchecked Sendable.
public final class FileUsageSampleLog: UsageSampleLog {
    public let directory: URL

    /// How long day files are kept. Thirteen calendar months, so that a month that has just ended can be set beside the
    /// whole of the same month a year before. Mark chose it on 1 Jan 2027, in place of 40 days, for longer charts that
    /// may come later. Until then History reads 30 days, and it opens only the files its span needs. Calendar months,
    /// not a count of days: 13 months are 393 to 397 days.
    static let retentionMonths = 13

    static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 0)
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    static let dayRegex: NSRegularExpression = {
        try! NSRegularExpression(pattern: #"^samples-(\d{4}-\d{2}-\d{2})\.jsonl$"#)
    }()

    public init(directory: URL) {
        self.directory = directory
    }

    public func append(_ sample: UsageSample) throws {
        // Encode with deterministic sorted keys before touching the file.
        let encoder = CacheCoding.encoder()
        encoder.outputFormatting = [.sortedKeys]
        let recordData = try encoder.encode(sample)

        let dayString = Self.dayFormatter.string(from: sample.t)
        let dayFileURL = directory.appendingPathComponent("samples-\(dayString).jsonl")
        let isNewDayFile = try SecureFileStore.appendLine(recordData, to: dayFileURL, in: directory)

        // Retention: When an append has just created a new day file, after the record is written,
        // prune matching regular files older than `retentionMonths`.
        if isNewDayFile {
            pruneRetainedFiles(currentDay: sample.t)
        }
    }

    private func pruneRetainedFiles(currentDay: Date) {
        // Deliberate decision: a failed prune does not fail the append because the record is already
        // written, so throwing would report a sample as lost when it isn't, and sampleWriteFailed would lie.
        // Pruning is best-effort; unpruned files will be retried on the next new-day append.
        do {
            var utcCalendar = Calendar(identifier: .gregorian)
            utcCalendar.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let currentDayStart = utcCalendar.date(from: utcCalendar.dateComponents([.year, .month, .day], from: currentDay)),
                  let cutoffDate = utcCalendar.date(byAdding: .month, value: -Self.retentionMonths, to: currentDayStart) else {
                return
            }

            let entries = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                options: [.skipsSubdirectoryDescendants]
            )

            for entryURL in entries {
                let filename = entryURL.lastPathComponent
                let range = NSRange(filename.startIndex..., in: filename)
                guard let match = Self.dayRegex.firstMatch(in: filename, range: range),
                      let dateRange = Range(match.range(at: 1), in: filename) else {
                    continue
                }
                let dateStr = String(filename[dateRange])
                guard let fileDate = Self.dayFormatter.date(from: dateStr),
                      fileDate < cutoffDate else {
                    continue
                }

                let values = try entryURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                if values.isRegularFile == true && values.isSymbolicLink == false {
                    unlink(entryURL.path)
                }
            }
        } catch {
            // Best-effort: ignore prune errors as documented above.
        }
    }
}

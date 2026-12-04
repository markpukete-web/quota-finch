import Foundation

/// The single place that decides how this app writes to disk.
///
/// One helper rather than per-file logic, so the permission rules cannot drift apart
/// as files are added. Everything the app persists — the log, the safety state, the
/// cached reading — goes through here.
///
/// Two behaviours that are easy to get wrong and are the reason this is centralised:
///
///  - **Existing files keep their old mode.** Creating a file with `0600` attributes
///    does nothing if the file is already there at `0644`. Modes are therefore
///    re-applied on every write, not only on creation.
///  - **Atomic writes replace the inode.** `Data.write(options: .atomic)` writes a
///    temporary file and renames it over the target, so the permissions you set
///    earlier do not survive. Hardening must happen *after* the write, every time.
public enum SecureStore {
    public static let directoryPermissions = 0o700
    public static let filePermissions = 0o600

    /// Creates the directory if needed and tightens it either way.
    public static func prepareDirectory(_ url: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: directoryPermissions]
        )
        try? manager.setAttributes([.posixPermissions: directoryPermissions], ofItemAtPath: url.path)
    }

    public static func harden(_ url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: filePermissions], ofItemAtPath: url.path)
    }

    public static func write(_ data: Data, to url: URL) throws {
        prepareDirectory(url.deletingLastPathComponent())
        try data.write(to: url, options: .atomic)
        harden(url)
    }

    public static func append(_ data: Data, to url: URL) {
        prepareDirectory(url.deletingLastPathComponent())

        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url, options: .atomic)
        }
        // Applies to files that already existed with a weaker mode, not just ones we
        // just created.
        harden(url)
    }
}

/// Best-effort scrubbing of secret-shaped strings before they reach a log.
///
/// **This is a reduction in risk, not a guarantee.** Pattern matching cannot
/// recognise every possible secret, and a novel credential format would pass
/// straight through. The primary control remains not handing tokens to the logger in
/// the first place; this is a second line of defence for the case where somebody
/// later interpolates the wrong value into a message.
public enum Redaction {
    /// A deliberate trade-off, not a magic number. Real opaque credentials here run
    /// to well over a hundred characters, while useful diagnostics — a `request_id`
    /// like `req_011CdpKT5tNAHqgWfvdP3nfX` at 27 — sit below this. Set too low, the
    /// log stops being useful; too high, a short secret slips through. Prefixed
    /// formats are matched separately and are not subject to it.
    static let minimumRunLength = 32

    public static func scrub(_ message: String) -> String {
        var result = message

        // Known Anthropic prefixes first, so they are caught regardless of length.
        result = replaceMatches(in: result, pattern: "sk-ant-[A-Za-z0-9_\\-]+")

        // Then anything long and mixed enough to look like an opaque token. The
        // digit-and-letter requirement keeps ordinary long words — identifiers,
        // error names, file paths — intact.
        result = replaceMatches(
            in: result,
            pattern: "[A-Za-z0-9_\\-]{\(minimumRunLength),}",
            onlyIfMixed: true
        )

        return result
    }

    private static func replaceMatches(in text: String, pattern: String, onlyIfMixed: Bool = false) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }

        var output = text
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed()

        for match in matches {
            guard let range = Range(match.range, in: text) else { continue }
            let candidate = String(text[range])

            if onlyIfMixed {
                let hasDigit = candidate.contains { $0.isNumber }
                let hasLetter = candidate.contains { $0.isLetter }
                guard hasDigit, hasLetter else { continue }
            }

            guard let outputRange = output.range(of: candidate) else { continue }
            output.replaceSubrange(outputRange, with: "‹redacted \(candidate.count) chars›")
        }

        return output
    }
}

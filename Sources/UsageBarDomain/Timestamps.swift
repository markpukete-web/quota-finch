import Foundation

public enum TimestampError: Error, Equatable, Sendable {
    case unparseable(String)
}

/// Parses the timestamps providers actually send.
///
/// Two configurations, tried in order, because one is not enough: an
/// `ISO8601DateFormatter` set to `.withFractionalSeconds` returns **nil** for
/// `"2026-08-25T00:42:22Z"`, the exact shape of Antigravity's real `resetTime`.
///
/// **Throws rather than returning nil.** A window whose reset time will not parse
/// must invalidate the read; an optional would be `compactMap`ped into a silently
/// missing window by the first adapter that felt tidy.
public enum ProviderTimestamp {
    public static func parse(_ value: String) throws -> Date {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }

        throw TimestampError.unparseable(value)
    }
}

/// The cache stores dates at **millisecond precision**, rounded here rather than
/// truncated silently inside a serialiser.
public enum CacheDate {
    public static func roundedToMilliseconds(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1000).rounded() / 1000)
    }
}

/// The one encoder/decoder pair for everything this app persists.
///
/// Readable ISO-8601 rather than a bare number: the cache is a debugging aid as
/// well as machine state, and the documented millisecond limit costs nothing real.
public enum CacheCoding {
    /// A synchronous static function, NOT a captured local. `.custom` takes an
    /// `@Sendable` closure and `ISO8601DateFormatter` is not `Sendable`, so
    /// capturing one warns under strict concurrency. Building it inside the
    /// function captures nothing. Verified.
    private static func format(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        return formatter.string(from: date)
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(format(CacheDate.roundedToMilliseconds(date)))
        }
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            if let date = writerShapeDate(text) { return date }
            do {
                return try ProviderTimestamp.parse(text)
            } catch {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "unparseable date: \(text)")
                )
            }
        }
        return decoder
    }

    /// The exact shape `format(_:)` writes, `yyyy-MM-ddTHH:mm:ss.SSSZ`, parsed by arithmetic.
    static func writerShapeDate(_ text: String) -> Date? {
        let u = Array(text.utf8)
        guard u.count == 24,
              u[4] == 45,  // -
              u[7] == 45,  // -
              u[10] == 84, // T
              u[13] == 58, // :
              u[16] == 58, // :
              u[19] == 46, // .
              u[23] == 90  // Z
        else { return nil }

        func parseDigits(_ start: Int, _ end: Int) -> Int? {
            var value = 0
            for i in start..<end {
                let digit = Int(u[i]) - 48
                guard digit >= 0 && digit <= 9 else { return nil }
                value = value * 10 + digit
            }
            return value
        }

        guard let year = parseDigits(0, 4),
              let month = parseDigits(5, 7),
              let day = parseDigits(8, 10),
              let hour = parseDigits(11, 13),
              let minute = parseDigits(14, 16),
              let second = parseDigits(17, 19),
              let millisecond = parseDigits(20, 23)
        else { return nil }

        guard (1970...2099).contains(year) else { return nil }
        guard (1...12).contains(month) else { return nil }
        guard (0...23).contains(hour) else { return nil }
        guard (0...59).contains(minute) else { return nil }
        guard (0...59).contains(second) else { return nil }

        let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDays: Int
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: maxDays = 31
        case 4, 6, 9, 11: maxDays = 30
        case 2: maxDays = isLeap ? 29 : 28
        default: return nil
        }
        guard day >= 1 && day <= maxDays else { return nil }

        func daysFromCivil(_ y0: Int, _ m: Int, _ d: Int) -> Int { // Howard Hinnant
            let y = m <= 2 ? y0 - 1 : y0
            let era = (y >= 0 ? y : y - 399) / 400
            let yoe = y - era * 400
            let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + d - 1
            let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
            return era * 146097 + doe - 719468
        }

        let unixSeconds = daysFromCivil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second
        return Date(timeIntervalSince1970: Double(unixSeconds) + Double(millisecond) / 1000)
    }
}

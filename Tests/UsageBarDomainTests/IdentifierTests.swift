import XCTest
@testable import UsageBarDomain

final class IdentifierTests: XCTestCase {
    /// Every identifier this project actually uses.
    private let legal = [
        "claude", "codex", "antigravity", "3p",
        "antigravity.gemini-5h", "gemini-weekly", "3p-5h",
        "claude.five_hour", "claude.oauth.usage", "antigravity.local.quota-summary",
    ]

    /// A character whitelist alone accepts every one of these. They become path
    /// components: "." is the current directory, ".claude" and "claude." are
    /// hidden or trailing-dot files, "-" is a leading dash.
    private let illegal = [
        "", ".", "..", ".claude", "claude.", "claude..weekly",
        "-", "_", "-claude", "_claude",
        "a/b", "a\\b", "../etc", "Claude", "clau de", "clau\u{0}de",
    ]

    func testAcceptsEveryIdentifierThisProjectUses() throws {
        for raw in legal {
            XCTAssertNoThrow(try ProviderID(validating: raw), "must accept \(raw.debugDescription)")
        }
        XCTAssertEqual(try WindowID(validating: "antigravity.gemini-5h").rawValue, "antigravity.gemini-5h")
    }

    func testRejectsEveryMalformedForm() {
        for raw in illegal {
            XCTAssertThrowsError(try ProviderID(validating: raw), "must reject \(raw.debugDescription)")
        }
    }

    func testRejectsOverlyLong() {
        XCTAssertThrowsError(try ProviderID(validating: String(repeating: "a", count: 65))) { error in
            XCTAssertEqual(error as? SlugError, .tooLong(65))
        }
    }

    func testReportsWhyItRejected() {
        XCTAssertThrowsError(try ProviderID(validating: "")) {
            XCTAssertEqual($0 as? SlugError, .empty)
        }
        XCTAssertThrowsError(try ProviderID(validating: "claude.")) {
            XCTAssertEqual($0 as? SlugError, .emptyComponent)
        }
        XCTAssertThrowsError(try ProviderID(validating: "-claude")) {
            XCTAssertEqual($0 as? SlugError, .componentStartsIllegally("-"))
        }
        XCTAssertThrowsError(try ProviderID(validating: "a/b")) {
            XCTAssertEqual($0 as? SlugError, .illegalCharacter("/"))
        }
    }

    func testKnownProviderConstants() {
        XCTAssertEqual(ProviderID.claude.rawValue, "claude")
        XCTAssertEqual(ProviderID.codex.rawValue, "codex")
        XCTAssertEqual(ProviderID.antigravity.rawValue, "antigravity")
    }

    /// Non-interchangeability is a COMPILE-time property of the phantom tags —
    /// `XCTAssertEqual(provider, window)` would not compile, which is the actual
    /// guarantee. This only records that one raw value may exist under two tags.
    func testTheSameRawValueCanExistUnderTwoTags() throws {
        XCTAssertEqual(try ProviderID(validating: "claude").rawValue,
                       try WindowID(validating: "claude").rawValue)
    }

    func testEncodesAsABareStringAndRevalidatesOnDecode() throws {
        let id = try ProviderID(validating: "antigravity")
        let data = try JSONEncoder().encode(id)
        XCTAssertEqual(String(data: data, encoding: .utf8), "\"antigravity\"")
        XCTAssertEqual(try JSONDecoder().decode(ProviderID.self, from: data), id)

        // A corrupt or hand-edited cache must not smuggle a path-significant id
        // past the validating initialiser.
        for hostile in ["\"../../etc/passwd\"", "\".hidden\"", "\"..\""] {
            XCTAssertThrowsError(try JSONDecoder().decode(ProviderID.self, from: Data(hostile.utf8)))
        }
    }
}

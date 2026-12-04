import XCTest
@testable import UsageBarDomain
@testable import UsageBarProviders

final class ClaudePurchasedCreditDecoderTests: XCTestCase {
    func testDecodesFixtureWithPurchasedCredit() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/claude-prepaid-credits.json")
        let data = try Data(contentsOf: url)
        let credit = ClaudePurchasedCreditDecoder.decode(data)
        XCTAssertEqual(credit, .balance(minorUnits: 5492, exponent: 2, currency: "AUD"))
    }

    // Gate, 13 Oct: the exponent is read, not assumed. Without this, a decoder that hard-codes 2 passes every other test
    // (mutation f). JPY has no minor unit.
    func testExponentZeroIsKept() {
        let data = Data(#"{"balance":{"money":{"amount_minor":5492,"exponent":0,"currency":"JPY"}}}"#.utf8)
        XCTAssertEqual(ClaudePurchasedCreditDecoder.decode(data), .balance(minorUnits: 5492, exponent: 0, currency: "JPY"))
    }

    // Codex P2 on PR #14: a long number outside `balance.money` is not read, so it does not cost the balance.
    func testLongNumberOutsideTheMoneyIsRead() {
        let long = "5492" + String(repeating: "0", count: 40)
        let data = Data(#"{"amount": \#(long), "balance": {"money": {"amount_minor": 5492, "exponent": 2, "currency": "AUD"}, "amount_minor": \#(long)}}"#.utf8)
        XCTAssertEqual(ClaudePurchasedCreditDecoder.decode(data), .balance(minorUnits: 5492, exponent: 2, currency: "AUD"))
    }

    func testRootAmount999IgnoredInFavorOfBalance() {
        let json = """
        {
          "amount": 999,
          "balance": {
            "money": {
              "amount_minor": 5492,
              "exponent": 2,
              "currency": "AUD"
            }
          }
        }
        """
        let credit = ClaudePurchasedCreditDecoder.decode(Data(json.utf8))
        XCTAssertEqual(credit, .balance(minorUnits: 5492, exponent: 2, currency: "AUD"))
    }

    func testRejectedNotJSON() {
        let credit = ClaudePurchasedCreditDecoder.decode(Data("not json".utf8))
        XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidJSONDetail))
    }

    func testRejectedRootAnArray() {
        let credit = ClaudePurchasedCreditDecoder.decode(Data("[]".utf8))
        XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidJSONDetail))
    }

    func testRejectedBalanceMissingNullArray() {
        let cases = [
            "{}",
            "{\"balance\": null}",
            "{\"balance\": []}"
        ]
        for c in cases {
            let credit = ClaudePurchasedCreditDecoder.decode(Data(c.utf8))
            XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidBalanceDetail), "Failed for: \(c)")
        }
    }

    func testRejectedMoneyMissingAndNull() {
        let cases = [
            "{\"balance\": {}}",
            "{\"balance\": {\"money\": null}}"
        ]
        for c in cases {
            let credit = ClaudePurchasedCreditDecoder.decode(Data(c.utf8))
            XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidBalanceMoneyDetail), "Failed for: \(c)")
        }
    }

    func testRejectedAmountMinorInvalid() {
        let cases = [
            "{\"balance\": {\"money\": {\"exponent\": 2, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": -1, \"exponent\": 2, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 1.5, \"exponent\": 2, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": true, \"exponent\": 2, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": \"5492\", \"exponent\": 2, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 10000000000, \"exponent\": 2, \"currency\": \"AUD\"}}}"
        ]
        for c in cases {
            let credit = ClaudePurchasedCreditDecoder.decode(Data(c.utf8))
            XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidBalanceAmountDetail), "Failed for: \(c)")
        }
    }

    func testRejectedExponentInvalid() {
        let cases = [
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"exponent\": 5, \"currency\": \"AUD\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"exponent\": true, \"currency\": \"AUD\"}}}"
        ]
        for c in cases {
            let credit = ClaudePurchasedCreditDecoder.decode(Data(c.utf8))
            XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidBalanceExponentDetail), "Failed for: \(c)")
        }
    }

    func testRejectedCurrencyInvalid() {
        let cases = [
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"exponent\": 2}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"exponent\": 2, \"currency\": \"aud\"}}}",
            "{\"balance\": {\"money\": {\"amount_minor\": 5492, \"exponent\": 2, \"currency\": 4}}}"
        ]
        for c in cases {
            let credit = ClaudePurchasedCreditDecoder.decode(Data(c.utf8))
            XCTAssertEqual(credit, .unreadable(ClaudePurchasedCreditDecoder.invalidBalanceCurrencyDetail), "Failed for: \(c)")
        }
    }

    func testRejectedDuplicateKeys() {
        let duplicateAmount = """
        {
          "balance": {
            "money": {
              "amount_minor": 5492,
              "amount_minor": 5492,
              "exponent": 2,
              "currency": "AUD"
            }
          }
        }
        """
        let credit1 = ClaudePurchasedCreditDecoder.decode(Data(duplicateAmount.utf8))
        XCTAssertEqual(credit1, .unreadable(ClaudePurchasedCreditDecoder.invalidJSONDuplicateKeyDetail))

        let duplicateBalance = """
        {
          "balance": {
            "money": {
              "amount_minor": 5492,
              "exponent": 2,
              "currency": "AUD"
            }
          },
          "balance": {
            "money": {
              "amount_minor": 5492,
              "exponent": 2,
              "currency": "AUD"
            }
          }
        }
        """
        let credit2 = ClaudePurchasedCreditDecoder.decode(Data(duplicateBalance.utf8))
        XCTAssertEqual(credit2, .unreadable(ClaudePurchasedCreditDecoder.invalidJSONDuplicateKeyDetail))
    }

    // Fable F5 (13 Oct): drive the real decoder to each detail, so a detail the decoder writes but the set leaves out
    // goes red. The set is what the IPC accepts; a detail outside it would cost that read's numbers.
    func testEveryDetailProducedIsInFixedDetails() {
        func money(_ amount: String, _ exponent: String, _ currency: String) -> String {
            "{\"balance\":{\"money\":{\"amount_minor\":\(amount),\"exponent\":\(exponent),\"currency\":\(currency)}}}"
        }
        let cases: [(body: String, detail: String)] = [
            ("not json", ClaudePurchasedCreditDecoder.invalidJSONDetail),
            ("{\"balance\":{},\"balance\":{}}", ClaudePurchasedCreditDecoder.invalidJSONDuplicateKeyDetail),
            ("{\"\\uZZZZ\":1}", ClaudePurchasedCreditDecoder.invalidJSONKeyDetail),
            (money("5492" + String(repeating: "0", count: 27), "2", "\"AUD\""), ClaudePurchasedCreditDecoder.invalidJSONNumberTooLongDetail),
            ("{}", ClaudePurchasedCreditDecoder.invalidBalanceDetail),
            ("{\"balance\":{}}", ClaudePurchasedCreditDecoder.invalidBalanceMoneyDetail),
            (money("-1", "2", "\"AUD\""), ClaudePurchasedCreditDecoder.invalidBalanceAmountDetail),
            (money("1", "9", "\"AUD\""), ClaudePurchasedCreditDecoder.invalidBalanceExponentDetail),
            (money("1", "2", "\"aud\""), ClaudePurchasedCreditDecoder.invalidBalanceCurrencyDetail)
        ]
        for item in cases {
            let result = ClaudePurchasedCreditDecoder.decode(Data(item.body.utf8))
            XCTAssertEqual(result, .unreadable(item.detail), "body: \(item.body)")
            if case .unreadable(let detail) = result {
                XCTAssertTrue(ClaudePurchasedCreditDecoder.fixedDetails.contains(detail), "not in fixedDetails: \(detail)")
            }
        }
    }
}

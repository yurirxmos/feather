import XCTest
@testable import FeatherCore

final class LLMErrorPresentationTests: XCTestCase {
    func testQuotaWordingNeedsAKnownPhraseAndNeverMatchesPartialWords() {
        for quota in ["Monthly allowance spent", "  monthly   allowance   spent ", "quota exceeded", "insufficient_quota", "Allowance exhausted"] {
            XCTAssertTrue(LLMError.isQuotaMessage(quota), quota)
        }
        for rateLimit in ["more than 30 requests in a minute", "quotation", "quota", "rate limit"] {
            XCTAssertFalse(LLMError.isQuotaMessage(rateLimit), rateLimit)
        }
        XCTAssertFalse(LLMError.isQuotaMessage(nil))
    }

    func testDetailSanitizesControlBidiWhitespaceSecretsAndHTML() {
        let raw = "Error <b>bold</b>\r\n\tBearer abc.def\u{202E}evil\u{200B}zero\u{0007}bell\r\nsk-secret1234567890 ghp_abcdefghijklmnopqrstuvwxyz0123456789 key=supersecret"
        XCTAssertEqual(
            LLMError.sanitizedDetail(raw),
            "Error <b>bold</b> Bearer [redacted] [redacted] [redacted] key=[redacted]"
        )
        XCTAssertNil(LLMError.sanitizedDetail(" \n\t\u{202E}\u{200B} "))
        XCTAssertNil(LLMError.sanitizedDetail(""))
        XCTAssertNil(LLMError.sanitizedDetail(nil))
    }

    func testDetailTruncatesByCharacterWithoutBreakingEmoji() {
        let truncated = LLMError.sanitizedDetail(String(repeating: "😀", count: 400))
        XCTAssertEqual(truncated?.count, 300)
        XCTAssertTrue(truncated?.hasPrefix("😀") == true)
        XCTAssertTrue(truncated?.hasSuffix("…") == true)
        let exactly = String(repeating: "é", count: 300)
        XCTAssertEqual(LLMError.sanitizedDetail(exactly), exactly)
    }

    func testHTTPDetailKeepsStatusAsSourceOfTruth() {
        XCTAssertEqual(LLMError.httpDetail(status: 400, message: "Bad model"), "400: Bad model")
        XCTAssertEqual(LLMError.httpDetail(status: 429, message: "Monthly allowance spent"), "429: Monthly allowance spent")
        XCTAssertEqual(LLMError.httpDetail(status: 418, message: nil), "HTTP 418")
        XCTAssertEqual(LLMError.httpDetail(status: 429, message: "Bearer abc"), "429: Bearer [redacted]")
    }
}

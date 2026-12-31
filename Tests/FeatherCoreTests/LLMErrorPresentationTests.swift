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

    func testNamedSecretsAreRedactedAndSimilarMessagesAreKept() {
        for (raw, expected) in [
            (#"{"api_key": "two words", "model": "x"}"#, #"{"api_key": [redacted], "model": "x"}"#),
            (#"{"accessToken":"ab\"cd"}"#, #"{"accessToken":[redacted]}"#),
            (#"{'password': 'hunter'}"#, #"{'password': [redacted]}"#),
            (#"Authorization: Basic dXNlcg== rejected"#, #"Authorization: [redacted] rejected"#),
            (#"bearer: abc"#, #"bearer: [redacted]"#),
            (#"client_secret: ab12 rejected"#, #"client_secret: [redacted] rejected"#),
            (#"API key: abc, try again"#, #"API key: [redacted], try again"#),
            (#"password = "two words" rejected"#, #"password = [redacted] rejected"#),
            (#"token=abc rejected"#, #"token=[redacted] rejected"#),
        ] {
            XCTAssertEqual(LLMError.sanitizedDetail(raw), expected)
        }
        for useful in [
            #"{"max_tokens": "4096", "model": "x"}"#,
            #"Unexpected token '<' at position 5"#,
            #"Invalid token: expected a string"#,
            #"Authorization header is missing"#,
            #"max_tokens: 4096 is above the limit"#,
            #"API keys: 3 allowed"#,
            #"password: must be at least 8 characters"#,
            #"secretary: ana"#,
            #"Invalid API key provided"#,
        ] {
            XCTAssertEqual(LLMError.sanitizedDetail(useful), useful)
        }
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

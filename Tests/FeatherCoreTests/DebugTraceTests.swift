import XCTest
@testable import FeatherCore

final class DebugTraceTests: XCTestCase {
    func testNamesTheFileFromTheUTCInstant() {
        XCTAssertEqual(DebugTrace.fileName(epochMilliseconds: 0), "1970-01-01T00-00-00Z.md")
        XCTAssertEqual(DebugTrace.fileName(epochMilliseconds: 1_796_822_317_886), "2026-12-09T13-18-37Z.md")
        XCTAssertEqual(DebugTrace.fileName(epochMilliseconds: 1_796_847_245_000), "2026-12-09T20-14-05Z.md")
    }

    func testStampsEveryLineWithHoursMinutesSecondsAndMillis() {
        XCTAssertEqual(DebugTrace.timestamp(epochMilliseconds: 0), "00:00:00.000")
        XCTAssertEqual(DebugTrace.timestamp(epochMilliseconds: 1_796_847_245_123), "20:14:05.123")
        XCTAssertEqual(
            DebugTrace.line(epochMilliseconds: 1_796_847_245_123, event: "open", detail: "version=1.0.15"),
            "20:14:05.123 open version=1.0.15\n"
        )
        XCTAssertEqual(
            DebugTrace.line(epochMilliseconds: 1_796_847_245_123, event: "done", detail: ""),
            "20:14:05.123 done\n"
        )
    }

    func testKeepsOneEventOnOneLine() {
        XCTAssertEqual(DebugTrace.quote("oi\nmundo"), "\"oi\\nmundo\"")
        XCTAssertEqual(DebugTrace.quote("diz \"não\""), "\"diz \\\"não\\\"\"")
        XCTAssertEqual(DebugTrace.quote("a\r\nb"), "\"a\\nb\"")
    }

    func testCountsCharactersNotBytes() {
        XCTAssertEqual(DebugTrace.characters("ação"), 4)
        XCTAssertEqual(DebugTrace.characters(""), 0)
    }

    func testReadsOnlyTheHostOfABaseURL() {
        XCTAssertEqual(DebugTrace.host("https://feather-api.rxmos.dev"), "feather-api.rxmos.dev")
        XCTAssertEqual(DebugTrace.host("https://api.openai.com/v1"), "api.openai.com")
        XCTAssertEqual(DebugTrace.host("http://127.0.0.1:8787/v1"), "127.0.0.1:8787")
        XCTAssertEqual(DebugTrace.host(""), "")
    }

    func testPutsTheFileInTheDevLogsFolder() {
        let path = DebugTrace.path(for: URL(fileURLWithPath: "/repo"), epochMilliseconds: 0)
        XCTAssertEqual(path.path, "/repo/dev-logs/1970-01-01T00-00-00Z.md")
    }
}

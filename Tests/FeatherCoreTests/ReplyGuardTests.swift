import XCTest
@testable import FeatherCore

/// The decisions that used to fail silently: an empty reply was announced as "Reply ready." with
/// nothing to insert, and a reply that repeated the other person was shown as the user's own text.
final class ReplyGuardTests: XCTestCase {
    private let ana = "[16:07, 12/9/2026] Ana Laura: Pq eu nunca precisei dele e ele me enche justamente o saco nisso"
    private let anaText = "Pq eu nunca precisei dele e ele me enche justamente o saco nisso"
    private let echo = "Eu não preciso dele pra nada. Ele só me enche o saco."
    private let reply = "Nossa, sério? Então nem liga pra ele, você não precisa disso."

    private func whatsapp(_ windowText: String) -> ScreenContext {
        ScreenContext(appName: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", windowTitle: "WhatsApp", windowText: windowText)
    }

    private func guardInChat() -> ReplyGuard {
        ReplyGuard(instruction: "responde", context: whatsapp(ana), options: ContextOptions())
    }

    func testAnEmptyFirstReplyIsGeneratedAgainWithANote() {
        var replyGuard = guardInChat()
        XCTAssertEqual(replyGuard.check(raw: "", suggestion: "", answer: ""), .retry(note: ReplyGuard.emptyRetryNote))
        XCTAssertEqual(replyGuard.attempts, 1)
        XCTAssertNil(replyGuard.echoReport)
        XCTAssertEqual(replyGuard.check(raw: reply, suggestion: reply, answer: ""), .use)
    }

    func testTwoEmptyRepliesFailInsteadOfShowingNothing() {
        var replyGuard = guardInChat()
        XCTAssertEqual(replyGuard.check(raw: "", suggestion: "", answer: ""), .retry(note: ReplyGuard.emptyRetryNote))
        XCTAssertEqual(replyGuard.check(raw: "  \n ", suggestion: "  \n ", answer: "\n"), .fail(.empty))
        XCTAssertEqual(replyGuard.attempts, ReplyGuard.maxAttempts)
    }

    func testAnEchoIsGeneratedAgainOnceWithTheContactName() {
        var replyGuard = guardInChat()
        guard case .retry(let note) = replyGuard.check(raw: echo, suggestion: echo, answer: "") else {
            return XCTFail("the echo was not caught")
        }
        XCTAssertTrue(note.contains("repeated a message from Ana Laura"))
        XCTAssertGreaterThanOrEqual(replyGuard.echoReport?.firstSimilarity ?? 0, 60)
    }

    func testTwoEchoedRepliesFailInsteadOfAcceptingTheCopy() {
        var replyGuard = guardInChat()
        guard case .retry = replyGuard.check(raw: echo, suggestion: echo, answer: "") else {
            return XCTFail("the first echo was not caught")
        }
        XCTAssertEqual(replyGuard.check(raw: anaText, suggestion: anaText, answer: ""), .fail(.echoed))
        XCTAssertEqual(replyGuard.attempts, ReplyGuard.maxAttempts)
    }

    func testAnEchoFollowedByAnEmptyReplyFails() {
        var replyGuard = guardInChat()
        guard case .retry = replyGuard.check(raw: echo, suggestion: echo, answer: "") else {
            return XCTFail("the echo was not caught")
        }
        XCTAssertEqual(replyGuard.check(raw: "", suggestion: "", answer: ""), .fail(.empty))
    }

    func testAnEmptyReplyFollowedByAnEchoFailsWithoutAThirdAttempt() {
        var replyGuard = guardInChat()
        XCTAssertEqual(replyGuard.check(raw: "", suggestion: "", answer: ""), .retry(note: ReplyGuard.emptyRetryNote))
        XCTAssertEqual(replyGuard.check(raw: echo, suggestion: echo, answer: ""), .fail(.echoed))
        XCTAssertEqual(replyGuard.attempts, ReplyGuard.maxAttempts)
    }

    func testARealReplyIsUsedWithoutRetrying() {
        var replyGuard = guardInChat()
        XCTAssertEqual(replyGuard.check(raw: reply, suggestion: reply, answer: ""), .use)
        XCTAssertEqual(replyGuard.attempts, 1)
        XCTAssertNil(replyGuard.echoReport)
    }

    /// An assistant-mode reply that only answers the user's question is not an empty one.
    func testAnAnswerWithoutASuggestionIsNotAnEmptyReply() {
        var replyGuard = guardInChat()
        let raw = "<answer>Lisbon is on UTC+0.</answer>"
        XCTAssertEqual(replyGuard.check(raw: raw, suggestion: "", answer: "Lisbon is on UTC+0."), .use)
        XCTAssertEqual(replyGuard.attempts, 1)
    }

    func testCopyRequestsAreNeverTreatedAsEchoes() {
        var translate = ReplyGuard(instruction: "traduz pro inglês", context: whatsapp(ana), options: ContextOptions())
        XCTAssertEqual(translate.check(raw: echo, suggestion: echo, answer: ""), .use)
        XCTAssertNil(translate.echoReport)
    }

    func testTheFirstAttemptIsKeptForAFailedRetry() {
        var replyGuard = guardInChat()
        guard case .retry = replyGuard.check(raw: echo, suggestion: echo, answer: "") else {
            return XCTFail("the echo was not caught")
        }
        XCTAssertEqual(replyGuard.firstAttempt, echo)
        XCTAssertEqual(replyGuard.check(raw: reply, suggestion: reply, answer: ""), .use)
        XCTAssertNil(replyGuard.firstAttempt)
    }
}

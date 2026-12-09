import XCTest
@testable import FeatherCore

final class EchoGuardTests: XCTestCase {
    private let ana = "[16:07, 12/9/2026] Ana Laura: Pq eu nunca precisei dele e ele me enche justamente o saco nisso"
    private let anaText = "Pq eu nunca precisei dele e ele me enche justamente o saco nisso"
    private let echo = "Eu não preciso dele pra nada. Ele só me enche o saco."
    private let reply = "Nossa, sério? Então nem liga pra ele, você não precisa disso."

    private func whatsapp(_ windowText: String) -> ScreenContext {
        ScreenContext(appName: "WhatsApp", bundleID: "net.whatsapp.WhatsApp", windowTitle: "WhatsApp", windowText: windowText)
    }

    func testReadsWhatsAppSenderHeaders() {
        XCTAssertEqual(EchoDetector.parseLine(ana), SenderMessage(sender: "Ana Laura", text: anaText))
        XCTAssertEqual(EchoDetector.parseLine("Ana Laura: oi"), SenderMessage(sender: "Ana Laura", text: "oi"))
        XCTAssertEqual(EchoDetector.parseLine("Você: tudo bem?")?.sender, "Você")
        XCTAssertNil(EchoDetector.parseLine("Obs: traz o carregador"))
        XCTAssertNil(EchoDetector.parseLine("https://example.com"))
        XCTAssertNil(EchoDetector.parseLine("Reunião às 16:07 hoje"))
        XCTAssertNil(EchoDetector.parseLine("a gente se vê: amanhã"))
    }

    func testTheContactIsWhoeverSentTheMessages() {
        let context = whatsapp("Ana Laura\nonline\n\(ana)\n[16:08, 12/9/2026] Você: Sério? Por quê?")
        let conversation = EchoDetector.analyze(instruction: "responde", context: context, options: ContextOptions())
        XCTAssertEqual(conversation.contact, "Ana Laura")
        XCTAssertTrue(conversation.isChat)
        XCTAssertTrue(conversation.otherMessages.contains(anaText))
        XCTAssertFalse(conversation.otherMessages.contains { $0.contains("Sério") })
    }

    func testAPastedMessageInTheInstructionBelongsToItsSender() {
        let conversation = EchoDetector.analyze(instruction: ana, context: ScreenContext(), options: ContextOptions())
        XCTAssertEqual(conversation.contact, "Ana Laura")
        XCTAssertTrue(conversation.reminder?.contains("never repeat or rephrase Ana Laura's messages") == true)
    }

    func testTheUsersDraftIsNeverSomeoneElsesMessage() {
        var context = whatsapp("Ana Laura\nvou chegar uns dez minutos atrasado hoje")
        context.focusedText = "vou chegar uns dez minutos atrasado hoje"
        XCTAssertTrue(EchoDetector.analyze(instruction: "melhora", context: context, options: ContextOptions()).otherMessages.isEmpty)
    }

    func testAMailWindowIsNotAChat() {
        let context = ScreenContext(appName: "Mail", windowTitle: "Re: meeting")
        let conversation = EchoDetector.analyze(instruction: "reply", context: context, options: ContextOptions())
        XCTAssertFalse(conversation.isConversation)
        XCTAssertNil(conversation.reminder)
    }

    func testCatchesTheReportedEcho() {
        let found = EchoDetector.findEcho(reply: echo, messages: [anaText])
        XCTAssertNotNil(found)
        XCTAssertGreaterThan(found?.similarity ?? 0, 0.6)
        XCTAssertNotNil(EchoDetector.findEcho(reply: anaText, messages: [anaText]))
    }

    func testARealReplyIsNotAnEcho() {
        XCTAssertNil(EchoDetector.findEcho(reply: reply, messages: [anaText]))
        XCTAssertNil(EchoDetector.findEcho(reply: "Kkkk entendi", messages: [anaText]))
        XCTAssertNil(EchoDetector.findEcho(
            reply: "I've followed your team's work for years, and I want to help build products people rely on every day.",
            messages: ["Why do you want to work here?"]
        ))
    }

    func testCopyRequestsAreRecognized() {
        XCTAssertTrue(EchoDetector.asksForCopy("reescreve isso"))
        XCTAssertTrue(EchoDetector.asksForCopy("traduz pro inglês"))
        XCTAssertTrue(EchoDetector.asksForCopy("translate this"))
        XCTAssertFalse(EchoDetector.asksForCopy("responde"))
        XCTAssertFalse(EchoDetector.asksForCopy("não sei o que responder pra ela"))
    }

    func testTheGuardRetriesAnEchoOnceAndAcceptsARealReply() {
        var echoGuard = EchoGuard(instruction: "responde", context: whatsapp(ana), options: ContextOptions())
        guard case .retry(let note) = echoGuard.check(raw: echo, suggestion: echo) else {
            return XCTFail("the echo was not caught")
        }
        XCTAssertTrue(note.contains("repeated a message from Ana Laura"))
        XCTAssertEqual(echoGuard.firstAttempt, echo)
        XCTAssertEqual(echoGuard.check(raw: reply, suggestion: reply), .accept)
        XCTAssertGreaterThanOrEqual(echoGuard.report?.firstSimilarity ?? 0, 60)
        XCTAssertNil(echoGuard.report?.retrySimilarity)
        XCTAssertEqual(echoGuard.report?.keptFirst, false)
    }

    func testWhenBothAttemptsEchoTheLessSimilarOneIsKept() {
        var echoGuard = EchoGuard(instruction: "responde", context: whatsapp(ana), options: ContextOptions())
        guard case .retry = echoGuard.check(raw: echo, suggestion: echo) else { return XCTFail("no retry") }
        XCTAssertEqual(echoGuard.check(raw: anaText, suggestion: anaText), .useFirst(echo))
        XCTAssertEqual(echoGuard.report?.keptFirst, true)
        XCTAssertGreaterThan(echoGuard.report?.retrySimilarity ?? 0, echoGuard.report?.firstSimilarity ?? 100)
        // Never a third attempt.
        XCTAssertEqual(echoGuard.check(raw: echo, suggestion: echo), .accept)
    }

    func testTheGuardStaysOutOfCopyRequestsAndRealReplies() {
        var translate = EchoGuard(instruction: "traduz pro inglês", context: whatsapp(ana), options: ContextOptions())
        XCTAssertEqual(translate.check(raw: echo, suggestion: echo), .accept)
        var real = EchoGuard(instruction: "responde", context: whatsapp(ana), options: ContextOptions())
        XCTAssertEqual(real.check(raw: reply, suggestion: reply), .accept)
        XCTAssertNil(real.report)
    }

    func testTheCorrectionNamesTheContact() {
        let text = EchoDetector.correction(for: Echo(message: "Pq eu nunca precisei dele", similarity: 0.7), contact: "Ana Laura")
        XCTAssertTrue(text.contains("repeated a message from Ana Laura (\"Pq eu nunca precisei dele\")"))
        XCTAssertTrue(text.contains("Write the user's own reply to Ana Laura now"))
    }

    /// In a chat, the turn ends with the instruction and then a reminder naming the contact.
    func testAChatTurnEndsWithAReminderAboutTheContact() {
        let context = whatsapp("Ana Laura\n\(ana)")
        let first = PromptBuilder.request(instruction: "responde", context: context, options: ContextOptions(), model: "model")
        XCTAssertTrue(first.turns.last?.text.hasSuffix("My instruction: responde\n\nReminder: the user is talking to Ana Laura. Messages from Ana Laura are theirs, never the user's. Write the user's own next message to Ana Laura; never repeat or rephrase Ana Laura's messages.") == true)

        let followUp = PromptBuilder.request(
            instruction: "mais curto",
            context: context,
            options: ContextOptions(),
            history: [Exchange(instruction: "responde", result: "Sério?")],
            model: "model"
        )
        XCTAssertTrue(followUp.turns.last?.text.hasPrefix("mais curto\n\nReminder: the user is talking to Ana Laura.") == true)

        let translate = PromptBuilder.request(instruction: "traduz a mensagem dela", context: context, options: ContextOptions(), model: "model")
        XCTAssertFalse(translate.turns.last?.text.contains("Reminder:") == true)
        let mail = PromptBuilder.request(instruction: "reply formally", context: ScreenContext(), options: ContextOptions(), model: "model")
        XCTAssertTrue(mail.turns.last?.text.hasSuffix("My instruction: reply formally") == true)
    }
}

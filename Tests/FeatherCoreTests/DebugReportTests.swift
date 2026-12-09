import XCTest
@testable import FeatherCore

final class DebugReportTests: XCTestCase {
    private func fields(
        _ context: ScreenContext,
        options: ContextOptions = ContextOptions(),
        image: DebugImage? = nil,
        late: Bool = false
    ) -> [DebugField] {
        DebugFields.fields(context: context, options: options, image: image, late: late)
    }

    private func field(_ fields: [DebugField], _ kind: DebugField.Kind) -> DebugField {
        fields.first { $0.kind == kind }!
    }

    func testEveryContextSourceSaysIncludedEmptyOrOff() {
        let context = ScreenContext(
            appName: "Mail",
            bundleID: "com.apple.mail",
            windowTitle: "Inbox",
            focusedText: "Draft",
            selectedText: "Selected",
            windowText: "Body"
        )
        let all = fields(context, image: DebugImage(bytes: 1_200, width: 1280, height: 800))
        XCTAssertEqual(field(all, .app).state, .included)
        XCTAssertEqual(field(all, .windowTitle).state, .included)
        XCTAssertEqual(field(all, .selectedText).state, .included)
        XCTAssertEqual(field(all, .focusedText).state, .included)
        XCTAssertEqual(field(all, .windowText).state, .included)
        XCTAssertEqual(field(all, .screenshot).state, .included)

        let off = fields(
            context,
            options: ContextOptions(
                includeApp: false,
                includeFocusedText: false,
                includeSelection: false,
                includeWindowText: false,
                includeWindow: false
            ),
            image: DebugImage(bytes: 1_200)
        )
        for field in off {
            XCTAssertEqual(field.state, .off, "\(field.kind) should be off")
        }

        let empty = fields(ScreenContext(), image: nil)
        XCTAssertEqual(field(empty, .app).state, .empty)
        XCTAssertEqual(field(empty, .windowText).state, .empty)
        XCTAssertEqual(field(empty, .screenshot).state, .empty)
    }

    func testTheCutAtEightThousandCharactersIsReported() {
        let long = String(repeating: "a", count: PromptBuilder.maxFieldCharacters + 25)
        let all = fields(ScreenContext(windowText: long))
        XCTAssertEqual(field(all, .windowText).detail, .some(.characters(count: PromptBuilder.maxFieldCharacters, cut: true, partial: false)))

        let short = fields(ScreenContext(windowText: "Hi"))
        XCTAssertEqual(field(short, .windowText).detail, .some(.characters(count: 2, cut: false, partial: false)))

        let partial = fields(ScreenContext(windowText: "Hi", windowTextWasTruncated: true))
        XCTAssertEqual(field(partial, .windowText).detail, .some(.characters(count: 2, cut: false, partial: true)))
    }

    func testFocusedTextEqualToTheSelectionIsNotSentTwice() {
        let all = fields(ScreenContext(focusedText: "Same", selectedText: "Same"))
        XCTAssertEqual(field(all, .selectedText).state, .included)
        XCTAssertEqual(field(all, .focusedText).state, .empty)
    }

    func testAScreenshotThatMissedTheRequestSaysSo() {
        let late = fields(ScreenContext(), image: nil, late: true)
        XCTAssertEqual(field(late, .screenshot).state, .empty)
        XCTAssertEqual(field(late, .screenshot).detail, .some(.notReady))

        let notCaptured = fields(ScreenContext(), image: nil, late: false)
        XCTAssertNil(field(notCaptured, .screenshot).detail)
    }

    func testReadsTheProxyDebugHeaders() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://feather-api.example/v1/chat/completions")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: [
                "X-Feather-Debug-Provider": "opencode-go",
                "X-Feather-Debug-Model": "deepseek-v4.1-flash",
                "X-Feather-Debug-Image": "forwarded",
                "X-Feather-Debug-Image-Bytes": "143200",
                "X-Feather-Debug-Attempts": "workers-ai:daily_limit,opencode-go:ok",
            ]
        ))
        let server = try XCTUnwrap(DebugServer(response: response))
        XCTAssertEqual(server.provider, "opencode-go")
        XCTAssertEqual(server.model, "deepseek-v4.1-flash")
        XCTAssertEqual(server.image, "forwarded")
        XCTAssertEqual(server.imageBytes, 143_200)
        XCTAssertEqual(server.attempts, ["workers-ai:daily_limit", "opencode-go:ok"])
    }

    func testAResponseWithoutDebugHeadersReportsNothing() throws {
        let response = try XCTUnwrap(HTTPURLResponse(
            url: URL(string: "https://api.openai.com/v1/chat/completions")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "text/event-stream"]
        ))
        XCTAssertNil(DebugServer(response: response))
    }

    func testTheImageReadAsksAboutTheSameContextWithoutChangingTheReplyPrompt() {
        XCTAssertFalse(DebugPrompt.describe.isEmpty)
        XCTAssertFalse(DebugPrompt.describeInstruction.isEmpty)
        // The reply's system prompt is untouched by the debug mode.
        XCTAssertFalse(PromptBuilder.systemPrompt.contains("another assistant was given"))
    }
}

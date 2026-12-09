import AppKit
import FeatherCore
import os
import SwiftUI

/// State shown by `PromptView` for one hotkey invocation.
@MainActor
final class PromptSession: ObservableObject {
    enum CaptureStatus {
        case readingScreen
        case capturingWindow
    }

    @Published var instruction = ""
    @Published var result = ""
    @Published var streamingResult = ""
    /// What Feather says to the user, in assistant mode only; `result` is the text to insert.
    @Published var answer = ""
    @Published var streamingAnswer = ""
    @Published var isGenerating = false
    @Published var generationStartedAt: Date?
    @Published var errorMessage: String?
    @Published var notice: String?
    /// Whether `notice` reports something done, such as a copy, rather than something to review.
    @Published var noticeIsSuccess = false
    /// No provider is connected yet, so the panel only offers to open Settings.
    @Published var needsSetup = false
    @Published var context = ScreenContext()
    @Published var isCapturing = false
    @Published var captureStatus: CaptureStatus?
    @Published var options = ContextOptions()
    /// The last instruction was a question on a connection that only assists typing.
    @Published var suggestsPlus = false
    /// The app Insert pastes into; nil when the reply goes to Feather's own window or nowhere.
    @Published var insertTarget: String?
    /// Bumped on every show so the view re-focuses its text field.
    @Published var focusToken = 0
    /// How many times the shortcut has read the screen for this conversation.
    @Published var captureCount = 0
    /// How many recent conversations ↑ can bring back.
    @Published var recentCount = 0

    var history: [Exchange] = []
    var lastInstruction = ""
    /// Which recent conversation ↑ brought back: nil is this panel's own, 0 the newest saved one.
    @Published var browsingIndex: Int?
    @Published var browsingCount = 0
    /// This panel's own conversation, put back when ↓ returns to it.
    var ownConversation: SavedConversation?
    /// The saved conversation shown or refined here, replaced when this one is saved.
    var restoredFrom: SavedConversation?
    /// The turn state before the running generation, restored when it is cancelled.
    var turnBeforeGeneration: (history: [Exchange], lastInstruction: String)?
    var sessionID = UUID().uuidString
    var isSuspendedForRecapture = false
    /// When and over which app the panel was hidden for a recapture.
    var suspendedAt: Date?
    var suspendedAppPID: pid_t?
    /// Whether the target's focused field takes a password.
    var focusedFieldIsSecure = false
    /// The last request went without the screenshot because it was not ready within
    /// `PromptTurn.screenshotWait`.
    var screenshotSkipped = false
    /// What the panel's Debug section shows. In memory only; nil unless an admin turned it on.
    @Published var debug: DebugSnapshot?

    /// Clears the conversation but keeps what was captured, so a new one starts on the same screen.
    func startNewConversation() {
        instruction = ""
        result = ""
        streamingResult = ""
        answer = ""
        streamingAnswer = ""
        isGenerating = false
        generationStartedAt = nil
        errorMessage = nil
        notice = nil
        noticeIsSuccess = false
        suggestsPlus = false
        history = []
        lastInstruction = ""
        browsingIndex = nil
        browsingCount = 0
        ownConversation = nil
        restoredFrom = nil
        turnBeforeGeneration = nil
        screenshotSkipped = false
        debug = nil
        sessionID = UUID().uuidString
        focusToken += 1
    }

    func reset(includeWindow: Bool) {
        instruction = ""
        result = ""
        streamingResult = ""
        answer = ""
        streamingAnswer = ""
        isGenerating = false
        generationStartedAt = nil
        errorMessage = nil
        notice = nil
        noticeIsSuccess = false
        needsSetup = false
        context = ScreenContext()
        isCapturing = false
        captureStatus = nil
        options = ContextOptions(includeApp: true, includeFocusedText: true, includeWindow: includeWindow)
        suggestsPlus = false
        insertTarget = nil
        history = []
        lastInstruction = ""
        browsingIndex = nil
        browsingCount = 0
        ownConversation = nil
        restoredFrom = nil
        turnBeforeGeneration = nil
        sessionID = UUID().uuidString
        isSuspendedForRecapture = false
        suspendedAt = nil
        suspendedAppPID = nil
        focusedFieldIsSecure = false
        screenshotSkipped = false
        debug = nil
        captureCount = 0
        recentCount = 0
    }
}

@MainActor
final class PromptController: NSObject, NSWindowDelegate {
    /// Timings only; screen content, instructions, and responses are never logged.
    private static let timingLogger = Logger(subsystem: "com.feather.app", category: "generation")

    private let credentialStore: any CredentialStore
    private let openSettings: () -> Void
    private let session = PromptSession()
    /// Dev-only trace of this panel invocation; nil in release builds.
    private var trace: DebugTrace?
    private let recentConversations = RecentConversationStore.shared
    private lazy var panel: PromptPanel = makePanel()
    private var targetApp: NSRunningApplication?
    /// Feather's own window that was key when the shortcut was pressed, such as the welcome
    /// guide's practice box. Replies go straight into its field: ⌘V posted to Feather itself
    /// pastes nowhere, because the menu-bar app has no Edit menu.
    private weak var ownWindow: NSWindow?
    private var captureTask: Task<Void, Never>?
    private var screenshotTask: Task<Void, Never>?
    /// True while `screenshotTask` is taking the screenshot; a submitted prompt waits for it, up to
    /// `PromptTurn.screenshotWait`.
    private var screenshotPending = false
    private var generationTask: Task<Void, Never>?
    /// The on-demand "What does the AI see?" request, kept apart from the reply.
    private var visionTask: Task<Void, Never>?
    private var noticeTask: Task<Void, Never>?
    private var keyMonitor: Any?
    private var isPresenting = false

    init(credentialStore: any CredentialStore = KeychainCredentialStore.shared, openSettings: @escaping () -> Void) {
        self.credentialStore = credentialStore
        self.openSettings = openSettings
        super.init()
    }

    func toggle() {
        if panel.isVisible || isPresenting {
            suspendForRecapture()
        } else {
            show()
        }
    }

    // MARK: Showing

    private func show() {
        // Settings > Replies changed on another computer reach this one by the next reply.
        ReplySettingsSync.shared.pull(throttled: true)
        // Remember the target before the panel takes keyboard focus.
        let front = NSWorkspace.shared.frontmostApplication
        let isFeather = front?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        targetApp = isFeather ? nil : front
        ownWindow = isFeather ? NSApp.keyWindow : nil

        let settings = FeatherCore.Settings.current()
        guard settings.hasCredentials(using: credentialStore) else {
            showSetupNeeded()
            return
        }
        if session.isSuspendedForRecapture {
            let sameApp = targetApp?.processIdentifier == session.suspendedAppPID
            let hiddenFor = session.suspendedAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if !PromptTurn.resumesSuspendedSession(sameApp: sameApp, suspendedFor: hiddenFor) {
                // A reply still running for the other app is dropped rather than shown here.
                cancelGeneration()
                session.isSuspendedForRecapture = false
            }
        }
        if !session.isSuspendedForRecapture {
            saveConversation()
            session.reset(includeWindow: settings.includeScreenshot)
        } else {
            session.options.includeWindow = settings.includeScreenshot
        }
        session.insertTarget = targetApp?.localizedName
        session.recentCount = recentConversations.conversations.count
        isPresenting = true
        // Connecting can take seconds on a cold or flaky network; do it while the user types.
        let provider = settings.makeProvider()
        Task.detached(priority: .utility) { await provider.preconnect() }
        startCapture(includeScreenshot: settings.includeScreenshot)
    }

    /// Without a provider there is nothing to generate with, so nothing is captured: the panel
    /// says what is missing and Return opens Settings.
    private func showSetupNeeded() {
        cancelGeneration()
        saveConversation()
        session.reset(includeWindow: false)
        session.needsSetup = true
        if let screen = screenUnderPointer() { panel.position(on: screen) }
        isPresenting = true
        presentPanel()
    }

    /// Closes the panel and discards everything captured for this invocation.
    func close() {
        noticeTask?.cancel()
        generationTask?.cancel()
        captureTask?.cancel()
        screenshotTask?.cancel()
        visionTask?.cancel()
        noticeTask = nil
        generationTask = nil
        captureTask = nil
        screenshotTask = nil
        visionTask = nil
        screenshotPending = false
        removeKeyMonitor()
        isPresenting = false
        panel.orderOut(nil)
        restoreOwnWindow()
        rollBackGeneration()
        saveConversation()
        session.reset(includeWindow: false)
    }

    // MARK: Recent conversations

    private var currentConversation: SavedConversation? {
        RecentConversations.conversation(
            history: session.history,
            lastInstruction: session.lastInstruction,
            answer: session.answer,
            result: session.result
        )
    }

    /// Keeps the finished conversation on this computer for ↑. Screen context is not part of it.
    private func saveConversation() {
        guard !session.isGenerating, let conversation = currentConversation else { return }
        recentConversations.save(conversation, restoredFrom: session.restoredFrom)
    }

    /// ↑ and ↓ with an empty field move through recent conversations. Returns false when there is
    /// nowhere to go, so the key keeps its usual meaning.
    private func browse(_ direction: RecentConversations.Direction) -> Bool {
        guard session.instruction.isEmpty, !session.isGenerating, !session.needsSetup else { return false }
        let saved = recentConversations.conversations
        let index = RecentConversations.browse(from: session.browsingIndex, direction, count: saved.count)
        guard index != session.browsingIndex else { return false }
        if session.browsingIndex == nil {
            session.ownConversation = currentConversation
        }
        let shown = index.map { saved[$0] } ?? session.ownConversation
        session.history = shown?.history ?? []
        session.lastInstruction = shown?.lastInstruction ?? ""
        session.answer = shown?.answer ?? ""
        session.result = shown?.result ?? ""
        session.restoredFrom = index.map { saved[$0] }
        session.browsingIndex = index
        session.browsingCount = saved.count
        session.errorMessage = nil
        session.notice = nil
        session.suggestsPlus = false
        return true
    }

    /// Hides the panel without discarding the task, allowing the user to scroll and capture again.
    /// A running generation keeps going, so clicking away to reread the conversation loses nothing.
    /// Only the same app, within `PromptTurn.resumeWindow`, picks the session up again.
    private func suspendForRecapture() {
        captureTask?.cancel()
        screenshotTask?.cancel()
        visionTask?.cancel()
        captureTask = nil
        screenshotTask = nil
        visionTask = nil
        screenshotPending = false
        session.debug?.vision.isLoading = false
        removeKeyMonitor()
        session.isCapturing = false
        session.captureStatus = nil
        session.isSuspendedForRecapture = !session.needsSetup
        session.suspendedAt = .now
        session.suspendedAppPID = targetApp?.processIdentifier
        isPresenting = false
        panel.orderOut(nil)
        restoreOwnWindow()
    }

    /// Gives the keyboard back to Feather's own window; closing a key panel does not.
    private func restoreOwnWindow() {
        guard NSApp.isActive, let ownWindow, ownWindow.isVisible else { return }
        ownWindow.makeKeyAndOrderFront(nil)
    }

    private func makePanel() -> PromptPanel {
        let panel = PromptPanel.make()
        let hosting = NSHostingController(
            rootView: PromptView(
                session: session,
                submit: { [weak self] in self?.submit() },
                insertResult: { [weak self] in self?.insert() },
                copyResult: { [weak self] in self?.copyResult() },
                retryResult: { [weak self] in self?.regenerate() },
                newConversation: { [weak self] in self?.startNewConversation() },
                cancelGeneration: { [weak self] in self?.cancelGeneration() },
                describeImage: { [weak self] in self?.describeImage() },
                openSettings: { [weak self] in self?.openSettingsFromPanel() },
                showRecent: { [weak self] in _ = self?.browse(.older) }
            )
        )
        hosting.sizingOptions = [.preferredContentSize]
        panel.contentViewController = hosting
        panel.delegate = self
        return panel
    }

    private func startCapture(includeScreenshot: Bool) {
        guard let app = targetApp else {
            if let screen = screenUnderPointer() { panel.position(on: screen) }
            presentPanel()
            return
        }
        session.context.appName = app.localizedName
        session.context.bundleID = app.bundleIdentifier
        session.isCapturing = true
        session.captureStatus = .readingScreen
        let pid = app.processIdentifier
        let captureStarted = Date()
        trace = DebugTrace()
        trace?.event("open", Self.openLine(settings: FeatherCore.Settings.current(), sessionID: session.sessionID))
        captureTask = Task { [weak self] in
            // Open the panel as soon as the window's position is known; the field stays disabled
            // while the window text is read, which can take up to the capture budget.
            let frame = await Task.detached { AccessibilityContext.windowFrame(pid: pid) }.value
            guard let self, !Task.isCancelled else { return }
            if let frame, let primaryScreen {
                let appKitFrame = PanelPlacement.appKitFrame(fromAccessibilityFrame: frame, primaryScreenFrame: primaryScreen.frame)
                let screen = screen(intersecting: appKitFrame) ?? primaryScreen
                panel.position(on: screen, windowFrame: appKitFrame)
            } else {
                if let screen = screenUnderPointer() { panel.position(on: screen) }
            }
            presentPanel()

            let snapshot = await Task.detached { AccessibilityContext.capture(pid: pid) }.value
            guard !Task.isCancelled else { return }
            session.context.windowTitle = snapshot.windowTitle ?? session.context.windowTitle
            session.context.focusedText = snapshot.focusedText ?? session.context.focusedText
            session.context.selectedText = snapshot.selectedText ?? session.context.selectedText
            session.context.windowText = PromptTurn.mergeWindowText(snapshot.windowText, with: session.context.windowText)
            session.context.windowTextWasTruncated = session.context.windowTextWasTruncated || snapshot.windowTextWasTruncated
            session.context.focusIsInTextField = session.context.focusIsInTextField || snapshot.focusIsInTextField
            session.focusedFieldIsSecure = snapshot.focusedFieldIsSecure
            session.captureCount += 1
            trace?.event("capture", Self.captureLine(session.context, elapsed: Date().timeIntervalSince(captureStarted)))
            if includeScreenshot {
                session.captureStatus = .capturingWindow
                // A screenshot improves visual context but must not hold a submitted prompt for
                // long: `run()` waits for it only up to `PromptTurn.screenshotWait`.
                screenshotPending = true
                screenshotTask = Task { [weak self] in
                    let jpeg = await WindowCapture.captureJPEG(pid: pid, title: snapshot.windowTitle, frame: snapshot.windowFrame)
                    guard let self, !Task.isCancelled else { return }
                    screenshotPending = false
                    session.context.screenshotJPEG = jpeg
                    session.isCapturing = false
                    session.captureStatus = nil
                    trace?.event("capture", "image=\(Self.imageLine(jpeg)) late=1")
                }
            } else {
                session.isCapturing = false
                session.captureStatus = nil
            }
        }
    }

    private var primaryScreen: NSScreen? {
        // NSScreen.main follows keyboard focus; AX's top-left origin is anchored to the primary display.
        NSScreen.screens.first
    }

    private func screen(intersecting frame: CGRect) -> NSScreen? {
        NSScreen.screens.first(where: { $0.frame.intersects(frame) })
    }

    private func screenUnderPointer() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? primaryScreen
    }

    private func presentPanel() {
        guard isPresenting else { return }
        isPresenting = false
        panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 1 : 0
        panel.makeKeyAndOrderFront(nil)
        session.isSuspendedForRecapture = false
        installKeyMonitor()
        session.focusToken += 1

        guard panel.alphaValue == 0 else { return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 1
        }
    }

    // MARK: Actions

    private func submit() {
        if session.needsSetup {
            openSettingsFromPanel()
            return
        }
        switch PromptTurn.submission(instruction: session.instruction, result: session.result, answer: session.answer, isGenerating: session.isGenerating) {
        case .generate(let text): generate(text)
        case .insert: insert()
        case .copy: copyResult()
        case .none: break
        }
    }

    private func openSettingsFromPanel() {
        close()
        openSettings()
    }

    /// A new instruction after a result refines that result.
    private func generate(_ instruction: String) {
        session.turnBeforeGeneration = (session.history, session.lastInstruction)
        session.history = PromptTurn.history(
            session.history,
            lastInstruction: session.lastInstruction,
            result: AssistantReply(answer: session.answer, suggestion: session.result).raw,
            isGenerating: session.isGenerating
        )
        session.lastInstruction = instruction
        session.instruction = ""
        // A refined conversation is this panel's own again, and replaces the one it came from.
        session.browsingIndex = nil
        run()
    }

    /// Saves this conversation for ↑ and starts a new one on the same screen.
    private func startNewConversation() {
        guard !session.needsSetup else { return }
        noticeTask?.cancel()
        noticeTask = nil
        cancelGeneration()
        saveConversation()
        session.startNewConversation()
        session.recentCount = recentConversations.conversations.count
    }

    private func regenerate() {
        guard !session.lastInstruction.isEmpty, !session.isGenerating else { return }
        session.turnBeforeGeneration = (session.history, session.lastInstruction)
        run()
    }

    /// Stops the stream, keeps the previous result, and puts the instruction back for editing.
    private func cancelGeneration() {
        guard session.isGenerating else { return }
        generationTask?.cancel()
        generationTask = nil
        rollBackGeneration()
    }

    /// Undoes the running generation's turn and puts its instruction back in the field.
    private func rollBackGeneration() {
        guard session.isGenerating else { return }
        let instruction = session.lastInstruction
        if let previous = session.turnBeforeGeneration {
            session.history = previous.history
            session.lastInstruction = previous.lastInstruction
        }
        session.turnBeforeGeneration = nil
        session.streamingResult = ""
        session.streamingAnswer = ""
        session.generationStartedAt = nil
        session.isGenerating = false
        if session.instruction.isEmpty {
            session.instruction = instruction
        }
    }

    /// A failed generation leaves the panel as it was before, with the instruction back in the
    /// field, so Return tries again.
    private func fail(_ message: String) {
        rollBackGeneration()
        session.suggestsPlus = false
        session.errorMessage = message
        announce(message)
    }

    private func run() {
        generationTask?.cancel()
        // A new reply starts a new debug snapshot; an image read of the old one must not land in it.
        visionTask?.cancel()
        visionTask = nil
        session.streamingResult = ""
        session.streamingAnswer = ""
        session.errorMessage = nil
        session.notice = nil
        session.screenshotSkipped = false
        session.isGenerating = true
        session.generationStartedAt = .now
        let settings = FeatherCore.Settings.current()
        // Only the paid plans answer questions; the free version assists typing.
        let mode: PromptMode = settings.connection == .featherPlus ? .assistant : .typeAssist
        session.suggestsPlus = mode == .typeAssist && FeatherPlus.isEnabled() && PromptTurn.looksLikeQuestion(session.lastInstruction)
        let submitted = Date()
        trace?.event("instruction", "history=\(session.history.count) text=\(DebugTrace.quote(session.lastInstruction))")
        generationTask = Task { [weak self] in
            guard let self else { return }
            await captureTask?.value
            guard !Task.isCancelled else { return }
            if !(await waitForScreenshot()) {
                guard !Task.isCancelled else { return }
                // Sent with text only; a screenshot that arrives later goes with the next request.
                session.screenshotSkipped = session.options.includeWindow
            }
            let provider: LLMProvider
            switch settings.connection {
            case .openAI:
                provider = settings.makeProvider(openAIAPIKey: credentialStore.openAIAPIKey() ?? "")
            case .claude:
                provider = settings.makeProvider(claudeAPIKey: credentialStore.claudeAPIKey() ?? "")
            case .featherPlus:
                guard let token = credentialStore.plusToken() else {
                    fail(String(localized: "Sign in to Feather Plus in Settings.", bundle: .app))
                    return
                }
                provider = settings.makeProvider(plusToken: token)
            case .openCodeGo:
                provider = settings.makeProvider(apiKey: credentialStore.apiKey() ?? "")
            }
            let request = PromptBuilder.request(
                instruction: session.lastInstruction,
                context: session.context,
                options: session.options,
                history: session.history,
                model: settings.model,
                sessionID: session.sessionID,
                includeContext: true,
                customInstructions: settings.replyStyle.writingPreferences(customInstructions: settings.customInstructions),
                mode: mode
            )
            // Debug is for an admin's account only. The proxy checks again for Feather Plus, and
            // the panel keeps everything below in memory until it closes.
            let debugOn = settings.debugEnabled && credentialStore.plusToken() != nil
            var debugRequest = request
            if debugOn { debugRequest.debug = .metadata }
            session.debug = debugOn ? debugSnapshot(for: debugRequest, late: session.screenshotSkipped) : nil
            trace?.event("request", Self.requestLine(request))
            trace?.event("context", "text=\(DebugTrace.quote(request.turns.first?.text ?? ""))")
            let requestStartedAt = ContinuousClock.now
            var firstTextAfter: Duration?
            var text = ""
            var publishedAt = requestStartedAt
            var outcome = "completed"
            let responseHeaders = DebugHeaders()
            // One retry when the reply came back empty or only repeated the other person, and an
            // explicit failure when the retry has the same problem; see `ReplyGuard`.
            var replyGuard = ReplyGuard(instruction: session.lastInstruction, context: session.context, options: session.options)
            var attemptRequest = debugRequest
            var failure: ReplyFailure?
            do {
                attempts: while true {
                    text = ""
                    var chunks = 0
                    var lastProgress = Date()
                    let attemptSentAt = Date()
                    trace?.event("sent", "attempt=\(replyGuard.attempts + 1) ms=\(Self.millis(since: submitted))")
                    for try await chunk in provider.stream(attemptRequest, onResponse: { response in
                        responseHeaders.set(DebugServer(response: response))
                    }) {
                        text += chunk
                        chunks += 1
                        if firstTextAfter == nil {
                            firstTextAfter = requestStartedAt.duration(to: .now)
                            trace?.event("first-token", "ms=\(Self.millis(since: attemptSentAt))")
                        }
                        // Every published delta re-lays out the panel; a few updates per second
                        // still read as live typing.
                        if publishedAt.duration(to: .now) >= .milliseconds(80) {
                            let reply = AssistantReply(parsing: text, mode: mode)
                            session.streamingResult = reply.suggestion
                            session.streamingAnswer = reply.answer
                            publishedAt = .now
                        }
                        if Date().timeIntervalSince(lastProgress) >= 1 {
                            lastProgress = Date()
                            trace?.progress(characters: DebugTrace.characters(text))
                        }
                    }
                    trace?.event("stream-end", "chunks=\(chunks) ms=\(Self.millis(since: attemptSentAt))")
                    guard !Task.isCancelled else { return }
                    let parsed = AssistantReply(parsing: text, mode: mode)
                    let verdict = replyGuard.check(raw: text, suggestion: parsed.suggestion, answer: parsed.answer)
                    session.debug?.echo = replyGuard.echoReport
                    let verdictLabel: String
                    switch verdict {
                    case .use: verdictLabel = "accept"
                    case .retry: verdictLabel = "retry"
                    case .fail: verdictLabel = "fail"
                    }
                    trace?.event(
                        "parse",
                        "answer_chars=\(DebugTrace.characters(parsed.answer)) suggestion_chars=\(DebugTrace.characters(parsed.suggestion)) verdict=\(verdictLabel) attempt=\(replyGuard.attempts)"
                    )
                    if verdictLabel != "accept",
                       let report = replyGuard.echoReport,
                       !parsed.suggestion.isEmpty || !parsed.answer.isEmpty {
                        trace?.event(
                            "echo",
                            "verdict=\(verdictLabel) attempt=\(replyGuard.attempts) similarity=\(report.firstSimilarity) retry_similarity=\(report.retrySimilarity.map(String.init) ?? "") rejected=\(DebugTrace.quote(parsed.suggestion))"
                        )
                    }
                    switch verdict {
                    case .use:
                        break attempts
                    case .retry(let note):
                        trace?.event("retry", "reason=\(parsed.suggestion.isEmpty && parsed.answer.isEmpty ? "empty" : "echo") note=\(DebugTrace.quote(note))")
                        attemptRequest.turns[attemptRequest.turns.count - 1].text += "\n\n" + note
                        session.streamingResult = ""
                        session.streamingAnswer = ""
                        continue attempts
                    case .fail(let reason):
                        failure = reason
                        break attempts
                    }
                }
                if let failure {
                    let message = failure == .empty
                        ? String(localized: "Feather couldn't write a reply. Try again.", bundle: .app)
                        : String(localized: "Feather repeated the message on screen instead of writing a reply. Try again.", bundle: .app)
                    session.debug?.error = message
                    session.debug?.server = responseHeaders.server
                    logTiming(
                        outcome: failure == .empty ? "empty_twice" : "echo_twice",
                        firstTextAfter: firstTextAfter,
                        total: requestStartedAt.duration(to: .now)
                    )
                    trace?.event(
                        "failed",
                        "outcome=\(failure == .empty ? "empty_twice" : "echo_twice") total_ms=\(Self.millis(since: submitted)) error=\(DebugTrace.quote(message))"
                    )
                    fail(message)
                    return
                }
                let reply = AssistantReply(parsing: text, mode: mode)
                session.result = reply.suggestion
                session.answer = reply.answer
                trace?.event("reply", Self.replyLine(reply))
                if replyGuard.attempts > 1 { outcome = "completed_after_retry" }
            } catch {
                guard !Task.isCancelled else { return }
                session.debug?.server = responseHeaders.server
                let llmError = error as? LLMError
                // A failed retry still has the first attempt to show.
                if let first = replyGuard.firstAttempt {
                    let reply = AssistantReply(parsing: first, mode: mode)
                    session.result = reply.suggestion
                    session.answer = reply.answer
                    session.debug?.error = llmError?.localizedMessage ?? error.localizedDescription
                    session.debug?.server = responseHeaders.server
                    session.streamingResult = ""
                    session.streamingAnswer = ""
                    session.isGenerating = false
                    session.turnBeforeGeneration = nil
                    if !session.result.isEmpty || !session.answer.isEmpty {
                        announce(String(localized: "Reply ready.", bundle: .app))
                    }
                    trace?.event(
                        "failed",
                        "outcome=echo_retry_failed total_ms=\(Self.millis(since: submitted)) error=\(DebugTrace.quote(llmError?.localizedMessage ?? error.localizedDescription))"
                    )
                    logTiming(outcome: "echo_retry_failed", firstTextAfter: firstTextAfter, total: requestStartedAt.duration(to: .now))
                    return
                }
                let partial = AssistantReply(parsing: text, mode: mode)
                let hasText = !partial.suggestion.isEmpty || !partial.answer.isEmpty
                if hasText, llmError == .timedOut || llmError == .stalled {
                    outcome = llmError == .timedOut ? "timed_out_with_text" : "stalled_with_text"
                    session.result = partial.suggestion
                    session.answer = partial.answer
                    trace?.event("reply", Self.replyLine(partial))
                    session.noticeIsSuccess = false
                    session.notice = llmError == .timedOut
                        ? String(localized: "Stopped after 1 minute. Review the text before inserting it.", bundle: .app)
                        : String(localized: "The reply stopped arriving and may be incomplete. Review it before inserting it.", bundle: .app)
                } else {
                    let message = llmError?.localizedMessage ?? error.localizedDescription
                    session.debug?.error = message
                    trace?.event(
                        "failed",
                        "outcome=failed total_ms=\(Self.millis(since: submitted)) error=\(DebugTrace.quote(message))"
                    )
                    logTiming(outcome: "failed", firstTextAfter: firstTextAfter, total: requestStartedAt.duration(to: .now))
                    fail(message)
                    return
                }
            }
            if let server = responseHeaders.server {
                trace?.event("server", Self.serverLine(server))
            }
            session.debug?.server = responseHeaders.server
            session.streamingResult = ""
            session.streamingAnswer = ""
            session.isGenerating = false
            session.turnBeforeGeneration = nil
            // Match the desktop panel: only announce a reply when there is text to show.
            if session.notice != nil || !session.result.isEmpty || !session.answer.isEmpty {
                announce(session.notice ?? String(localized: "Reply ready.", bundle: .app))
            }
            trace?.event("done", "outcome=\(outcome) total_ms=\(Self.millis(since: submitted))")
            logTiming(outcome: outcome, firstTextAfter: firstTextAfter, total: requestStartedAt.duration(to: .now))
        }
    }

    /// The Debug section's contents for the request about to be sent.
    private func debugSnapshot(for request: GenerationRequest, late: Bool) -> DebugSnapshot {
        let image = request.imageJPEG
        let size = image.flatMap { jpegDimensions($0) }
        let reported = image.map { DebugImage(bytes: $0.count, width: size?.width, height: size?.height) }
        return DebugSnapshot(
            fields: DebugFields.fields(context: session.context, options: session.options, image: reported, late: late),
            context: request.turns.first?.text ?? "",
            systemPrompt: request.system,
            image: reported,
            sentImageJPEG: image,
            imageLate: late
        )
    }

    /// Asks the same provider and model, with the same screenshot and context, what it sees. It is
    /// a separate call: the reply's prompt is never changed by the debug mode.
    private func describeImage() {
        guard let debug = session.debug, !debug.vision.isLoading, !session.isGenerating else { return }
        let settings = FeatherCore.Settings.current()
        let provider: LLMProvider
        switch settings.connection {
        case .openAI:
            provider = settings.makeProvider(openAIAPIKey: credentialStore.openAIAPIKey() ?? "")
        case .claude:
            provider = settings.makeProvider(claudeAPIKey: credentialStore.claudeAPIKey() ?? "")
        case .featherPlus:
            guard let token = credentialStore.plusToken() else {
                session.debug?.vision.error = String(localized: "Sign in to Feather Plus in Settings.", bundle: .app)
                return
            }
            provider = settings.makeProvider(plusToken: token)
        case .openCodeGo:
            provider = settings.makeProvider(apiKey: credentialStore.apiKey() ?? "")
        }
        let request = GenerationRequest(
            system: DebugPrompt.describe,
            turns: [Turn(role: .user, text: debug.context + "\n\n" + DebugPrompt.describeInstruction)],
            imageJPEG: debug.sentImageJPEG,
            model: settings.model,
            maxTokens: 2_000,
            sessionID: session.sessionID,
            reasoning: .providerDefault,
            debug: .describe
        )
        session.debug?.vision.isLoading = true
        session.debug?.vision.text = ""
        session.debug?.vision.error = nil
        session.debug?.vision.server = nil
        visionTask?.cancel()
        visionTask = Task { [weak self] in
            guard let self else { return }
            let responseHeaders = DebugHeaders()
            var text = ""
            var publishedAt = ContinuousClock.now
            do {
                for try await chunk in provider.stream(request, onResponse: { response in
                    responseHeaders.set(DebugServer(response: response))
                }) {
                    text += chunk
                    if publishedAt.duration(to: .now) >= .milliseconds(80) {
                        session.debug?.vision.text = text
                        publishedAt = .now
                    }
                }
                guard !Task.isCancelled else { return }
                session.debug?.vision.text = text
            } catch {
                guard !Task.isCancelled else { return }
                session.debug?.vision.error = (error as? LLMError)?.localizedMessage ?? error.localizedDescription
            }
            guard !Task.isCancelled else { return }
            session.debug?.vision.server = responseHeaders.server
            session.debug?.vision.isLoading = false
        }
    }

    /// Waits for a screenshot still being taken, up to `PromptTurn.screenshotWait`. Returns false
    /// when it was not ready in time.
    private func waitForScreenshot() async -> Bool {
        let deadline = ContinuousClock.now + PromptTurn.screenshotWait
        while screenshotPending {
            guard ContinuousClock.now < deadline, !Task.isCancelled else { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    // MARK: Dev trace

    private static func millis(since date: Date) -> Int {
        Int(Date().timeIntervalSince(date) * 1000)
    }

    private static func openLine(settings: FeatherCore.Settings, sessionID: String) -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        return "version=\(version) connection=\(settings.connection.rawValue) model=\(DebugTrace.quote(settings.model)) host=\(DebugTrace.quote(baseHost(settings))) session=\(sessionID)"
    }

    private static func baseHost(_ settings: FeatherCore.Settings) -> String {
        let url: String
        switch settings.connection {
        case .openCodeGo: url = OpenCodeGoProvider.defaultBaseURL
        case .openAI: url = OpenAIProvider.defaultBaseURL
        case .claude: url = ClaudeProvider.defaultBaseURL
        case .featherPlus: url = settings.plusBaseURL
        }
        return DebugTrace.host(url)
    }

    private static func captureLine(_ context: ScreenContext, elapsed: TimeInterval) -> String {
        let app = context.appName ?? ""
        let title = context.windowTitle ?? ""
        return "app=\(DebugTrace.quote(app)) title=\(DebugTrace.quote(title)) app_chars=\(DebugTrace.characters(app)) title_chars=\(DebugTrace.characters(title)) selection_chars=\(DebugTrace.characters(context.selectedText ?? "")) field_chars=\(DebugTrace.characters(context.focusedText ?? "")) window_chars=\(DebugTrace.characters(context.windowText ?? "")) image=\(imageLine(context.screenshotJPEG)) ms=\(Int(elapsed * 1000))"
    }

    private static func imageLine(_ image: Data?) -> String {
        guard let image else { return "none" }
        guard let size = jpegDimensions(image) else { return "?x? \(image.count)B" }
        return "\(size.width)x\(size.height) \(image.count)B"
    }

    private static func requestLine(_ request: GenerationRequest) -> String {
        let reasoning = request.reasoning == .minimal ? "minimal" : "providerDefault"
        return "turns=\(request.turns.count) first_chars=\(DebugTrace.characters(request.turns.first?.text ?? "")) max_tokens=\(request.maxTokens) reasoning=\(reasoning) image=\(request.imageJPEG != nil)"
    }

    private static func replyLine(_ reply: AssistantReply) -> String {
        let shown = !reply.suggestion.isEmpty ? "suggestion" : (!reply.answer.isEmpty ? "answer" : "none")
        return "shown=\(shown) answer=\(DebugTrace.quote(reply.answer)) suggestion=\(DebugTrace.quote(reply.suggestion))"
    }

    private static func serverLine(_ server: DebugServer) -> String {
        "provider=\(server.provider ?? "") model=\(server.model ?? "") image=\(server.image ?? "") image_bytes=\(server.imageBytes.map(String.init) ?? "") attempts=\(server.attempts.joined(separator: ","))"
    }

    private func logTiming(outcome: String, firstTextAfter: Duration?, total: Duration) {
        func seconds(_ duration: Duration) -> String {
            String(format: "%.2fs", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
        }
        let firstText = firstTextAfter.map(seconds) ?? "none"
        let screenshot = session.screenshotSkipped ? "skipped" : "ok"
        Self.timingLogger.notice("generation \(outcome, privacy: .public): first_text=\(firstText, privacy: .public) total=\(seconds(total), privacy: .public) screenshot=\(screenshot, privacy: .public)")
    }

    private func insert() {
        let text = session.result
        guard !text.isEmpty, !session.isGenerating else { return }
        if let field = ownWindow?.firstResponder as? NSTextView {
            close()
            field.insertText(text, replacementRange: field.selectedRange())
            return
        }
        let route = PromptTurn.insertRoute(
            hasTarget: targetApp != nil,
            targetIsRunning: targetApp.map { !$0.isTerminated } ?? false,
            canPaste: TextInserter.canPaste,
            focusedFieldIsSecure: session.focusedFieldIsSecure
        )
        switch route {
        case .paste:
            let app = targetApp
            close()
            Task {
                await TextInserter.paste(text, into: app)
            }
        case .copyWithoutTarget:
            TextInserter.copy(text)
            showCopiedNotice(explanation: String(localized: "Copied. Paste it with ⌘V.", bundle: .app))
        case .copyWithoutPermission:
            TextInserter.copy(text)
            showCopiedNotice(explanation: String(localized: "Copied. To insert text, allow Feather in System Settings › Privacy & Security › Accessibility. For now, paste it with ⌘V.", bundle: .app))
        case .copyIntoSecureField:
            TextInserter.copy(text)
            showCopiedNotice(explanation: String(localized: "That field takes a password, so Feather copied the reply instead of pasting it.", bundle: .app))
        case .targetClosed:
            let format = String(localized: "%@ is no longer open, so Feather can't insert the reply. Copy it instead.", bundle: .app)
            let message = String(format: format, locale: .current, session.insertTarget ?? session.context.appName ?? "")
            session.errorMessage = message
            announce(message)
        }
    }

    private func copyResult() {
        let text = PromptTurn.copyableText(result: session.result, answer: session.answer)
        guard !text.isEmpty, !session.isGenerating else { return }
        TextInserter.copy(text)
        showCopiedNotice()
    }

    /// Copying keeps the panel open, so the user can copy again, refine, or insert. The plain
    /// notice fades after a moment; an explanation of why Insert copied instead stays up.
    private func showCopiedNotice(explanation: String? = nil) {
        noticeTask?.cancel()
        noticeTask = nil
        session.errorMessage = nil
        session.noticeIsSuccess = true
        guard explanation == nil else {
            session.notice = explanation
            announce(explanation ?? "")
            return
        }
        let notice = String(localized: "Copied to clipboard.", bundle: .app)
        session.notice = notice
        announce(notice)
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: PromptTurn.copiedNoticeDuration)
            guard let self, !Task.isCancelled, session.notice == notice else { return }
            session.notice = nil
        }
    }

    /// VoiceOver reads status changes the panel shows only visually.
    private func announce(_ message: String) {
        guard !message.isEmpty else { return }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ]
        )
    }

    // MARK: Keyboard

    private func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window === self.panel else { return event }
                return self.handle(event) ? nil : event
            }
        }
    }

    private func removeKeyMonitor() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
    }

    /// Returns true when the event was consumed.
    private func handle(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection([.shift, .option, .control, .command])
        let command = PromptTurn.command(for: PromptKeyInput(
            keyCode: event.keyCode,
            command: modifiers.contains(.command),
            shift: modifiers.contains(.shift),
            option: modifiers.contains(.option),
            control: modifiers.contains(.control),
            characters: event.charactersIgnoringModifiers
        ))
        switch command {
        case .cancel:
            // Esc stops a running reply; otherwise it closes, and ↑ brings the conversation back.
            if session.isGenerating {
                cancelGeneration()
            } else {
                close()
            }
        case .copy:
            copyResult()
        case .submit:
            submit()
        case .regenerate:
            regenerate()
        case .newConversation:
            startNewConversation()
        case .older:
            return browse(.older)
        case .newer:
            return browse(.newer)
        case nil:
            return false
        }
        return true
    }

    // MARK: NSWindowDelegate

    func windowDidResignKey(_ notification: Notification) {
        if panel.isVisible { suspendForRecapture() }
    }

    func windowDidMove(_ notification: Notification) {
        panel.anchorBottom = panel.frame.minY
    }
}

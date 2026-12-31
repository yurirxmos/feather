import AppKit
import FeatherCore
import SwiftUI

struct PromptView: View {
    @ObservedObject var session: PromptSession
    let submit: () -> Void
    let insertResult: () -> Void
    let copyResult: () -> Void
    let retryResult: () -> Void
    let newConversation: () -> Void
    let cancelGeneration: () -> Void
    let describeImage: () -> Void
    let openSettings: () -> Void
    let showRecent: () -> Void
    @FocusState private var isFieldFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isTyping = false
    @State private var strokes = 0
    @State private var typingStopTask: Task<Void, Never>?
    /// The Debug section starts collapsed and shows the system prompt only on request.
    @State private var isDebugExpanded = false
    @State private var showsSystemPrompt = false

    private var hasResult: Bool { !session.result.isEmpty || !session.answer.isEmpty || session.isGenerating }

    /// Once a new reply starts arriving it takes the place of the previous one, so there is only
    /// ever one reply on screen, always in the same spot above the field.
    private var isStreaming: Bool {
        session.isGenerating && (!session.streamingAnswer.isEmpty || !session.streamingResult.isEmpty)
    }
    private var shownAnswer: String { isStreaming ? session.streamingAnswer : session.answer }
    private var shownResult: String { isStreaming ? session.streamingResult : session.result }

    var body: some View {
        Group {
            if session.needsSetup {
                setupView
            } else {
                promptView
            }
        }
        .padding(16)
        .frame(width: 600)
        .background(Color.black, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.white.opacity(0.18)))
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .onAppear {
            isFieldFocused = true
        }
        .onChange(of: session.focusToken) {
            isFieldFocused = true
            // Each new panel starts with the Debug section collapsed.
            isDebugExpanded = false
            showsSystemPrompt = false
        }
        .onChange(of: isFieldDisabled) { _, value in
            if !value { isFieldFocused = true }
        }
        .onChange(of: session.instruction) { _, value in
            updateTypingState(for: value)
        }
        .onDisappear {
            typingStopTask?.cancel()
        }
    }

    private var promptView: some View {
        VStack(alignment: .leading, spacing: 12) {
            if hasContextPreview {
                contextPreview
            }

            if let index = session.browsingIndex {
                browsingCaption(index: index)
            }

            // Paid plans answer questions; the answer is for reading and only the suggestion is inserted.
            if !shownAnswer.isEmpty {
                blockLabel(String(localized: "Answer", bundle: .app))
                answerBlock(shownAnswer, muted: session.isGenerating)
            }
            if !shownAnswer.isEmpty, !shownResult.isEmpty {
                blockLabel(String(localized: "Suggested text", bundle: .app))
            }
            if !shownResult.isEmpty {
                responseBlock(shownResult, muted: session.isGenerating)
            }

            if let debug = session.debug {
                debugSection(debug)
            }

            HStack(alignment: .firstTextBaseline, spacing: 10) {
                FeatherIcon(isAnimating: isTyping, strokes: strokes, reduceMotion: reduceMotion)
                    .frame(width: 20, height: 20)
                TextField(placeholder, text: $session.instruction, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 17, design: .serif))
                    .foregroundStyle(.white)
                    .lineLimit(1...5)
                    .focused($isFieldFocused)
                    .disabled(isFieldDisabled)
                    .opacity(isFieldDisabled ? 0.45 : 1)
                    .animation(.easeOut(duration: 0.15), value: isFieldDisabled)
            }

            if session.isGenerating {
                GeneratingIndicator(startedAt: session.generationStartedAt ?? .now, cancel: cancelGeneration)
            }

            if let error = session.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.red.opacity(0.95))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let detail = session.errorDetail {
                // Provider text is plain data: verbatim Text (never markdown/link parsing) and hidden
                // from assistive tech because only the main message is announced.
                Text(verbatim: detail)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            if let notice = session.notice {
                Label(notice, systemImage: session.noticeIsSuccess ? "checkmark.circle" : "info.circle")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.75))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if session.suggestsPlus, !session.isGenerating, !session.result.isEmpty {
                Text("To get answers to your questions while Feather writes, subscribe to Feather Plus.", bundle: .app)
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.6))
            }

            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        contextChips
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 10) {
                    if canStartNewConversation {
                        KeyHint(key: "⌘ N", label: String(localized: "New", bundle: .app), action: newConversation)
                    }
                    primaryKeyHint
                    if canInsert {
                        secondaryKeyHints
                    } else if canCopyAnswer {
                        retryKeyHint
                    }
                }
                .fixedSize()
            }
        }
    }

    /// Shown when the shortcut is pressed before any provider is connected.
    private var setupView: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                FeatherIcon(isAnimating: false, strokes: 0, reduceMotion: reduceMotion)
                    .frame(width: 20, height: 20)
                Text("Connect a provider in Settings so Feather can write for you.", bundle: .app)
                    .font(.system(size: 17, design: .serif))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                KeyHint(showsReturn: true, label: String(localized: "Open Settings", bundle: .app), isHighlighted: true, action: openSettings)
            }
        }
    }

    /// The panel opens before the window text is read; typing waits for it.
    private var isFieldDisabled: Bool {
        session.isGenerating || session.captureStatus == .readingScreen
    }

    private var placeholder: String {
        hasResult
            ? String(localized: "Refine: shorter, more formal…", bundle: .app)
            : String(localized: "What do you want to write?", bundle: .app)
    }

    private func responseBlock(_ text: String, muted: Bool) -> some View {
        ScrollView {
            Text(text)
                .font(.system(size: 14, design: .serif))
                .foregroundStyle(muted ? Color.white.opacity(0.52) : Color.white)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxHeight: 320)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Shown while ↑ and ↓ move through recent conversations.
    private func browsingCaption(index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "clock.arrow.circlepath")
                Text(String(format: String(localized: "Previous conversation %1$d of %2$d", bundle: .app), locale: .current, index + 1, session.browsingCount))
                Spacer(minLength: 8)
                Text("↑ ↓")
                    .font(.system(size: 11, design: .monospaced))
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.6))
            if !session.lastInstruction.isEmpty {
                Text(session.lastInstruction)
                    .font(.system(size: 12, design: .serif))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
        }
    }

    private func blockLabel(_ text: String) -> some View {
        Text(text.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .tracking(0.4)
            .foregroundStyle(.white.opacity(0.6))
    }

    private func answerBlock(_ text: String, muted: Bool) -> some View {
        ScrollView {
            Text(text)
                .font(.system(size: 14, design: .serif))
                .foregroundStyle(muted ? Color.white.opacity(0.52) : Color.white)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxHeight: 200)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private var hasContextPreview: Bool {
        !(session.context.selectedText ?? "").isEmpty
    }

    private var contextPreview: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let selected = session.context.selectedText, !selected.isEmpty {
                Text(selected.replacingOccurrences(of: "\n", with: " "))
                    .font(.system(size: 12, design: .serif))
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(2)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    @ViewBuilder
    private var contextChips: some View {
        if session.context.focusIsInTextField {
            TextFieldBadge()
        }

        if let app = session.context.appName {
            ContextChip(
                title: app,
                systemImage: "app.dashed",
                isOn: session.options.includeApp,
                help: String(localized: "Feather knows which app you are in", bundle: .app)
            ) { session.options.includeApp.toggle() }

        }

        if session.context.selectedText != nil {
            ContextChip(
                title: String(localized: "Text selected", bundle: .app),
                systemImage: "text.quote",
                isOn: session.options.includeSelection,
                help: String(localized: "Feather sees the text you selected", bundle: .app)
            ) { session.options.includeSelection.toggle() }
        }

        if session.context.windowText != nil {
            // A window too large to read whole within the capture limits is read in part.
            let isPartial = session.context.windowTextWasTruncated
            ContextChip(
                title: isPartial ? String(localized: "Partial window", bundle: .app) : String(localized: "Window", bundle: .app),
                systemImage: "macwindow",
                isOn: session.options.includeWindowText,
                help: isPartial
                    ? String(localized: "This window is too large to read whole, so Feather read only part of it", bundle: .app)
                    : String(localized: "Feather is reading the window you are in", bundle: .app)
            ) { session.options.includeWindowText.toggle() }
        }

        if session.context.screenshotJPEG != nil {
            ContextChip(
                title: String(localized: "Screenshot", bundle: .app),
                systemImage: "camera.viewfinder",
                isOn: session.options.includeWindow,
                help: String(localized: "Feather sends a picture of the window with your request", bundle: .app)
            ) { session.options.includeWindow.toggle() }
        }

        if session.captureCount > 1 {
            ChipCaption(
                title: String(format: String(localized: "%d captures", bundle: .app), locale: .current, session.captureCount),
                systemImage: "square.stack",
                help: String(localized: "You pressed the shortcut more than once in this app, so Feather combined what it read each time.", bundle: .app)
            )
        }

        if session.isCapturing {
            CaptureIndicator(status: session.captureStatus)
        }
        if session.context.appName == nil && session.context.selectedText == nil && session.context.windowText == nil {
            Text("No app context", bundle: .app)
                .font(.caption)
                .foregroundStyle(.white.opacity(0.6))
        }
    }

    private var secondaryKeyHints: some View {
        HStack(spacing: 10) {
            KeyHint(key: "⌘", showsReturn: true, label: String(localized: "Copy", bundle: .app), action: copyResult)
            retryKeyHint
        }
    }

    private var retryKeyHint: some View {
        KeyHint(key: "⌘ R", label: String(localized: "Retry", bundle: .app), action: retryResult)
    }

    /// Return refines or generates while there is an instruction, and inserts once the field is
    /// empty and a reply is ready; the hint always names what Return will do.
    @ViewBuilder
    private var primaryKeyHint: some View {
        if !session.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !session.isGenerating {
            KeyHint(
                showsReturn: true,
                label: hasResult ? String(localized: "Refine", bundle: .app) : String(localized: "Generate", bundle: .app),
                action: submit
            )
        } else if canInsert {
            KeyHint(showsReturn: true, label: insertLabel, isHighlighted: true, action: insertResult)
        } else if canCopyAnswer {
            // Only an answer came back, so there is nothing to insert.
            KeyHint(
                showsReturn: true,
                label: String(localized: "Copy", bundle: .app),
                isHighlighted: true,
                action: copyResult
            )
        } else if session.instruction.isEmpty, !hasResult, session.browsingIndex == nil, session.recentCount > 0 {
            KeyHint(key: "↑", label: String(localized: "Recent", bundle: .app), action: showRecent)
        }
    }

    private var insertLabel: String {
        guard let app = session.insertTarget else { return String(localized: "Insert", bundle: .app) }
        return String(format: String(localized: "Insert into %@", bundle: .app), locale: .current, app)
    }

    /// ⌘N works at any time; the hint shows once there is a conversation to leave.
    private var canStartNewConversation: Bool {
        !session.result.isEmpty || !session.answer.isEmpty || session.isGenerating
    }

    private var canInsert: Bool {
        !session.result.isEmpty && !session.isGenerating
    }

    private var canCopyAnswer: Bool {
        session.result.isEmpty && !session.answer.isEmpty && !session.isGenerating
    }

    /// What was sent and what came back. Everything here comes from this panel's memory; nothing
    /// is saved, logged, or exported.
    private func debugSection(_ debug: DebugSnapshot) -> some View {
        DisclosureGroup(isExpanded: $isDebugExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                blockLabel(String(localized: "Context sent", bundle: .app))
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(debug.fields, id: \.kind) { field in
                        debugFieldRow(field, late: debug.imageLate)
                    }
                }
                if let jpeg = debug.sentImageJPEG, let image = NSImage(data: jpeg) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(maxWidth: 260, maxHeight: 170, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.white.opacity(0.2)))
                        .accessibilityLabel(String(localized: "The screenshot sent with the request", bundle: .app))
                }
                ScrollView {
                    Text(debug.context)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 180)
                .padding(8)
                .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))

                DisclosureGroup(isExpanded: $showsSystemPrompt) {
                    ScrollView {
                        Text(debug.systemPrompt)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 180)
                    .padding(8)
                    .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                } label: {
                    Text("System prompt", bundle: .app)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.7))
                }

                blockLabel(String(localized: "Server", bundle: .app))
                if let server = debug.server {
                    debugServerRows(server)
                } else {
                    Text("No debug headers: this provider doesn't report them, or this account isn't an admin.", bundle: .app)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.65))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let echo = debug.echo {
                    Group {
                        if let retry = echo.retrySimilarity {
                            Text("The retry repeated the other person too (\(retry)% similar); showing the attempt least like their message.", bundle: .app)
                        } else {
                            Text("The first reply repeated the other person (\(echo.firstSimilarity)% similar), so Feather generated it again.", bundle: .app)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.65))
                    .fixedSize(horizontal: false, vertical: true)
                }
                if let error = debug.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    Button(action: describeImage) {
                        Label(String(localized: "What does the AI see?", bundle: .app), systemImage: "eye")
                            .font(.caption)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(debug.vision.isLoading || session.isGenerating)
                    .pointingHandCursor()
                    if debug.vision.isLoading {
                        ProgressView().controlSize(.small)
                    }
                }
                if let error = debug.vision.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red.opacity(0.95))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if !debug.vision.text.isEmpty {
                    Text(debug.vision.text)
                        .font(.system(size: 12, design: .serif))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                }
                if let server = debug.vision.server {
                    debugServerRows(server)
                }
            }
            .padding(.top, 8)
        } label: {
            Label(String(localized: "Debug", bundle: .app), systemImage: "ladybug")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white.opacity(0.7))
        }
    }

    private func debugFieldRow(_ field: DebugField, late: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(debugFieldLabel(field.kind))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 120, alignment: .leading)
            Text(debugFieldValue(field, late: late))
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.85))
            Spacer(minLength: 0)
        }
    }

    private func debugFieldLabel(_ kind: DebugField.Kind) -> String {
        switch kind {
        case .app: String(localized: "App", bundle: .app)
        case .windowTitle: String(localized: "Window title", bundle: .app)
        case .selectedText: String(localized: "Selected text", bundle: .app)
        case .focusedText: String(localized: "Focused field text", bundle: .app)
        case .windowText: String(localized: "Window text", bundle: .app)
        case .screenshot: String(localized: "Screenshot", bundle: .app)
        }
    }

    private func debugFieldValue(_ field: DebugField, late: Bool) -> String {
        if field.state == .off {
            return String(localized: "Off", bundle: .app)
        }
        if field.state == .empty {
            if case .some(.notReady) = field.detail {
                return String(localized: "Not ready when the request was sent", bundle: .app)
            }
            return String(localized: "Empty", bundle: .app)
        }
        guard let detail = field.detail else {
            return String(localized: "Included", bundle: .app)
        }
        switch detail {
        case .characters(let count, let cut, let partial):
            var parts = [String(format: String(localized: "%d characters", bundle: .app), locale: .current, count)]
            if cut { parts.append(String(localized: "cut to 8,000 characters", bundle: .app)) }
            if partial { parts.append(String(localized: "partial window", bundle: .app)) }
            return parts.joined(separator: " · ")
        case .image(let bytes, let width, let height):
            var value = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
            if let width, let height { value += " · \(width)×\(height)" }
            if late { value += " · " + String(localized: "Not ready when the request was sent", bundle: .app) }
            return value
        case .notReady:
            return String(localized: "Included", bundle: .app)
        }
    }

    private func debugServerRows(_ server: DebugServer) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let provider = server.provider {
                debugRow(String(localized: "Provider", bundle: .app), provider)
            }
            if let model = server.model {
                debugRow(String(localized: "Model", bundle: .app), model)
            }
            if let image = server.image {
                debugRow(String(localized: "Image", bundle: .app), debugImageDelivery(image))
            }
            if !server.attempts.isEmpty {
                debugRow(String(localized: "Attempts", bundle: .app), server.attempts.joined(separator: ", "))
            }
        }
    }

    private func debugRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.62))
                .frame(width: 120, alignment: .leading)
            Text(value)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.85))
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    private func debugImageDelivery(_ image: String) -> String {
        switch image {
        case "forwarded": String(localized: "Forwarded", bundle: .app)
        case "stripped": String(localized: "Stripped: the model can't read images", bundle: .app)
        case "none": String(localized: "None", bundle: .app)
        default: image
        }
    }

    private func updateTypingState(for instruction: String) {
        typingStopTask?.cancel()
        guard !instruction.isEmpty else {
            withAnimation(.easeOut(duration: 0.22)) { isTyping = false }
            return
        }

        withAnimation(.easeInOut(duration: 0.12)) {
            isTyping = true
            strokes += 1
        }
        typingStopTask = Task {
            try? await Task.sleep(for: .milliseconds(420))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.28)) { isTyping = false }
        }
    }

}

/// Writes while the user types: each keystroke swings the feather the other way around its nib,
/// and it settles once typing stops. Nothing in the panel may animate forever: Feather is never
/// the active app, so every frame's commit blocks the main thread on the window server and
/// delays streaming, Insert, and key handling by seconds.
private struct FeatherIcon: View {
    let isAnimating: Bool
    let strokes: Int
    let reduceMotion: Bool

    /// The nib, at the bottom left of `FeatherShape`.
    private static let nib = UnitPoint(x: 0.15, y: 0.95)

    private var isWriting: Bool { isAnimating && !reduceMotion }
    private var isUpstroke: Bool { strokes.isMultiple(of: 2) }

    var body: some View {
        FeatherShape()
            .rotationEffect(.degrees(isWriting ? (isUpstroke ? -14 : 6) : 0), anchor: Self.nib)
            .offset(x: isWriting ? (isUpstroke ? 1 : -0.5) : 0, y: isWriting ? (isUpstroke ? -1 : 0.5) : 0)
            .foregroundStyle(isAnimating ? Color.accentColor : .white)
            .animation(.easeOut(duration: 0.28), value: isAnimating)
            .accessibilityHidden(true)
    }
}

/// A context source the user can leave out of this request. Off is shown by a dimmer, struck
/// through label and read by VoiceOver as the switch's value.
private struct ContextChip: View {
    let title: String
    let systemImage: String
    let isOn: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption)
                .lineLimit(1)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(isOn ? Color.white.opacity(0.18) : Color.white.opacity(0.07), in: Capsule())
                .foregroundStyle(isOn ? Color.white : Color.white.opacity(0.6))
                .strikethrough(!isOn)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
        .accessibilityValue(isOn ? String(localized: "Included", bundle: .app) : String(localized: "Left out", bundle: .app))
        .accessibilityAddTraits(.isToggle)
        .pointingHandCursor()
    }
}

/// Information next to the chips that cannot be switched off.
private struct ChipCaption: View {
    let title: String
    let systemImage: String
    let help: String

    var body: some View {
        Label(title, systemImage: systemImage)
            .font(.caption2)
            .lineLimit(1)
            .foregroundStyle(.white.opacity(0.6))
            .help(help)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityHint(help)
    }
}

/// Shows that the shortcut was pressed while typing in a field, so Insert writes the reply there.
private struct TextFieldBadge: View {
    var body: some View {
        Label(String(localized: "Typing in a field", bundle: .app), systemImage: "character.cursor.ibeam")
            .font(.caption)
            .lineLimit(1)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.accentColor.opacity(0.28), in: Capsule())
            .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.55)))
            .foregroundStyle(.white)
            .help(String(localized: "Feather opened while you were typing; Insert writes the reply in that field", bundle: .app))
    }
}

private struct CaptureIndicator: View {
    let status: PromptSession.CaptureStatus?

    var body: some View {
        HStack(spacing: 5) {
            ProgressView().controlSize(.mini).tint(.white.opacity(0.75))
            Text(label, bundle: .app)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.65))
        }
        .transition(.opacity)
    }

    private var label: LocalizedStringKey {
        switch status {
        case .capturingWindow: "Capturing window…"
        default: "Reading window…"
        }
    }
}

/// Static on purpose; see `FeatherIcon`. The elapsed time already shows progress.
private struct GeneratingIndicator: View {
    let startedAt: Date
    let cancel: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Generating…", bundle: .app)
                .font(.system(size: 14, design: .serif))
                .foregroundStyle(.white.opacity(0.6))
            Spacer()
            TimelineView(.periodic(from: startedAt, by: 1)) { timeline in
                Text(ElapsedTime.string(timeline.date.timeIntervalSince(startedAt)))
                    .font(.system(size: 11, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.6))
                    .contentTransition(.identity)
            }
            .accessibilityHidden(true)
            Button(action: cancel) {
                HStack(spacing: 4) {
                    Text("Cancel", bundle: .app)
                    Text(verbatim: "esc")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.white.opacity(0.6))
                }
                .font(.caption)
                .foregroundStyle(.white.opacity(0.75))
                .padding(.horizontal, 8)
                .frame(minHeight: 20)
                .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "Cancel", bundle: .app))
            .pointingHandCursor()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct KeyHint: View {
    var key = ""
    var showsReturn = false
    let label: String
    var isHighlighted = false
    var action: (() -> Void)? = nil

    var body: some View {
        if let action {
            Button(action: action) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .pointingHandCursor()
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 6) {
            HStack(spacing: 3) {
                if !key.isEmpty {
                    Text(key)
                }
                if showsReturn {
                    ReturnKeyShape()
                        .frame(width: 11, height: 11)
                }
            }
            .font(.caption.monospaced())
            .padding(.horizontal, 5)
            .frame(minWidth: 22, minHeight: 20)
            .background(
                isHighlighted ? Color.blue.opacity(0.9) : Color.white.opacity(0.12),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            Text(label)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 200, alignment: .leading)
                .foregroundStyle(
                    isHighlighted ? Color.blue.opacity(0.9) : Color.white.opacity(0.75)
                )
        }
        .foregroundStyle(.white.opacity(0.58))
    }

}

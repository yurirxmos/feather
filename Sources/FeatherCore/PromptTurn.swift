import Foundation

public struct PromptKeyInput: Equatable, Sendable {
    public var keyCode: UInt16
    public var command: Bool
    public var shift: Bool
    public var option: Bool
    public var control: Bool
    public var characters: String?

    public init(keyCode: UInt16, command: Bool, shift: Bool = false, option: Bool = false, control: Bool = false, characters: String? = nil) {
        self.keyCode = keyCode
        self.command = command
        self.shift = shift
        self.option = option
        self.control = control
        self.characters = characters
    }
}

public enum PromptCommand: Equatable, Sendable {
    case cancel
    case copy
    case submit
    case regenerate
    /// ⌘N: save this conversation and start a new one, keeping the captured screen context.
    case newConversation
    /// ↑ and ↓: move through recent conversations.
    case older
    case newer
}

public enum PromptSubmission: Equatable, Sendable {
    case generate(String)
    case insert
    /// Only an answer came back, so there is nothing to insert; Enter copies the answer.
    case copy
    case none
}

/// How Insert delivers the reply.
public enum InsertRoute: Equatable, Sendable {
    /// Bring the target app back and paste into its focused field.
    case paste
    /// There is no app to paste into, such as when the shortcut was pressed over the desktop.
    case copyWithoutTarget
    /// Pasting needs a permission Feather does not have, or this session cannot do it.
    case copyWithoutPermission
    /// The focused field takes a password; a reply never goes into one.
    case copyIntoSecureField
    /// The target app quit after the shortcut, so a paste would land in whatever app is in front.
    case targetClosed
}

/// Pure decisions for one prompt invocation. AppKit remains in the controller adapter.
public enum PromptTurn {
    /// How long "Copied to clipboard." stays up; copying never closes the panel.
    public static let copiedNoticeDuration: Duration = .seconds(2)

    /// How long a panel hidden by the shortcut or a click elsewhere can be picked up again.
    public static let resumeWindow: TimeInterval = 60

    /// How long a submitted prompt waits for the window screenshot after the text capture. A
    /// screenshot that is not ready by then is left out of that request, which goes with text only.
    public static let screenshotWait: Duration = .milliseconds(1500)

    /// Whether showing the panel resumes the hidden session, adding a new capture to it, instead
    /// of saving it to recent conversations and starting fresh. Only the same app, soon after,
    /// resumes, so one app's context and conversation never shape a reply meant for another.
    public static func resumesSuspendedSession(sameApp: Bool, suspendedFor seconds: TimeInterval) -> Bool {
        sameApp && seconds >= 0 && seconds < resumeWindow
    }

    public static func insertRoute(
        hasTarget: Bool,
        targetIsRunning: Bool,
        canPaste: Bool,
        focusedFieldIsSecure: Bool
    ) -> InsertRoute {
        guard hasTarget else { return .copyWithoutTarget }
        guard targetIsRunning else { return .targetClosed }
        guard canPaste else { return .copyWithoutPermission }
        return focusedFieldIsSecure ? .copyIntoSecureField : .paste
    }

    public static func mergeWindowText(_ newText: String?, with existing: String?) -> String? {
        guard let newText, !newText.isEmpty else { return existing }
        guard let existing, !existing.isEmpty else { return newText }
        let existingLines = Set(existing.split(separator: "\n").map(String.init))
        let additions = newText.split(separator: "\n").map(String.init).filter { !existingLines.contains($0) }
        return additions.isEmpty ? existing : existing + "\n" + additions.joined(separator: "\n")
    }

    public static func submission(instruction: String, result: String, answer: String = "", isGenerating: Bool) -> PromptSubmission {
        let trimmed = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return .generate(trimmed) }
        guard !isGenerating else { return .none }
        if !result.isEmpty { return .insert }
        if !answer.isEmpty { return .copy }
        return .none
    }

    /// The text ⌘↵ copies: the suggestion, or the answer when no suggestion came back.
    public static func copyableText(result: String, answer: String) -> String {
        result.isEmpty ? answer : result
    }

    private static let questionWords: Set<String> = [
        "what", "why", "how", "who", "which", "where",
        "qual", "quais", "quem", "onde", "quanto", "quanta", "quantos", "quantas", "pq",
    ]
    private static let questionPhrases = ["o que", "por que", "por quê"]

    /// Whether an instruction reads as a question. Only Feather Plus answers questions, so the
    /// other connections point to it when one is asked. Ambiguous openers such as "como" or
    /// "when" are left out so ordinary messages don't get the pointer.
    public static func looksLikeQuestion(_ instruction: String) -> Bool {
        let text = instruction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasSuffix("?") || text.hasPrefix("¿") { return true }
        let words = text.split(whereSeparator: \.isWhitespace).map { $0.trimmingCharacters(in: .punctuationCharacters) }
        // "what's" opens a question as much as "what".
        guard let first = words.first?.split(whereSeparator: { $0 == "'" || $0 == "’" }).first.map(String.init) else { return false }
        if questionWords.contains(first) { return true }
        return words.count > 1 && questionPhrases.contains("\(first) \(words[1])")
    }

    public static func history(
        _ history: [Exchange],
        lastInstruction: String,
        result: String,
        isGenerating: Bool
    ) -> [Exchange] {
        guard !result.isEmpty, !isGenerating else { return history }
        return history + [Exchange(instruction: lastInstruction, result: result)]
    }

    public static func command(for input: PromptKeyInput) -> PromptCommand? {
        let noModifiers = !input.command && !input.shift && !input.option && !input.control
        let onlyCommand = input.command && !input.shift && !input.option && !input.control
        switch input.keyCode {
        case 53: return .cancel
        case 36, 76:
            if onlyCommand { return .copy }
            if noModifiers { return .submit }
            return nil
        case 126: return noModifiers ? .older : nil
        case 125: return noModifiers ? .newer : nil
        default:
            guard onlyCommand else { return nil }
            switch input.characters?.lowercased() {
            case "r": return .regenerate
            case "n": return .newConversation
            default: return nil
            }
        }
    }
}

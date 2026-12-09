import Foundation

/// Why a reply was given up on after the last allowed attempt.
public enum ReplyFailure: Equatable, Sendable {
    /// The model answered with no text twice.
    case empty
    /// Both attempts repeated what the other person wrote.
    case echoed
}

/// What the controller does after one generation attempt.
public enum ReplyVerdict: Equatable, Sendable {
    /// The reply stands.
    case use
    /// Generate once more with this note added to the last turn.
    case retry(note: String)
    /// Both attempts failed. Show this to the user and put the instruction back in the field.
    case fail(ReplyFailure)
}

/// Decides what to do with a finished reply: one retry when it came back empty or repeated the
/// other person, and an explicit failure when the retry has the same problem. An empty or copied
/// reply is never shown as a finished one.
public struct ReplyGuard: Sendable {
    /// All attempts allowed, the first one included.
    public static let maxAttempts = 2

    /// Added to the last turn when the first attempt came back with no text.
    public static let emptyRetryNote = "Your previous reply was empty. Write the user's reply now, as the user; never repeat the message on screen."

    private var echo: EchoGuard
    public private(set) var attempts = 0
    /// What the Debug section shows when the echo guard caught something.
    public private(set) var echoReport: EchoReport?

    public init(instruction: String, context: ScreenContext, options: ContextOptions) {
        echo = EchoGuard(instruction: instruction, context: context, options: options)
    }

    /// The first attempt, kept while the retry runs so a failed retry can fall back to it.
    public var firstAttempt: String? { echo.firstAttempt }

    /// `raw` is the whole reply as it streamed; `suggestion` and `answer` are the parts parsed
    /// from it. `suggestion` is what would be typed, so an empty one with an empty `answer` means
    /// the model wrote nothing.
    public mutating func check(raw: String, suggestion: String, answer: String) -> ReplyVerdict {
        attempts += 1
        let hasSuggestion = !suggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAnswer = !answer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasSuggestion && !hasAnswer {
            guard attempts < Self.maxAttempts else { return .fail(.empty) }
            return .retry(note: Self.emptyRetryNote)
        }
        switch echo.check(raw: raw, suggestion: suggestion) {
        case .accept:
            echoReport = echo.report
            return .use
        case .retry(let note):
            echoReport = echo.report
            guard attempts < Self.maxAttempts else { return .fail(.echoed) }
            return .retry(note: note)
        case .useFirst:
            // Both attempts repeated the other person. Presenting the less bad copy as a finished
            // reply is exactly the bug being fixed, so this fails instead.
            echoReport = echo.report
            return .fail(.echoed)
        }
    }
}

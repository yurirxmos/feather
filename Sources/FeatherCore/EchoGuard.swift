import Foundation

// Tells the user's messages from the other person's in a conversation, and catches a reply that
// only repeats what the other person said. Mirrors `core/echo.rs` in the desktop app.
//
// A typing assistant that sees a chat sometimes returns the other person's last message rewritten
// as if the user wrote it. The prompt says not to; this file labels the conversation so the model
// knows who is who, and checks the reply afterwards so the controller can ask once more.

/// A message with a sender header, such as "[16:07, 12/9/2026] Ana Laura: Oi" or "Ana Laura: Oi".
public struct SenderMessage: Equatable, Sendable {
    public var sender: String
    public var text: String
}

/// What the capture says about the conversation on screen.
public struct Conversation: Equatable, Sendable {
    /// The person the user is talking to, when the text names them.
    public var contact: String?
    /// The screen shows a chat app, even when no sender could be read.
    public var isChat: Bool
    /// Text the other person wrote, or that is on screen and not the user's draft. A reply must
    /// not be a copy or close paraphrase of any of these.
    public var otherMessages: [String]

    public var isConversation: Bool { contact != nil || isChat }

    /// The note that goes after the instruction, last in the turn, so it is the closest text to
    /// what the model writes next.
    public var reminder: String? {
        guard isConversation else { return nil }
        guard let contact else {
            return "Reminder: write the user's own next message in this conversation; never repeat or rephrase the other person's messages."
        }
        return "Reminder: the user is talking to \(contact). Messages from \(contact) are theirs, never the user's. Write the user's own next message to \(contact); never repeat or rephrase \(contact)'s messages."
    }
}

/// How a reply matched one of the other person's messages.
public struct Echo: Equatable, Sendable {
    public var message: String
    /// Dice coefficient of the word stems, 0 to 1.
    public var similarity: Double
}

/// What the Debug section shows when a reply echoed the other person. Similarities are percents.
public struct EchoReport: Equatable, Sendable {
    public var firstSimilarity: Int
    /// Nil while the retry runs, or when the retry was a real reply.
    public var retrySimilarity: Int?
    /// Both attempts echoed and the first was further from the other person's message.
    public var keptFirst: Bool
}

/// What the controller does after an attempt.
public enum EchoVerdict: Equatable, Sendable {
    /// The reply stands.
    case accept
    /// Generate once more with this note added to the last turn.
    case retry(String)
    /// Both attempts echoed: show this first attempt, which was the less similar one.
    case useFirst(String)
}

public enum EchoDetector {
    /// Names the user's own messages carry in chat apps and exports.
    static let selfNames: Set<String> = ["você", "voce", "you", "eu", "me", "mim"]

    /// Labels that look like a sender but are not one.
    static let notSenders: Set<String> = [
        "app", "window", "selected text", "focused field text", "window text", "my instruction", "note", "nota", "obs", "re",
        "fwd", "subject", "assunto", "to", "para", "from", "de", "cc", "date", "data", "reminder", "http", "https", "ps",
    ]

    static let chatApps = ["whatsapp", "telegram", "signal", "discord", "slack", "teams", "messenger", "instagram", "imessage"]

    /// Instructions that ask for the text on screen itself, so a reply close to it is expected.
    static let copyRequests = [
        "rewrite", "reescrev", "reescreva", "translat", "traduz", "tradução", "fix", "corrig", "corrija", "quote", "cita",
        "repeat", "repet", "copy", "copi", "melhor", "improve", "revis", "resum", "summar", "paraphras", "parafras",
    ]

    /// A reply shorter than this many stems is too short to judge.
    static let minSharedStems = 4
    /// The share of the reply's stems that come from the other person's message.
    static let replyShare = 0.6
    /// The share of the other person's stems the reply reuses.
    static let messageShare = 0.5

    /// Reads a sender header at the start of one line.
    public static func parseLine(_ line: String) -> SenderMessage? {
        var rest = Substring(line.trimmingCharacters(in: .whitespaces))
        if rest.hasPrefix("[") {
            guard let close = rest.firstIndex(of: "]") else { return nil }
            let stamp = rest[rest.index(after: rest.startIndex)..<close]
            guard stamp.contains(where: { $0.isASCII && $0.isNumber }) else { return nil }
            rest = rest[rest.index(after: close)...].drop(while: { $0.isWhitespace })
        }
        guard let colon = rest.firstIndex(of: ":") else { return nil }
        let sender = rest[..<colon].trimmingCharacters(in: .whitespaces)
        let afterColon = rest[rest.index(after: colon)...]
        let text = afterColon.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, afterColon.first?.isWhitespace == true, isName(sender) else { return nil }
        guard !notSenders.contains(sender.lowercased()) else { return nil }
        return SenderMessage(sender: sender, text: text)
    }

    static func isName(_ value: String) -> Bool {
        let words = value.split(separator: " ")
        guard let firstWord = words.first, let first = firstWord.first, words.count <= 4, value.count <= 40 else { return false }
        guard first.isLetter, first.isUppercase || selfNames.contains(firstWord.lowercased()) else { return false }
        return value.allSatisfy { $0.isLetter || $0 == " " || $0 == "." || $0 == "'" || $0 == "-" }
    }

    static func isSelf(_ sender: String) -> Bool {
        selfNames.contains(sender.lowercased())
    }

    /// Reads who the user is talking to and what the other person wrote, from the parts of the
    /// context the user allowed and from the instruction (a pasted message is still theirs).
    public static func analyze(instruction: String, context: ScreenContext, options: ContextOptions) -> Conversation {
        func allowed(_ include: Bool, _ value: String?) -> String? {
            guard include, let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        let focused = allowed(options.includeFocusedText, context.focusedText)
        let selected = allowed(options.includeSelection, context.selectedText)
        let window = allowed(options.includeWindowText, context.windowText)

        var counts: [String: Int] = [:]
        var order: [String] = []
        var otherMessages: [String] = []
        func push(_ text: String) {
            if !otherMessages.contains(text) { otherMessages.append(text) }
        }

        // Sender-labeled messages, wherever they are, belong to their sender. The focused field is
        // the user's own draft, so only a header there marks someone else's message.
        for source in [instruction, selected, focused, window].compactMap({ $0 }) {
            for line in source.components(separatedBy: .newlines) {
                guard let message = parseLine(line), !isSelf(message.sender) else { continue }
                if counts[message.sender] == nil { order.append(message.sender) }
                counts[message.sender, default: 0] += 1
                push(message.text)
            }
        }

        // Other lines of the window are someone's messages or the page around them. None of them
        // is the user's draft, which lives in the focused field.
        if let window {
            let draft = focused.map(normalized) ?? ""
            for line in window.components(separatedBy: .newlines) where parseLine(line) == nil {
                let line = line.trimmingCharacters(in: .whitespaces)
                let words = normalized(line)
                if words.split(separator: " ").count < 5 || (!draft.isEmpty && draft.contains(words)) { continue }
                push(line)
            }
        }

        // The most frequent sender; the first one seen wins a tie.
        var contact: String?
        for sender in order where contact == nil || counts[sender, default: 0] > counts[contact!, default: 0] {
            contact = sender
        }
        let app = [context.appName, context.bundleID, context.windowTitle].compactMap { $0 }.joined(separator: " ").lowercased()
        let isChat = options.includeApp && chatApps.contains { app.contains($0) }
        return Conversation(contact: contact, isChat: isChat, otherMessages: otherMessages)
    }

    /// True when the instruction asks to rewrite, translate, fix, or quote text, so a reply close to
    /// the text on screen is what the user wants.
    public static func asksForCopy(_ instruction: String) -> Bool {
        instruction.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .contains { word in copyRequests.contains { word.hasPrefix($0) } }
    }

    /// The message the reply copies or paraphrases, if any.
    ///
    /// Words are compared by their first five letters without accents, so "preciso" and "precisei"
    /// match. A reply echoes a message when it contains it, or when at least four stems are shared,
    /// they make up 60% or more of the reply, and they cover half or more of the message. A real
    /// reply reuses a word or two ("ele", "precisa"); the echo in the bug report reused 8 of its 12
    /// stems and 8 of the message's 13.
    public static func findEcho(reply: String, messages: [String]) -> Echo? {
        let replyWords = normalized(reply)
        let replyStems = stems(replyWords)
        guard replyStems.count >= minSharedStems else { return nil }
        var best: Echo?
        for message in messages {
            let messageWords = normalized(message)
            let messageStems = stems(messageWords)
            guard messageStems.count >= minSharedStems else { continue }
            let shared = replyStems.intersection(messageStems).count
            let similarity = 2.0 * Double(shared) / Double(replyStems.count + messageStems.count)
            let contains = replyWords.contains(messageWords) || messageWords.contains(replyWords)
            let paraphrase = shared >= minSharedStems
                && Double(shared) / Double(replyStems.count) >= replyShare
                && Double(shared) / Double(messageStems.count) >= messageShare
            if contains || paraphrase, best == nil || similarity > best!.similarity {
                best = Echo(message: message, similarity: contains ? max(similarity, 0.99) : similarity)
            }
        }
        return best
    }

    /// The note added to the last turn when the first reply echoed the other person.
    public static func correction(for echo: Echo, contact: String?) -> String {
        let who = contact ?? "the other person"
        return "Your previous reply repeated a message from \(who) (\"\(echo.message.prefix(300))\") instead of answering it. Write the user's own reply to \(who) now, as the user; do not repeat or rephrase that message."
    }

    /// Lowercase words without accents or punctuation, separated by single spaces.
    static func normalized(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .joined(separator: " ")
    }

    static func stems(_ words: String) -> Set<String> {
        Set(words.split(separator: " ").map { String($0.prefix(5)) })
    }
}

/// Checks each finished reply against the other person's messages and allows one retry.
public struct EchoGuard: Sendable {
    private var contact: String?
    private var messages: [String] = []
    private var first: (raw: String, echo: Echo)?
    private var retried = false
    public private(set) var report: EchoReport?

    public init(instruction: String, context: ScreenContext, options: ContextOptions) {
        guard !EchoDetector.asksForCopy(instruction) else { return }
        let conversation = EchoDetector.analyze(instruction: instruction, context: context, options: options)
        contact = conversation.contact
        messages = conversation.otherMessages
    }

    /// `raw` is the whole reply as it streamed; `suggestion` is the part that would be typed.
    public mutating func check(raw: String, suggestion: String) -> EchoVerdict {
        guard let echo = EchoDetector.findEcho(reply: suggestion, messages: messages) else {
            // A clean reply ends the retry: nothing of the first attempt may linger to be shown.
            first = nil
            return .accept
        }
        if !retried {
            retried = true
            report = EchoReport(firstSimilarity: Self.percent(echo.similarity), retrySimilarity: nil, keptFirst: false)
            first = (raw, echo)
            return .retry(EchoDetector.correction(for: echo, contact: contact))
        }
        guard let first else { return .accept }
        self.first = nil
        let keptFirst = first.echo.similarity < echo.similarity
        report = EchoReport(
            firstSimilarity: Self.percent(first.echo.similarity),
            retrySimilarity: Self.percent(echo.similarity),
            keptFirst: keptFirst
        )
        return keptFirst ? .useFirst(first.raw) : .accept
    }

    /// The first attempt, kept while the retry runs so a failed retry can fall back to it.
    public var firstAttempt: String? { first?.raw }

    static func percent(_ similarity: Double) -> Int {
        min(100, max(0, Int((similarity * 100).rounded())))
    }
}

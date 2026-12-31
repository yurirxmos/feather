import Foundation

public struct Turn: Equatable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
    }

    public var role: Role
    public var text: String

    public init(role: Role, text: String) {
        self.role = role
        self.text = text
    }
}

public struct GenerationRequest: Equatable, Sendable {
    public enum Reasoning: Equatable, Sendable {
        /// Asks the model to skip extended reasoning. Writing short text rarely needs it, and it
        /// can delay the first word by tens of seconds.
        case minimal
        /// Leaves reasoning to the model's own default.
        case providerDefault
    }

    /// Whether the Feather Plus proxy should report what it did with this request. Only an admin
    /// account may ask, and the proxy checks again; the value is the `X-Feather-Debug` header.
    public enum Debug: String, Equatable, Sendable {
        /// A normal reply: metadata headers only, still counted against the allowance.
        case metadata = "1"
        /// The panel's on-demand "What does the AI see?" call: metadata headers, never charged.
        case describe
    }

    public var system: String
    /// Alternating user/assistant turns, starting and ending with a user turn.
    public var turns: [Turn]
    /// Attached to the first user turn.
    public var imageJPEG: Data?
    public var model: String
    public var maxTokens: Int
    public var sessionID: String
    public var reasoning: Reasoning
    public var debug: Debug?

    public init(
        system: String,
        turns: [Turn],
        imageJPEG: Data?,
        model: String,
        maxTokens: Int,
        sessionID: String = "",
        reasoning: Reasoning = .minimal,
        debug: Debug? = nil
    ) {
        self.system = system
        self.turns = turns
        self.imageJPEG = imageJPEG
        self.model = model
        self.maxTokens = maxTokens
        self.sessionID = sessionID
        self.reasoning = reasoning
        self.debug = debug
    }
}

public enum StreamChunk: Equatable, Sendable {
    case text(String)
    /// The last text of the response; the stream ends after it.
    case finalText(String)
    case done
    case ignore
}

public enum LLMError: Error, Equatable, Sendable {
    case missingAPIKey
    case missingModel
    case invalidBaseURL
    case http(status: Int, message: String?)
    case api(message: String)
    case refused
    case timedOut
    /// The stream stopped sending text before it said it was done.
    case stalled
    /// The request never reached the provider.
    case network
}

extension LLMError {
    /// The technical line shown under the panel's error; at most this many characters.
    public static let maxDetailCharacters = 300

    /// Closed list of secret names followed by `:` or `=` and a value, quoted or not. Keep the pattern and
    /// the test cases identical in `error.rs`.
    /// shortcut: an unquoted value without a digit is redacted only when it ends the text or clause, so
    /// "Invalid token: expected a string" stays readable; tighten if providers echo such values mid-sentence.
    private static let namedSecretPattern =
        #"(?i)((?:\b|_|access|auth|client|refresh)(?:api[ _-]?key|token|authorization|bearer|password|secret)["']?\s*[:=]\s*)(?:"[^"\\]*(?:\\.[^"\\]*)*"?|'[^']*'?|(?:bearer|basic)\s+\S+|\S*\d\S*|[^\s,;"'{}]+(\s*$|[,;}]))"#

    /// Whether a 429's provider text means the period allowance is spent (not a short rate limit).
    /// Only used to choose the friendly wording; the HTTP status remains the source of truth.
    public static func isQuotaMessage(_ message: String?) -> Bool {
        guard let message else { return false }
        let normalized = message.lowercased().split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let phrases = [
            "monthly allowance",
            "allowance spent",
            "allowance exhausted",
            "allowance exceeded",
            "quota exceeded",
            "quota exhausted",
            "insufficient quota",
            "insufficient_quota",
            "out of quota",
            "usage limit reached",
            "monthly limit reached",
        ]
        return phrases.contains { normalized.contains($0) }
    }

    /// Builds the technical detail for an HTTP status and provider message, then sanitizes it.
    public static func httpDetail(status: Int, message: String?) -> String? {
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let raw = trimmed.isEmpty ? "HTTP \(status)" : "\(status): \(trimmed)"
        return sanitizedDetail(raw)
    }

    /// Cleans provider text for the secondary line: removes control and bidi/zero-width characters,
    /// collapses whitespace, redacts echoed credentials, and truncates by characters (never bytes).
    public static func sanitizedDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var cleaned = String.UnicodeScalarView()
        var pendingSpace = false
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            // First: Foundation counts U+200B as whitespace, which would split a secret in two.
            if isBidiOrZeroWidth(value) { continue }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !cleaned.isEmpty { pendingSpace = true }
                continue
            }
            if CharacterSet.controlCharacters.contains(scalar) { continue }
            if pendingSpace {
                cleaned.append(" ")
                pendingSpace = false
            }
            cleaned.append(scalar)
        }
        let text = String(cleaned).trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: namedSecretPattern, with: "$1[redacted]$2", options: .regularExpression)
        guard !text.isEmpty else { return nil }

        var masked: [String] = []
        var redactNext = false
        for word in text.split(separator: " ", omittingEmptySubsequences: true).map(String.init) {
            if redactNext {
                masked.append("[redacted]")
                redactNext = false
                continue
            }
            if word.lowercased() == "bearer" {
                masked.append(word)
                redactNext = true
                continue
            }
            masked.append(maskWord(word))
        }
        let joined = masked.joined(separator: " ")
        guard !joined.isEmpty else { return nil }
        let truncated: String
        if joined.count > maxDetailCharacters {
            truncated = String(joined.prefix(maxDetailCharacters - 1)) + "…"
        } else {
            truncated = joined
        }
        let trimmed = truncated.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isBidiOrZeroWidth(_ value: UInt32) -> Bool {
        value == 0x061C || (0x200B...0x200F).contains(value) || (0x202A...0x202E).contains(value)
            || (0x2066...0x2069).contains(value) || value == 0xFEFF
    }

    /// Redacts credential-looking tokens a provider might echo back: `key=value` with a secret-like
    /// key, `sk-...`, and long opaque tokens. Ordinary words are left alone.
    private static func maskWord(_ word: String) -> String {
        if let equals = word.firstIndex(of: "=") {
            let name = String(word[..<equals])
            let value = String(word[word.index(after: equals)...])
            let lower = name.lowercased()
            let secretKey = ["key", "token", "secret", "password", "authorization", "auth"].contains { lower.contains($0) }
            if secretKey && !value.isEmpty { return "\(name)=[redacted]" }
        }
        let lower = word.lowercased()
        if lower.hasPrefix("sk-") && word.count >= 8 { return "[redacted]" }
        var allowed = true
        var hasAlphanumeric = false
        for scalar in word.unicodeScalars {
            let value = scalar.value
            let alphanumeric = (48...57).contains(value) || (65...90).contains(value) || (97...122).contains(value)
            let symbol = value == 46 || value == 95 || value == 126 || value == 43 || value == 47 || value == 45 || value == 61
            if alphanumeric {
                hasAlphanumeric = true
            } else if !symbol {
                allowed = false
                break
            }
        }
        if word.count >= 24 && allowed && hasAlphanumeric {
            return "[redacted]"
        }
        return word
    }
}

public enum ConnectionKind: String, CaseIterable, Sendable {
    case openCodeGo
    case openAI
    case claude
    case featherPlus

    public var defaultModel: String {
        switch self {
        case .openCodeGo: OpenCodeGoProvider.defaultModel
        case .openAI: OpenAIProvider.defaultModel
        case .claude: ClaudeProvider.defaultModel
        case .featherPlus: FeatherPlusProvider.defaultModel
        }
    }
}

/// A chat backend that streams text over server-sent events.
public protocol LLMProvider: Sendable {
    func makeURLRequest(for request: GenerationRequest) throws -> URLRequest
    func parse(_ event: SSEEvent) throws -> StreamChunk
    func errorMessage(fromBody body: Data) -> String?
    /// Whether `GenerationRequest.reasoning` changes the request body.
    var controlsReasoning: Bool { get }
    /// A URL on the provider's host that is cheap to request without credentials.
    var preconnectURL: URL? { get }
}

extension LLMProvider {
    public func errorMessage(fromBody body: Data) -> String? {
        ProviderTransport.errorMessage(from: body)
    }

    public var controlsReasoning: Bool { false }
    public var preconnectURL: URL? { nil }

    /// Opens the connection to the provider before the prompt is ready, so DNS, TCP, and TLS
    /// are done when the user submits. Sends no credentials, prompt, or screen content.
    public func preconnect(session: URLSession = .shared) async {
        guard let url = preconnectURL else { return }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "HEAD"
        request.setValue(ProviderTransport.userAgent, forHTTPHeaderField: "User-Agent")
        _ = try? await session.data(for: request)
    }

    /// Streams text deltas. Cancelling the consuming task cancels the HTTP request. The stream
    /// fails with `LLMError.timedOut` once `deadline` passes. `onResponse` sees every response
    /// before its body, including a rejected one, for the admin debug headers.
    public func stream(
        _ request: GenerationRequest,
        session: URLSession = .shared,
        deadline: Duration = LLMStreamPump.responseDeadline,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)? = nil
    ) -> AsyncThrowingStream<String, Error> {
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    var request = request
                    if !controlsReasoning || ReasoningSupport.shared.rejectsMinimal(request.model) {
                        request.reasoning = .providerDefault
                    }
                    var (bytes, status) = try await open(request, session: session, onResponse: onResponse)
                    // Some models reject the reasoning control. Ask again with the model's
                    // default and remember it, so later requests skip the failed attempt.
                    if status == 400, request.reasoning == .minimal {
                        request.reasoning = .providerDefault
                        (bytes, status) = try await open(request, session: session, onResponse: onResponse)
                        if (200..<300).contains(status) {
                            ReasoningSupport.shared.markMinimalRejected(request.model)
                        }
                    }
                    guard (200..<300).contains(status) else {
                        let body = try await LLMStreamPump.readErrorBody(from: bytes)
                        throw LLMStreamPump.httpError(statusCode: status, body: body, provider: self)
                    }
                    for try await text in LLMStreamPump.stream(lines: bytes.lines, parse: { try self.parse($0) }) {
                        continuation.yield(text)
                    }
                    continuation.finish()
                } catch let error as URLError where error.code != .cancelled {
                    continuation.finish(throwing: LLMError.network)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return LLMStreamPump.limit(stream, to: deadline)
    }

    private func open(
        _ request: GenerationRequest,
        session: URLSession,
        onResponse: (@Sendable (HTTPURLResponse) -> Void)?
    ) async throws -> (URLSession.AsyncBytes, Int) {
        let (bytes, response) = try await session.bytes(for: makeURLRequest(for: request))
        let http = response as? HTTPURLResponse
        if let http { onResponse?(http) }
        return (bytes, http?.statusCode ?? 0)
    }
}

/// Models that returned HTTP 400 for `GenerationRequest.Reasoning.minimal` during this launch.
public final class ReasoningSupport: @unchecked Sendable {
    public static let shared = ReasoningSupport()

    private let lock = NSLock()
    private var rejectingModels: Set<String> = []

    public init() {}

    public func rejectsMinimal(_ model: String) -> Bool {
        lock.withLock { rejectingModels.contains(model) }
    }

    public func markMinimalRejected(_ model: String) {
        lock.withLock { _ = rejectingModels.insert(model) }
    }
}

extension URL {
    /// Parses a user-entered base URL and appends `path`, tolerating a trailing slash.
    static func endpoint(base: String, path: String) throws -> URL {
        var trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        guard let url = URL(string: trimmed + path), let scheme = url.scheme,
              ["http", "https"].contains(scheme), url.host != nil
        else {
            throw LLMError.invalidBaseURL
        }
        return url
    }
}

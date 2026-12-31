import Foundation

/// Feather Plus's OpenAI-compatible endpoint. Every plan uses the same model, chosen by the
/// server, so the model sent is the selected mode's placeholder id and the request body is
/// otherwise OpenCode Go's.
public struct FeatherPlusProvider: LLMProvider {
    public var token: String
    public var baseURL: String

    /// The three modes a paying Feather Plus account can choose. The server maps each id to its
    /// OpenRouter model; "fast" and "premium" were old placeholders and mean Equilibrado now.
    public static let modes: [String] = ["rapido", "equilibrado", "high"]
    public static let defaultModel = "equilibrado"
    /// Model names only Feather Plus uses. `premium` was a tier that plans no longer have.
    private static let modelNames: Set<String> = ["rapido", "equilibrado", "high", "fast", "premium"]

    /// Canonical Feather Plus mode id for a stored or requested model; legacy and unknown names
    /// fall back to Equilibrado.
    public static func mode(for model: String) -> String {
        switch model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "rapido": return "rapido"
        case "high": return "high"
        default: return defaultModel
        }
    }

    /// The system the app runs on, as `feather-api` counts it in /admin. The package builds for
    /// macOS; the other branches keep a port from sending a name the server would have to guess.
    public static let platform: String = {
        #if os(macOS)
        "macOS"
        #elseif os(Windows)
        "Windows"
        #elseif os(Linux)
        "Linux"
        #else
        "Unknown"
        #endif
    }()

    /// The release channel sent to Feather Plus. The macOS app is always the direct build; the
    /// Windows Store build is the only one that sends `store`.
    public static let channel = "direct"

    /// Normalizes an app version to a short strict `X.Y.Z` for `X-Feather-Version`. Accepts
    /// `1.2.3`, `v1.2.3`, `1.2.3-beta.1`, `1.2.3+build`, and the MSIX four-part `1.2.3.0` (only
    /// when the fourth part is zero); anything else is nil so no arbitrary text reaches the header.
    public static func normalizedVersion(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") { trimmed.removeFirst() }
        if let suffix = trimmed.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            guard trimmed.index(after: suffix) < trimmed.endIndex else { return nil }
            trimmed = String(trimmed[..<suffix])
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 || (parts.count == 4 && parts[3] == "0") else { return nil }
        var normalized: [String] = []
        for part in parts.prefix(3) {
            guard !part.isEmpty, part.count <= 5, part.allSatisfy({ $0.isASCII && $0.isNumber }), let value = Int(part), value <= 65_535 else {
                return nil
            }
            normalized.append(String(value))
        }
        return normalized.joined(separator: ".")
    }

    /// The app's release version, read from the bundle and normalized; nil in dev builds.
    public static let appVersion: String? = FeatherPlusProvider.normalizedVersion(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)

    /// Release version for the header; tests may override it. The initializer keeps the bundle's.
    public var version: String? = FeatherPlusProvider.appVersion

    public init(token: String, baseURL: String = FeatherPlus.defaultBaseURL) {
        self.token = token
        self.baseURL = baseURL
    }

    public static func isPlusModel(_ model: String) -> Bool {
        modelNames.contains(model)
    }

    public func makeURLRequest(for request: GenerationRequest) throws -> URLRequest {
        guard !token.isEmpty else { throw LLMError.missingAPIKey }
        guard !request.model.isEmpty else { throw LLMError.missingModel }
        // Send the canonical mode id; older builds stored or sent "fast" and "premium".
        var normalized = request
        normalized.model = Self.mode(for: request.model)
        var urlRequest = try ProviderTransport.request(
            endpoint: .endpoint(base: baseURL, path: "/v1/chat/completions"),
            token: token,
            sessionHeader: nil,
            body: OpenCodeGoProvider(apiKey: token, baseURL: baseURL).body(for: normalized)
        )
        // Which system asked, for /admin's platform counts. Only Feather Plus sees it.
        urlRequest.setValue(Self.platform, forHTTPHeaderField: "X-Feather-Platform")
        // Release channel and normalized app version, for the future per-channel minimum version
        // check. Additive metadata, only sent to Feather Plus.
        urlRequest.setValue(Self.channel, forHTTPHeaderField: "X-Feather-Channel")
        if let normalizedVersion = Self.normalizedVersion(self.version) {
            urlRequest.setValue(normalizedVersion, forHTTPHeaderField: "X-Feather-Version")
        }
        // The proxy decides whether this account may debug, and answers with metadata headers
        // instead of content. Other providers have no debug headers to read.
        if let debug = request.debug { urlRequest.setValue(debug.rawValue, forHTTPHeaderField: "X-Feather-Debug") }
        return urlRequest
    }

    /// Reasoning controls are model specific, and the client does not know the real model, so
    /// the server decides. The proxy also reports upstream 400s as 502, so the retry without
    /// the control would never run.
    public var controlsReasoning: Bool { false }

    public var preconnectURL: URL? { try? .endpoint(base: baseURL, path: "/health") }

    public func parse(_ event: SSEEvent) throws -> StreamChunk {
        try OpenCodeGoProvider(apiKey: token, baseURL: baseURL).parse(event)
    }
}

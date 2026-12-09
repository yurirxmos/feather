import Foundation

/// What the Feather Plus proxy reported for an admin's request, read from the `X-Feather-Debug-*`
/// response headers. Metadata only: which provider and model answered, whether the screenshot was
/// forwarded or stripped, its size, and the providers tried.
public struct DebugServer: Equatable, Sendable {
    public var provider: String?
    public var model: String?
    /// `forwarded`, `stripped` (the model can't read images), or `none`.
    public var image: String?
    public var imageBytes: Int?
    /// One entry per provider tried, such as `workers-ai:daily_limit` and `opencode-go:ok`.
    public var attempts: [String]

    public init(
        provider: String? = nil,
        model: String? = nil,
        image: String? = nil,
        imageBytes: Int? = nil,
        attempts: [String] = []
    ) {
        self.provider = provider
        self.model = model
        self.image = image
        self.imageBytes = imageBytes
        self.attempts = attempts
    }

    /// Nil when the response carries no debug headers, as for a provider other than Feather Plus
    /// or an account the proxy did not accept as an admin.
    public init?(response: HTTPURLResponse) {
        func value(_ name: String) -> String? {
            guard let raw = response.value(forHTTPHeaderField: name)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty
            else { return nil }
            return raw
        }
        provider = value("X-Feather-Debug-Provider")
        model = value("X-Feather-Debug-Model")
        image = value("X-Feather-Debug-Image")
        imageBytes = value("X-Feather-Debug-Image-Bytes").flatMap { Int($0) }
        attempts = value("X-Feather-Debug-Attempts")?.split(separator: ",").map(String.init) ?? []
        if provider == nil, model == nil, image == nil, imageBytes == nil, attempts.isEmpty { return nil }
    }
}

/// One part of the context, as the first turn actually carried it.
public struct DebugField: Equatable, Sendable {
    public enum Kind: String, Hashable, Sendable, CaseIterable {
        case app
        case windowTitle
        case selectedText
        case focusedText
        case windowText
        case screenshot
    }

    /// `included`: sent with a value; `empty`: allowed but nothing was captured; `off`: the user
    /// left it out of this request.
    public enum State: String, Equatable, Sendable {
        case included
        case empty
        case off
    }

    public enum Detail: Equatable, Sendable {
        /// Characters that went into the prompt after the cut, and whether the 8,000-character
        /// limit cut the value. `partial` is a window the capture itself could not read whole.
        case characters(count: Int, cut: Bool, partial: Bool)
        /// The screenshot that went with the request.
        case image(bytes: Int, width: Int?, height: Int?)
        /// The screenshot was still being taken when the request left.
        case notReady
    }

    public var kind: Kind
    public var state: State
    public var detail: Detail?

    public init(kind: Kind, state: State, detail: Detail? = nil) {
        self.kind = kind
        self.state = state
        self.detail = detail
    }
}

/// The screenshot actually sent, and its size.
public struct DebugImage: Equatable, Sendable {
    public var bytes: Int
    public var width: Int?
    public var height: Int?

    public init(bytes: Int, width: Int? = nil, height: Int? = nil) {
        self.bytes = bytes
        self.width = width
        self.height = height
    }
}

public enum DebugFields {
    /// Describes every context source exactly as `PromptBuilder.firstTurn` used it. `late` marks a
    /// screenshot that was not ready when the request left.
    public static func fields(
        context: ScreenContext,
        options: ContextOptions,
        image: DebugImage?,
        late: Bool
    ) -> [DebugField] {
        func text(_ value: String?) -> String? {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : PromptBuilder.neutralized(trimmed)
        }
        func field(_ kind: DebugField.Kind, included: Bool, value: String?, partial: Bool = false) -> DebugField {
            guard included else { return DebugField(kind: kind, state: .off) }
            guard let value else { return DebugField(kind: kind, state: .empty) }
            let count = value.count
            return DebugField(
                kind: kind,
                state: .included,
                detail: .characters(
                    count: min(count, PromptBuilder.maxFieldCharacters),
                    cut: count > PromptBuilder.maxFieldCharacters,
                    partial: partial
                )
            )
        }

        let app = text(context.appName)
        let selected = text(context.selectedText)
        let focused = text(context.focusedText)
        // The first turn sends the focused text only when it differs from the selection.
        let focusedSent = focused != nil && focused != selected
        var fields = [
            field(.app, included: options.includeApp, value: app),
            field(.windowTitle, included: options.includeApp, value: text(context.windowTitle)),
            field(.selectedText, included: options.includeSelection, value: selected),
            field(.focusedText, included: options.includeFocusedText, value: focusedSent ? focused : nil),
            field(
                .windowText,
                included: options.includeWindowText,
                value: text(context.windowText),
                partial: context.windowTextWasTruncated
            ),
        ]
        if !options.includeWindow {
            fields.append(DebugField(kind: .screenshot, state: .off))
        } else if let image {
            fields.append(DebugField(kind: .screenshot, state: .included, detail: .image(bytes: image.bytes, width: image.width, height: image.height)))
        } else {
            fields.append(DebugField(kind: .screenshot, state: .empty, detail: late ? .notReady : nil))
        }
        return fields
    }
}

/// The on-demand "What does the AI see?" request. It asks about the exact first turn and screenshot
/// the reply carried, without changing the prompt the reply itself uses.
public enum DebugPrompt {
    public static let describe = """
        You are checking what another assistant was given. Read the attached screenshot and the \
        context above, then describe, briefly and concretely, what you see and what you understand \
        from the context. Say plainly when there is no screenshot attached. Answer in the language \
        of the context, in plain text, with no tags or headings.
        """

    /// The user turn that asks for the description, after the exact context the reply carried.
    public static let describeInstruction = "Describe the screenshot and what you understood from the context above."
}

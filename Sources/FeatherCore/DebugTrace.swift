import Foundation

/// Dev-only trace of one panel invocation, written to `dev-logs/` at the repository root.
///
/// A debug build keeps one text file per invocation and flushes every line, so a freeze leaves the
/// file ending exactly at the last event. Release builds never write: `DebugTrace()` returns nil
/// and no folder is created.
///
/// Never put a key, a token, or the screenshot itself here: only sizes and dimensions. The
/// instruction, the captured context, and the reply are allowed: it is the owner's own machine in a
/// dev build, and `dev-logs/` is ignored by git.
public struct DebugTrace {
    /// The folder at the repository root holding one file per panel invocation.
    public static let directory = "dev-logs"

    /// The repository root of a dev checkout: this file lives in `Sources/FeatherCore/`.
    public static var root: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    /// `dev-logs/2026-12-09T20-14-05Z.md` for the given instant.
    public static func path(for root: URL, epochMilliseconds: Int) -> URL {
        root.appendingPathComponent(directory).appendingPathComponent(fileName(epochMilliseconds: epochMilliseconds))
    }

    /// The file name of a run started at `epochMilliseconds`, in UTC.
    public static func fileName(epochMilliseconds: Int) -> String {
        let parts = utc(epochMilliseconds)
        return String(
            format: "%04ld-%02ld-%02ldT%02ld-%02ld-%02ldZ.md",
            parts.year ?? 0, parts.month ?? 0, parts.day ?? 0,
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0
        )
    }

    /// `20:14:05.123`, the prefix of every line, in UTC.
    public static func timestamp(epochMilliseconds: Int) -> String {
        let parts = utc(epochMilliseconds)
        let millis = ((epochMilliseconds % 1000) + 1000) % 1000
        return String(
            format: "%02ld:%02ld:%02ld.%03ld",
            parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0, millis
        )
    }

    /// One event line, newline included.
    public static func line(epochMilliseconds: Int, event: String, detail: String) -> String {
        let prefix = "\(timestamp(epochMilliseconds: epochMilliseconds)) \(event)"
        return detail.isEmpty ? "\(prefix)\n" : "\(prefix) \(detail)\n"
    }

    /// A quoted value that stays on one line.
    public static func quote(_ text: String) -> String {
        "\"\(escaped(text))\""
    }

    /// Newlines and quotes escaped, so one event is always one line.
    public static func escaped(_ text: String) -> String {
        text.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    /// Characters, not bytes: the model counts characters.
    public static func characters(_ text: String) -> Int {
        text.unicodeScalars.count
    }

    /// The host of a base URL, without scheme, path, or credentials.
    public static func host(_ url: String) -> String {
        let rest = url.range(of: "://").map { String(url[$0.upperBound...]) } ?? url
        let host = rest.split(whereSeparator: { $0 == "/" || $0 == "?" || $0 == "#" }).first.map(String.init) ?? ""
        return host.trimmingCharacters(in: .whitespaces)
    }

    /// Milliseconds since the Unix epoch, the instant every line is stamped with.
    public static func nowMilliseconds() -> Int {
        Int((Date().timeIntervalSince1970 * 1000).rounded())
    }

    private var handle: FileHandle?
    private var lastProgress = Date()

    /// Starts the file for one panel invocation, creating `dev-logs/` when needed.
    /// Nil outside a debug build, or when the folder cannot be written.
    public init?() {
        #if DEBUG
        let path = Self.path(for: Self.root, epochMilliseconds: Self.nowMilliseconds())
        do {
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
        } catch {
            return nil
        }
        guard FileManager.default.createFile(atPath: path.path, contents: nil) else { return nil }
        guard let handle = try? FileHandle(forWritingTo: path) else { return nil }
        self.handle = handle
        #else
        return nil
        #endif
    }

    /// Whether this build writes a file.
    public var isOn: Bool {
        handle != nil
    }

    /// One event line, written and flushed at once. `detail` only runs when tracing is on.
    public mutating func event(_ name: String, _ detail: @autoclosure () -> String = "") {
        guard let handle else { return }
        let text = Self.line(epochMilliseconds: Self.nowMilliseconds(), event: name, detail: detail())
        guard let data = text.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
        try? handle.synchronize()
    }

    /// A heartbeat at most once a second, so a long stream stays readable.
    public mutating func progress(characters: Int) {
        guard handle != nil, Date().timeIntervalSince(lastProgress) >= 1 else { return }
        lastProgress = Date()
        event("progress", "chars=\(characters)")
    }

    private static func utc(_ epochMilliseconds: Int) -> DateComponents {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? TimeZone(identifier: "UTC")!
        return calendar.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: Date(timeIntervalSince1970: Double(epochMilliseconds) / 1000)
        )
    }
}

import FeatherCore
import Foundation
import ImageIO

/// Everything the panel's Debug section shows for one session. It lives in memory with the
/// session and is discarded when the panel closes: never saved, logged, exported, or put in
/// `RecentConversations`.
struct DebugSnapshot {
    struct Vision {
        var isLoading = false
        var text = ""
        var error: String? = nil
        var server: DebugServer? = nil
    }

    var fields: [DebugField]
    /// The exact first turn the reply carried.
    var context: String
    var systemPrompt: String
    /// The screenshot exactly as sent, and its size.
    var image: DebugImage?
    var sentImageJPEG: Data?
    /// The screenshot was still being taken when the request left.
    var imageLate: Bool
    /// What Feather Plus reported, when it answered with debug headers.
    var server: DebugServer? = nil
    var error: String? = nil
    /// The reply repeated the other person and was generated again; see `EchoGuard`.
    var echo: EchoReport? = nil
    var vision = Vision()
}

/// Carries the last response headers from the streaming task back to the panel without a hop.
final class DebugHeaders: @unchecked Sendable {
    private let lock = NSLock()
    private var value: DebugServer?

    func set(_ server: DebugServer?) {
        lock.lock()
        defer { lock.unlock() }
        value = server
    }

    var server: DebugServer? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

/// The pixel size of a JPEG, read from its header without decoding the image.
func jpegDimensions(_ data: Data) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
          let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
          let height = properties[kCGImagePropertyPixelHeight as String] as? Int
    else { return nil }
    return (width, height)
}

import AppKit
import Sparkle

/// Owns Sparkle's standard updater. Release builds carry `SUFeedURL` in their Info.plist (see
/// `scripts/bundle.sh`); local builds without it never start the updater.
///
/// The owner's rule: an update installs without asking the user. Sparkle's silent mode downloads
/// it in the background and applies it on the next quit, which is when macOS lets a running bundle
/// be replaced; the scheduled check and the check on launch are what find it.
@MainActor
final class AppUpdater: NSObject {
    private var controller: SPUStandardUpdaterController?

    override init() {
        super.init()
        if let feedURL = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String, !feedURL.isEmpty {
            controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
            // Never asks, and never opens an alert: the download runs quietly and the install
            // happens when Feather quits.
            controller?.updater.automaticallyDownloadsUpdates = true
        }
    }

    var isConfigured: Bool {
        controller != nil
    }

    @objc func checkForUpdates(_ sender: Any?) {
        controller?.checkForUpdates(sender)
    }

    /// Silent check on launch, in addition to Sparkle's scheduled checks: an update it finds
    /// downloads and installs without a prompt.
    func checkForUpdatesInBackground() {
        controller?.updater.checkForUpdatesInBackground()
    }
}

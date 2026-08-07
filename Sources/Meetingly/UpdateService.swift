import AppKit
import Foundation
import MeetinglyCore

/// FR-54: in-app updates check a signed feed, install only with user consent, and can
/// be disabled. When disabled, this type makes no network request of any kind - it is
/// the only background network call in the default configuration (NFR-2).
@MainActor
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    @Published private(set) var availableUpdate: AppcastItem?
    @Published private(set) var isChecking = false
    @Published private(set) var lastError: String?

    private let preferences = AppEnvironment.shared.preferences

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    private var checker: UpdateChecker? {
        guard
            let feed = Bundle.main.object(forInfoDictionaryKey: "MeetinglyFeedURL") as? String,
            let url = URL(string: feed)
        else { return nil }
        let key = Bundle.main.object(forInfoDictionaryKey: "MeetinglyUpdatePublicKey") as? String ?? ""
        return UpdateChecker(feedURL: url, publicKeyBase64: key)
    }

    /// True when this build is capable of updating itself at all. Without a public key
    /// there is no way to verify a download, so updates stay off rather than accepting
    /// an unverified one.
    var isConfigured: Bool {
        guard let key = Bundle.main.object(forInfoDictionaryKey: "MeetinglyUpdatePublicKey") as? String
        else { return false }
        return !key.isEmpty && checker != nil
    }

    /// Once a day at most, and never when the user has turned checks off.
    func checkOnLaunch() {
        guard preferences.automaticUpdateChecks, isConfigured else { return }
        if let last = preferences.lastUpdateCheck, Date().timeIntervalSince(last) < 86_400 { return }
        Task { await check(userInitiated: false) }
    }

    func check(userInitiated: Bool) async {
        guard let checker else {
            lastError = "This build has no update feed configured."
            return
        }
        // A manual check works even with automatic checks off; an automatic one does not.
        let enabled = userInitiated || preferences.automaticUpdateChecks
        guard enabled else { return }

        isChecking = true
        lastError = nil
        defer { isChecking = false }

        do {
            let item = try await checker.checkForUpdate(
                currentVersion: currentVersion, enabled: enabled)
            preferences.lastUpdateCheck = Date()
            availableUpdate = item
            if let item {
                present(item)
            } else if userInitiated {
                let alert = NSAlert()
                alert.messageText = "Meetingly is up to date"
                alert.informativeText = "You're running version \(currentVersion)."
                alert.runModal()
            }
        } catch {
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            lastError = message
            if userInitiated {
                let alert = NSAlert()
                alert.messageText = "Couldn't check for updates"
                alert.informativeText = message
                alert.runModal()
            }
        }
    }

    /// FR-54: installs only with user consent, and only after the signature verifies.
    private func present(_ item: AppcastItem) {
        let alert = NSAlert()
        alert.messageText = "Meetingly \(item.shortVersion) is available"
        alert.informativeText =
            (item.releaseNotes ?? "A new version is available.")
            + "\n\nYou're running \(currentVersion)."
        alert.addButton(withTitle: "Download")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        Task {
            do {
                guard let checker else { return }
                let url = try await checker.downloadAndVerify(item)
                // The signature verified; hand the disk image to the user rather than
                // replacing the running app underneath them.
                NSWorkspace.shared.open(url)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .critical
                alert.messageText = "The update was not installed"
                alert.informativeText =
                    (error as? LocalizedError)?.errorDescription ?? "\(error)"
                alert.runModal()
            }
        }
    }
}

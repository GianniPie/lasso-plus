import AppKit
import Observation
import Sparkle

/// In-app updates, through Sparkle.
///
/// Lasso reads the update feed (`appcast.xml`, published with each GitHub release; `SUFeedURL` in
/// Info.plist) and installs a new version only if its archive is signed with Lasso's update key
/// (EdDSA; the public half is `SUPublicEDKey`, the private half stays in the maintainer's Keychain).
/// That key, not Apple's code signature, is what an update is trusted by, so updates keep working when
/// the Apple Development certificate changes.
///
/// No web view anywhere: release notes in the feed are plain text (`sparkle:format="plain-text"`),
/// which Sparkle shows in a text view. Local-only mode blocks every check at the source
/// (`updater(_:mayPerform:)`), whatever starts it: the schedule, the menu, or Settings.
@MainActor
@Observable
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    @ObservationIgnored private var controller: SPUStandardUpdaterController?

    /// Mirrors Sparkle's own setting (stored by Sparkle in Lasso's defaults).
    var automaticallyChecks: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue }
    }

    /// Download and install updates on their own (Sparkle's setting; on by default via
    /// `SUAutomaticallyUpdate`). Installed as soon as Lasso is idle, see `installWhenIdle`.
    var automaticallyInstalls: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue }
    }

    /// Whether "Check for Updates…" can run right now (not already checking, not local-only, not a
    /// custom build).
    var canCheck: Bool {
        (controller?.updater.canCheckForUpdates ?? false) && !PrivacyMode.localOnly && !Self.isCustomBuild
    }

    /// A build of the fork with Google Translate (`LassoCustomBuild` in Info.plist): never updated
    /// from the official feed, which would replace it.
    nonisolated static var isCustomBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey: "LassoCustomBuild") as? Bool ?? false
    }

    /// Called once at launch.
    func start() {
        // Not inside the unit-test host: no feed requests, no installs during a test run.
        guard controller == nil, !Self.isCustomBuild,
              ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self,
                                                  userDriverDelegate: nil)
    }

    @ObservationIgnored private var pendingInstall: (() -> Void)?
    @ObservationIgnored private var idleTimer: Timer?

    /// A downloaded update installs, and Lasso relaunches, the first moment nothing is in progress.
    /// Waiting for a quit would mean weeks: a menu bar app rarely quits.
    func installWhenIdle(_ install: @escaping () -> Void) {
        pendingInstall = install
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { _ in
            Task { @MainActor in AppUpdater.shared.installIfIdle() }
        }
        installIfIdle()
    }

    /// Idle: no capture overlay up, no chat reply (or Agent turn) streaming in any conversation.
    /// Replaceable so tests can make Lasso look busy.
    @ObservationIgnored var isIdle: () -> Bool = {
        !CaptureCoordinator.shared.isActive && !ChatController.shared.sessions.contains { $0.isStreaming }
            && Busy.count == 0
    }

    /// Whether a downloaded update is waiting for Lasso to be idle.
    var hasPendingInstall: Bool { pendingInstall != nil }

    func installIfIdle() {
        guard let install = pendingInstall, isIdle() else { return }
        pendingInstall = nil
        idleTimer?.invalidate()
        idleTimer = nil
        Log.app.notice("update · installing a downloaded update while idle")
        install()
    }

    func checkForUpdates() {
        guard !PrivacyMode.localOnly else { return }
        NSApp.activate(ignoringOtherApps: true)
        controller?.checkForUpdates(nil)
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    /// Sparkle has an update downloaded and would install it at quit; Lasso installs it when idle
    /// instead (returning true means Lasso takes over the timing).
    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let install = UncheckedInstall(run: immediateInstallHandler)
        Task { @MainActor in AppUpdater.shared.installWhenIdle(install.run) }
        return true
    }

    /// Testing hook: `defaults write <bundle id> LassoUpdateFeedURL <url>` points Lasso at another
    /// feed (a local server, for the end-to-end update test). Safe to leave in: whatever the feed, an
    /// update installs only if it's signed with Lasso's update key.
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.string(forKey: "LassoUpdateFeedURL")
    }

    /// The one gate for every update check: local-only means nothing leaves the Mac.
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        // This build adds Google Translate. An official update would install over it and take that
        // away, so it never checks: update it by building the fork again.
        if AppUpdater.isCustomBuild {
            throw NSError(domain: "Lasso.Updates", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Updates are off in this custom build (with Google Translate): an official update would replace it.",
            ])
        }
        if PrivacyMode.localOnly {
            throw NSError(domain: "Lasso.Updates", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Update checks are off in local-only mode.",
            ])
        }
    }
}

/// Sparkle's install block crosses to the main actor once; it's only ever called there.
private struct UncheckedInstall: @unchecked Sendable {
    let run: () -> Void
}

/// Work outside chat and capture that an update must not cut off: a result card's answer still
/// coming in, a model download. Hold it for the duration (`Busy.during { … }`).
@MainActor
enum Busy {
    private(set) static var count = 0
    static func begin() { count += 1 }
    static func end() { count = max(0, count - 1) }
    static func during<T>(_ work: () async throws -> T) async rethrows -> T {
        begin()
        defer { end() }
        return try await work()
    }
}

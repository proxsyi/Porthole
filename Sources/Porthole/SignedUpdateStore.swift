import AppKit
import Combine
import Foundation
import Security
import Sparkle

/// Sparkle owns archive verification, extraction, installation, and relaunch.
/// This gate keeps a running development bridge independent of the updater.
@MainActor final class UpdateInstallGate {
    private var bridges: Set<UUID> = []
    private var pending: (() -> Void)?
    private(set) var installationStarted = false
    var active: Bool { !bridges.isEmpty }
    var waiting: Bool { pending != nil }
    var canBeginBridge: Bool { !installationStarted && pending == nil }

    func beginBridge() -> UUID? {
        guard canBeginBridge else { return nil }
        let token = UUID()
        bridges.insert(token)
        return token
    }
    func endBridge(_ token: UUID) {
        bridges.remove(token)
    }
    func deferInstallation(_ handler: @escaping () -> Void) {
        pending = handler
    }
    func installWhenIdle() {
        guard !active, !installationStarted, let handler = pending else { return }
        pending = nil
        installationStarted = true
        handler()
    }
    func resetAfterFailure() {
        pending = nil
        installationStarted = false
    }
}

enum SignedUpdatePolicy {
    static let officialFeed = "https://github.com/proxsyi/Porthole/releases/latest/download/appcast.xml"
    static let releasePage = URL(string: "https://github.com/proxsyi/Porthole/releases")!
    static let productID = "com.proxsyi.porthole.dev"

    static func feed(in bundle: Bundle) -> URL? {
        guard let id = bundle.bundleIdentifier, let raw = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String,
              let url = URL(string: raw), let key = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
              Data(base64Encoded: key)?.count == 32,
              bundle.object(forInfoDictionaryKey: "SUVerifyUpdateBeforeExtraction") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "SURequireSignedFeed") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "SURequireFeedBundleIdentifier") as? Bool == true,
              bundle.object(forInfoDictionaryKey: "SUSignedFeedFailureExpirationInterval") as? Int == 0,
              bundle.object(forInfoDictionaryKey: "SUAllowsKeyRotationBeforeExtraction") as? Bool == false,
              bundle.object(forInfoDictionaryKey: "SUAllowsPackageUpdates") as? Bool == false else { return nil }
        if id == productID, raw == officialFeed { return url }
        #if DEBUG
        if id.hasPrefix("com.proxsyi.porthole.updatefixture."), isLoopback(url) { return url }
        #endif
        return nil
    }

    static func isLoopback(_ url: URL) -> Bool {
        url.scheme == "http" && url.host == "127.0.0.1" && url.port != nil &&
        url.user == nil && url.password == nil && url.query == nil && url.fragment == nil
    }

    /// A normal user-facing app must have a stable Apple Developer ID identity.
    /// Local ad-hoc development builds cannot guarantee TCC permission continuity.
    static func hasDeveloperID(_ bundle: Bundle) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundle.bundleURL as CFURL, [], &code) == errSecSuccess,
              let code else { return false }
        var requirement: SecRequirement?
        let expression = "anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and identifier \"\(productID)\""
        guard SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    static func allowsArchive(_ url: URL, feed: URL) -> Bool {
        guard url.user == nil, url.password == nil, url.fragment == nil, url.query == nil else { return false }
        if isLoopback(feed) {
            #if DEBUG
            return isLoopback(url) && url.port == feed.port && url.pathExtension.lowercased() == "zip"
            #else
            return false
            #endif
        }
        return url.scheme == "https" && url.host == "github.com" &&
            url.path.hasPrefix("/proxsyi/Porthole/releases/download/") &&
            ["zip", "dmg", "xz", "aar"].contains(url.pathExtension.lowercased())
    }
}

@MainActor final class SignedUpdateStore: NSObject, ObservableObject, SPUUpdaterDelegate {
    static let shared = SignedUpdateStore()
    enum Phase: String, Codable { case idle, checking, available, deferred, installing, upToDate, failed, metadataOnly }
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message = "Software updates"
    @Published private(set) var latestVersion: String?
    @Published private(set) var automaticChecks = true
    @Published private(set) var automaticInstallation = true
    @Published private(set) var sessionInProgress = false
    @Published private(set) var canCheck = false
    @Published private(set) var canBeginBridge = true
    private(set) var diagnosticError: NSError?
    private var started = false
    private let bundle: Bundle
    private var approvedFeed: URL?
    private var sparkle: SPUUpdater?
    private var userDriver: SPUStandardUserDriver?
    private let gate = UpdateInstallGate()
    private var observers: Set<AnyCancellable> = []
    private let metadata: ReleaseUpdateStore

    init(bundle: Bundle = .main, metadata: ReleaseUpdateStore = .shared) {
        self.bundle = bundle
        self.metadata = metadata
        super.init()
    }

    var signedUpdaterConfigured: Bool { sparkle != nil }
    var isUpdateNotice: Bool { [.available, .deferred, .installing].contains(phase) }
    var canChangeSettings: Bool { sparkle != nil && !gate.active && !sessionInProgress && !gate.waiting && !gate.installationStarted }

    func checkOnLaunch() async {
        guard !started else { return }
        started = true
        let feed = SignedUpdatePolicy.feed(in: bundle)
        var isolatedTest = false
        #if DEBUG
        isolatedTest = bundle.bundleIdentifier?.hasPrefix("com.proxsyi.porthole.updatefixture.") == true &&
            (feed.map(SignedUpdatePolicy.isLoopback) ?? false)
        #endif
        guard let feed, isolatedTest || SignedUpdatePolicy.hasDeveloperID(bundle) else {
            // Existing development builds retain the original metadata-only notice.
            // They must never self-replace with a different signing identity.
            phase = .metadataOnly
            message = "Signed install requires a Developer ID release."
            automaticInstallation = false
            canCheck = true
            if bundle.bundleIdentifier == SignedUpdatePolicy.productID {
                await checkMetadata()
            }
            return
        }
        approvedFeed = feed
        let driver = SPUStandardUserDriver(hostBundle: bundle, delegate: nil)
        userDriver = driver
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: driver, delegate: self)
        sparkle = updater
        do {
            try updater.start()
            automaticChecks = updater.automaticallyChecksForUpdates
            automaticInstallation = updater.automaticallyDownloadsUpdates
            updater.publisher(for: \.canCheckForUpdates).sink { [weak self] value in
                Task { @MainActor [weak self] in self?.canCheck = value }
            }.store(in: &observers)
            updater.publisher(for: \.sessionInProgress).sink { [weak self] value in
                Task { @MainActor [weak self] in
                    self?.sessionInProgress = value
                    self?.refreshGate()
                }
            }.store(in: &observers)
            updater.publisher(for: \.automaticallyChecksForUpdates).sink { [weak self] value in
                Task { @MainActor [weak self] in self?.automaticChecks = value }
            }.store(in: &observers)
            updater.publisher(for: \.automaticallyDownloadsUpdates).sink { [weak self] value in
                Task { @MainActor [weak self] in self?.automaticInstallation = value }
            }.store(in: &observers)
            if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
        } catch {
            sparkle = nil
            userDriver = nil
            fail(error)
        }
    }

    private func checkMetadata() async {
        guard !gate.active else { message = "Stop the preview before checking."; return }
        canCheck = false
        await metadata.checkNow()
        canCheck = true
        if case .available(let version, _) = metadata.state {
            latestVersion = version
            phase = .available
            message = "Update \(version) — signed release required for automatic install."
        } else {
            phase = .metadataOnly
            message = "\(metadata.state.message) · Development build"
        }
    }

    func checkNow() async {
        guard !gate.active else { message = "Stop the preview before checking."; return }
        if let sparkle {
            guard sparkle.canCheckForUpdates else { return }
            sparkle.checkForUpdates()
        } else if bundle.bundleIdentifier == SignedUpdatePolicy.productID {
            await checkMetadata()
        }
    }

    func setAutomaticChecks(_ enabled: Bool) {
        guard canChangeSettings, let sparkle else { return }
        sparkle.automaticallyChecksForUpdates = enabled
    }
    func setAutomaticInstallation(_ enabled: Bool) {
        guard canChangeSettings, let sparkle else { return }
        sparkle.automaticallyDownloadsUpdates = enabled
    }

    func reserveBridge() -> UUID? {
        guard sparkle?.sessionInProgress != true, let token = gate.beginBridge() else { return nil }
        refreshGate()
        return token
    }
    func releaseBridge(_ token: UUID) {
        gate.endBridge(token)
        refreshGate()
        if gate.waiting { drainInstallation() }
        else if !gate.active && phase == .deferred { sparkle?.resetUpdateCycleAfterShortDelay() }
    }
    private func refreshGate() {
        canBeginBridge = gate.canBeginBridge && sparkle?.sessionInProgress != true
    }
    private func drainInstallation() {
        guard !gate.active, gate.waiting else { return }
        phase = .installing
        message = "Installing signed update…"
        refreshGate()
        gate.installWhenIdle()
        refreshGate()
    }

    private func blocked() -> NSError {
        NSError(domain: "com.proxsyi.porthole.update", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Wait until the preview has stopped."])
    }

    func feedURLString(for updater: SPUUpdater) -> String? { approvedFeed?.absoluteString }
    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if gate.active {
            phase = .deferred; message = "Updates wait for preview to stop."
            throw blocked()
        }
        phase = .checking
        message = "Checking signed updates…"
        diagnosticError = nil
        refreshGate()
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate updateItem: SUAppcastItem,
                 updateCheck: SPUUpdateCheck) throws {
        guard !gate.active else { throw blocked() }
        guard let feed = approvedFeed, let archive = updateItem.fileURL,
              SignedUpdatePolicy.allowsArchive(archive, feed: feed) else {
            throw NSError(domain: "com.proxsyi.porthole.update", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "Update archive is not from the approved release source."])
        }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        latestVersion = item.displayVersionString
        phase = .available
        message = "Update \(item.displayVersionString) available"
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        phase = .upToDate
        message = "No compatible update available"
    }

    func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                 immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        gate.deferInstallation(immediateInstallHandler)
        phase = .deferred
        message = gate.active ? "Signed update ready; waiting for preview to stop." : "Signed update ready"
        refreshGate()
        Task { @MainActor [weak self] in
            await Task.yield()
            self?.drainInstallation()
        }
        // Sparkle retains its own verified installer; no custom file replacement.
        return true
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard gate.active else { return false }
        gate.deferInstallation(installHandler)
        phase = .deferred
        message = "Signed update ready; waiting for preview to stop."
        refreshGate()
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        phase = .installing
        message = "Installing signed update…"
        refreshGate()
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        fail(error)
    }
    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if let error { fail(error) }
        else if phase == .checking { phase = .idle; message = "No pending update" }
        refreshGate()
    }

    private func fail(_ failure: Error) {
        let error = failure as NSError
        diagnosticError = error
        if error.domain == "com.proxsyi.porthole.update" && error.code == 1 {
            phase = .deferred
            message = "Updates wait for preview to stop."
            return
        }
        if error.code == 1001 && error.domain == SUSparkleErrorDomain {
            phase = .upToDate
            message = "No compatible update available"
        } else {
            phase = .failed
            message = "Update unavailable. Try again or view releases."
        }
        gate.resetAfterFailure()
        canCheck = sparkle?.canCheckForUpdates ?? true
        refreshGate()
    }
}

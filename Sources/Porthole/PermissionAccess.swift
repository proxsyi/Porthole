import AppKit
@preconcurrency import ApplicationServices
import Combine

/// Apple's granular permission check is advisory. The native driver must still
/// check the actual AX request result and selected process/window on each use.
@MainActor enum ScopedAccessibility {
    static var isGranular: Bool {
        if #available(macOS 27.3, *) { return true }
        return false
    }

    static func trusted(target: String?, prompt: Bool = false) -> Bool {
        if #available(macOS 27.3, *) {
            // Never allow a missing target to fall back to full-device access.
            guard let target, !target.isEmpty, !target.hasPrefix("com.apple."),
                  target != Bundle.main.bundleIdentifier,
                  target != (kAXTrustedCheckTargetAllApplications as String) else { return false }
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt,
                           kAXTrustedCheckOptionTargetBundleIdentifier as String: target] as [String: Any]
            return AXIsProcessTrustedWithOptions(options as CFDictionary)
        }
        guard !prompt else {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }
}

/// Reading permissions never presents a prompt. Only an explicit user click
/// invokes the corresponding system request, and macOS owns the user's decision.
@MainActor final class PermissionAccess: ObservableObject {
    enum Kind: CaseIterable { case screen, accessibility }
    struct Backend {
        let granular: Bool
        let read: @MainActor (Kind, String?) -> Bool
        let request: @MainActor (Kind, String?) -> Void

        @MainActor static var live: Backend {
            Backend(granular: ScopedAccessibility.isGranular, read: { kind, target in
                switch kind {
                case .screen: CGPreflightScreenCaptureAccess()
                case .accessibility: ScopedAccessibility.trusted(target: target)
                }
            }, request: { kind, target in
                switch kind {
                case .screen: _ = CGRequestScreenCaptureAccess()
                case .accessibility: _ = ScopedAccessibility.trusted(target: target, prompt: true)
                }
            })
        }
    }

    @Published private(set) var screen = false
    @Published private(set) var accessibility = false
    @Published private(set) var hint: String?
    private(set) var target: String?
    private var targetName: String?
    private let backend: Backend

    init(backend: Backend = .live) {
        self.backend = backend
        refresh()
    }

    var granular: Bool { backend.granular }
    var allGranted: Bool { screen && accessibility }

    func setTarget(_ identifier: String?, name: String? = nil) {
        target = identifier
        targetName = name
        hint = nil
        refresh()
    }

    func granted(_ kind: Kind) -> Bool {
        switch kind {
        case .screen: screen
        case .accessibility: accessibility
        }
    }

    func canRequest(_ kind: Kind) -> Bool {
        kind != .accessibility || !granular || target != nil
    }

    func refresh() {
        screen = backend.read(.screen, nil)
        accessibility = canRequest(.accessibility) && backend.read(.accessibility, target)
        if allGranted { hint = nil }
    }

    /// Call only from the named permission button, never on launch or status refresh.
    func requestFromUserClick(_ kind: Kind) {
        refresh()
        guard canRequest(kind), !granted(kind) else { return }
        backend.request(kind, kind == .accessibility ? target : nil)
        refresh()
        guard !granted(kind) else { hint = nil; return }
        if granular && kind == .accessibility {
            hint = "If no prompt appears: Privacy & Security → System & App Protection Override → + → Porthole → Choose Apps → \(targetName ?? "selected app") → Ask First. Return here and click App Control."
        } else {
            hint = "If no prompt appears, enable access in Settings and reopen if requested."
        }
    }
}

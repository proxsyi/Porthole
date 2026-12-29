import AppKit
@preconcurrency import ApplicationServices
import Combine

/// Reading permissions never presents a prompt. Only an explicit user click
/// invokes the corresponding system request, and macOS owns the user's decision.
@MainActor final class PermissionAccess: ObservableObject {
    enum Kind: CaseIterable { case screen, accessibility }
    struct Backend {
        let read: @MainActor (Kind) -> Bool
        let request: @MainActor (Kind) -> Void

        static var live: Backend {
            Backend(read: { kind in
                switch kind {
                case .screen: CGPreflightScreenCaptureAccess()
                case .accessibility: AXIsProcessTrusted()
                }
            }, request: { kind in
                switch kind {
                case .screen:
                    _ = CGRequestScreenCaptureAccess()
                case .accessibility:
                    let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                    _ = AXIsProcessTrustedWithOptions(options)
                }
            })
        }
    }

    @Published private(set) var screen = false
    @Published private(set) var accessibility = false
    @Published private(set) var hint: String?
    private let backend: Backend

    init(backend: Backend = .live) {
        self.backend = backend
        refresh()
    }

    var allGranted: Bool { screen && accessibility }

    func granted(_ kind: Kind) -> Bool {
        switch kind {
        case .screen: screen
        case .accessibility: accessibility
        }
    }

    func refresh() {
        screen = backend.read(.screen)
        accessibility = backend.read(.accessibility)
        if allGranted { hint = nil }
    }

    /// Call only from the named permission button, never on launch or status refresh.
    func requestFromUserClick(_ kind: Kind) {
        refresh()
        guard !granted(kind) else { return }
        backend.request(kind)
        refresh()
        if !granted(kind) {
            hint = "If no prompt appears, enable access in Settings and reopen if requested."
        } else {
            hint = nil
        }
    }
}

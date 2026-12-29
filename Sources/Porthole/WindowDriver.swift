// Porthole's native target driver. Scope is one explicitly selected, sanitized
// development window. Nothing here requests any system privacy permission.
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
import os
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

struct WindowCandidate: Identifiable, Hashable, Sendable {
    var id: CGWindowID { windowID }
    let title: String
    let pid: pid_t
    let windowID: CGWindowID
    let bundleURL: URL
    let bundleIdentifier: String
    let launchDate: Date
}

enum WindowDriverError: LocalizedError {
    case permission, invalidTarget, invalidWindow, notFocused, invalidAction, unavailable
    case unsafeWindow(String)
    case windowNotVisible, windowTransition, windowTransitionReason(String), inspectionTimeout(Int), accessibilityUnavailable
    case windowIdentityMismatch(String)
    var errorDescription: String? {
        switch self {
        case .permission: "Screen Recording and control of the selected app are required. Grant access manually in System Settings if you choose."
        case .invalidTarget: "Choose a running, explicitly approved development app in your home folder."
        case .invalidWindow: "The selected native window cannot be identified unambiguously."
        case .unsafeWindow(let reason): "Preview blocked: \(reason)."
        case .notFocused: "Input requires the selected native window. Unsupported background actions require the target already be frontmost; Porthole never activates it."
        case .invalidAction: "The requested input is outside the permitted native-window action set."
        case .unavailable: "The selected window could not be captured."
        case .windowNotVisible: "Preview paused. Show or restore the selected window; it will resume after verification."
        case .windowTransition: "Preview paused while the selected window becomes available."
        case .windowTransitionReason(let reason): "Preview paused: \(reason). Retrying."
        case .windowIdentityMismatch(let reason): "Preview blocked: \(reason). Stop and select the development window again."
        case .inspectionTimeout(let count): "Preview paused: accessibility inspection timed out (\(count) nodes). Retrying safely."
        case .accessibilityUnavailable: "Preview paused while the selected app updates its accessibility tree. Retrying safely."
        }
    }
}

/// Resume only transient availability failures of the already-approved exact
/// window. A pause invalidates any in-flight proof and never authorizes a new target.
struct WindowRecoveryState {
    private(set) var epoch = UUID()
    private(set) var attempts = 0
    var isPaused: Bool { attempts > 0 }
    var delay: Duration {
        switch attempts { case 0: .milliseconds(500); case 1: .seconds(1); case 2: .seconds(2); default: .seconds(4) }
    }
    mutating func pause(for failure: Error) -> Bool {
        guard let failure = failure as? WindowDriverError else { return false }
        switch failure {
        case .windowNotVisible, .windowTransition, .windowTransitionReason, .inspectionTimeout, .accessibilityUnavailable:
            epoch = UUID()
            attempts = min(3, attempts + 1)
            return true
        default: return false
        }
    }
    mutating func didVerify() { attempts = 0 }
}

@MainActor final class WindowDriver {
    private struct CheckedWindow: @unchecked Sendable {
        let app: AXUIElement
        let window: AXUIElement
        let rect: CGRect
        let elements: [BridgeElement]
        let blockedControls: [AXUIElement]
        let blockedRects: [CGRect]
        let nodeCount: Int
        let elapsed: Duration
    }

    private struct InspectedTree {
        let elements: [BridgeElement]
        let blockedControls: [AXUIElement]
        let blockedRects: [CGRect]
        let nodeCount: Int
        let elapsed: Duration
    }

    private struct MetadataSnapshot {
        let values: [String: CFTypeRef]
        let permitsInput: Bool
    }

    private struct Snapshot {
        let frame: BridgeFrame
        let rect: CGRect
        let time: ContinuousClock.Instant
        let capturedAt: ContinuousClock.Instant
        let frameEpoch: UUID
    }

    // AX handles are opaque immutable references. All complete inspections run
    // serially off the UI actor; no input is dispatched while an inspection is pending.
    private let inspector = DispatchQueue(label: "com.proxsyi.porthole.native-inspector", qos: .userInitiated)
    private var inputInProgress = false
    private var approved: WindowCandidate?
    // The exact AX window itself is independently pinned in addition to CG ID,
    // bundle, PID and process launch date. A resumed scene cannot substitute a
    // different native window even if a system window ID were reused.
    private var approvedAXWindow: AXUIElement?
    private var generation = UUID()
    private var filter: SCContentFilter?
    private var windowCapture: WindowCapture?
    private var selectedTextControl: AXUIElement?
    private var captureTask: Task<Void, Never>?
    private var snapshot: Snapshot?
    private var recovery = WindowRecoveryState()
    private(set) var lastFailure: String?
    var isRecovering: Bool { recovery.isPaused && approved != nil }

    nonisolated static func hasPermissions(target: String) -> Bool {
        CGPreflightScreenCaptureAccess() && ScopedAccessibility.trusted(target: target)
    }

    // Deliberately restricted to local development builds owned by the user, not
    // system applications or normal installed third-party applications.
    nonisolated static func targetIdentity(_ url: URL) throws -> (URL, String) {
        let canonical = url.resolvingSymlinksInPath().standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().standardizedFileURL.path
        guard canonical.isFileURL, canonical.path.hasPrefix(home + "/"),
              canonical.pathExtension.lowercased() == "app",
              let bundle = Bundle(url: canonical), let identifier = bundle.bundleIdentifier,
              !identifier.isEmpty, !identifier.hasPrefix("com.apple."),
              bundle.executableURL != nil else { throw WindowDriverError.invalidTarget }
        return (canonical, identifier)
    }

    static func discover(bundleURL: URL) async throws -> [WindowCandidate] {
        let (canonical, identifier) = try targetIdentity(bundleURL)
        guard hasPermissions(target: identifier) else { throw WindowDriverError.permission }
        let processes = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .filter { $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == canonical && !$0.isTerminated }
        guard processes.count == 1, let process = processes.first, let launched = process.launchDate else {
            throw WindowDriverError.invalidTarget
        }
        let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        return shareable.windows.compactMap { window in
            guard window.owningApplication?.processID == process.processIdentifier,
                  window.owningApplication?.bundleIdentifier == identifier,
                  window.windowLayer == 0, window.isOnScreen,
                  window.frame.width >= 120, window.frame.height >= 100,
                  let title = window.title, !title.isEmpty,
                  !sensitive(title) else { return nil }
            return WindowCandidate(title: title, pid: process.processIdentifier, windowID: window.windowID,
                                   bundleURL: canonical, bundleIdentifier: identifier, launchDate: launched)
        }.sorted { ($0.title, $0.windowID) < ($1.title, $1.windowID) }
    }

    func start(_ candidate: WindowCandidate) async throws {
        await stop()
        try Self.verifyProcess(candidate)
        guard Self.hasPermissions(target: candidate.bundleIdentifier) else { throw WindowDriverError.permission }
        let intent = generation
        let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard generation == intent, !Task.isCancelled else { throw CancellationError() }
        let matched = shareable.windows.filter {
            $0.windowID == candidate.windowID && $0.owningApplication?.processID == candidate.pid &&
            $0.owningApplication?.bundleIdentifier == candidate.bundleIdentifier &&
            $0.windowLayer == 0
        }
        guard matched.count == 1, let selected = matched.first else { throw WindowDriverError.invalidWindow }
        let initial = try await inspectAsync(candidate)
        guard generation == intent, !Task.isCancelled else { throw CancellationError() }
        // Local diagnostics contain only counts/timing, never accessibility labels or values.
        let ms = Int(initial.elapsed.components.seconds * 1000 + initial.elapsed.components.attoseconds / 1_000_000_000_000_000)
        Logger(subsystem: "com.proxsyi.porthole", category: "NativeInspection").info("Initial AX inspection: \(initial.nodeCount, privacy: .public) nodes, \(ms, privacy: .public) ms")
        generation = UUID()
        let selectedGeneration = generation
        approved = candidate
        approvedAXWindow = initial.window
        filter = SCContentFilter(desktopIndependentWindow: selected)
        lastFailure = nil
        captureTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == selectedGeneration else { return }
                await self.refresh(selectedGeneration)
                try? await Task.sleep(for: self.recovery.delay)
            }
        }
    }

    /// A user may explicitly reveal the existing approved development app.
    /// No automatic capture retry changes focus or moves any app/Space.
    func showApprovedApp() throws {
        guard isRecovering, let approved, let approvedAXWindow else { throw WindowDriverError.invalidWindow }
        try Self.verifyProcess(approved)
        guard Self.hasPermissions(target: approved.bundleIdentifier) else { throw WindowDriverError.permission }
        guard let app = NSRunningApplication(processIdentifier: approved.pid), !app.isTerminated else {
            throw WindowDriverError.invalidTarget
        }
        if app.isHidden { _ = app.unhide() }
        // User-initiated only. Scope is the existing pinned app/window; never
        // launch a replacement process or mutate Stage Manager/Space settings.
        _ = app.activate(options: [])
        _ = AXUIElementPerformAction(approvedAXWindow, kAXRaiseAction as CFString)
    }

    func stop() async {
        generation = UUID()
        captureTask?.cancel()
        captureTask = nil
        approved = nil
        approvedAXWindow = nil
        selectedTextControl = nil
        filter = nil
        windowCapture?.stop(); windowCapture = nil
        snapshot = nil
        inputInProgress = false
        selectedTextControl = nil
        recovery = WindowRecoveryState()
        lastFailure = nil
    }

    // Invalidation does not leave a frozen old frame available to the web bridge.
    private func block(_ error: Error) {
        generation = UUID()
        captureTask?.cancel()
        captureTask = nil
        approved = nil
        approvedAXWindow = nil
        selectedTextControl = nil
        filter = nil
        windowCapture?.stop(); windowCapture = nil
        snapshot = nil
        recovery = WindowRecoveryState()
        lastFailure = (error as? WindowDriverError)?.errorDescription ?? WindowDriverError.unavailable.errorDescription
    }

    private func handleUnavailable(_ error: Error) {
        // Repeated polling never keeps a previous frame available during a pause.
        // Drop the old capture filter as well: a later attempt must select the
        // same exact window again from fresh ScreenCaptureKit content.
        guard approved != nil, recovery.pause(for: error) else { block(error); return }
        snapshot = nil
        selectedTextControl = nil
        filter = nil
        windowCapture?.stop(); windowCapture = nil
        lastFailure = (error as? WindowDriverError)?.errorDescription
    }

    private func verifyPinnedWindow(_ checked: CheckedWindow) throws {
        guard let approvedAXWindow, CFEqual(approvedAXWindow, checked.window) else {
            throw WindowDriverError.windowIdentityMismatch("native accessibility window identity changed")
        }
    }

    private func inspectAsync(_ candidate: WindowCandidate) async throws -> CheckedWindow {
        try await withCheckedThrowingContinuation { continuation in
            inspector.async {
                do { continuation.resume(returning: try Self.check(candidate)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    func frame() -> BridgeFrame? {
        guard !inputInProgress, let approved, let snapshot, windowCapture?.hasFreshFrame(epoch: snapshot.frameEpoch) == true,
              snapshot.time.duration(to: .now) < .seconds(2),
              snapshot.capturedAt.duration(to: .now) < .seconds(5) else { return nil }
        do {
            // This JPEG only exists after complete pre- and post-capture proofs.
            // Do not repeat the full scan for separate GET /frame and /state requests.
            // Revocation, process/window identity or geometry change still blocks every delivery.
            let current = try Self.verifiedGeometry(approved)
            guard let approvedAXWindow else { throw WindowDriverError.windowTransition }
            try Self.ensureNotMinimized(approvedAXWindow)
            guard Self.sameRect(current.rect, snapshot.rect) else {
                self.snapshot = nil
                return nil
            }
            return snapshot.frame
        } catch {
            handleUnavailable(error)
            return nil
        }
    }

    private func freshFilter(_ candidate: WindowCandidate) async throws -> SCContentFilter {
        _ = try Self.verifiedGeometry(candidate)
        let content: SCShareableContent
        do { content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false) }
        catch { _ = try Self.verifiedGeometry(candidate); throw error }
        _ = try Self.verifiedGeometry(candidate)
        let matches = content.windows.filter {
            $0.windowID == candidate.windowID && $0.owningApplication?.processID == candidate.pid &&
            $0.owningApplication?.bundleIdentifier == candidate.bundleIdentifier &&
            $0.windowLayer == 0
        }
        // An exact CG window that is temporarily missing from SCK is not a
        // replacement target. Retry only that same ID; ambiguity is fatal.
        guard !matches.isEmpty else { throw WindowDriverError.windowTransitionReason("exact window unavailable to ScreenCaptureKit") }
        guard matches.count == 1, let window = matches.first else { throw WindowDriverError.windowIdentityMismatch("multiple matching ScreenCaptureKit windows") }
        return SCContentFilter(desktopIndependentWindow: window)
    }

    private func refresh(_ token: UUID) async {
        guard generation == token, !inputInProgress, let approved else { return }
        let proofEpoch = recovery.epoch
        do {
            // Exact geometry/identity and deliberate hidden-app checks precede
            // capture, including when Gui obscures the selected window.
            _ = try Self.verifiedGeometry(approved)
            let currentFilter: SCContentFilter
            if let filter { currentFilter = filter }
            else {
                currentFilter = try await freshFilter(approved)
                guard generation == token, recovery.epoch == proofEpoch, !Task.isCancelled, !inputInProgress else { return }
                filter = currentFilter
            }
            // Complete two proofs on the serial worker; no partial image delivery.
            let first = try await inspectAsync(approved)
            guard generation == token, recovery.epoch == proofEpoch, !Task.isCancelled, !inputInProgress else { return }
            try verifyPinnedWindow(first)
            // The worker may have taken several seconds. Verify exact identity,
            // visibility and geometry again immediately before any pixel capture.
            let beforeCapture = try Self.verifiedGeometry(approved)
            guard Self.sameRect(beforeCapture.rect, first.rect) else { snapshot = nil; return }
            let config = SCStreamConfiguration()
            let scale = min(1, 1280 / first.rect.width, 960 / first.rect.height)
            config.width = max(1, Int((first.rect.width * scale).rounded()))
            config.height = max(1, Int((first.rect.height * scale).rounded()))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.minimumFrameInterval = CMTime(value: 1, timescale: 6)
            config.queueDepth = 3
            config.showsCursor = false
            config.capturesAudio = false
            config.captureMicrophone = false
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            config.includeChildWindows = false
            config.scalesToFit = true
            config.preservesAspectRatio = true
            // Use a real window-scoped stream; unlike repeated screenshot
            // requests it naturally supports occlusion and display transitions.
            let capture: WindowCapture
            if let existing = windowCapture, existing.width == config.width, existing.height == config.height {
                capture = existing
            } else {
                windowCapture?.stop(); windowCapture = nil
                capture = try WindowCapture(filter: currentFilter, configuration: config)
                windowCapture = capture
                do { try await capture.start() }
                catch {
                    capture.stop()
                    if !(try Self.verifiedGeometry(approved)).onScreen { throw WindowDriverError.windowTransitionReason("window stream unavailable offscreen") }
                    throw error
                }
                guard generation == token, recovery.epoch == proofEpoch, !Task.isCancelled else { capture.stop(); return }
            }
            let frame = try await capture.frame(after: .now)
            let image = frame.image
            let capturedAt = frame.witnessedAt
            guard generation == token, recovery.epoch == proofEpoch, !Task.isCancelled, !inputInProgress else { return }
            let second = try await inspectAsync(approved)
            guard generation == token, recovery.epoch == proofEpoch, !Task.isCancelled, !inputInProgress else { return }
            try verifyPinnedWindow(second)
            guard Self.sameRect(first.rect, second.rect),
                  capture.hasFreshFrame(epoch: frame.epoch),
                  image.width == config.width, image.height == config.height else {
                snapshot = nil
                return
            }
            let data = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw WindowDriverError.unavailable
            }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            guard CGImageDestinationFinalize(destination), data.length > 0, data.length <= 2_000_000 else {
                throw WindowDriverError.unavailable
            }
            // Recheck exact lightweight identity/geometry once after the second proof;
            // only now publish the verified JPEG and measure complete frame cadence.
            let current = try Self.verifiedGeometry(approved)
            guard Self.sameRect(current.rect, second.rect) else { snapshot = nil; return }
            snapshot = Snapshot(frame: BridgeFrame(jpeg: data as Data, width: image.width, height: image.height,
                                                   elements: second.elements),
                                rect: second.rect, time: .now, capturedAt: capturedAt, frameEpoch: frame.epoch)
            recovery.didVerify()
            lastFailure = nil
        } catch {
            guard generation == token, recovery.epoch == proofEpoch else { return }
            handleUnavailable(error)
        }
    }

    func perform(_ action: BridgeAction) async throws {
        guard !inputInProgress, let candidate = approved, let snapshot, windowCapture?.hasFreshFrame(epoch: snapshot.frameEpoch) == true,
              snapshot.time.duration(to: .now) < .seconds(2),
              snapshot.capturedAt.duration(to: .now) < .seconds(5) else { throw WindowDriverError.invalidWindow }
        let intent = generation
        let proofEpoch = recovery.epoch
        inputInProgress = true
        defer { if generation == intent { inputInProgress = false } }
        let checked: CheckedWindow
        do {
            checked = try await inspectAsync(candidate)
            guard generation == intent, recovery.epoch == proofEpoch, !Task.isCancelled else { throw CancellationError() }
            try verifyPinnedWindow(checked)
            let current = try Self.verifiedGeometry(candidate)
            try Self.ensureNotMinimized(checked.window)
            guard Self.sameRect(current.rect, checked.rect) else { throw WindowDriverError.invalidWindow }
        } catch {
            if generation == intent, recovery.epoch == proofEpoch {
                if error is CancellationError { self.snapshot = nil }
                else { handleUnavailable(error) }
            }
            throw error
        }
        guard Self.sameRect(snapshot.rect, checked.rect),
              snapshot.frame.elements.map({ $0.role }) == checked.elements.map({ $0.role }) else {
            self.snapshot = nil
            throw WindowDriverError.invalidWindow
        }
        // Background input uses bounded Accessibility actions only. CGEvent
        // is never sent unless the target is already frontmost. No activation,
        // global pointer warp, or cross-window fallback is allowed.
        let onScreen = try Self.verifiedGeometry(candidate).onScreen
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == candidate.pid && onScreen
        guard let focused = try Self.attribute(checked.app, kAXFocusedWindowAttribute),
              let focusedWindow = Self.element(focused),
              CFEqual(focusedWindow, checked.window) else { throw WindowDriverError.notFocused }

        let point: (Double, Double) throws -> (CGPoint, AXUIElement) = { x, y in
            guard x.isFinite, y.isFinite, x >= 0, y >= 0, x < 1, y < 1 else {
                throw WindowDriverError.invalidAction
            }
            let p = CGPoint(x: checked.rect.minX + checked.rect.width * x,
                            y: checked.rect.minY + checked.rect.height * y)
            var hit: AXUIElement?
            guard AXUIElementCopyElementAtPosition(checked.app, Float(p.x), Float(p.y), &hit) == .success,
                  let hit, try Self.belongsToWindow(hit, checked.window) else {
                throw WindowDriverError.invalidAction
            }
            guard !checked.blockedRects.contains(where: { $0.contains(p) }) else {
                throw WindowDriverError.invalidAction
            }
            try Self.verifyInputPath(hit, checked: checked)
            return (p, hit)
        }

        // Every action invalidates its source frame, including an action that
        // changes native focus or opens a new accessibility subtree.
        defer { snapshotInvalidation() }
        switch action {
        case .click(let x, let y):
            let (p, hit) = try point(x, y)
            if !frontmost {
                selectedTextControl = try Self.backgroundPress(hit, checked: checked)
                snapshotInvalidation()
                return
            }
            selectedTextControl = nil
            // Process-targeted events only. Never CGEvent.post(tap:).
            guard let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p, mouseButton: .left),
                  let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p, mouseButton: .left) else {
                throw WindowDriverError.invalidAction
            }
            down.flags = []
            up.flags = []
            down.postToPid(candidate.pid)
            up.postToPid(candidate.pid)
        case .text(let value):
            guard !value.isEmpty, value.utf16.count <= 128,
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw WindowDriverError.invalidAction
            }
            let focus: AXUIElement
            if !frontmost, let explicitField = selectedTextControl {
                guard try Self.belongsToWindow(explicitField, checked.window) else { throw WindowDriverError.invalidAction }
                try Self.verifyInputPath(explicitField, checked: checked)
                guard let rect = try Self.geometry(explicitField), checked.rect.intersects(rect),
                      !checked.blockedRects.contains(where: { $0.intersects(rect) }) else { throw WindowDriverError.invalidAction }
                focus = explicitField
            } else {
                focus = try Self.checkKeyboardFocus(checked)
            }
            if !frontmost {
                // Insert/replace the explicitly selected ordinary field's text selection.
                // This does not move global keyboard focus or activate the app.
                // No field value is ever read or transmitted, including for typing.
                guard let role = try Self.attribute(focus, kAXRoleAttribute) as? String,
                      ["AXTextField", "AXTextArea"].contains(role) else { throw WindowDriverError.invalidAction }
                var settable = DarwinBoolean(false)
                guard AXUIElementIsAttributeSettable(focus, kAXSelectedTextAttribute as CFString, &settable) == .success,
                      settable.boolValue,
                      AXUIElementSetAttributeValue(focus, kAXSelectedTextAttribute as CFString, value as CFString) == .success else {
                    throw WindowDriverError.invalidAction
                }
                snapshotInvalidation()
                return
            }
            guard let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) else {
                throw WindowDriverError.invalidAction
            }
            let units = Array(value.utf16)
            units.withUnsafeBufferPointer {
                down.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
                up.keyboardSetUnicodeString(stringLength: $0.count, unicodeString: $0.baseAddress)
            }
            down.flags = []
            up.flags = []
            down.postToPid(candidate.pid)
            up.postToPid(candidate.pid)
        case .key(let value):
            selectedTextControl = nil
            guard frontmost else { throw WindowDriverError.notFocused }
            _ = try Self.checkKeyboardFocus(checked)
            let keys: [String: CGKeyCode] = ["Backspace": 51, "Delete": 117, "Enter": 36, "Tab": 48,
                                           "Escape": 53, "ArrowLeft": 123, "ArrowRight": 124,
                                           "ArrowDown": 125, "ArrowUp": 126, "Home": 115, "End": 119]
            guard let code = keys[value],
                  let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
                  let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else {
                throw WindowDriverError.invalidAction
            }
            down.flags = []
            up.flags = []
            down.postToPid(candidate.pid)
            up.postToPid(candidate.pid)
        case .scroll(let x, let y, let dx, let dy):
            selectedTextControl = nil
            let (p, hit) = try point(x, y)
            guard (-1000...1000).contains(dx), (-1000...1000).contains(dy) else {
                throw WindowDriverError.invalidAction
            }
            if !frontmost {
                try Self.backgroundScroll(hit, window: checked.window, dx: dx, dy: dy)
                snapshotInvalidation()
                return
            }
            guard let scroll = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                       wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) else {
                throw WindowDriverError.invalidAction
            }
            scroll.location = p
            scroll.flags = []
            scroll.postToPid(candidate.pid)
        case .resize(let width, let height):
            guard (320...1920).contains(width), (240...1440).contains(height) else {
                throw WindowDriverError.invalidAction
            }
            var settable = DarwinBoolean(false)
            guard AXUIElementIsAttributeSettable(checked.window, kAXSizeAttribute as CFString, &settable) == .success,
                  settable.boolValue else { throw WindowDriverError.invalidAction }
            var size = CGSize(width: width, height: height)
            guard let value = AXValueCreate(.cgSize, &size),
                  AXUIElementSetAttributeValue(checked.window, kAXSizeAttribute as CFString, value) == .success else {
                throw WindowDriverError.invalidAction
            }
            snapshotInvalidation()
        }
    }

    private func snapshotInvalidation() { snapshot = nil; windowCapture?.invalidatePixels() }

    private static func checkKeyboardFocus(_ checked: CheckedWindow) throws -> AXUIElement {
        guard let value = try attribute(checked.app, kAXFocusedUIElementAttribute),
              let focus = element(value),
              try belongsToWindow(focus, checked.window) else { throw WindowDriverError.notFocused }
        try verifyInputPath(focus, checked: checked)
        return focus
    }

    private static func verifyInputPath(_ item: AXUIElement, checked: CheckedWindow) throws {
        var current = item
        for _ in 0..<32 {
            if CFEqual(current, checked.window) { return }
            guard !checked.blockedControls.contains(where: { CFEqual($0, current) }) else {
                throw WindowDriverError.invalidAction
            }
            try ensureNonSensitive(current)
            guard let raw = try attribute(current, kAXParentAttribute), let parent = element(raw),
                  !CFEqual(current, parent) else { throw WindowDriverError.invalidAction }
            current = parent
        }
        throw WindowDriverError.invalidAction
    }

    private static func backgroundPress(_ item: AXUIElement, checked: CheckedWindow) throws -> AXUIElement? {
        let window = checked.window
        // Only a hit-tested, known ordinary interactive item may receive AXPress.
        let roles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle", "AXTab"]
        var current = item
        for _ in 0..<20 {
            guard !CFEqual(current, window), try belongsToWindow(current, window) else {
                throw WindowDriverError.invalidAction
            }
            try ensureNonSensitive(current)
            let role = try attribute(current, kAXRoleAttribute) as? String
            if let role, ["AXTextField", "AXTextArea"].contains(role) {
                try verifyInputPath(current, checked: checked)
                var settable = DarwinBoolean(false)
                guard AXUIElementIsAttributeSettable(current, kAXSelectedTextAttribute as CFString, &settable) == .success,
                      settable.boolValue else { throw WindowDriverError.invalidAction }
                // A user click explicitly selected this exact safe field. Store
                // its AX handle; writes revalidate it, never activate the app.
                return current
            }
            if let role, roles.contains(role) {
                // Window chrome must not be activated via generic AXPress.
                let subrole = try attribute(current, kAXSubroleAttribute) as? String
                if let subrole, ["AXCloseButton", "AXMinimizeButton", "AXZoomButton",
                                   "AXFullScreenButton"].contains(subrole) {
                    throw WindowDriverError.invalidAction
                }
                var actions: CFArray?
                guard AXUIElementCopyActionNames(current, &actions) == .success,
                      let names = actions as? [String], names.contains(kAXPressAction),
                      AXUIElementPerformAction(current, kAXPressAction as CFString) == .success else {
                    throw WindowDriverError.invalidAction
                }
                return nil
            }
            guard let raw = try attribute(current, kAXParentAttribute), let parent = element(raw),
                  !CFEqual(current, parent) else { throw WindowDriverError.invalidAction }
            current = parent
        }
        throw WindowDriverError.invalidAction
    }

    private static func backgroundScroll(_ item: AXUIElement, window: AXUIElement, dx: Int, dy: Int) throws {
        let vertical = abs(dy) >= abs(dx)
        let delta = vertical ? dy : dx
        guard delta != 0 else { return }
        var current = item
        for _ in 0..<20 {
            guard !CFEqual(current, window), try belongsToWindow(current, window) else {
                throw WindowDriverError.invalidAction
            }
            try ensureNonSensitive(current)
            if let role = try attribute(current, kAXRoleAttribute) as? String, role == "AXScrollArea" {
                let name = vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute
                let rawBar = try attribute(current, name)
                let bar = rawBar.flatMap(element)
                if let bar {
                    guard try belongsToWindow(bar, window),
                          let role = try attribute(bar, kAXRoleAttribute) as? String, role == "AXScrollBar" else {
                        throw WindowDriverError.invalidAction
                    }
                    try ensureNonSensitive(bar)
                    // Numeric viewport position is safe to read for this exact
                    // verified scroll bar. Never read any editable text value.
                    var settable = DarwinBoolean(false)
                    if AXUIElementIsAttributeSettable(bar, kAXValueAttribute as CFString, &settable) == .success,
                       settable.boolValue,
                       let raw = try attribute(bar, kAXValueAttribute),
                       CFGetTypeID(raw) == CFNumberGetTypeID(),
                       let number = raw as? NSNumber, number.doubleValue.isFinite,
                       (0...1).contains(number.doubleValue) {
                        let before = number.doubleValue
                        let increment = min(0.25, max(0.025, Double(abs(delta)) / 1200))
                        let next = min(1, max(0, before + (delta > 0 ? increment : -increment)))
                        if next == before { return }
                        let status = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, NSNumber(value: next))
                        guard status == .success else { throw WindowDriverError.invalidAction }
                        return
                    }
                }
                // Native directional actions remain the fallback for scroll
                // areas without a settable normalized scroll bar.
                let direction = vertical ? (delta > 0 ? "AXScrollDown" : "AXScrollUp") : (delta > 0 ? "AXScrollRight" : "AXScrollLeft")
                var scrollActions: CFArray?
                if AXUIElementCopyActionNames(current, &scrollActions) == .success,
                   let names = scrollActions as? [String], names.contains(direction) {
                    guard AXUIElementPerformAction(current, direction as CFString) == .success else { throw WindowDriverError.invalidAction }
                    return
                }
                guard let bar else { throw WindowDriverError.invalidAction }
                let action = delta > 0 ? kAXIncrementAction : kAXDecrementAction
                var actions: CFArray?
                guard AXUIElementCopyActionNames(bar, &actions) == .success,
                      let names = actions as? [String], names.contains(action),
                      AXUIElementPerformAction(bar, action as CFString) == .success else {
                    throw WindowDriverError.invalidAction
                }
                return
            }
            guard let raw = try attribute(current, kAXParentAttribute), let parent = element(raw),
                  !CFEqual(current, parent) else { throw WindowDriverError.invalidAction }
            current = parent
        }
        throw WindowDriverError.invalidAction
    }

    private static func belongsToWindow(_ item: AXUIElement, _ window: AXUIElement) throws -> Bool {
        if CFEqual(item, window) { return true }
        if let value = try attribute(item, kAXWindowAttribute),
           let owner = element(value) { return CFEqual(owner, window) }
        // Some titlebar and container nodes lack AXWindow. Traverse parents, bounded.
        var current = item
        var visited: [AXUIElement] = [item]
        for _ in 0..<32 {
            guard let parent = try attribute(current, kAXParentAttribute), let next = element(parent),
                  !visited.contains(where: { CFEqual($0, next) }) else { return false }
            if CFEqual(next, window) { return true }
            visited.append(next)
            current = next
        }
        return false
    }

    @discardableResult
    private nonisolated static func verifyProcess(_ candidate: WindowCandidate) throws -> NSRunningApplication {
        let (url, identifier) = try targetIdentity(candidate.bundleURL)
        guard identifier == candidate.bundleIdentifier, url.path == candidate.bundleURL.path else {
            throw WindowDriverError.windowIdentityMismatch("development bundle identity changed")
        }
        // AppKit may temporarily omit a process record during Space changes.
        // Retry only an unavailable record; present mismatched identity is fatal.
        guard let process = NSRunningApplication(processIdentifier: candidate.pid) else {
            throw WindowDriverError.windowTransitionReason("process identity temporarily unavailable")
        }
        guard !process.isTerminated else { throw WindowDriverError.windowIdentityMismatch("development process terminated") }
        guard let actualIdentifier = process.bundleIdentifier,
              let actualURL = process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
              let launched = process.launchDate else {
            throw WindowDriverError.windowTransitionReason("process metadata temporarily unavailable")
        }
        guard actualIdentifier == candidate.bundleIdentifier, actualURL.path == candidate.bundleURL.path,
              launched == candidate.launchDate else {
            throw WindowDriverError.windowIdentityMismatch("development process identity changed")
        }
        return process
    }

    private nonisolated static func sameRect(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX-b.minX) <= 2 && abs(a.minY-b.minY) <= 2 &&
        abs(a.width-b.width) <= 2 && abs(a.height-b.height) <= 2
    }

    private nonisolated static func verifiedGeometry(_ candidate: WindowCandidate) throws -> (rect: CGRect, title: String, onScreen: Bool) {
        let process = try verifyProcess(candidate)
        guard hasPermissions(target: candidate.bundleIdentifier) else { throw WindowDriverError.permission }
        // A missing exact window record during a Space transition is not a
        // new target. Reacquisition never guesses another ID or owner, and the
        // pinned AX window must still match before any future capture/input.
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, candidate.windowID) as? [[String: Any]],
              !rows.isEmpty else { throw WindowDriverError.windowTransitionReason("exact Core Graphics window record unavailable") }
        guard rows.count == 1, let row = rows.first else { throw WindowDriverError.windowIdentityMismatch("ambiguous Core Graphics window records") }
        guard (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == candidate.windowID,
              (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == candidate.pid,
              (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else {
            throw WindowDriverError.windowIdentityMismatch("Core Graphics window owner, ID or layer changed")
        }
        // Apple's desktop-independent filter supports occluded and offscreen
        // windows. The on-screen bit is a raw input guard, not identity.
        // Deliberately hidden apps are paused; never capture another window.
        guard !process.isHidden else { throw WindowDriverError.windowNotVisible }
        let onScreen = (row[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
        guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              rect.width >= 120, rect.height >= 100,
              let title = row[kCGWindowName as String] as? String, !title.isEmpty else { throw WindowDriverError.windowTransitionReason("native window title or geometry unavailable") }
        guard !sensitive(title) else { throw WindowDriverError.unsafeWindow("potentially sensitive window title") }
        return (rect, title, onScreen)
    }

    private nonisolated static func ensureNotMinimized(_ window: AXUIElement) throws {
        // Standard application windows advertise AXMinimized; fail closed when
        // a nonstandard surface cannot confirm visibility independently.
        guard let value = try attribute(window, kAXMinimizedAttribute),
              CFGetTypeID(value) == CFBooleanGetTypeID(),
              let minimized = value as? Bool else { throw WindowDriverError.windowTransitionReason("native minimize state unavailable") }
        guard !minimized else { throw WindowDriverError.windowNotVisible }
    }

    private nonisolated static func check(_ candidate: WindowCandidate) throws -> CheckedWindow {
        let (rect, title, _) = try verifiedGeometry(candidate)
        let app = AXUIElementCreateApplication(candidate.pid)
        let timeoutResult = AXUIElementSetMessagingTimeout(app, 0.15)
        guard timeoutResult == .success else { throw WindowDriverError.unsafeWindow("AX messaging setup failed (\(timeoutResult.rawValue))") }
        guard let rawList = try attribute(app, kAXWindowsAttribute) else { throw WindowDriverError.windowTransitionReason("native accessibility window list unavailable") }
        guard let list = rawList as? [AXUIElement] else { throw WindowDriverError.unsafeWindow("malformed accessibility window list") }
        var matches: [AXUIElement] = []
        for window in list {
            guard let windowTitle = try attribute(window, kAXTitleAttribute) as? String,
                  let windowRect = try geometry(window) else {
                // Refuse an uninspectable sibling rather than guessing.
                throw WindowDriverError.windowTransitionReason("native sibling window metadata unavailable")
            }
            if windowTitle == title, sameRect(windowRect, rect) { matches.append(window) }
        }
        guard !matches.isEmpty else { throw WindowDriverError.windowTransitionReason("native accessibility title or geometry not yet matched") }
        guard matches.count == 1, let window = matches.first else { throw WindowDriverError.windowIdentityMismatch("multiple matching accessibility windows") }
        try ensureNotMinimized(window)
        let tree = try inspect(window, inside: rect)
        return CheckedWindow(app: app, window: window, rect: rect, elements: tree.elements,
                             blockedControls: tree.blockedControls, blockedRects: tree.blockedRects,
                             nodeCount: tree.nodeCount, elapsed: tree.elapsed)
    }

    private nonisolated static func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
        var result: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, name as CFString, &result)
        switch status {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        case .apiDisabled: throw WindowDriverError.permission
        case .cannotComplete, .invalidUIElement: throw WindowDriverError.accessibilityUnavailable
        default: throw WindowDriverError.unsafeWindow("AX \(name) request failed (\(status.rawValue))")
        }
    }

    private nonisolated static func element(_ value: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private nonisolated static func geometry(_ element: AXUIElement) throws -> CGRect? {
        try geometry(position: attribute(element, kAXPositionAttribute), size: attribute(element, kAXSizeAttribute))
    }

    private nonisolated static func geometry(position: CFTypeRef?, size dimensions: CFTypeRef?) throws -> CGRect? {
        guard let p = position, let s = dimensions,
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &position),
              AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &size),
              position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width >= 0, size.height >= 0 else { throw WindowDriverError.unsafeWindow("invalid accessibility geometry") }
        return CGRect(origin: position, size: size)
    }

    // Read only accessibility metadata locally to screen for credential-related
    // labels. Never read text AXValue or transmit titles/labels/identifiers to the web.
    // The only AXValue read is a verified numeric scroll-bar position.
    private nonisolated static func sensitive(_ string: String) -> Bool {
        let value = string.lowercased()
        let indicators = ["password", "passcode", "passphrase", "credential", "secret", "private key",
                          "api key", "apikey", "access token", "refresh token", "one time code",
                          "one-time code", "verification code", "security code", "2fa", "authenticator",
                          "securetextfield", "secure text", "credit card", "card number", "cvv", "pin code",
                          "recovery phrase", "account recovery", "license key", "ssh key", "security key",
                          "sign in", "sign-in", "log in", "log-in", "authentication", "payment details"]
        return indicators.contains { value.contains($0) } ||
            value.range(of: #"\b(pin|otp)\b"#, options: .regularExpression) != nil
    }

    // Query exactly the metadata the target advertises. Unsupported optional
    // attributes must not be probed as if they were required AX properties.
    nonisolated static let safetyMetadataNames = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                                     "AXIdentifier", "AXPlaceholderValue", "AXLabel"]
    nonisolated static let inspectionNames = [kAXRoleAttribute, kAXSubroleAttribute] + safetyMetadataNames +
        [kAXPositionAttribute, kAXSizeAttribute, kAXChildrenAttribute]

    nonisolated static func advertisedInspectionNames(_ advertised: Set<String>) throws -> [String] {
        guard advertised.contains(kAXRoleAttribute) else {
            throw WindowDriverError.unsafeWindow("accessibility item does not advertise a role")
        }
        return inspectionNames.filter { advertised.contains($0) }
    }

    private nonisolated static let passiveRoles: Set<String> = ["AXWindow", "AXGroup", "AXStaticText", "AXImage",
        "AXToolbar", "AXTabGroup", "AXSplitGroup", "AXScrollArea", "AXLayoutArea", "AXSeparator",
        "AXRadioGroup", "AXList", "AXRow", "AXColumn", "AXOutline", "AXTable"]
    private nonisolated static let interactiveRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXTextField",
        "AXTextArea", "AXComboBox", "AXSlider", "AXPopUpButton", "AXDisclosureTriangle", "AXTab", "AXMenuButton",
        "AXLink", "AXMenu", "AXMenuItem", "AXScrollBar", "AXStepper", "AXSheet", "AXDialog", "AXWebArea"]

    // Standard controls are not text-entry surfaces, even if they have an
    // AXValue (e.g. a checkbox). If their optional description is unavailable,
    // an independently labeled one remains actionable. An unlabeled one is
    // visible only, and its entire hit region/path is blocked for input.
    private nonisolated static let standardNonTextControls: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton",
        "AXSlider", "AXPopUpButton", "AXDisclosureTriangle", "AXTab", "AXMenuButton", "AXLink", "AXScrollBar", "AXStepper"]
    enum DescriptionDisposition: Equatable { case trusted, displayOnly, reject }

    nonisolated static func unavailableDescriptionDisposition(_ values: [String: CFTypeRef], verifiedRoot: Bool) throws -> DescriptionDisposition {
        try unavailableMetadataDisposition(values, missing: [kAXDescriptionAttribute], verifiedRoot: verifiedRoot)
    }

    nonisolated static func unavailableMetadataDisposition(_ values: [String: CFTypeRef], missing: Set<String>, verifiedRoot: Bool) throws -> DescriptionDisposition {
        guard !missing.isEmpty, missing.isSubset(of: Set(safetyMetadataNames + [kAXSubroleAttribute])) else { return .reject }
        let role = try checkSafetyMetadata(values)
        let labelledEditableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]
        if labelledEditableRoles.contains(role) {
            // An unavailable technical identifier/help does not erase a verified
            // non-sensitive semantic label. Missing semantic role, subrole, title,
            // placeholder, or description remains fail-closed for text entry.
            let semanticNames = [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", "AXLabel"]
            let hasSemanticLabel = semanticNames.contains { name in (values[name] as? String).map { !$0.isEmpty } ?? false }
            return missing.isSubset(of: ["AXIdentifier", kAXHelpAttribute]) && hasSemanticLabel ? .trusted : .reject
        }
        guard passiveRoles.contains(role) || standardNonTextControls.contains(role) else { return .reject }
        if missing.contains(kAXSubroleAttribute) {
            // Subrole can identify a secure editable control. Never treat a
            // failed text/unknown/window subrole as safe. Known structural nodes
            // have fully inspected child lists; known non-text leaves are
            // display only, not action targets, if subrole cannot be read.
            let structural: Set<String> = ["AXGroup", "AXToolbar", "AXTabGroup", "AXSplitGroup", "AXScrollArea",
                "AXLayoutArea", "AXRadioGroup", "AXList", "AXRow", "AXColumn", "AXOutline", "AXTable"]
            if structural.contains(role), (values[kAXChildrenAttribute] as? [AXUIElement]).map({ !$0.isEmpty }) == true,
               missing == [kAXSubroleAttribute] { return .trusted }
            if missing == [kAXSubroleAttribute], standardNonTextControls.contains(role) || ["AXStaticText", "AXImage", "AXSeparator"].contains(role) {
                return .displayOnly
            }
            return .reject
        }
        if role == "AXWindow" && !verifiedRoot { return .reject }
        // Other successfully queried, non-sensitive metadata must identify the
        // passive node. A structural unlabeled container can instead be proved by
        // its non-empty, completely inspected child list (checked by the caller).
        let hasAlternateLabel = safetyMetadataNames.filter { !missing.contains($0) }.contains { name in
            (values[name] as? String).map { !$0.isEmpty } ?? false
        }
        if hasAlternateLabel { return .trusted }
        if standardNonTextControls.contains(role) { return .displayOnly }
        // A failed technical ID/help on a passive decoration may be shown as
        // display-only if geometry is independently proven. Do not excuse a
        // missing semantic description/title on an otherwise unidentified leaf.
        if ["AXStaticText", "AXImage", "AXSeparator"].contains(role), missing.isSubset(of: ["AXIdentifier", kAXHelpAttribute]) { return .displayOnly }
        let structuralRoles: Set<String> = ["AXGroup", "AXToolbar", "AXTabGroup", "AXSplitGroup", "AXScrollArea",
            "AXLayoutArea", "AXRadioGroup", "AXList", "AXRow", "AXColumn", "AXOutline", "AXTable"]
        return structuralRoles.contains(role) && (values[kAXChildrenAttribute] as? [AXUIElement]).map { !$0.isEmpty } == true ? .trusted : .reject
    }

    private nonisolated static func metadata(_ item: AXUIElement, verifiedRoot: Bool = false) throws -> MetadataSnapshot {
        var names: CFArray?
        let status = AXUIElementCopyAttributeNames(item, &names)
        guard status == .success, let advertised = names as? [String] else {
            if status == .apiDisabled { throw WindowDriverError.permission }
            if status == .cannotComplete || status == .invalidUIElement { throw WindowDriverError.accessibilityUnavailable }
            throw WindowDriverError.unsafeWindow("AX attribute discovery failed (\(status.rawValue))")
        }
        let requested = try advertisedInspectionNames(Set(advertised))
        var result: CFArray?
        let read = AXUIElementCopyMultipleAttributeValues(item, requested as CFArray,
                                                         AXCopyMultipleAttributeOptions(rawValue: 0), &result)
        guard read == .success, let result, CFArrayGetCount(result) == requested.count else {
            if read == .apiDisabled { throw WindowDriverError.permission }
            if read == .cannotComplete || read == .invalidUIElement { throw WindowDriverError.accessibilityUnavailable }
            throw WindowDriverError.unsafeWindow("AX metadata batch failed (\(read.rawValue))")
        }
        var values: [String: CFTypeRef] = [:]
        var unavailableMetadata: Set<String> = []
        for (index, name) in requested.enumerated() {
            guard let value = CFArrayGetValueAtIndex(result, index) else {
                throw WindowDriverError.unsafeWindow("AX metadata returned an invalid value")
            }
            let object: CFTypeRef = Unmanaged<AnyObject>.fromOpaque(value).takeUnretainedValue()
            if CFGetTypeID(object) == CFNullGetTypeID() { continue }
            if CFGetTypeID(object) == AXValueGetTypeID() {
                let wrapped = unsafeDowncast(object, to: AXValue.self)
                if AXValueGetType(wrapped) == .axError {
                    var error = AXError.failure
                    guard AXValueGetValue(wrapped, .axError, &error) else {
                        throw WindowDriverError.unsafeWindow("AX metadata returned an invalid error")
                    }
                    switch error {
                    case .attributeUnsupported, .noValue: continue
                    case .apiDisabled: throw WindowDriverError.permission
                    case .cannotComplete, .invalidUIElement: throw WindowDriverError.accessibilityUnavailable
                    case .failure where safetyMetadataNames.contains(name) || name == kAXSubroleAttribute:
                        // SwiftUI sometimes advertises an optional descriptor but
                        // returns generic AX failure. Retry once, then classify the
                        // missing metadata with independently available semantics.
                        var retryValue: CFTypeRef?
                        let retry = AXUIElementCopyAttributeValue(item, name as CFString, &retryValue)
                        switch retry {
                        case .success:
                            if let retryValue { values[name] = retryValue }
                        case .attributeUnsupported, .noValue: break
                        case .apiDisabled: throw WindowDriverError.permission
                        case .cannotComplete, .invalidUIElement: throw WindowDriverError.accessibilityUnavailable
                        case .failure: unavailableMetadata.insert(name)
                        default: throw WindowDriverError.unsafeWindow("AX advertised \(name) retry failed (\(retry.rawValue))")
                        }
                        continue
                    default: throw WindowDriverError.unsafeWindow("AX advertised \(name) request failed (\(error.rawValue))")
                    }
                }
            }
            values[name] = object
        }
        var permitsInput = true
        if !unavailableMetadata.isEmpty {
            switch try unavailableMetadataDisposition(values, missing: unavailableMetadata, verifiedRoot: verifiedRoot) {
            case .trusted: break
            case .displayOnly: permitsInput = false
            case .reject:
                let role = values[kAXRoleAttribute] as? String ?? "unknown"
                let kind = passiveRoles.contains(role) || interactiveRoles.contains(role) ? role : "unknown role"
                throw WindowDriverError.unsafeWindow("optional AX metadata unavailable for \(kind) (\(unavailableMetadata.sorted().joined(separator: ", "))); insufficient independent metadata")
            }
        }
        return MetadataSnapshot(values: values, permitsInput: permitsInput)
    }

    private nonisolated static func ensureNonSensitive(_ item: AXUIElement) throws {
        let metadata = try metadata(item)
        _ = try checkSafetyMetadata(metadata.values)
        guard metadata.permitsInput else { throw WindowDriverError.invalidAction }
    }

    nonisolated static func checkSafetyMetadata(_ values: [String: CFTypeRef]) throws -> String {
        guard let role = values[kAXRoleAttribute] as? String, !role.isEmpty,
              role != "AXUnknown", role != "AXWebArea", !sensitive(role) else {
            throw WindowDriverError.unsafeWindow("unknown, unsupported or sensitive accessibility role")
        }
        if let raw = values[kAXSubroleAttribute] {
            guard let subrole = raw as? String, !sensitive(subrole) else {
                throw WindowDriverError.unsafeWindow("unknown or sensitive accessibility subrole")
            }
        }
        var hasLabel = false
        for name in safetyMetadataNames {
            if let raw = values[name] {
                guard let value = raw as? String else {
                    throw WindowDriverError.unsafeWindow("unexpected accessibility metadata type (\(name))")
                }
                if !value.isEmpty {
                    hasLabel = true
                    guard !sensitive(value) else { throw WindowDriverError.unsafeWindow("sensitive accessibility metadata (\(name))") }
                }
            }
        }
        // Unknown or unlabeled writable text fields are not trusted. The parent
        // application's explicit sanitized development opt-in is still necessary:
        // inaccessible custom-drawn secrets cannot be inferred by accessibility.
        if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role), !hasLabel {
            throw WindowDriverError.unsafeWindow("unlabeled editable accessibility field")
        }
        return role
    }

    private nonisolated static func inspect(_ root: AXUIElement, inside bounds: CGRect) throws -> InspectedTree {
        var stack = [root]
        var seen: [AXUIElement] = []
        var result: [BridgeElement] = []
        var blockedControls: [AXUIElement] = []
        var blockedRects: [CGRect] = []
        let started = ContinuousClock.now
        let deadline = started.advanced(by: .seconds(4))
        let visibleRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea",
                                         "AXSlider", "AXPopUpButton", "AXComboBox", "AXDisclosureTriangle",
                                         "AXTab", "AXLink", "AXMenuButton", "AXScrollArea", "AXStepper"]
        while let item = stack.popLast() {
            guard seen.count < 220 else { throw WindowDriverError.unsafeWindow("accessibility tree exceeds the node budget") }
            guard ContinuousClock.now < deadline else { throw WindowDriverError.inspectionTimeout(seen.count) }
            if seen.contains(where: { CFEqual($0, item) }) { continue }
            seen.append(item)
            let meta = try metadata(item, verifiedRoot: CFEqual(item, root))
            let values = meta.values
            let role = try checkSafetyMetadata(values)
            // A sheet or dialog can contain credentials and might not be the selected
            // target; do not deliver or control it as an implicit child window.
            guard role != "AXSheet", role != "AXDialog" else { throw WindowDriverError.unsafeWindow("an unexpected sheet or dialog is present") }
            if !meta.permitsInput {
                guard let rect = try geometry(position: values[kAXPositionAttribute], size: values[kAXSizeAttribute]) else {
                    throw WindowDriverError.unsafeWindow("display-only control lacks verifiable geometry")
                }
                blockedControls.append(item)
                let clipped = rect.intersection(bounds)
                if !clipped.isNull, clipped.width > 0, clipped.height > 0 { blockedRects.append(clipped) }
            } else if visibleRoles.contains(role), let rect = try geometry(position: values[kAXPositionAttribute], size: values[kAXSizeAttribute]) {
                let clipped = rect.intersection(bounds)
                if !clipped.isNull, clipped.width > 0, clipped.height > 0 {
                    result.append(BridgeElement(role: role, x: (clipped.minX-bounds.minX)/bounds.width,
                                                y: (clipped.minY-bounds.minY)/bounds.height,
                                                width: clipped.width/bounds.width, height: clipped.height/bounds.height))
                }
            }
            if let raw = values[kAXChildrenAttribute] {
                guard let children = raw as? [AXUIElement], children.count <= 220 else {
                    throw WindowDriverError.unsafeWindow("accessibility child list is malformed or exceeds the node budget")
                }
                stack.append(contentsOf: children.reversed())
            }
        }
        guard ContinuousClock.now < deadline else { throw WindowDriverError.inspectionTimeout(seen.count) }
        // No inspectable content beyond the window itself is not a usable proof.
        guard seen.count > 1, !result.isEmpty || !blockedControls.isEmpty else { throw WindowDriverError.unsafeWindow("no inspectable controls found inside selected window") }
        let eligibleOverlays = result.filter { control in
            let region = CGRect(x: bounds.minX + control.x * bounds.width, y: bounds.minY + control.y * bounds.height,
                                width: control.width * bounds.width, height: control.height * bounds.height)
            return !blockedRects.contains(where: { $0.intersects(region) })
        }
        return InspectedTree(elements: eligibleOverlays, blockedControls: blockedControls, blockedRects: blockedRects,
                             nodeCount: seen.count, elapsed: started.duration(to: .now))
    }
}

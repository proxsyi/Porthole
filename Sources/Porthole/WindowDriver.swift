// Porthole's native target driver. Scope is one explicitly selected, sanitized
// development window. Nothing here requests any system privacy permission.
import AppKit
import ApplicationServices
import CoreGraphics
import ImageIO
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
    case permission, invalidTarget, invalidWindow, unsafeWindow, notFocused, invalidAction, unavailable
    var errorDescription: String? {
        switch self {
        case .permission: "Screen Recording and control of the selected app are required. Grant access manually in System Settings if you choose."
        case .invalidTarget: "Choose a running, explicitly approved development app in your home folder."
        case .invalidWindow: "The selected native window cannot be identified unambiguously."
        case .unsafeWindow: "The accessibility tree is unavailable, ambiguous, or indicates a potentially sensitive surface. Capture and control are blocked."
        case .notFocused: "Input requires the selected native window. Unsupported background actions require the target already be frontmost; Porthole never activates it."
        case .invalidAction: "The requested input is outside the permitted native-window action set."
        case .unavailable: "The selected window could not be captured."
        }
    }
}

@MainActor final class WindowDriver {
    private struct CheckedWindow {
        let app: AXUIElement
        let window: AXUIElement
        let rect: CGRect
        let elements: [BridgeElement]
    }

    private struct Snapshot {
        let frame: BridgeFrame
        let rect: CGRect
        let time: ContinuousClock.Instant
    }

    private var approved: WindowCandidate?
    private var generation = UUID()
    private var filter: SCContentFilter?
    private var captureTask: Task<Void, Never>?
    private var snapshot: Snapshot?
    private(set) var lastFailure: String?

    static func hasPermissions(target: String) -> Bool {
        CGPreflightScreenCaptureAccess() && ScopedAccessibility.trusted(target: target)
    }

    // Deliberately restricted to local development builds owned by the user, not
    // system applications or normal installed third-party applications.
    static func targetIdentity(_ url: URL) throws -> (URL, String) {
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
        let shareable = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard generation == intent, !Task.isCancelled else { throw CancellationError() }
        let matched = shareable.windows.filter {
            $0.windowID == candidate.windowID && $0.owningApplication?.processID == candidate.pid &&
            $0.owningApplication?.bundleIdentifier == candidate.bundleIdentifier &&
            $0.windowLayer == 0 && $0.isOnScreen
        }
        guard matched.count == 1, let selected = matched.first else { throw WindowDriverError.invalidWindow }
        _ = try Self.check(candidate)
        generation = UUID()
        let selectedGeneration = generation
        approved = candidate
        filter = SCContentFilter(desktopIndependentWindow: selected)
        lastFailure = nil
        captureTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.generation == selectedGeneration else { return }
                await self.refresh(selectedGeneration)
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    func stop() async {
        generation = UUID()
        captureTask?.cancel()
        captureTask = nil
        approved = nil
        filter = nil
        snapshot = nil
        lastFailure = nil
    }

    // Invalidation does not leave a frozen old frame available to the web bridge.
    private func block(_ error: Error) {
        generation = UUID()
        captureTask?.cancel()
        captureTask = nil
        approved = nil
        filter = nil
        snapshot = nil
        lastFailure = (error as? WindowDriverError)?.errorDescription ?? WindowDriverError.unavailable.errorDescription
    }

    func frame() -> BridgeFrame? {
        guard let approved, let snapshot,
              snapshot.time.duration(to: .now) < .seconds(2) else { return nil }
        do {
            let checked = try Self.check(approved)
            guard Self.sameRect(checked.rect, snapshot.rect) else {
                self.snapshot = nil
                return nil
            }
            return BridgeFrame(jpeg: snapshot.frame.jpeg, width: snapshot.frame.width,
                               height: snapshot.frame.height, elements: checked.elements)
        } catch {
            block(error)
            return nil
        }
    }

    private func refresh(_ token: UUID) async {
        guard generation == token, let approved, let filter else { return }
        do {
            // The window is checked both before capture and after the async screenshot
            // completes. A third check occurs immediately before delivery or input.
            let first = try Self.check(approved)
            let config = SCStreamConfiguration()
            let scale = min(1, 1280 / first.rect.width, 960 / first.rect.height)
            config.width = max(1, Int((first.rect.width * scale).rounded()))
            config.height = max(1, Int((first.rect.height * scale).rounded()))
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = false
            config.capturesAudio = false
            config.captureMicrophone = false
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            config.includeChildWindows = false
            config.scalesToFit = true
            config.preservesAspectRatio = true
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            guard generation == token, !Task.isCancelled else { return }
            let second = try Self.check(approved)
            guard Self.sameRect(first.rect, second.rect),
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
            snapshot = Snapshot(frame: BridgeFrame(jpeg: data as Data, width: image.width, height: image.height,
                                                   elements: second.elements),
                                rect: second.rect, time: .now)
        } catch {
            guard generation == token else { return }
            block(error)
        }
    }

    func perform(_ action: BridgeAction) async throws {
        guard let candidate = approved, let snapshot,
              snapshot.time.duration(to: .now) < .seconds(2) else { throw WindowDriverError.invalidWindow }
        let checked: CheckedWindow
        do {
            checked = try Self.check(candidate)
        } catch {
            block(error)
            throw error
        }
        guard Self.sameRect(snapshot.rect, checked.rect) else {
            self.snapshot = nil
            throw WindowDriverError.invalidWindow
        }
        // Background input uses bounded Accessibility actions only. CGEvent
        // is never sent unless the target is already frontmost. No activation,
        // global pointer warp, or cross-window fallback is allowed.
        let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier == candidate.pid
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
            return (p, hit)
        }

        // Every action invalidates its source frame, including an action that
        // changes native focus or opens a new accessibility subtree.
        defer { snapshotInvalidation() }
        switch action {
        case .click(let x, let y):
            let (p, hit) = try point(x, y)
            if !frontmost {
                try Self.backgroundPress(hit, window: checked.window)
                snapshotInvalidation()
                return
            }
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
            let focus = try Self.checkKeyboardFocus(checked)
            if !frontmost {
                // Insert/replace the ordinary focused field's selected text only.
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

    private func snapshotInvalidation() { snapshot = nil }

    private static func checkKeyboardFocus(_ checked: CheckedWindow) throws -> AXUIElement {
        guard let value = try attribute(checked.app, kAXFocusedUIElementAttribute),
              let focus = element(value),
              try belongsToWindow(focus, checked.window) else { throw WindowDriverError.notFocused }
        try ensureNonSensitive(focus)
        return focus
    }

    private static func backgroundPress(_ item: AXUIElement, window: AXUIElement) throws {
        // Only a hit-tested, known ordinary interactive item may receive AXPress.
        let roles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXDisclosureTriangle", "AXTab"]
        var current = item
        for _ in 0..<20 {
            guard !CFEqual(current, window), try belongsToWindow(current, window) else {
                throw WindowDriverError.invalidAction
            }
            try ensureNonSensitive(current)
            if let role = try attribute(current, kAXRoleAttribute) as? String, roles.contains(role) {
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
                return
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
                guard let raw = try attribute(current, name), let bar = element(raw),
                      try belongsToWindow(bar, window),
                      let barRole = try attribute(bar, kAXRoleAttribute) as? String, barRole == "AXScrollBar" else {
                    throw WindowDriverError.invalidAction
                }
                try ensureNonSensitive(bar)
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

    private static func verifyProcess(_ candidate: WindowCandidate) throws {
        let (url, identifier) = try targetIdentity(candidate.bundleURL)
        guard identifier == candidate.bundleIdentifier, url == candidate.bundleURL,
              let process = NSRunningApplication(processIdentifier: candidate.pid),
              !process.isTerminated, process.bundleIdentifier == candidate.bundleIdentifier,
              process.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == candidate.bundleURL,
              process.launchDate == candidate.launchDate else {
            throw WindowDriverError.invalidTarget
        }
    }

    private static func sameRect(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX-b.minX) <= 2 && abs(a.minY-b.minY) <= 2 &&
        abs(a.width-b.width) <= 2 && abs(a.height-b.height) <= 2
    }

    private static func check(_ candidate: WindowCandidate) throws -> CheckedWindow {
        try verifyProcess(candidate)
        guard hasPermissions(target: candidate.bundleIdentifier) else { throw WindowDriverError.permission }
        guard let rows = CGWindowListCopyWindowInfo(.optionIncludingWindow, candidate.windowID) as? [[String: Any]],
              rows.count == 1, let row = rows.first,
              (row[kCGWindowNumber as String] as? NSNumber)?.uint32Value == candidate.windowID,
              (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == candidate.pid,
              (row[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
              let bounds = row[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
              rect.width >= 120, rect.height >= 100,
              let title = row[kCGWindowName as String] as? String, !title.isEmpty,
              !sensitive(title) else { throw WindowDriverError.invalidWindow }
        let app = AXUIElementCreateApplication(candidate.pid)
        guard AXUIElementSetMessagingTimeout(app, 0.15) == .success,
              let list = try attribute(app, kAXWindowsAttribute) as? [AXUIElement] else {
            throw WindowDriverError.unsafeWindow
        }
        var matches: [AXUIElement] = []
        for window in list {
            guard let windowTitle = try attribute(window, kAXTitleAttribute) as? String,
                  let windowRect = try geometry(window) else {
                // Refuse an uninspectable sibling rather than guessing.
                throw WindowDriverError.unsafeWindow
            }
            if windowTitle == title, sameRect(windowRect, rect) { matches.append(window) }
        }
        guard matches.count == 1, let window = matches.first else { throw WindowDriverError.invalidWindow }
        let elements = try inspect(window, inside: rect)
        return CheckedWindow(app: app, window: window, rect: rect, elements: elements)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
        var result: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, name as CFString, &result) {
        case .success: return result
        case .attributeUnsupported, .noValue: return nil
        case .apiDisabled: throw WindowDriverError.permission
        default: throw WindowDriverError.unsafeWindow
        }
    }

    private static func element(_ value: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(value, to: AXUIElement.self)
    }

    private static func geometry(_ element: AXUIElement) throws -> CGRect? {
        guard let p = try attribute(element, kAXPositionAttribute),
              let s = try attribute(element, kAXSizeAttribute),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var position = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(unsafeDowncast(p, to: AXValue.self), .cgPoint, &position),
              AXValueGetValue(unsafeDowncast(s, to: AXValue.self), .cgSize, &size),
              position.x.isFinite, position.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width >= 0, size.height >= 0 else { throw WindowDriverError.unsafeWindow }
        return CGRect(origin: position, size: size)
    }

    // Read only accessibility metadata locally to screen for credential-related
    // labels. Never read AXValue or transmit titles/labels/identifiers to the web.
    private static func sensitive(_ string: String) -> Bool {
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

    private static func ensureNonSensitive(_ item: AXUIElement) throws {
        guard let role = try attribute(item, kAXRoleAttribute) as? String, !role.isEmpty,
              role != "AXUnknown", role != "AXWebArea", !sensitive(role) else {
            throw WindowDriverError.unsafeWindow
        }
        let subrole = try attribute(item, kAXSubroleAttribute) as? String
        guard subrole.map({ !sensitive($0) }) ?? true else { throw WindowDriverError.unsafeWindow }
        let names = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute,
                     "AXIdentifier", "AXPlaceholderValue", "AXLabel"]
        var hasLabel = false
        for name in names {
            if let value = try attribute(item, name) as? String, !value.isEmpty {
                hasLabel = true
                guard !sensitive(value) else { throw WindowDriverError.unsafeWindow }
            }
        }
        // Unknown or unlabeled writable text fields are not trusted. The parent
        // application's explicit sanitized development opt-in is still necessary:
        // inaccessible custom-drawn secrets cannot be inferred by accessibility.
        if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role), !hasLabel {
            throw WindowDriverError.unsafeWindow
        }
    }

    private static func inspect(_ root: AXUIElement, inside bounds: CGRect) throws -> [BridgeElement] {
        var stack = [root]
        var seen: [AXUIElement] = []
        var result: [BridgeElement] = []
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(300))
        let visibleRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXTextField", "AXTextArea",
                                         "AXSlider", "AXPopUpButton", "AXComboBox", "AXDisclosureTriangle",
                                         "AXTab", "AXLink", "AXMenuButton", "AXScrollArea", "AXStepper"]
        while let item = stack.popLast() {
            guard seen.count < 220, ContinuousClock.now < deadline else { throw WindowDriverError.unsafeWindow }
            if seen.contains(where: { CFEqual($0, item) }) { continue }
            seen.append(item)
            try ensureNonSensitive(item)
            guard let role = try attribute(item, kAXRoleAttribute) as? String else { throw WindowDriverError.unsafeWindow }
            // A sheet or dialog can contain credentials and might not be the selected
            // target; do not deliver or control it as an implicit child window.
            guard role != "AXSheet", role != "AXDialog" else { throw WindowDriverError.unsafeWindow }
            if visibleRoles.contains(role), let rect = try geometry(item) {
                let clipped = rect.intersection(bounds)
                if !clipped.isNull, clipped.width > 0, clipped.height > 0 {
                    result.append(BridgeElement(role: role, x: (clipped.minX-bounds.minX)/bounds.width,
                                                y: (clipped.minY-bounds.minY)/bounds.height,
                                                width: clipped.width/bounds.width, height: clipped.height/bounds.height))
                }
            }
            if let raw = try attribute(item, kAXChildrenAttribute) {
                guard let children = raw as? [AXUIElement], children.count <= 220 else {
                    throw WindowDriverError.unsafeWindow
                }
                stack.append(contentsOf: children.reversed())
            }
        }
        // No inspectable content beyond the window itself is not a usable proof.
        guard seen.count > 1, !result.isEmpty else { throw WindowDriverError.unsafeWindow }
        return result
    }
}

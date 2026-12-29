import AppKit
import ApplicationServices
import SwiftUI

@MainActor
struct PortholeView: View {
    @StateObject private var bridge = LoopbackBridge()
    @ObservedObject private var updates = SignedUpdateStore.shared
    @State private var bridgeReservation: UUID?
    @AppStorage("lastProjectConfigPath") private var lastProjectConfigPath = ""
    @State private var fixture: FixtureDriver?
    @State private var native: WindowDriver?
    @State private var installation: ProjectInstall?
    @State private var candidates: [WindowCandidate] = []
    @State private var selected: WindowCandidate?
    @State private var error = ""
    @State private var busy = false
    @State private var sessionGeneration = UUID()
    @State private var confirmNative = false
    @StateObject private var permissions = PermissionAccess()

    private var running: Bool { bridge.url != nil }
    private var permissionOK: Bool { permissions.allGranted }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if running, let url = bridge.url {
                activeSession(url)
            } else {
                targetControls
            }
            if updates.isUpdateNotice {
                HStack {
                    Label(updates.message, systemImage: "arrow.down.circle").font(.caption)
                    Spacer(minLength: 0)
                    if !updates.signedUpdaterConfigured {
                        Button("Release…") { NSWorkspace.shared.open(SignedUpdatePolicy.releasePage) }
                    }
                }
            }
            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 360, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .controlSize(.small)
        .confirmationDialog("Start preview?", isPresented: $confirmNative, titleVisibility: .visible) {
            Button("Start local session") { Task { await startNative() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Share only the selected development window. Do not open credentials, private data or production accounts. Unsafe or unsupported surfaces block capture or input.")
        }
        .onDisappear { Task { await stop() } }
        .task { await updates.checkOnLaunch() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
        .onAppear {
            if let index = CommandLine.arguments.firstIndex(of: "--project-config"), CommandLine.arguments.indices.contains(index + 1) {
                load(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            } else if !lastProjectConfigPath.isEmpty {
                load(URL(fileURLWithPath: lastProjectConfigPath))
            }
        }
    }

    private var targetControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Target").font(.caption).foregroundStyle(.secondary)
                    Text(installation?.appURL.deletingPathExtension().lastPathComponent ?? "No project selected")
                        .font(.headline).lineLimit(1)
                        .help(installation?.bundleIdentifier ?? "Choose an installed development project.")
                }
                Spacer()
                Button(installation == nil ? "Choose…" : "Change…") { chooseInstallation() }
                    .disabled(busy)
                    .help("Open a project's local .porthole/target.json")
                updateMenu
            }
            HStack(spacing: 6) {
                permission("Screen Recording", kind: .screen)
                permission(permissions.granular ? "App Control" : "Accessibility", kind: .accessibility)
                Spacer(minLength: 0)
                if !permissionOK {
                    Button {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
                            NSWorkspace.shared.open(url)
                        }
                    } label: { Image(systemName: "gearshape") }
                    .accessibilityLabel("Privacy & Security settings")
                    .help(permissions.granular ? "Open Privacy & Security → System & App Protection Override to grant only the selected app." : "Manually enable Porthole in Privacy & Security. Porthole cannot grant permissions.")
                }
                Button { permissions.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Refresh permissions")
                    .help("Recheck permissions without requesting access.")
            }
            if let hint = permissions.hint {
                Text(hint).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            HStack {
                if !candidates.isEmpty {
                    Picker("Window", selection: $selected) {
                        Text("Choose window").tag(Optional<WindowCandidate>.none)
                        ForEach(candidates) { item in
                            Text(item.title).tag(Optional(item))
                        }
                    }.labelsHidden()
                    Button { Task { await discover() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("Refresh windows").help("Find windows in the selected development app.")
                        .disabled(!permissionOK || busy)
                } else {
                    Button("Find windows", systemImage: "rectangle.on.rectangle") { Task { await discover() } }
                        .disabled(installation == nil || !permissionOK || busy)
                        .help("Only the exact selected app is searched.")
                }
                Spacer()
                Button("Sample") { Task { await startFixture() } }
                    .disabled(busy || !updates.canBeginBridge)
                    .help("Try a safe native SwiftUI sample without permissions.")
                Button("Start", systemImage: "play.fill") { confirmNative = true }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected == nil || !permissionOK || busy || !updates.canBeginBridge)
            }
        }
    }

    private func activeSession(_ url: URL) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(fixture != nil ? "Sample window" : (selected?.title ?? "Selected window"))
                        .font(.headline).lineLimit(1)
                    Text("127.0.0.1:\(url.port ?? 0)").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                Spacer()
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let failure = native?.lastFailure != nil
                    Label(failure ? (native?.isRecovering == true ? "Paused" : "Blocked") : "Active",
                          systemImage: failure ? "exclamationmark.shield" : "lock.shield.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(failure ? Color.orange : Color.green)
                        .help("Local authenticated session. Frames are never recorded; a paused or blocked target sends no frames.")
                }
                updateMenu
            }
            if let native {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    if let reason = native.lastFailure {
                        VStack(alignment: .leading, spacing: 5) {
                            Label(reason, systemImage: "exclamationmark.shield")
                                .font(.caption).foregroundStyle(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                            if native.isRecovering {
                                Button("Show selected app") {
                                    do { try native.showApprovedApp() }
                                    catch { self.error = error.localizedDescription }
                                }.help("Reveal only the existing development app; capture resumes after verification.")
                            }
                        }
                    }
                }
            }
            Divider()
            HStack {
                if let installation, GuiLauncher.adapter(for: installation) != nil {
                    Button("Open in Gui", systemImage: "arrow.up.right.square") {
                        do { try GuiLauncher.open(project: installation, bridge: bridge); error = "" }
                        catch { self.error = error.localizedDescription }
                    }.buttonStyle(.borderedProminent)
                    Button("Browser", systemImage: "safari") { openInBrowser() }
                        .help("Open an authenticated preview directly in your browser.")
                } else {
                    Button("Open in browser", systemImage: "arrow.up.right.square") { openInBrowser() }
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
                Button("Stop", role: .destructive) { Task { await stop() } }
            }
        }
    }

    private func openInBrowser() {
        do {
            let address = try bridge.makeGuiBootstrapURL()
            guard NSWorkspace.shared.open(address) else { bridge.revokeGuiBootstrap(); throw ToolError("Could not open the browser.") }
            error = ""
        } catch { self.error = error.localizedDescription }
    }

    private var updateMenu: some View {
        Menu {
            Text(updates.message)
            if updates.signedUpdaterConfigured {
                Toggle("Check automatically", isOn: Binding(get: { updates.automaticChecks }, set: { updates.setAutomaticChecks($0) }))
                    .disabled(!updates.canChangeSettings)
                Toggle("Install automatically", isOn: Binding(get: { updates.automaticInstallation }, set: { updates.setAutomaticInstallation($0) }))
                    .disabled(!updates.canChangeSettings)
            }
            Button("Check for updates") { Task { await updates.checkNow() } }
                .disabled(!updates.canCheck || running)
            Button("View releases…") { NSWorkspace.shared.open(SignedUpdatePolicy.releasePage) }
        } label: {
            Image(systemName: "arrow.down.circle")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityLabel("Software updates")
        .help(updates.message)
    }

    private func permission(_ name: String, kind: PermissionAccess.Kind) -> some View {
        let allowed = permissions.granted(kind)
        return Button {
            if kind == .accessibility, permissions.granular {
                guard let installation, let (_, identifier) = try? WindowDriver.targetIdentity(installation.appURL),
                      identifier == installation.bundleIdentifier else {
                    permissions.setTarget(nil); error = "Choose the exact development app first."; return
                }
                permissions.setTarget(identifier, name: installation.appURL.deletingPathExtension().lastPathComponent)
            }
            permissions.requestFromUserClick(kind)
        } label: {
            Label(name, systemImage: allowed ? "checkmark.circle.fill" : "xmark.circle")
                .font(.caption).foregroundStyle(allowed ? Color.green : Color.secondary)
        }
        .buttonStyle(.borderless)
        .disabled(!permissions.canRequest(kind) || busy)
        .accessibilityLabel(name + (allowed ? ": granted" : ": not granted"))
        .help(allowed ? "Permission granted. Click to recheck." : "Click to ask macOS for \(name) access.")
    }
    private func chooseInstallation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = "Select the local .porthole/target.json file in your project."
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }
    private func load(_ url: URL) {
        do {
            let project = try ProjectInstall.read(url)
            let (_, identifier) = try WindowDriver.targetIdentity(project.appURL)
            guard identifier == project.bundleIdentifier else { throw WindowDriverError.invalidTarget }
            installation = project
            permissions.setTarget(identifier, name: project.appURL.deletingPathExtension().lastPathComponent)
            lastProjectConfigPath = url.resolvingSymlinksInPath().path
            candidates = []; selected = nil; error = ""
        } catch { self.error = error.localizedDescription }
    }
    private func discover() async {
        guard let installation, permissionOK else { return }
        busy = true; defer { busy = false }
        do { candidates = try await WindowDriver.discover(bundleURL: installation.appURL); selected = nil; error = candidates.isEmpty ? "Open the selected app’s window on this desktop, then find windows again." : "" }
        catch { self.error = error.localizedDescription }
    }
    private func startFixture() async {
        guard !running, let reservation = updates.reserveBridge() else { error = "Wait for the update check to finish."; return }
        bridgeReservation = reservation
        busy = true; defer { busy = false }
        let generation = UUID(); sessionGeneration = generation
        let new = FixtureDriver(visible: true)
        do {
            try await bridge.start(handler: { try await new.perform($0) }, frame: { new.frame() })
            guard sessionGeneration == generation else { bridge.stop(); new.stop(); releaseReservation(reservation); return }
            fixture = new; error = ""
        } catch { new.stop(); releaseReservation(reservation); self.error = error.localizedDescription }
    }
    private func startNative() async {
        permissions.refresh()
        guard let selected, !running, permissionOK else { error = "Select a window and grant its required permissions."; return }
        guard let reservation = updates.reserveBridge() else { error = "Wait for the update check to finish."; return }
        bridgeReservation = reservation
        busy = true; defer { busy = false }
        let generation = UUID(); sessionGeneration = generation
        let new = WindowDriver()
        do {
            try await new.start(selected)
            guard sessionGeneration == generation else { await new.stop(); releaseReservation(reservation); return }
            try await bridge.start(handler: { try await new.perform($0) }, frame: { new.frame() })
            guard sessionGeneration == generation else { bridge.stop(); await new.stop(); releaseReservation(reservation); return }
            native = new; error = ""
        } catch { await new.stop(); releaseReservation(reservation); self.error = error.localizedDescription }
    }
    private func releaseReservation(_ token: UUID) {
        if bridgeReservation == token { bridgeReservation = nil }
        updates.releaseBridge(token)
    }

    private func stop() async {
        sessionGeneration = UUID()
        bridge.stop()
        fixture?.stop(); fixture = nil
        if let native { await native.stop() }
        native = nil; error = ""
        if let reservation = bridgeReservation { releaseReservation(reservation) }
    }
}

struct PortholeApp: App {
    var body: some Scene {
        WindowGroup("Porthole") { PortholeView() }
            .defaultSize(width: 360, height: 126)
            .windowResizability(.contentSize)
    }
}

/// The headless fixture mode is a local verification entry point only. It never
/// accesses another app, activates the system, or stores frames.
@main struct PortholeEntry {
    @MainActor static func main() {
        #if DEBUG
        if SparkleUpdateFixture.runIfConfigured() { return }
        #endif
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixture-server" {
            let app = NSApplication.shared
            app.setActivationPolicy(.prohibited)
            let output = URL(fileURLWithPath: CommandLine.arguments[2])
            let fixture = FixtureDriver(visible: false)
            let bridge = LoopbackBridge()
            Task { @MainActor in
                do {
                    try await bridge.start(handler: { try await fixture.perform($0) }, frame: { fixture.frame() })
                    guard let url = bridge.url else { throw ToolError("Fixture server did not start.") }
                    let bootstrap = try bridge.makeGuiBootstrapURL()
                    guard let harnessToken = bridge.fixtureAuthorizationForTest() else { throw ToolError("Fixture authorization missing.") }
                    // These are disposable synthetic fixture secrets, stored only
                    // in the test harness's 0700 temporary directory.
                    try Data((url.absoluteString + "\n" + bootstrap.absoluteString + "\n" + harnessToken).utf8).write(to: output, options: .atomic)
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: output.path)
                } catch {
                    FileHandle.standardError.write(Data("Fixture server failed.\n".utf8))
                    bridge.stop(); fixture.stop(); app.terminate(nil)
                }
            }
            app.run()
            bridge.stop(); fixture.stop()
        } else { PortholeApp.main() }
    }
}

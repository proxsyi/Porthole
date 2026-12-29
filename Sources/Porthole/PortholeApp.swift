import AppKit
import ApplicationServices
import SwiftUI

@MainActor
struct PortholeView: View {
    @StateObject private var bridge = LoopbackBridge()
    @State private var fixture: FixtureDriver?
    @State private var native: WindowDriver?
    @State private var installation: ProjectInstall?
    @State private var candidates: [WindowCandidate] = []
    @State private var selected: WindowCandidate?
    @State private var error = ""
    @State private var busy = false
    @State private var sessionGeneration = UUID()
    @State private var confirmNative = false
    @State private var hasScreen = CGPreflightScreenCaptureAccess()
    @State private var hasAccessibility = AXIsProcessTrusted()

    private var running: Bool { bridge.url != nil }
    private var permissionOK: Bool { hasScreen && hasAccessibility }

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(alignment: .top) {
                Image(systemName: "rectangle.inset.filled.and.person.filled")
                    .font(.system(size: 35, weight: .light)).foregroundStyle(.tint)
                    .frame(width: 48, height: 48)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Porthole").font(.largeTitle.bold())
                    Text("A local window into native development.").foregroundStyle(.secondary)
                }
                Spacer()
                Label(running ? "Bridge active" : "Stopped", systemImage: running ? "circle.fill" : "circle")
                    .foregroundStyle(running ? Color.green : Color.secondary)
                    .font(.subheadline.weight(.medium)).padding(8)
            }
            Divider()
            if running, let url = bridge.url {
                VStack(alignment: .leading, spacing: 10) {
                    Label(fixture != nil ? "Safe fixture" : "Approved development window", systemImage: "rectangle.on.rectangle")
                        .font(.headline)
                    Text("127.0.0.1:\(url.port ?? 0) · session-authenticated · nothing recorded")
                        .monospaced().font(.caption).foregroundStyle(.secondary)
                    Text(bridge.status).font(.subheadline).foregroundStyle(.secondary)
                    if let native {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            if let reason = native.lastFailure {
                                Label(reason, systemImage: "exclamationmark.shield").font(.caption).foregroundStyle(.orange)
                            } else {
                                Text("The approved window is monitored before each frame and input.").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack {
                        Button("Open local preview", systemImage: "arrow.up.right.square") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.borderedProminent)
                        Button("Copy link", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url.absoluteString, forType: .string)
                        }
                        Spacer()
                        Button("Stop session", role: .destructive) { Task { await stop() } }
                    }
                }
                .padding(16).background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Start with the safe fixture").font(.headline)
                    Text("A real SwiftUI window with isolated sample controls. No screen or accessibility permissions are needed.")
                        .foregroundStyle(.secondary)
                    Button("Start fixture", systemImage: "play.fill") { Task { await startFixture() } }
                        .buttonStyle(.borderedProminent).disabled(busy)
                }
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text("Development app").font(.headline)
                    HStack {
                        Button("Open project installation…", systemImage: "folder") { chooseInstallation() }
                            .disabled(busy)
                        Spacer()
                        Button("Refresh permissions", systemImage: "arrow.clockwise") { refreshPermissions() }
                    }
                    HStack(spacing: 16) {
                        permission("Screen Recording", allowed: hasScreen)
                        permission("Accessibility", allowed: hasAccessibility)
                    }
                    Text("Porthole never requests or grants these permissions. Authorize the app yourself in System Settings only if you want a real development-window session.")
                        .font(.caption).foregroundStyle(.secondary)
                    if let installation {
                        Text(installation.bundleIdentifier).font(.caption.monospaced()).textSelection(.enabled)
                        HStack {
                            Button("Find matching windows") { Task { await discover() } }.disabled(!permissionOK || busy)
                            Spacer()
                        }
                        if !candidates.isEmpty {
                            ScrollView {
                                VStack(alignment: .leading, spacing: 4) {
                                    ForEach(candidates) { item in
                                        Button {
                                            selected = item
                                        } label: {
                                            HStack {
                                                Image(systemName: selected?.id == item.id ? "checkmark.circle.fill" : "circle")
                                                Text(item.title).lineLimit(1)
                                                Spacer()
                                            }.padding(6).contentShape(Rectangle())
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }.frame(maxHeight: 100)
                            Button("Approve selected window…") { confirmNative = true }
                                .disabled(selected == nil || !permissionOK || busy)
                        } else { Text("Only windows belonging to this exact installed development app will be listed.").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
            if !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Divider()
            Label("Do not use with credentials, private documents, secure views, or production accounts.", systemImage: "hand.raised")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(28)
        .frame(minWidth: 610, minHeight: 570)
        .confirmationDialog("Approve this sanitized development window?", isPresented: $confirmNative, titleVisibility: .visible) {
            Button("Start local session") { Task { await startNative() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Only the selected development window will be streamed. Do not open sign-in, credentials, personal data, or sensitive custom-drawn content. Porthole stops delivery on uncertain accessibility state. Some inactive-window input is unsupported.")
        }
        .onDisappear { Task { await stop() } }
        .onAppear {
            if let index = CommandLine.arguments.firstIndex(of: "--project-config"), CommandLine.arguments.indices.contains(index + 1) {
                load(URL(fileURLWithPath: CommandLine.arguments[index + 1]))
            }
        }
    }

    private func permission(_ name: String, allowed: Bool) -> some View {
        Label(name, systemImage: allowed ? "checkmark.circle.fill" : "xmark.circle")
            .font(.caption).foregroundStyle(allowed ? Color.green : Color.secondary)
    }
    private func refreshPermissions() {
        hasScreen = CGPreflightScreenCaptureAccess()
        hasAccessibility = AXIsProcessTrusted()
    }
    private func chooseInstallation() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false; panel.showsHiddenFiles = true
        panel.message = "Select the local .porthole/target.json file in your project."
        if panel.runModal() == .OK, let url = panel.url { load(url) }
    }
    private func load(_ url: URL) {
        do { installation = try ProjectInstall.read(url); candidates = []; selected = nil; error = "" }
        catch { self.error = error.localizedDescription }
    }
    private func discover() async {
        guard let installation, permissionOK else { return }
        busy = true; defer { busy = false }
        do { candidates = try await WindowDriver.discover(bundleURL: installation.appURL); selected = nil; error = candidates.isEmpty ? "Start the exact development app first." : "" }
        catch { self.error = error.localizedDescription }
    }
    private func startFixture() async {
        guard !running else { return }
        busy = true; defer { busy = false }
        let generation = UUID(); sessionGeneration = generation
        let new = FixtureDriver(visible: true)
        do {
            try await bridge.start(handler: { try await new.perform($0) }, frame: { new.frame() })
            guard sessionGeneration == generation else { bridge.stop(); new.stop(); return }
            fixture = new; error = ""
        } catch { new.stop(); self.error = error.localizedDescription }
    }
    private func startNative() async {
        guard let selected, !running, permissionOK else { return }
        busy = true; defer { busy = false }
        let generation = UUID(); sessionGeneration = generation
        let new = WindowDriver()
        do {
            try await new.start(selected)
            guard sessionGeneration == generation else { await new.stop(); return }
            try await bridge.start(handler: { try await new.perform($0) }, frame: { new.frame() })
            guard sessionGeneration == generation else { bridge.stop(); await new.stop(); return }
            native = new; error = ""
        } catch { await new.stop(); self.error = error.localizedDescription }
    }
    private func stop() async {
        sessionGeneration = UUID()
        bridge.stop()
        fixture?.stop(); fixture = nil
        if let native { await native.stop() }
        native = nil; error = ""
    }
}

struct PortholeApp: App {
    var body: some Scene {
        WindowGroup("Porthole") { PortholeView() }
            .defaultSize(width: 650, height: 650)
            .windowResizability(.contentMinSize)
    }
}

/// The headless fixture mode is a local verification entry point only. It never
/// accesses another app, activates the system, or stores frames.
@main struct PortholeEntry {
    @MainActor static func main() {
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
                    try Data(url.absoluteString.utf8).write(to: output, options: .atomic)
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

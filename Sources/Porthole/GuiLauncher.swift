import AppKit
import Foundation
import Security

/// Launch only the recognized local consumer adapter using Gui's official signed
/// app and its bundled command. No shell, remote address, reusable token or new
/// developer authorization is involved.
@MainActor enum GuiLauncher {
    static func adapter(for installation: ProjectInstall) -> URL? {
        let folder = URL(fileURLWithPath: installation.projectRoot, isDirectory: true)
            .appendingPathComponent(".porthole/gui", isDirectory: true).standardizedFileURL
        guard folder.resolvingSymlinksInPath().path == folder.path,
              let values = try? folder.resourceValues(forKeys: [.isDirectoryKey]), values.isDirectory == true else { return nil }
        let index = folder.appendingPathComponent("index.html")
        guard index.resolvingSymlinksInPath().path == index.path,
              let values = try? index.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, let size = values.fileSize, size <= 65536,
              let contents = try? String(contentsOf: index, encoding: .utf8),
              contents.contains("Porthole Gui adapter v1") else { return nil }
        return folder
    }

    static func open(project: ProjectInstall, bridge: LoopbackBridge) throws {
        guard let folder = adapter(for: project) else { throw ToolError("Install the local Gui adapter first.") }
        guard let gui = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.gui.app"),
              Bundle(url: gui)?.bundleIdentifier == "dev.gui.app" else { throw ToolError("Gui is not installed.") }
        let app = gui.resolvingSymlinksInPath()
        var code: SecStaticCode?
        var requirement: SecRequirement?
        let expression = "anchor apple generic and identifier \"dev.gui.app\" and certificate leaf[subject.OU] = \"3RDK6464J7\""
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let code, let requirement,
              SecStaticCodeCheckValidity(code, [], requirement) == errSecSuccess else {
            throw ToolError("Gui's official signing identity could not be verified. Use the browser instead.")
        }
        let command = app.appendingPathComponent("Contents/Resources/bin/gui")
        guard command.resolvingSymlinksInPath().path.hasPrefix(app.path + "/"),
              FileManager.default.isExecutableFile(atPath: command.path) else { throw ToolError("Gui's bundled command is unavailable.") }
        let address = try bridge.makeGuiBootstrapURL()
        let process = Process()
        process.executableURL = command
        process.arguments = ["--url", address.absoluteString, folder.path]
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": FileManager.default.homeDirectoryForCurrentUser.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { bridge.revokeGuiBootstrap(); throw ToolError("Could not open Gui.") }
    }
}

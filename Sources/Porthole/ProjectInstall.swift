import AppKit
import Foundation

struct ProjectInstall: Decodable, Sendable {
    let schema: Int
    let projectRoot: String
    let appPath: String
    let bundleIdentifier: String
    let capturePolicy: String

    var appURL: URL { URL(fileURLWithPath: appPath, isDirectory: true) }

    static func read(_ file: URL) throws -> ProjectInstall {
        guard file.isFileURL, file.lastPathComponent == "target.json",
              file.deletingLastPathComponent().lastPathComponent == ".porthole",
              (try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])).isRegularFile == true,
              let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 8192 else {
            throw ToolError("Choose a project-local .porthole/target.json installation file.")
        }
        let target = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let root = file.deletingLastPathComponent().deletingLastPathComponent().resolvingSymlinksInPath()
        guard target.schema == 1, target.capturePolicy == "sanitized-development-only",
              root.path == URL(fileURLWithPath: target.projectRoot).resolvingSymlinksInPath().path,
              target.appURL.pathExtension == "app",
              let bundle = Bundle(url: target.appURL), bundle.bundleIdentifier == target.bundleIdentifier,
              target.bundleIdentifier != Bundle.main.bundleIdentifier else {
            throw ToolError("This installation no longer matches its project or exact development app.")
        }
        return target
    }
}

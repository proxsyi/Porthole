#if DEBUG
import AppKit
import Foundation

/// Test-only entrypoint. The test bundle is separately named, keyed, and points
/// only to a local loopback feed. Normal Porthole never enters this path.
@MainActor enum SparkleUpdateFixture {
    static func runIfConfigured() -> Bool {
        let bundle = Bundle.main
        guard let id = bundle.bundleIdentifier, id.hasPrefix("com.proxsyi.porthole.updatefixture."),
              let feed = SignedUpdatePolicy.feed(in: bundle), SignedUpdatePolicy.isLoopback(feed),
              let path = bundle.object(forInfoDictionaryKey: "PortholeFixtureStatusPath") as? String,
              path.hasPrefix("/") else { return false }
        let status = URL(fileURLWithPath: path)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let updates = SignedUpdateStore(bundle: bundle)
        func writeStatus() {
            let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown"
            var report: [String: Any] = [
                "pid": ProcessInfo.processInfo.processIdentifier, "version": version, "bundleID": id,
                "phase": updates.phase.rawValue, "message": updates.message,
                "sessionInProgress": updates.sessionInProgress
            ]
            if let error = updates.diagnosticError {
                report["errorDomain"] = error.domain
                report["errorCode"] = error.code
                var codes: [Int] = [], descriptions: [String] = []
                var current: NSError? = error
                for _ in 0..<6 {
                    guard let next = current else { break }
                    codes.append(next.code)
                    descriptions.append(next.localizedDescription)
                    current = next.userInfo[NSUnderlyingErrorKey] as? NSError
                }
                report["errorCodes"] = codes
                report["errorDescription"] = descriptions.joined(separator: " | ")
            }
            if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                try? data.write(to: status, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: status.path)
            }
        }
        Task { @MainActor in
            await updates.checkOnLaunch()
        }
        Task { @MainActor in
            while !Task.isCancelled {
                writeStatus()
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        app.run()
        return true
    }
}
#endif

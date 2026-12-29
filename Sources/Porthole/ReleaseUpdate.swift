import Combine
import Foundation

struct ReleaseHTTPResponse: Sendable {
    let statusCode: Int
    let data: Data
}

enum ReleaseUpdateState: Equatable, Sendable {
    case idle, checking, current, noRelease
    case available(version: String, url: URL)
    case failed(String)

    var message: String {
        switch self {
        case .idle: "Check for updates"
        case .checking: "Checking GitHub…"
        case .current: "Up to date"
        case .noRelease: "No public stable release yet"
        case .available(let version, _): "Porthole \(version) is available"
        case .failed(let reason): reason
        }
    }
    var checking: Bool { self == .checking }
}

/// Fetch only public release metadata. Never follow redirects, download assets,
/// transmit local project state, access credentials, or install code.
enum GitHubReleaseChecker {
    static let endpoint = URL(string: "https://api.github.com/repos/proxsyi/Porthole/releases/latest")!
    private static let maximumResponse = 256 * 1024

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    // https://docs.github.com/en/rest/releases/releases#get-the-latest-release
    static func fetchLatest() async throws -> ReleaseHTTPResponse {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: endpoint)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2026-03-10", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("Porthole", forHTTPHeaderField: "User-Agent")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, http.url == endpoint else {
            throw URLError(.badServerResponse)
        }
        guard http.statusCode == 200 else {
            return ReleaseHTTPResponse(statusCode: http.statusCode, data: Data())
        }
        guard http.expectedContentLength <= maximumResponse else {
            throw URLError(.dataLengthExceedsMaximum)
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximumResponse else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return ReleaseHTTPResponse(statusCode: http.statusCode, data: data)
    }

    private struct Release: Decodable {
        let tag_name: String
        let html_url: String
        let draft: Bool
        let prerelease: Bool
    }

    private struct Version: Comparable {
        let major: Int
        let minor: Int
        let patch: Int

        init?(_ value: String, allowV: Bool) {
            let version = allowV && value.hasPrefix("v") ? String(value.dropFirst()) : value
            let parts = version.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let numbers = parts.compactMap { part -> Int? in
                guard !part.isEmpty, part.count <= 9,
                      part.utf8.allSatisfy({ (48...57).contains($0) }),
                      part.count == 1 || part.first != "0" else { return nil }
                return Int(part)
            }
            guard numbers.count == 3 else { return nil }
            major = numbers[0]; minor = numbers[1]; patch = numbers[2]
        }
        static func < (lhs: Version, rhs: Version) -> Bool {
            (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
        }
        var description: String { "\(major).\(minor).\(patch)" }
    }

    static func evaluate(_ response: ReleaseHTTPResponse, currentVersion: String) -> ReleaseUpdateState {
        switch response.statusCode {
        case 404: return .noRelease
        case 403, 429: return .failed("GitHub unavailable or rate-limited. Try again later.")
        case 200: break
        default: return .failed("Could not check GitHub. Try again.")
        }
        guard response.data.count <= maximumResponse,
              let installed = Version(currentVersion, allowV: false),
              let release = try? JSONDecoder().decode(Release.self, from: response.data),
              !release.draft, !release.prerelease,
              let latest = Version(release.tag_name, allowV: true),
              let officialURL = URL(string: "https://github.com/proxsyi/Porthole/releases/tag/\(release.tag_name)"),
              release.html_url == officialURL.absoluteString else {
            return .failed("Release metadata could not be verified. Try again.")
        }
        guard latest > installed else { return .current }
        return .available(version: latest.description, url: officialURL)
    }
}

@MainActor final class ReleaseUpdateStore: ObservableObject {
    static let shared = ReleaseUpdateStore()
    @Published private(set) var state: ReleaseUpdateState = .idle
    private let currentVersion: String
    private let fetch: @Sendable () async throws -> ReleaseHTTPResponse
    private var checkedOnLaunch = false

    init(currentVersion: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "",
         fetch: @escaping @Sendable () async throws -> ReleaseHTTPResponse = GitHubReleaseChecker.fetchLatest) {
        self.currentVersion = currentVersion
        self.fetch = fetch
    }

    /// One automatic metadata request per process launch; no polling or background updater.
    func checkOnLaunch() async {
        guard !checkedOnLaunch else { return }
        await checkNow()
    }

    func checkNow() async {
        guard !state.checking else { return }
        checkedOnLaunch = true
        state = .checking
        do {
            let response = try await fetch()
            guard !Task.isCancelled else { state = .idle; return }
            state = GitHubReleaseChecker.evaluate(response, currentVersion: currentVersion)
        } catch {
            state = Task.isCancelled ? .idle : .failed("Could not check GitHub. Try again.")
        }
    }
}

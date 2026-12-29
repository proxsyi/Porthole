import Foundation
import Testing
@testable import Porthole

private actor FixtureTransport {
    var calls = 0
    let result: ReleaseHTTPResponse
    init(_ result: ReleaseHTTPResponse) { self.result = result }
    func fetch() -> ReleaseHTTPResponse { calls += 1; return result }
}

private func response(tag: String = "v0.2.0", url: String? = nil,
                      draft: Bool = false, prerelease: Bool = false) throws -> ReleaseHTTPResponse {
    .init(statusCode: 200, data: try JSONSerialization.data(withJSONObject: [
        "tag_name": tag, "html_url": url ?? "https://github.com/proxsyi/Porthole/releases/tag/\(tag)",
        "draft": draft, "prerelease": prerelease
    ]))
}

@MainActor @Test func releaseCheckRunsOnceOnLaunchAndProvidesOfficialLink() async throws {
    let transport = FixtureTransport(try response())
    let checker = ReleaseUpdateStore(currentVersion: "0.1.0", fetch: { await transport.fetch() })
    await checker.checkOnLaunch()
    await checker.checkOnLaunch()
    #expect(await transport.calls == 1)
    #expect(checker.state == .available(version: "0.2.0", url: URL(string: "https://github.com/proxsyi/Porthole/releases/tag/v0.2.0")!))
    await checker.checkNow()
    #expect(await transport.calls == 2)
}

@Test func releaseMetadataFailsClosedAndNoReleaseIsTruthful() throws {
    let current = "0.1.0"
    #expect(GitHubReleaseChecker.evaluate(try response(tag: "v0.1.0"), currentVersion: current) == .current)
    #expect(GitHubReleaseChecker.evaluate(.init(statusCode: 404, data: Data()), currentVersion: current) == .noRelease)
    #expect(GitHubReleaseChecker.evaluate(.init(statusCode: 429, data: Data()), currentVersion: current) == .failed("GitHub unavailable or rate-limited. Try again later."))
    let failure = ReleaseUpdateState.failed("Release metadata could not be verified. Try again.")
    #expect(GitHubReleaseChecker.evaluate(try response(url: "https://example.invalid/update"), currentVersion: current) == failure)
    #expect(GitHubReleaseChecker.evaluate(try response(tag: "v0.2.0-beta", prerelease: true), currentVersion: current) == failure)
    #expect(GitHubReleaseChecker.evaluate(try response(draft: true), currentVersion: current) == failure)
}

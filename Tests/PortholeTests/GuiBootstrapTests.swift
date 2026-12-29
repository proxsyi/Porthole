import Testing
@testable import Porthole

@Test func guiBootstrapIsExpiringAndSingleUse() {
    let now = ContinuousClock.now
    let correct = String(repeating: "a", count: 64)
    var grant = GuiBootstrapGrant(code: correct, expires: now.advanced(by: .seconds(30)))
    let wrong = grant.consume(String(repeating: "b", count: 64), now: now)
    #expect(!wrong)
    let first = grant.consume(correct, now: now)
    #expect(first)
    let replay = grant.consume(correct, now: now)
    #expect(!replay)
    var expired = GuiBootstrapGrant(code: correct, expires: now)
    let late = expired.consume(correct, now: now)
    #expect(!late)
}

@Test func tabReconnectGrantsRotateExpireAndRevoke() {
    let now = ContinuousClock.now
    var grants = ReconnectGrantStore()
    grants.insert("first", now: now)
    let redeemed = grants.consume("first", now: now)
    #expect(redeemed)
    let replay = grants.consume("first", now: now)
    #expect(!replay)
    grants.insert("next", now: now)
    let expired = grants.consume("next", now: now.advanced(by: .seconds(300)))
    #expect(!expired)
    grants.insert("stop", now: now)
    grants.revokeAll()
    let revoked = grants.consume("stop", now: now)
    #expect(!revoked)
}

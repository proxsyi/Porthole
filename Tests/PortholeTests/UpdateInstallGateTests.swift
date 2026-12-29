import Foundation

import Testing
@testable import Porthole

@MainActor @Test func signedInstallationCannotInterruptActiveBridge() {
    let gate = UpdateInstallGate()
    let first = gate.beginBridge()!
    let second = gate.beginBridge()!
    var installs = 0
    gate.deferInstallation { installs += 1 }
    gate.installWhenIdle()
    #expect(installs == 0)
    #expect(!gate.canBeginBridge)
    gate.endBridge(first)
    gate.installWhenIdle()
    #expect(installs == 0)
    gate.endBridge(second)
    gate.installWhenIdle()
    gate.installWhenIdle()
    #expect(installs == 1)
    #expect(gate.installationStarted && !gate.canBeginBridge)
    gate.resetAfterFailure()
    #expect(gate.canBeginBridge)
}

@Test func signedArchiveOriginIsBoundToOfficialReleaseOrExactFixtureLoopback() {
    let production = URL(string: SignedUpdatePolicy.officialFeed)!
    #expect(SignedUpdatePolicy.allowsArchive(URL(string:"https://github.com/proxsyi/Porthole/releases/download/v0.1.1/Porthole-0.1.1.zip")!, feed: production))
    #expect(!SignedUpdatePolicy.allowsArchive(URL(string:"https://github.com/other/Porthole/releases/download/v0.1.1/Porthole.zip")!, feed: production))
    #expect(!SignedUpdatePolicy.allowsArchive(URL(string:"http://127.0.0.1:1234/Porthole.zip")!, feed: production))
    let local = URL(string:"http://127.0.0.1:1234/appcast.xml")!
    #expect(SignedUpdatePolicy.allowsArchive(URL(string:"http://127.0.0.1:1234/Porthole.zip")!, feed: local))
    #expect(!SignedUpdatePolicy.allowsArchive(URL(string:"http://127.0.0.1:1235/Porthole.zip")!, feed: local))
}

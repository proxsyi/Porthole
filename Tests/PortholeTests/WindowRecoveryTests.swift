import Testing
@testable import Porthole

@Test func onlyTransientApprovedWindowAvailabilityCanRetry() {
    var state = WindowRecoveryState()
    let originalProof = state.epoch
    #expect(!state.isPaused)
    #expect(state.delay == .milliseconds(500))
    // Unavailable/hidden exact window invalidates the prior proof; no automatic
    // selection of a different target is allowed by recovery policy.
    let paused1 = state.pause(for: WindowDriverError.windowNotVisible)
    #expect(paused1)
    #expect(state.isPaused && state.epoch != originalProof)
    #expect(state.delay == .seconds(1))
    let pausedProof = state.epoch
    let paused2 = state.pause(for: WindowDriverError.inspectionTimeout(9))
    #expect(paused2)
    #expect(state.epoch != pausedProof && state.delay == .seconds(2))
    let paused3 = state.pause(for: WindowDriverError.windowTransition)
    #expect(paused3)
    #expect(state.delay == .seconds(4))
    let paused4 = state.pause(for: WindowDriverError.windowNotVisible)
    #expect(paused4)
    #expect(state.delay == .seconds(4))
    let unavailable = state.pause(for: WindowDriverError.accessibilityUnavailable)
    #expect(unavailable)
    let paused5 = state.pause(for: WindowDriverError.invalidTarget)
    #expect(!paused5)
    let paused6 = state.pause(for: WindowDriverError.invalidWindow)
    #expect(!paused6)
    let paused7 = state.pause(for: WindowDriverError.permission)
    #expect(!paused7)
    let paused8 = state.pause(for: WindowDriverError.unsafeWindow("synthetic unsafe role"))
    #expect(!paused8)
    let paused9 = state.pause(for: WindowDriverError.unavailable)
    #expect(!paused9)
    let changedNativeWindow = state.pause(for: WindowDriverError.windowIdentityMismatch("synthetic changed AX window"))
    #expect(!changedNativeWindow)
    // Only owner code publishes a fresh fully verified frame before clearing pause.
    state.didVerify()
    #expect(!state.isPaused && state.delay == .milliseconds(500))
    #expect(state.epoch != originalProof)
}

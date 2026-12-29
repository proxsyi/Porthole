import Testing
@testable import Porthole

@MainActor @Test func permissionPromptsOnlyFollowNamedUserClicks() {
    var granted: Set<PermissionAccess.Kind> = []
    var requested: [PermissionAccess.Kind] = []
    let backend = PermissionAccess.Backend(read: { granted.contains($0) }, request: { kind in
        requested.append(kind)
        // Simulate a user's independent OS grant of Screen Recording only.
        if kind == .screen { granted.insert(kind) }
    })
    let permissions = PermissionAccess(backend: backend)
    permissions.refresh()
    #expect(requested.isEmpty)
    #expect(!permissions.allGranted)
    permissions.requestFromUserClick(.screen)
    #expect(requested == [.screen])
    #expect(permissions.screen && !permissions.accessibility)
    permissions.requestFromUserClick(.screen)
    #expect(requested == [.screen])
    permissions.requestFromUserClick(.accessibility)
    #expect(requested == [.screen, .accessibility])
    #expect(!permissions.accessibility && permissions.hint != nil)
    granted.insert(.accessibility)
    permissions.refresh()
    #expect(permissions.allGranted && permissions.hint == nil)
    #expect(requested == [.screen, .accessibility])
}

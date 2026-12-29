import Testing
@testable import Porthole

@MainActor @Test func permissionPromptsOnlyFollowNamedUserClicks() {
    var granted: Set<PermissionAccess.Kind> = []
    var requested: [PermissionAccess.Kind] = []
    let backend = PermissionAccess.Backend(granular: false, read: { kind, _ in granted.contains(kind) }, request: { kind, _ in
        requested.append(kind)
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

@MainActor @Test func granularPermissionRequestsStayBoundToSelectedTarget() {
    var allowed: Set<String> = []
    var requests: [String] = []
    let backend = PermissionAccess.Backend(granular: true, read: { kind, target in
        if kind == .screen { return true }
        return target.map { allowed.contains($0) } ?? false
    }, request: { kind, target in
        if kind == .accessibility { requests.append(target ?? "UNSCOPED") }
    })
    let permissions = PermissionAccess(backend: backend)
    permissions.requestFromUserClick(.accessibility)
    #expect(requests.isEmpty && !permissions.allGranted)
    permissions.setTarget("dev.example.basket", name: "Basket Preview")
    permissions.refresh()
    #expect(requests.isEmpty && !permissions.accessibility)
    permissions.requestFromUserClick(.accessibility)
    #expect(requests == ["dev.example.basket"])
    #expect(permissions.hint?.contains("System & App Protection Override") == true)
    #expect(permissions.hint?.contains("Ask First") == true)
    allowed.insert("dev.example.basket")
    permissions.refresh()
    #expect(permissions.allGranted)
    permissions.setTarget("dev.example.other", name: "Other Preview")
    #expect(!permissions.accessibility && requests.count == 1)
    permissions.requestFromUserClick(.accessibility)
    #expect(requests == ["dev.example.basket", "dev.example.other"])
    permissions.setTarget("dev.example.basket", name: "Basket Preview")
    allowed.remove("dev.example.basket")
    permissions.refresh()
    #expect(!permissions.allGranted && requests.count == 2)
}

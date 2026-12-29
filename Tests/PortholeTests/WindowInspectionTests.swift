import ApplicationServices
import Testing
@testable import Porthole

@MainActor @Test func inspectionUsesAdvertisedMetadataWithoutIgnoringSafetyFields() throws {
    let requests = try WindowDriver.advertisedInspectionNames(["AXRole", "AXTitle", "AXChildren", "AXValue"])
    #expect(requests == ["AXRole", "AXTitle", "AXChildren"])
    #expect(try WindowDriver.checkSafetyMetadata(["AXRole": "AXButton" as CFString, "AXTitle": "Preview" as CFString]) == "AXButton")
    #expect(throws: WindowDriverError.self) { try WindowDriver.advertisedInspectionNames(["AXDescription"]) }
    #expect(throws: WindowDriverError.self) { try WindowDriver.checkSafetyMetadata(["AXRole": "AXTextField" as CFString]) }
    #expect(throws: WindowDriverError.self) { try WindowDriver.checkSafetyMetadata(["AXRole": "AXTextField" as CFString, "AXTitle": "Password" as CFString]) }
    #expect(throws: WindowDriverError.self) { try WindowDriver.checkSafetyMetadata(["AXRole": "AXTextField" as CFString, "AXSubrole": "AXSecureTextField" as CFString, "AXTitle": "Preview" as CFString]) }
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXWindow" as CFString, "AXTitle": "Preview" as CFString], verifiedRoot: true) == .trusted)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXWindow" as CFString, "AXTitle": "Preview" as CFString], verifiedRoot: false) == .reject)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXStaticText" as CFString, "AXTitle": "Preview" as CFString], verifiedRoot: false) == .trusted)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXTextField" as CFString, "AXTitle": "Preview" as CFString], verifiedRoot: false) == .reject)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXStaticText" as CFString], verifiedRoot: false) == .reject)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXCheckBox" as CFString], verifiedRoot: false) == .displayOnly)
    #expect(try WindowDriver.unavailableDescriptionDisposition(["AXRole": "AXCheckBox" as CFString, "AXTitle": "Safe areas" as CFString], verifiedRoot: false) == .trusted)
}

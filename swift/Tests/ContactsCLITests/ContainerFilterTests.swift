import Testing
import Contacts
@testable import ContactsCLI
@testable import PIMConfig

@Suite("Container Filtering")
struct ContainerFilterTests {
    private class Container: CNContainer {
        override var identifier: String { "synthetic-container" }
        override var name: String { "Synthetic account" }
    }

    @Test("restrictive access resolves only permitted container IDs")
    func testRestrictedAccess() {
        let config = PIMConfiguration(contacts: DomainFilterConfig(mode: .allowlist, items: ["Synthetic account"]))
        let mode = contactAccessMode(config: config, loadContainers: { [Container()] })
        guard case .scopedContainers(let ids) = mode else {
            Issue.record("Expected scoped access")
            return
        }
        #expect(ids == Set(["synthetic-container"]))
        let denied = PIMConfiguration(contacts: DomainFilterConfig(mode: .allowlist, items: ["Different account"]))
        guard case .scopedContainers(let deniedIDs) = contactAccessMode(config: denied, loadContainers: { [Container()] }) else {
            Issue.record("Expected scoped access")
            return
        }
        #expect(deniedIDs.isEmpty)
    }

    @Test("contactAccessMode returns fullAccess for mode all")
    func testAccessModeAllReturnsFullAccess() {
        let config = PIMConfiguration(contacts: DomainFilterConfig(mode: .all))
        let mode = contactAccessMode(config: config)
        guard case .fullAccess = mode else {
            Issue.record("Expected .fullAccess, got \(mode)")
            return
        }
    }

    @Test("contactAccessMode returns fullAccess for mode all even with items")
    func testAccessModeAllIgnoresItems() {
        let config = PIMConfiguration(contacts: DomainFilterConfig(mode: .all, items: ["Work", "Personal"]))
        let mode = contactAccessMode(config: config)
        guard case .fullAccess = mode else {
            Issue.record("Expected .fullAccess, got \(mode)")
            return
        }
    }

    @Test("ContactAccessMode enum cases are distinct")
    func testAccessModeEnumDistinct() {
        let full = ContactAccessMode.fullAccess
        let scoped = ContactAccessMode.scopedContainers(Set(["container-1", "container-2"]))

        switch full {
        case .fullAccess: break
        case .scopedContainers: Issue.record("fullAccess matched scopedContainers")
        }

        switch scoped {
        case .scopedContainers(let ids):
            #expect(ids.count == 2)
            #expect(ids.contains("container-1"))
            #expect(ids.contains("container-2"))
        case .fullAccess:
            Issue.record("scopedContainers matched fullAccess")
        }
    }
}

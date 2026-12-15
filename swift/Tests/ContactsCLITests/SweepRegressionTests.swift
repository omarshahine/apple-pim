import XCTest
import Contacts
@testable import ContactsCLI

final class SweepRegressionTests: XCTestCase {
    func testMalformedBirthdayCannotDropComponents() {
        for input in ["bad-01-02", "2028--01-02", "01--02", "01-02-"] {
            XCTAssertThrowsError(try parseBirthday(input), input)
        }
    }
    func testDuplicateValuesReserveExactLabelsBeforeRelabeling() {
        let home = CNLabeledValue(label: CNLabelHome, value: "sample" as NSString)
        let work = CNLabeledValue(label: CNLabelWork, value: "sample" as NSString)
        let desired = [CNLabeledValue(label: CNLabelOther, value: "sample" as NSString), home]
        let merged = mergeLabeledStrings(existing: [home, work], desired: desired)
        XCTAssertEqual(merged[0].identifier, work.identifier)
        XCTAssertEqual(merged[1].identifier, home.identifier)
    }
    func testFullAddressIncludesAllSupportedFields() {
        let contact = CNMutableContact()
        let address = CNMutablePostalAddress()
        address.isoCountryCode = "XX"
        address.subLocality = "Synthetic district"
        address.subAdministrativeArea = "Synthetic region"
        contact.postalAddresses = [CNLabeledValue(label: CNLabelOther, value: address)]
        let addresses = contactToDict(contact)["addresses"] as? [[String: String]]
        XCTAssertEqual(addresses?.first?["isoCountryCode"], "XX")
        XCTAssertEqual(addresses?.first?["subLocality"], "Synthetic district")
        XCTAssertEqual(addresses?.first?["subAdministrativeArea"], "Synthetic region")
    }
}

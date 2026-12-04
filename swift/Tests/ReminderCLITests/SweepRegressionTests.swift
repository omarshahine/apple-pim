import XCTest
@testable import ReminderCLI
final class SweepRegressionTests: XCTestCase {
    func testDueWindowKeepsInclusiveDaysAndExcludesUndated() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2030, month: 6, day: 10))!
        let window = try DueWindowOptions.parse(["--last-days", "2", "--next-days", "3"])
        XCTAssertFalse(window.includes(nil, now: now, calendar: calendar))
        for day in 8...13 {
            XCTAssertTrue(window.includes(DateComponents(year: 2030, month: 6, day: day, hour: 23), now: now, calendar: calendar))
        }
        for day in [7, 14] {
            XCTAssertFalse(window.includes(DateComponents(year: 2030, month: 6, day: day), now: now, calendar: calendar))
        }
    }
    func testRelativeDaysHaveNoTime() {
        for value in ["today", "Tomorrow", "YESTERDAY"] {
            XCTAssertTrue(isDateOnlyString(value))
            XCTAssertNil(reminderDueComponents(from: value)?.hour)
        }
    }
}

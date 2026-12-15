import XCTest
@testable import ReminderCLI
final class SweepRegressionTests: XCTestCase {
    func testWindowEndpointsNormalizeAfterMidnightDSTTransition() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Sao_Paulo")!
        let now = calendar.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 12))!
        XCTAssertEqual(calendar.component(.hour, from: calendar.startOfDay(for: now)), 1)
        let options = try DueWindowOptions.parse(["--last-days", "1", "--next-days", "0"])
        let window = try options.resolve(now: now, calendar: calendar)
        XCTAssertTrue(window.includes(DateComponents(year: 2018, month: 11, day: 3, hour: 0, minute: 30)))
        XCTAssertFalse(window.includes(DateComponents(year: 2018, month: 11, day: 5, hour: 0, minute: 30)))
    }
    func testUnrepresentableDayBoundsAreRejected() {
        for flag in ["--last-days", "--next-days"] {
            XCTAssertThrowsError(try DueWindowOptions.parse([flag, String(Int.max)]))
        }
    }
    func testUnsupportedCalendarEndpointsAreRejected() throws {
        for flag in ["--last-days", "--next-days"] {
            let options = try DueWindowOptions.parse([flag, String(Int.max - 1)])
            XCTAssertThrowsError(try options.resolve(now: Date(timeIntervalSince1970: 0)))
        }
    }
    func testDueWindowKeepsInclusiveDaysAndExcludesUndated() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = calendar.date(from: DateComponents(year: 2030, month: 6, day: 10))!
        let options = try DueWindowOptions.parse(["--last-days", "2", "--next-days", "3"])
        let window = try options.resolve(now: now, calendar: calendar)
        XCTAssertFalse(window.includes(nil))
        for day in 8...13 {
            XCTAssertTrue(window.includes(DateComponents(year: 2030, month: 6, day: day, hour: 23)))
        }
        for day in [7, 14] {
            XCTAssertFalse(window.includes(DateComponents(year: 2030, month: 6, day: day)))
        }
    }
    func testRelativeDaysHaveNoTime() {
        for value in ["today", "Tomorrow", "YESTERDAY"] {
            XCTAssertTrue(isDateOnlyString(value))
            XCTAssertNil(reminderDueComponents(from: value)?.hour)
        }
    }
}

import EventKit
import XCTest
@testable import ReminderCLI

final class RecurrenceParsingTests: XCTestCase {
    func testParsesDailyFrequency() throws {
        let rule = try parseRecurrenceRule("{\"frequency\":\"daily\"}")
        XCTAssertEqual(rule?.frequency, .daily)
        XCTAssertEqual(rule?.interval, 1)
    }

    func testParsesWeeklyDays() throws {
        let rule = try parseRecurrenceRule("""
        {"frequency":"weekly","daysOfTheWeek":["monday","wed","fri"]}
        """)
        XCTAssertEqual(rule?.frequency, .weekly)
        XCTAssertEqual(rule?.daysOfTheWeek?.map(\.dayOfTheWeek), [.monday, .wednesday, .friday])
    }

    func testParsesMonthlyDaysOfMonth() throws {
        let rule = try parseRecurrenceRule("""
        {"frequency":"monthly","daysOfTheMonth":[1,15]}
        """)
        XCTAssertEqual(rule?.frequency, .monthly)
        XCTAssertEqual(rule?.daysOfTheMonth?.map(\.intValue), [1, 15])
    }

    func testParsesYearlyInterval() throws {
        let rule = try parseRecurrenceRule("""
        {"frequency":"yearly","interval":2}
        """)
        XCTAssertEqual(rule?.frequency, .yearly)
        XCTAssertEqual(rule?.interval, 2)
    }

    func testParsesOccurrenceCountEnd() throws {
        let rule = try parseRecurrenceRule("""
        {"frequency":"weekly","occurrenceCount":10}
        """)
        XCTAssertEqual(rule?.recurrenceEnd?.occurrenceCount, 10)
    }

    func testParsesEndDate() throws {
        let rule = try parseRecurrenceRule("""
        {"frequency":"weekly","endDate":"2026-12-31"}
        """)
        XCTAssertNotNil(rule?.recurrenceEnd?.endDate)
    }

    func testInvalidJSONReturnsNil() throws {
        XCTAssertNil(try parseRecurrenceRule("{invalid"))
    }

    func testMissingFrequencyReturnsNil() throws {
        XCTAssertNil(try parseRecurrenceRule("{\"interval\":2}"))
    }

    func testNoneFrequencyReturnsNil() throws {
        XCTAssertNil(try parseRecurrenceRule("{\"frequency\":\"none\"}"))
    }

    func testInvalidExplicitEndDateIsRejected() throws {
        XCTAssertThrowsError(try parseRecurrenceRule("{\"frequency\":\"daily\",\"endDate\":\"invalid\",\"occurrenceCount\":5}"))
    }

    func testDayStringMappings() throws {
        XCTAssertEqual(dayStringToEKDay("monday")?.dayOfTheWeek, .monday)
        XCTAssertEqual(dayStringToEKDay("TUE")?.dayOfTheWeek, .tuesday)
        XCTAssertEqual(dayStringToEKDay("fri")?.dayOfTheWeek, .friday)
        XCTAssertNil(dayStringToEKDay("funday"))
    }
}

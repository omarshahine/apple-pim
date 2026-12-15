import EventKit
import XCTest
@testable import CalendarCLI

final class VerificationTests: XCTestCase {
    func testAllDayOmittedEndVerifiesTheWholeCalendarDay() {
        let event = EKEvent(eventStore: EKEventStore())
        let start = Calendar.current.date(from: DateComponents(year: 2030, month: 3, day: 18))!
        event.startDate = start
        event.endDate = start.addingTimeInterval(3600)
        event.isAllDay = true
        let result = buildVerification(event: event, requestedStart: "2030-03-18", requestedEnd: nil,
                                       requestedCalendar: nil, resolvedStart: start,
                                       resolvedEnd: start.addingTimeInterval(3600))
        XCTAssertEqual(result["endMatch"] as? Bool, true)
        XCTAssertEqual(result["allFieldsMatch"] as? Bool, true)
    }
    func testVerificationUsesResolvedDatesAndCalendarIdentifier() {
        let store = EKEventStore()
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = "Synthetic calendar"
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        let start = Date(timeIntervalSince1970: 1_900_000_000)
        let end = start.addingTimeInterval(3600)
        event.startDate = start
        event.endDate = end
        let result = buildVerification(event: event, requestedStart: "next week", requestedEnd: nil,
                                       requestedCalendar: calendar.calendarIdentifier,
                                       resolvedStart: start, resolvedEnd: end,
                                       targetCalendarID: calendar.calendarIdentifier)
        XCTAssertEqual(result["allFieldsMatch"] as? Bool, true)
        XCTAssertEqual(result["requestedStart"] as? String, "next week")
    }
}

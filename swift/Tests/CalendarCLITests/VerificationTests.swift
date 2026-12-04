import EventKit
import XCTest
@testable import CalendarCLI

final class VerificationTests: XCTestCase {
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

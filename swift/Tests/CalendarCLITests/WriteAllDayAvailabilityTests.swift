import EventKit
import XCTest
@testable import CalendarCLI

/// All-day and availability on create/update, and what verification reports for them.
/// No access request: unsaved events and argument parsing touch no calendar data and no TCC.
final class WriteAllDayAvailabilityTests: XCTestCase {

    private func unsavedEvent(start: String, minutes: Int = 60, allDay: Bool = false) -> EKEvent {
        let event = EKEvent(eventStore: EKEventStore())
        let startDate = parseDate(start)!
        event.startDate = startDate
        event.endDate = startDate.addingTimeInterval(TimeInterval(minutes * 60))
        event.isAllDay = allDay
        return event
    }

    // MARK: - Flags

    func testUpdateAllDayIsTriState() throws {
        XCTAssertNil(try UpdateEvent.parse(["--id", "EVENT-1"]).allDay)
        XCTAssertEqual(try UpdateEvent.parse(["--id", "EVENT-1", "--all-day"]).allDay, true)
        XCTAssertEqual(try UpdateEvent.parse(["--id", "EVENT-1", "--no-all-day"]).allDay, false)
    }

    func testAvailabilityAcceptsTheReadVocabulary() throws {
        for choice in AvailabilityChoice.allCases {
            XCTAssertEqual(try CreateEvent.parse(["--title", "T", "--start", "today", "--availability", choice.rawValue]).availability, choice)
            XCTAssertEqual(try UpdateEvent.parse(["--id", "EVENT-1", "--availability", choice.rawValue]).availability, choice)
        }
        XCTAssertNil(try CreateEvent.parse(["--title", "T", "--start", "today"]).availability)
        XCTAssertNil(try UpdateEvent.parse(["--id", "EVENT-1"]).availability)
    }

    func testAvailabilityRefusesAnUnknownValue() {
        XCTAssertThrowsError(try CreateEvent.parse(["--title", "T", "--start", "today", "--availability", "notSupported"]))
        XCTAssertThrowsError(try UpdateEvent.parse(["--id", "EVENT-1", "--availability", "maybe"]))
        XCTAssertThrowsError(try parseAvailability("maybe")) { error in
            XCTAssertEqual((error as? CLIError)?.errorDescription,
                           "Invalid availability: maybe (expected busy, free, tentative, or unavailable)")
        }
    }

    func testAvailabilityChoiceNamesMatchWhatReadsEmit() {
        for choice in AvailabilityChoice.allCases {
            XCTAssertEqual(availabilityString(choice.eventKit), choice.rawValue)
        }
    }

    func testBatchInputCarriesAvailability() throws {
        let events = try decodeBatchEvents(#"[{"title":"Focus","start":"2026-03-20 09:00","availability":"free"}]"#)
        XCTAssertEqual(events.first?.availability, "free")
        XCTAssertEqual(try parseAvailability("free"), .free)
    }

    // MARK: - Zero-length events

    func testZeroDurationEndsAtStart() throws {
        XCTAssertEqual(try CreateEvent.parse(["--title", "T", "--start", "today", "--duration", "0"]).duration, 0)
        let dates = try resolveBatchEventDates(
            BatchEventInput(title: "Marker", start: "2026-03-20 09:00", end: nil, duration: 0, calendar: nil,
                            location: nil, notes: nil, url: nil, allDay: nil, alarm: nil,
                            recurrence: nil, attendees: nil))
        XCTAssertEqual(dates.endDate, dates.startDate)
    }

    // MARK: - Verification

    func testTimedVerificationReportsNoAllDayOrAvailabilityFields() {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil, requestedCalendar: nil)
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
        XCTAssertNil(v["allDayMatch"])
        XCTAssertNil(v["availabilityMatch"])
    }

    func testTimedVerificationStillComparesTheInstant() {
        let event = unsavedEvent(start: "2026-03-20 15:30")
        let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil, requestedCalendar: nil)
        XCTAssertEqual(v["startMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAllDayVerificationComparesByDate() {
        let event = unsavedEvent(start: "2026-03-20 08:00", allDay: true)
        let requestedStart = "2026-03-20 14:30"
        let requestedEnd = "2026-03-20 15:30"
        XCTAssertNotEqual(event.startDate, parseDate(requestedStart))
        XCTAssertNotEqual(event.endDate, parseDate(requestedEnd))
        let v = buildVerification(event: event, requestedStart: requestedStart, requestedEnd: requestedEnd,
                                  requestedCalendar: nil, requestedAllDay: true)
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["endMatch"] as? Bool, true)
        XCTAssertEqual(v["allDayMatch"] as? Bool, true)
        XCTAssertEqual(v["requestedAllDay"] as? Bool, true)
        XCTAssertEqual(v["storedAllDay"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
    }

    func testAllDayVerificationStillCatchesAWrongDay() {
        let event = unsavedEvent(start: "2026-03-21 14:30", allDay: true)
        let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil,
                                  requestedCalendar: nil, requestedAllDay: true)
        XCTAssertEqual(v["startMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAllDayMismatchFoldsIntoAllFieldsMatch() {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil,
                                  requestedCalendar: nil, requestedAllDay: true)
        XCTAssertEqual(v["allDayMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAvailabilityVerificationReportsWhatWasStored() {
        // An event with no calendar ignores the availability setter, the same silent drop a
        // calendar that does not support availability produces: verification must show it.
        let event = unsavedEvent(start: "2026-03-20 14:30")
        event.availability = .free
        let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil,
                                  requestedCalendar: nil, requestedAvailability: .free)
        XCTAssertEqual(v["requestedAvailability"] as? String, "free")
        XCTAssertEqual(v["storedAvailability"] as? String, "notSupported")
        XCTAssertEqual(v["availabilityMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testZeroLengthVerificationMatches() {
        let event = unsavedEvent(start: "2026-03-20 17:00", minutes: 0)
        let v = buildVerification(event: event, requestedStart: "2026-03-20 17:00", requestedEnd: "2026-03-20 17:00",
                                  requestedCalendar: nil)
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["endMatch"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
    }

    func testVerificationAcceptsAnISOFormattedStart() {
        for allDay in [false, true] {
            let event = unsavedEvent(start: "2026-03-20 14:30", allDay: allDay)
            let v = buildVerification(event: event, requestedStart: ISO8601DateFormatter().string(from: event.startDate),
                                      requestedEnd: nil, requestedCalendar: nil, requestedAvailability: .busy)
            XCTAssertEqual(v["startMatch"] as? Bool, true, "allDay=\(allDay)")
            XCTAssertEqual(v["endMatch"] as? Bool, true, "allDay=\(allDay)")
            XCTAssertEqual(v["availabilityMatch"] as? Bool, false, "allDay=\(allDay)")
        }
    }

    func testRequestedCalendarMatchesByIdentifierOrTitle() {
        // The resolver accepts a calendar's identifier as well as its title.
        let store = EKEventStore()
        let calendar = EKCalendar(for: .event, eventStore: store)
        calendar.title = "Work"
        let event = EKEvent(eventStore: store)
        event.startDate = parseDate("2026-03-20 14:30")!
        event.endDate = event.startDate.addingTimeInterval(3600)
        event.calendar = calendar
        for requested in [calendar.calendarIdentifier, "work", "Work"] {
            let v = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil,
                                      requestedCalendar: requested)
            XCTAssertEqual(v["calendarMatch"] as? Bool, true, requested)
        }
        let other = buildVerification(event: event, requestedStart: "2026-03-20 14:30", requestedEnd: nil,
                                      requestedCalendar: "Home")
        XCTAssertEqual(other["calendarMatch"] as? Bool, false)
    }

    // MARK: - Update schedule changes

    func testClearingAllDayAppliesBothTimedBounds() throws {
        let event = unsavedEvent(start: "2026-03-20 00:00", allDay: true)
        try applyScheduleChanges(to: event, allDay: false, start: "2026-03-20 09:00", end: "2026-03-20 10:00")
        XCTAssertFalse(event.isAllDay)
        XCTAssertEqual(event.startDate, parseDate("2026-03-20 09:00"))
        XCTAssertEqual(event.endDate, parseDate("2026-03-20 10:00"))
    }

    func testSettingAllDayAppliesTheRequestedStartDay() throws {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        try applyScheduleChanges(to: event, allDay: true, start: "2026-03-22", end: nil)
        XCTAssertTrue(event.isAllDay)
        XCTAssertTrue(Calendar.current.isDate(event.startDate, inSameDayAs: parseDate("2026-03-22")!))
    }

    func testClearingAllDayAloneKeepsTheExistingRange() throws {
        let event = unsavedEvent(start: "2026-03-20 14:30", allDay: true)
        let (start, end) = (event.startDate, event.endDate)
        try applyScheduleChanges(to: event, allDay: false, start: nil, end: nil)
        XCTAssertFalse(event.isAllDay)
        XCTAssertEqual(event.startDate, start)
        XCTAssertEqual(event.endDate, end)
    }

    func testScheduleChangesRefuseAnInvalidDate() {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        XCTAssertThrowsError(try applyScheduleChanges(to: event, allDay: nil, start: "not a date", end: nil))
    }

    func testDatesMatchByDayOnlyForAllDay() {
        let morning = parseDate("2026-03-20 08:00")!
        let evening = parseDate("2026-03-20 20:00")!
        XCTAssertTrue(datesMatch(stored: morning, requested: evening, allDay: true))
        XCTAssertFalse(datesMatch(stored: morning, requested: evening, allDay: false))
        XCTAssertTrue(datesMatch(stored: morning, requested: morning, allDay: false))
    }
}

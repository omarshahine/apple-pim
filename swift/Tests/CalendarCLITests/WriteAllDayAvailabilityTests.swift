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

    /// Verification against the dates a write would resolve: the parsed request, or the event's own end.
    private func verify(_ event: EKEvent, start: String, end: String? = nil, allDay: Bool? = nil,
                        availability: AvailabilityChoice? = nil) -> [String: Any] {
        buildVerification(event: event, requestedStart: start, requestedEnd: end, requestedCalendar: nil,
                          resolvedStart: parseDate(start)!, resolvedEnd: end.flatMap(parseDate) ?? event.endDate,
                          requestedAllDay: allDay, requestedAvailability: availability)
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
        let v = verify(event, start: "2026-03-20 14:30")
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
        XCTAssertNil(v["allDayMatch"])
        XCTAssertNil(v["availabilityMatch"])
    }

    func testTimedVerificationStillComparesTheInstant() {
        let event = unsavedEvent(start: "2026-03-20 15:30")
        let v = verify(event, start: "2026-03-20 14:30")
        XCTAssertEqual(v["startMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAllDayVerificationComparesByDate() {
        let event = unsavedEvent(start: "2026-03-20 08:00", allDay: true)
        let requestedStart = "2026-03-20 14:30"
        let requestedEnd = "2026-03-20 15:30"
        XCTAssertNotEqual(event.startDate, parseDate(requestedStart))
        XCTAssertNotEqual(event.endDate, parseDate(requestedEnd))
        let v = verify(event, start: requestedStart, end: requestedEnd, allDay: true)
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["endMatch"] as? Bool, true)
        XCTAssertEqual(v["allDayMatch"] as? Bool, true)
        XCTAssertEqual(v["requestedAllDay"] as? Bool, true)
        XCTAssertEqual(v["storedAllDay"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
    }

    func testAllDayVerificationStillCatchesAWrongDay() {
        let event = unsavedEvent(start: "2026-03-21 14:30", allDay: true)
        let v = verify(event, start: "2026-03-20 14:30", allDay: true)
        XCTAssertEqual(v["startMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAllDayMismatchFoldsIntoAllFieldsMatch() {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let v = verify(event, start: "2026-03-20 14:30", allDay: true)
        XCTAssertEqual(v["allDayMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testAvailabilityVerificationReportsWhatWasStored() {
        // An event with no calendar ignores the availability setter, the same silent drop a
        // calendar that does not support availability produces: verification must show it.
        let event = unsavedEvent(start: "2026-03-20 14:30")
        event.availability = .free
        let v = verify(event, start: "2026-03-20 14:30", availability: .free)
        XCTAssertEqual(v["requestedAvailability"] as? String, "free")
        XCTAssertEqual(v["storedAvailability"] as? String, "notSupported")
        XCTAssertEqual(v["availabilityMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testVerificationCatchesAnEndOnAnotherDay() {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let v = verify(event, start: "2026-03-20 14:30", end: "2026-03-21 15:30")
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["endMatch"] as? Bool, false)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, false)
    }

    func testZeroLengthVerificationMatches() {
        let event = unsavedEvent(start: "2026-03-20 17:00", minutes: 0)
        let v = verify(event, start: "2026-03-20 17:00", end: "2026-03-20 17:00")
        XCTAssertEqual(v["startMatch"] as? Bool, true)
        XCTAssertEqual(v["endMatch"] as? Bool, true)
        XCTAssertEqual(v["allFieldsMatch"] as? Bool, true)
    }

    // MARK: - Post-commit readback receipts (synthetic, no calendar writes)

    func testCommittedReadbackUsesSavedIdAndReportsStoredAvailability() {
        let staged: [String: Any] = ["id": "committed-event", "availability": "free"]
        let receipt = committedWriteReceipt(staged: staged) { id in
            XCTAssertEqual(id, "committed-event")
            return (["id": id, "availability": "notSupported"], ["requestedAvailability": "free", "storedAvailability": "notSupported", "availabilityMatch": false, "allFieldsMatch": false])
        }
        XCTAssertEqual(receipt.event["id"] as? String, "committed-event")
        XCTAssertEqual(receipt.event["availability"] as? String, "notSupported")
        XCTAssertEqual(receipt.verification["status"] as? String, "verified")
        XCTAssertEqual(receipt.verification["availabilityMatch"] as? Bool, false)
        XCTAssertEqual(receipt.verification["allFieldsMatch"] as? Bool, false)
    }

    func testMissingCommittedReadbackPreservesReceiptAndDoesNotInviteRetry() {
        let staged: [String: Any] = ["id": "committed-event", "availability": "free"]
        let receipt = committedWriteReceipt(staged: staged) { _ in nil }
        XCTAssertEqual(receipt.event["id"] as? String, "committed-event")
        XCTAssertEqual(receipt.verification["status"] as? String, "unverified")
        XCTAssertEqual(receipt.verification["allFieldsMatch"] as? Bool, false)
        XCTAssertNil(receipt.verification["storedAvailability"])
        XCTAssertTrue((receipt.verification["message"] as? String)?.contains("Do not repeat") ?? false)
    }

    func testWrongIdReadbackIsUnverified() {
        let receipt = committedWriteReceipt(staged: ["id": "expected"]) { _ in
            (["id": "wrong"], ["allFieldsMatch": true])
        }
        XCTAssertEqual(receipt.event["id"] as? String, "expected")
        XCTAssertEqual(receipt.verification["status"] as? String, "unverified")
        XCTAssertEqual(receipt.verification["allFieldsMatch"] as? Bool, false)
    }

    func testSameSeriesIdCannotVerifyDifferentOrUnknownOccurrence() {
        let first = parseDate("2026-03-20 09:00")!
        let second = parseDate("2026-03-27 09:00")!
        XCTAssertFalse(matchesOccurrenceDate(isRecurring: true, expected: second, actual: first))
        XCTAssertFalse(matchesOccurrenceDate(isRecurring: true, expected: nil, actual: second))
        XCTAssertTrue(matchesOccurrenceDate(isRecurring: true, expected: second, actual: second))
        XCTAssertTrue(matchesOccurrenceDate(isRecurring: false, expected: nil, actual: nil))
    }

    func testUnavailableReadbackPreservesRequestedValuesAndBatchIndex() {
        let start = "2026-03-20 14:30"
        let event = unsavedEvent(start: start)
        let receipt = verifyCommittedWrite(event: event, lookup: { _ in nil }, requestedStart: start,
            requestedEnd: nil, requestedCalendar: "Fixture", resolvedStart: event.startDate,
            resolvedEnd: event.endDate, requestedAllDay: false, requestedAvailability: .free)
        let row = batchCommittedRow(index: 2, receipt: receipt)
        let verification = row["verification"] as? [String: Any]
        XCTAssertEqual(row["index"] as? Int, 2)
        XCTAssertEqual(verification?["status"] as? String, "unverified")
        XCTAssertEqual(verification?["requestedAvailability"] as? String, "free")
        XCTAssertEqual(verification?["requestedAllDay"] as? Bool, false)
        XCTAssertEqual(verification?["requestedCalendar"] as? String, "Fixture")
        XCTAssertEqual(verification?["requestedStart"] as? String, start)
        XCTAssertNil(verification?["storedAvailability"])
    }

    // MARK: - Update schedule changes

    func testClearingAllDayAppliesBothTimedBounds() throws {
        let event = unsavedEvent(start: "2026-03-20 00:00", allDay: true)
        try applyScheduleChanges(to: event, allDay: false, start: "2026-03-20 09:00", end: "2026-03-20 10:00")
        XCTAssertFalse(event.isAllDay)
        XCTAssertEqual(event.startDate, parseDate("2026-03-20 09:00"))
        XCTAssertEqual(event.endDate, parseDate("2026-03-20 10:00"))
    }

    func testSettingAllDayMovesBothBoundsToTheRequestedDay() throws {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let day = parseDate("2026-03-22")!
        let expected = try applyScheduleChanges(to: event, allDay: true, start: "2026-03-22", end: "2026-03-22")
        XCTAssertTrue(event.isAllDay)
        XCTAssertTrue(Calendar.current.isDate(event.startDate, inSameDayAs: day))
        XCTAssertTrue(Calendar.current.isDate(event.endDate, inSameDayAs: day))
        XCTAssertGreaterThanOrEqual(event.endDate, event.startDate)
        XCTAssertEqual(expected.start, day)
        XCTAssertEqual(expected.end, day)
    }

    func testScheduleChangesReportTheEventBoundForAnOmittedOne() throws {
        let event = unsavedEvent(start: "2026-03-20 14:30")
        let end = event.endDate
        let expected = try applyScheduleChanges(to: event, allDay: nil, start: "2026-03-20 15:00", end: nil)
        XCTAssertEqual(expected.start, parseDate("2026-03-20 15:00"))
        XCTAssertEqual(expected.end, end)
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
}

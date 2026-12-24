import ArgumentParser
import EventKit
import Foundation
import PIMConfig

@main
struct CalendarCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "calendar-cli",
        abstract: "Manage macOS Calendar events using EventKit",
        subcommands: [
            AuthStatus.self,
            ListCalendars.self,
            ListEvents.self,
            GetEvent.self,
            SearchEvents.self,
            CreateEvent.self,
            UpdateEvent.self,
            DeleteEvent.self,
            BatchCreateEvent.self,
            ConfigCommand.self,
        ]
    )
}

// MARK: - Auth Status (no prompts)

struct AuthStatus: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "auth-status",
        abstract: "Check calendar authorization status without triggering prompts"
    )

    func run() throws {
        let status: String
        if #available(macOS 14.0, *) {
            switch EKEventStore.authorizationStatus(for: .event) {
            case .fullAccess: status = "authorized"
            case .writeOnly: status = "writeOnly"
            case .denied: status = "denied"
            case .restricted: status = "restricted"
            case .notDetermined: status = "notDetermined"
            @unknown default: status = "unknown"
            }
        } else {
            switch EKEventStore.authorizationStatus(for: .event) {
            case .authorized: status = "authorized"
            case .denied: status = "denied"
            case .restricted: status = "restricted"
            case .notDetermined: status = "notDetermined"
            default: status = "unknown"
            }
        }
        let result = authStatusPayload(authorization: status)
        let data = try JSONSerialization.data(withJSONObject: result)
        print(String(data: data, encoding: .utf8)!)
    }
}

/// `authorization` is Calendar (EventKit) access. `calendarStore.readable` says whether this
/// process can read the local Calendar store that supplies subscribed events' availability; it
/// is probed by opening it, independent of `authorization`, and reflects Full Disk Access.
func authStatusPayload(authorization: String,
                       storePath: URL = CalendarStore.defaultPath()) -> [String: Any] {
    let calendarStore = (try? CalendarStore(path: storePath))?.authStatusInfo() ?? ["readable": false]
    return ["authorization": authorization, "calendarStore": calendarStore]
}

// MARK: - Shared Utilities

let eventStore = EKEventStore()

func requestCalendarAccess() async throws {
    if #available(macOS 14.0, *) {
        let granted = try await eventStore.requestFullAccessToEvents()
        guard granted else {
            throw CLIError.accessDenied("Calendar access denied. Grant access in System Settings > Privacy & Security > Calendars")
        }
    } else {
        let granted = try await eventStore.requestAccess(to: .event)
        guard granted else {
            throw CLIError.accessDenied("Calendar access denied. Grant access in System Settings > Privacy & Security > Calendars")
        }
    }
}

enum CLIError: Error, LocalizedError {
    case accessDenied(String)
    case notFound(String)
    case invalidInput(String)

    var errorDescription: String? {
        switch self {
        case .accessDenied(let msg): return msg
        case .notFound(let msg): return msg
        case .invalidInput(let msg): return msg
        }
    }
}

func outputJSON(_ value: Any) {
    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys]),
       let string = String(data: data, encoding: .utf8) {
        print(string)
    }
}

// MARK: - Date Output Formatting

private let posixLocale = Locale(identifier: "en_US_POSIX")

/// Format a date using the preset from APPLE_PIM_DATE_FORMAT (or an explicit override).
/// Presets: utc (default), local, day-utc, day-local. Unknown values fall back to utc.
func formatDate(_ date: Date, preset: String? = nil) -> String {
    let preset = (preset ?? ProcessInfo.processInfo.environment["APPLE_PIM_DATE_FORMAT"] ?? "utc").lowercased()
    let useLocal = preset == "local" || preset == "day-local"
    let useDay = preset == "day-utc" || preset == "day-local"

    let iso: String
    if useLocal {
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd'T'HH:mm:ssxxxxx"
        fmt.locale = posixLocale
        iso = fmt.string(from: date)
    } else {
        iso = ISO8601DateFormatter().string(from: date)
    }

    if useDay {
        let dayFmt = DateFormatter()
        dayFmt.dateFormat = "EEEE"
        dayFmt.locale = posixLocale
        dayFmt.timeZone = useLocal ? TimeZone.current : TimeZone(identifier: "UTC")!
        return "\(dayFmt.string(from: date)), \(iso)"
    }

    return iso
}

// MARK: - Date-Only Detection

private let dateOnlyISO = try! NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2}$"#)
private let dateOnlyUS  = try! NSRegularExpression(pattern: #"^\d{2}/\d{2}/\d{4}$"#)

/// Returns true if the string represents a date without an explicit time component.
/// Used to decide whether an end-date should be pushed to end-of-day (23:59:59).
func isDateOnly(_ string: String) -> Bool {
    let trimmed = string.trimmingCharacters(in: .whitespaces)
    let lowercased = trimmed.lowercased()
    if ["today", "tomorrow", "yesterday"].contains(lowercased) { return true }
    let range = NSRange(trimmed.startIndex..., in: trimmed)
    return dateOnlyISO.firstMatch(in: trimmed, range: range) != nil
        || dateOnlyUS.firstMatch(in: trimmed, range: range) != nil
}

/// Adjusts a date to end-of-day (23:59:59) when the original string had no time component.
/// This ensures `--from today --to today` spans the full day instead of a zero-width range.
func adjustToEndOfDay(_ date: Date, originalString: String) -> Date {
    guard isDateOnly(originalString) else { return date }
    var components = Calendar.current.dateComponents([.year, .month, .day], from: date)
    components.hour = 23
    components.minute = 59
    components.second = 59
    return Calendar.current.date(from: components) ?? date
}

func parseDate(_ string: String) -> Date? {
    // Handle relative dates first
    let lowercased = string.lowercased()
    let calendar = Calendar.current
    let now = Date()

    if lowercased == "today" {
        return calendar.startOfDay(for: now)
    } else if lowercased == "tomorrow" {
        return calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now))
    } else if lowercased == "yesterday" {
        return calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now))
    } else if lowercased.hasPrefix("next ") {
        let component = String(lowercased.dropFirst(5))
        switch component {
        case "week":
            return calendar.date(byAdding: .weekOfYear, value: 1, to: now)
        case "month":
            return calendar.date(byAdding: .month, value: 1, to: now)
        default:
            break
        }
    }

    // Try ISO 8601 first (handles offsets like -07:00, Z, and fractional seconds)
    let isoFormatter = ISO8601DateFormatter()
    isoFormatter.formatOptions = [.withInternetDateTime]
    if let date = isoFormatter.date(from: string) {
        return date
    }
    // Also try with fractional seconds
    isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = isoFormatter.date(from: string) {
        return date
    }

    // DateFormatter patterns for non-ISO formats
    let formats = [
        "yyyy-MM-dd'T'HH:mm:ss",
        "yyyy-MM-dd HH:mm",
        "yyyy-MM-dd h:mm a",
        "yyyy-MM-dd",
        "MM/dd/yyyy HH:mm",
        "MM/dd/yyyy",
    ]
    for format in formats {
        let formatter = DateFormatter()
        formatter.dateFormat = format
        formatter.locale = Locale(identifier: "en_US_POSIX")
        if let date = formatter.date(from: string) {
            return date
        }
    }

    // Try natural language
    let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)
    if let match = detector?.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
       let date = match.date {
        return date
    }

    return nil
}

func calendarToDict(_ calendar: EKCalendar) -> [String: Any] {
    return [
        "id": calendar.calendarIdentifier,
        "title": calendar.title,
        "type": calendarTypeString(calendar.type),
        "color": calendar.cgColor?.components?.map { Int($0 * 255) } ?? [],
        "allowsModifications": calendar.allowsContentModifications,
        "source": calendar.source?.title ?? "Unknown"
    ]
}

func calendarTypeString(_ type: EKCalendarType) -> String {
    switch type {
    case .local: return "local"
    case .calDAV: return "caldav"
    case .exchange: return "exchange"
    case .subscription: return "subscription"
    case .birthday: return "birthday"
    @unknown default: return "unknown"
    }
}

private let localDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd h:mm a"
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = .current
    return f
}()

/// `availability` is EventKit's value unless the caller resolved one for an event EventKit
/// cannot answer (see `AvailabilityResolver`).
func eventToDict(_ event: EKEvent, availability: String? = nil) -> [String: Any] {
    var dict: [String: Any] = [
        "id": event.eventIdentifier ?? "",
        "title": event.title ?? "",
        "startDate": formatDate(event.startDate),
        "endDate": formatDate(event.endDate),
        "localStart": localDateFormatter.string(from: event.startDate),
        "localEnd": localDateFormatter.string(from: event.endDate),
        "isAllDay": event.isAllDay,
        "calendar": event.calendar?.title ?? "",
        "calendarId": event.calendar?.calendarIdentifier ?? "",
        "availability": availability ?? availabilityString(event.availability)
    ]

    if let location = event.location, !location.isEmpty {
        dict["location"] = location
    }
    if let notes = event.notes, !notes.isEmpty {
        dict["notes"] = notes
    }
    if let url = event.url {
        dict["url"] = url.absoluteString
    }
    if event.hasRecurrenceRules, let rules = event.recurrenceRules {
        dict["recurrence"] = rules.map { ruleToDict($0) }
    }
    if event.hasAlarms, let alarms = event.alarms {
        dict["alarms"] = alarms.map { alarmToDict($0) }
    }
    if event.hasAttendees, let attendees = event.attendees {
        dict["attendees"] = attendees.map { attendeeToDict($0) }
    }

    return dict
}

func ruleToDict(_ rule: EKRecurrenceRule) -> [String: Any] {
    var dict: [String: Any] = [
        "frequency": frequencyString(rule.frequency),
        "interval": rule.interval
    ]
    if let end = rule.recurrenceEnd {
        if let endDate = end.endDate {
            dict["endDate"] = formatDate(endDate)
        } else {
            dict["occurrenceCount"] = end.occurrenceCount
        }
    }
    if let days = rule.daysOfTheWeek, !days.isEmpty {
        dict["daysOfTheWeek"] = days.map { weekdayString($0.dayOfTheWeek) }
    }
    if let days = rule.daysOfTheMonth, !days.isEmpty {
        dict["daysOfTheMonth"] = days.map { $0.intValue }
    }
    return dict
}

func frequencyString(_ freq: EKRecurrenceFrequency) -> String {
    switch freq {
    case .daily: return "daily"
    case .weekly: return "weekly"
    case .monthly: return "monthly"
    case .yearly: return "yearly"
    @unknown default: return "unknown"
    }
}

func alarmToDict(_ alarm: EKAlarm) -> [String: Any] {
    return [
        "relativeOffset": alarm.relativeOffset
    ]
}

func attendeeToDict(_ attendee: EKParticipant) -> [String: Any] {
    return [
        "name": attendee.name ?? "",
        "email": attendee.url.absoluteString.replacingOccurrences(of: "mailto:", with: ""),
        "status": participantStatusString(attendee.participantStatus),
        "role": participantRoleString(attendee.participantRole)
    ]
}

/// A future EventKit value reads as notSupported: the vocabulary stays closed.
func availabilityString(_ availability: EKEventAvailability) -> String {
    switch availability {
    case .notSupported: return "notSupported"
    case .busy: return "busy"
    case .free: return "free"
    case .tentative: return "tentative"
    case .unavailable: return "unavailable"
    @unknown default: return "notSupported"
    }
}

/// The availability values a write accepts: the read vocabulary minus notSupported.
enum AvailabilityChoice: String, CaseIterable, ExpressibleByArgument {
    case busy
    case free
    case tentative
    case unavailable

    var eventKit: EKEventAvailability {
        switch self {
        case .busy: return .busy
        case .free: return .free
        case .tentative: return .tentative
        case .unavailable: return .unavailable
        }
    }
}

func parseAvailability(_ value: String) throws -> AvailabilityChoice {
    guard let choice = AvailabilityChoice(rawValue: value) else {
        throw CLIError.invalidInput("Invalid availability: \(value) (expected busy, free, tentative, or unavailable)")
    }
    return choice
}

func participantStatusString(_ status: EKParticipantStatus) -> String {
    switch status {
    case .unknown: return "unknown"
    case .pending: return "pending"
    case .accepted: return "accepted"
    case .declined: return "declined"
    case .tentative: return "tentative"
    case .delegated: return "delegated"
    case .completed: return "completed"
    case .inProcess: return "inProcess"
    @unknown default: return "unknown"
    }
}

func participantRoleString(_ role: EKParticipantRole) -> String {
    switch role {
    case .unknown: return "unknown"
    case .required: return "required"
    case .optional: return "optional"
    case .chair: return "chair"
    case .nonParticipant: return "nonParticipant"
    @unknown default: return "unknown"
    }
}

// MARK: - Write Verification

/// Build a verification dict comparing requested inputs against stored event values.
/// Gives calling agents an immediate signal if date parsing produced wrong times.
func buildVerification(event: EKEvent, requestedStart: String, requestedEnd: String?, requestedCalendar: String?, resolvedStart: Date, resolvedEnd: Date, targetCalendarID: String? = nil, requestedAllDay: Bool? = nil, requestedAvailability: AvailabilityChoice? = nil) -> [String: Any] {
    let storedStart = formatDate(event.startDate)
    let storedEnd = formatDate(event.endDate)

    var calendar = Calendar.current
    if let zone = event.timeZone { calendar.timeZone = zone }
    let startMatch: Bool
    let endMatch: Bool
    if event.isAllDay {
        // EventKit reports the final all-day date at its last second. Compare
        // calendar-day boundaries rather than the timed one-hour default.
        startMatch = calendar.startOfDay(for: event.startDate) == calendar.startOfDay(for: resolvedStart)
        endMatch = calendar.startOfDay(for: event.endDate) == calendar.startOfDay(for: resolvedEnd)
    } else {
        startMatch = abs(event.startDate.timeIntervalSince(resolvedStart)) < 1.0
        endMatch = abs(event.endDate.timeIntervalSince(resolvedEnd)) < 1.0
    }

    let calendarMatch: Bool
    if let targetCalendarID {
        calendarMatch = event.calendar?.calendarIdentifier == targetCalendarID
    } else {
        calendarMatch = true
    }

    let allDayMatch = requestedAllDay.map { $0 == event.isAllDay } ?? true
    let storedAvailability = availabilityString(event.availability)
    let availabilityMatch = requestedAvailability.map { $0.rawValue == storedAvailability } ?? true

    var dict: [String: Any] = [
        "requestedStart": requestedStart,
        "storedStart": storedStart,
        "startMatch": startMatch,
        "storedEnd": storedEnd,
        "endMatch": endMatch,
        "allFieldsMatch": startMatch && endMatch && calendarMatch && allDayMatch && availabilityMatch
    ]

    // Only include optional fields when they were explicitly requested
    if let reqEnd = requestedEnd {
        dict["requestedEnd"] = reqEnd
    }
    if let reqCal = requestedCalendar {
        dict["requestedCalendar"] = reqCal
        dict["storedCalendar"] = event.calendar?.title ?? ""
        dict["calendarMatch"] = calendarMatch
    }
    if let reqAllDay = requestedAllDay {
        dict["requestedAllDay"] = reqAllDay
        dict["storedAllDay"] = event.isAllDay
        dict["allDayMatch"] = allDayMatch
    }
    if let reqAvailability = requestedAvailability {
        dict["requestedAvailability"] = reqAvailability.rawValue
        dict["storedAvailability"] = storedAvailability
        dict["availabilityMatch"] = availabilityMatch
    }

    return dict
}

/// A write has already committed. A missing or mismatched ID is a readback
/// problem, not a failed create: preserve the receipt and do not invite a retry.
func committedWriteReceipt(staged: [String: Any], readback: (String) -> (event: [String: Any], verification: [String: Any])?) -> (event: [String: Any], verification: [String: Any]) {
    if let id = staged["id"] as? String, !id.isEmpty,
       let stored = readback(id), stored.event["id"] as? String == id {
        var verification = stored.verification
        verification["status"] = "verified"
        return (stored.event, verification)
    }
    return (staged, [
        "status": "unverified",
        "allFieldsMatch": false,
        "message": "Write committed, but event readback is unavailable. Do not repeat the write; inspect the saved event first."
    ])
}

/// EventKit's series identifier can identify more than one occurrence. A
/// same-ID readback alone cannot prove we found the edited occurrence.
func matchesOccurrenceDate(isRecurring: Bool, expected: Date?, actual: Date?) -> Bool {
    guard isRecurring else { return true }
    guard let expected, let actual else { return false }
    return abs(expected.timeIntervalSince(actual)) < 1.0
}

func matchesCommittedOccurrence(event: EKEvent, stored: EKEvent) -> Bool {
    matchesOccurrenceDate(isRecurring: event.hasRecurrenceRules || event.isDetached || stored.hasRecurrenceRules || stored.isDetached,
                          expected: event.occurrenceDate, actual: stored.occurrenceDate)
}

/// Use a fresh store after commit, not the modified EventKit object. In
/// particular, availability may be ignored or normalized by the calendar.
func verifyCommittedWrite(event: EKEvent, lookup: (String) -> EKEvent?, requestedStart: String, requestedEnd: String?, requestedCalendar: String?, resolvedStart: Date, resolvedEnd: Date, targetCalendarID: String? = nil, requestedAllDay: Bool? = nil, requestedAvailability: AvailabilityChoice? = nil) -> (event: [String: Any], verification: [String: Any]) {
    let receipt = committedWriteReceipt(staged: eventToDict(event)) { id in
        guard let stored = lookup(id), matchesCommittedOccurrence(event: event, stored: stored) else { return nil }
        return (eventToDict(stored), buildVerification(event: stored, requestedStart: requestedStart, requestedEnd: requestedEnd,
            requestedCalendar: requestedCalendar, resolvedStart: resolvedStart, resolvedEnd: resolvedEnd,
            targetCalendarID: targetCalendarID, requestedAllDay: requestedAllDay, requestedAvailability: requestedAvailability))
    }
    // Preserve the original request even when the stored values cannot be read.
    if receipt.verification["status"] as? String == "unverified" {
        var verification = receipt.verification
        verification["requestedStart"] = requestedStart
        if let requestedEnd { verification["requestedEnd"] = requestedEnd }
        if let requestedCalendar { verification["requestedCalendar"] = requestedCalendar }
        if let requestedAllDay { verification["requestedAllDay"] = requestedAllDay }
        if let requestedAvailability { verification["requestedAvailability"] = requestedAvailability.rawValue }
        return (receipt.event, verification)
    }
    return receipt
}

func batchCommittedRow(index: Int, receipt: (event: [String: Any], verification: [String: Any])) -> [String: Any] {
    var row = receipt.event
    row["index"] = index
    row["verification"] = receipt.verification
    return row
}

// MARK: - Attendee Write Support (Private API)

struct AttendeeJSON: Codable {
    let email: String
    let name: String?
    let role: String?
}

func addAttendeesToEvent(_ event: EKEvent, json: String) throws {
    guard let data = json.data(using: .utf8) else {
        throw CLIError.invalidInput("Invalid attendees JSON encoding")
    }
    let attendeeInputs = try JSONDecoder().decode([AttendeeJSON].self, from: data)
    try setAttendeesOnEvent(event, attendees: attendeeInputs)
}

func addAttendeesToEvent(_ event: EKEvent, attendees attendeeInputs: [AttendeeJSON]) throws {
    try setAttendeesOnEvent(event, attendees: attendeeInputs)
}

/// Safely set a value via KVC, checking that the setter exists first.
/// Returns true if the setter was found and called, false otherwise.
/// This avoids uncatchable NSException crashes from setValue:forUndefinedKey:.
@discardableResult
private func safeSetValue(_ object: NSObject, _ value: Any?, forKey key: String) -> Bool {
    let setter = NSSelectorFromString("set\(key.prefix(1).uppercased())\(key.dropFirst()):")
    guard object.responds(to: setter) else { return false }
    object.setValue(value, forKey: key)
    return true
}

private func setAttendeesOnEvent(_ event: EKEvent, attendees attendeeInputs: [AttendeeJSON]) throws {
    guard let ekAttendeeClass = NSClassFromString("EKAttendee") as? NSObject.Type else {
        throw CLIError.invalidInput(
            "EKAttendee class not available on this macOS version. " +
            "Attendee write support requires the private EKAttendee class."
        )
    }

    // Verify required KVC keys are available on this macOS version
    let probe = ekAttendeeClass.init()
    guard probe.responds(to: NSSelectorFromString("setEmailAddress:")) else {
        throw CLIError.invalidInput(
            "EKAttendee on this macOS version does not support setEmailAddress:. " +
            "Attendee write support is not available."
        )
    }

    var attendeeObjects: [NSObject] = []

    for input in attendeeInputs {
        let attendee = ekAttendeeClass.init()

        // UUID is required — EventKit's _addNewAttendeesToRecentsIfNeeded
        // uses it as a dictionary key and crashes with nil if missing.
        // Fail loudly if UUID can't be set rather than risking a later NSException.
        guard safeSetValue(attendee, UUID().uuidString, forKey: "UUID") else {
            throw CLIError.invalidInput(
                "EKAttendee on this macOS version does not support setUUID:. " +
                "Cannot safely create attendees without UUID support."
            )
        }
        safeSetValue(attendee, input.email, forKey: "emailAddress")

        if let name = input.name, !name.isEmpty {
            let parts = name.split(separator: " ", maxSplits: 1)
            if let first = parts.first {
                safeSetValue(attendee, String(first), forKey: "firstName")
            }
            if parts.count > 1 {
                safeSetValue(attendee, String(parts[1]), forKey: "lastName")
            }
        }

        let role: Int
        switch input.role?.lowercased() {
        case "optional":
            role = EKParticipantRole.optional.rawValue
        case "chair":
            role = EKParticipantRole.chair.rawValue
        case "nonparticipant":
            role = EKParticipantRole.nonParticipant.rawValue
        default:
            role = EKParticipantRole.required.rawValue
        }
        safeSetValue(attendee, role, forKey: "participantRole")

        attendeeObjects.append(attendee)
    }

    // Set attendees on the event via KVC (replaces any existing attendees).
    // Guard against NSException if EKEvent doesn't expose this key.
    guard event.responds(to: NSSelectorFromString("setAttendees:")) else {
        throw CLIError.invalidInput(
            "EKEvent on this macOS version does not support setAttendees:. " +
            "Attendee write support is not available."
        )
    }
    event.setValue(attendeeObjects, forKey: "attendees")
}

// MARK: - Config Helpers

func checkCalendarsEnabled(config: PIMConfiguration) throws {
    guard config.calendars.enabled else {
        throw CLIError.accessDenied("Calendar access is disabled by PIM configuration")
    }
}

/// Get only the calendars allowed by the current PIM config.
func allowedCalendars(config: PIMConfiguration) -> [EKCalendar] {
    let all = eventStore.calendars(for: .event)
    return ItemFilter.filter(items: all, config: config.calendars, name: { $0.title }, id: { $0.calendarIdentifier })
}

/// Validate that an event's calendar is accessible under the current config.
/// Throws CLIError.accessDenied if blocked.
func validateEventAccess(_ event: EKEvent, config: PIMConfiguration) throws {
    guard let cal = event.calendar else { return }
    guard ItemFilter.isAllowed(name: cal.title, id: cal.calendarIdentifier, config: config.calendars) else {
        throw CLIError.accessDenied("Calendar '\(cal.title)' is not in your allowed list. Run /apple-pim:configure to update access.")
    }
}

/// Find a calendar by name or ID, validating it's in the allowed list.
func findAllowedCalendar(nameOrId: String, config: PIMConfiguration) throws -> EKCalendar {
    let allCalendars = eventStore.calendars(for: .event)
    guard let cal = allCalendars.first(where: {
        $0.calendarIdentifier == nameOrId || $0.title.lowercased() == nameOrId.lowercased()
    }) else {
        throw CLIError.notFound("Calendar not found: \(nameOrId)")
    }
    guard ItemFilter.isAllowed(name: cal.title, id: cal.calendarIdentifier, config: config.calendars) else {
        throw CLIError.accessDenied("Calendar '\(cal.title)' is not in your allowed list. Run /apple-pim:configure to update access.")
    }
    return cal
}

/// Resolve the target calendar for a create operation: explicit name > config default > system default.
func resolveTargetCalendar(explicit: String?, config: PIMConfiguration) throws -> EKCalendar {
    if let name = explicit {
        return try findAllowedCalendar(nameOrId: name, config: config)
    }
    if let defaultName = config.defaultCalendar {
        return try findAllowedCalendar(nameOrId: defaultName, config: config)
    }
    guard let systemDefault = eventStore.defaultCalendarForNewEvents else {
        throw CLIError.notFound("No default calendar available")
    }
    return systemDefault
}

// MARK: - Recurrence Helpers

struct RecurrenceJSON: Codable {
    let frequency: String?
    let interval: Int?
    let endDate: String?
    let occurrenceCount: Int?
    let daysOfTheWeek: [String]?
    let daysOfTheMonth: [Int]?
}

func weekdayString(_ weekday: EKWeekday) -> String {
    switch weekday {
    case .sunday: return "sunday"
    case .monday: return "monday"
    case .tuesday: return "tuesday"
    case .wednesday: return "wednesday"
    case .thursday: return "thursday"
    case .friday: return "friday"
    case .saturday: return "saturday"
    @unknown default: return "unknown"
    }
}

func dayStringToEKDay(_ day: String) -> EKRecurrenceDayOfWeek? {
    switch day.lowercased() {
    case "sunday", "sun": return EKRecurrenceDayOfWeek(.sunday)
    case "monday", "mon": return EKRecurrenceDayOfWeek(.monday)
    case "tuesday", "tue": return EKRecurrenceDayOfWeek(.tuesday)
    case "wednesday", "wed": return EKRecurrenceDayOfWeek(.wednesday)
    case "thursday", "thu": return EKRecurrenceDayOfWeek(.thursday)
    case "friday", "fri": return EKRecurrenceDayOfWeek(.friday)
    case "saturday", "sat": return EKRecurrenceDayOfWeek(.saturday)
    default: return nil
    }
}

func parseRecurrenceRule(_ json: String) throws -> EKRecurrenceRule? {
    guard let data = json.data(using: .utf8),
          let recurrence = try? JSONDecoder().decode(RecurrenceJSON.self, from: data) else {
        return nil
    }

    // A nil or "none" frequency means remove recurrence — return nil
    guard let freqStr = recurrence.frequency?.lowercased(), freqStr != "none" else {
        return nil
    }

    // Parse frequency
    let frequency: EKRecurrenceFrequency
    switch freqStr {
    case "daily": frequency = .daily
    case "weekly": frequency = .weekly
    case "monthly": frequency = .monthly
    case "yearly": frequency = .yearly
    default: return nil
    }

    // Parse interval (default: 1)
    let interval = recurrence.interval ?? 1

    // Parse end condition
    var recurrenceEnd: EKRecurrenceEnd? = nil
    if let endDateStr = recurrence.endDate {
        guard let endDate = parseDate(endDateStr) else {
            throw CLIError.invalidInput("Invalid recurrence end date: \(endDateStr)")
        }
        recurrenceEnd = EKRecurrenceEnd(end: endDate)
    } else if let count = recurrence.occurrenceCount {
        recurrenceEnd = EKRecurrenceEnd(occurrenceCount: count)
    }

    // Parse days of the week
    var daysOfTheWeek: [EKRecurrenceDayOfWeek]? = nil
    if let days = recurrence.daysOfTheWeek {
        daysOfTheWeek = days.compactMap { dayStringToEKDay($0) }
        if daysOfTheWeek?.isEmpty == true {
            daysOfTheWeek = nil
        }
    }

    // Parse days of the month
    var daysOfTheMonth: [NSNumber]? = nil
    if let days = recurrence.daysOfTheMonth {
        daysOfTheMonth = days.map { NSNumber(value: $0) }
        if daysOfTheMonth?.isEmpty == true {
            daysOfTheMonth = nil
        }
    }

    return EKRecurrenceRule(
        recurrenceWith: frequency,
        interval: interval,
        daysOfTheWeek: daysOfTheWeek,
        daysOfTheMonth: daysOfTheMonth,
        monthsOfTheYear: nil,
        weeksOfTheYear: nil,
        daysOfTheYear: nil,
        setPositions: nil,
        end: recurrenceEnd
    )
}

// MARK: - Commands

let availabilityEngineHelp: ArgumentHelp =
    "Availability engine: auto (EventKit, Calendar store for subscriptions), sqlite, or eventkit"

struct ListCalendars: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List all calendars"
    )

    @OptionGroup var pimOptions: PIMOptions

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)
        let calendars = allowedCalendars(config: config)
        let result = calendars.map { calendarToDict($0) }

        outputJSON([
            "success": true,
            "calendars": result
        ])
    }
}

struct ListEvents: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "events",
        abstract: "List events within a date range"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Calendar name or ID to filter by")
    var calendar: String?

    @Option(name: .long, help: "Start date (default: today)")
    var from: String = "today"

    @Option(name: .long, help: "End date (default: 7 days from now)")
    var to: String?

    @Option(name: .long, help: "Maximum number of events to return")
    var limit: Int = 100

    @Option(name: .long, help: availabilityEngineHelp)
    var engine: EngineChoice = .auto

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        guard let startDate = parseDate(from) else {
            throw CLIError.invalidInput("Invalid start date: \(from)")
        }

        let endDate: Date
        if let toStr = to {
            guard let parsed = parseDate(toStr) else {
                throw CLIError.invalidInput("Invalid end date: \(toStr)")
            }
            endDate = adjustToEndOfDay(parsed, originalString: toStr)
        } else {
            endDate = Calendar.current.date(byAdding: .day, value: 7, to: startDate) ?? startDate
        }

        // Resolve calendars: explicit filter > all allowed calendars
        var calendars: [EKCalendar]?
        if let calendarFilter = calendar {
            let cal = try findAllowedCalendar(nameOrId: calendarFilter, config: config)
            calendars = [cal]
        } else if config.calendars.mode != .all {
            // Restrict to allowed calendars only
            calendars = allowedCalendars(config: config)
        }

        let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
        let resolver = try AvailabilityResolver(engine: engine)
        let events = try eventStore.events(matching: predicate)
            .prefix(limit)
            .map { eventToDict($0, availability: try resolver.availability(for: $0)) }

        var result: [String: Any] = [
            "success": true,
            "events": Array(events),
            "count": events.count,
            "dateRange": [
                "from": formatDate(startDate),
                "to": formatDate(endDate)
            ]
        ]
        if resolver.openedStore { result["engine"] = "sqlite" }
        outputJSON(result)
    }
}

struct GetEvent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Get a single event by ID"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Event ID")
    var id: String

    @Option(name: .long, help: availabilityEngineHelp)
    var engine: EngineChoice = .auto

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        guard let event = eventStore.event(withIdentifier: id) else {
            throw CLIError.notFound("Event not found: \(id)")
        }

        try validateEventAccess(event, config: config)

        let resolver = try AvailabilityResolver(engine: engine)
        var result: [String: Any] = [
            "success": true,
            "event": eventToDict(event, availability: try resolver.availability(for: event))
        ]
        if resolver.openedStore { result["engine"] = "sqlite" }
        outputJSON(result)
    }
}

struct SearchEvents: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "search",
        abstract: "Search events by title"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Argument(help: "Search query")
    var query: String

    @Option(name: .long, help: "Calendar name or ID to search in")
    var calendar: String?

    @Option(name: .long, help: "Start date for search range (default: 30 days ago)")
    var from: String?

    @Option(name: .long, help: "End date for search range (default: 1 year from now)")
    var to: String?

    @Option(name: .long, help: "Maximum results")
    var limit: Int = 50

    @Option(name: .long, help: availabilityEngineHelp)
    var engine: EngineChoice = .auto

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        let startDate = from.flatMap { parseDate($0) } ?? Calendar.current.date(byAdding: .day, value: -30, to: Date())!
        let endDate: Date
        if let toStr = to, let parsed = parseDate(toStr) {
            endDate = adjustToEndOfDay(parsed, originalString: toStr)
        } else {
            endDate = Calendar.current.date(byAdding: .year, value: 1, to: Date())!
        }

        // Resolve calendars: explicit filter > all allowed calendars
        var calendars: [EKCalendar]?
        if let calendarFilter = calendar {
            let cal = try findAllowedCalendar(nameOrId: calendarFilter, config: config)
            calendars = [cal]
        } else if config.calendars.mode != .all {
            calendars = allowedCalendars(config: config)
        }

        let predicate = eventStore.predicateForEvents(withStart: startDate, end: endDate, calendars: calendars)
        let resolver = try AvailabilityResolver(engine: engine)
        let events = try eventStore.events(matching: predicate)
            .filter { event in
                let title = event.title?.lowercased() ?? ""
                let notes = event.notes?.lowercased() ?? ""
                let location = event.location?.lowercased() ?? ""
                let queryLower = query.lowercased()
                return title.contains(queryLower) || notes.contains(queryLower) || location.contains(queryLower)
            }
            .prefix(limit)
            .map { eventToDict($0, availability: try resolver.availability(for: $0)) }

        var result: [String: Any] = [
            "success": true,
            "query": query,
            "events": Array(events),
            "count": events.count
        ]
        if resolver.openedStore { result["engine"] = "sqlite" }
        outputJSON(result)
    }
}

struct CreateEvent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Create a new calendar event"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Event title")
    var title: String

    @Option(name: .long, help: "Start date/time")
    var start: String

    @Option(name: .long, help: "End date/time (default: 1 hour after start)")
    var end: String?

    @Option(name: .long, help: "Duration in minutes (alternative to --end)")
    var duration: Int?

    @Option(name: .long, help: "Calendar name or ID (default: default calendar)")
    var calendar: String?

    @Option(name: .long, help: "Event location")
    var location: String?

    @Option(name: .long, help: "Event notes")
    var notes: String?

    @Option(name: .long, help: "URL associated with the event")
    var url: String?

    @Flag(name: .long, help: "All-day event")
    var allDay: Bool = false

    @Option(name: .long, help: "Availability: busy, free, tentative, or unavailable (default: EventKit's)")
    var availability: AvailabilityChoice?

    @Option(name: .long, help: "Alarm minutes before event (can specify multiple)")
    var alarm: [Int] = []

    @Option(name: .long, help: "Recurrence rule as JSON (e.g., '{\"frequency\":\"weekly\",\"interval\":1}')")
    var recurrence: String?

    @Option(name: .long, help: "Attendees as JSON array (e.g., '[{\"email\":\"a@b.com\",\"name\":\"Name\"}]')")
    var attendees: String?

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        guard let startDate = parseDate(start) else {
            throw CLIError.invalidInput("Invalid start date: \(start)")
        }

        let endDate: Date
        if let endStr = end {
            guard let parsed = parseDate(endStr) else {
                throw CLIError.invalidInput("Invalid end date: \(endStr)")
            }
            endDate = parsed
        } else if let durationMinutes = duration {
            endDate = Calendar.current.date(byAdding: .minute, value: durationMinutes, to: startDate) ?? startDate
        } else {
            endDate = Calendar.current.date(byAdding: .hour, value: 1, to: startDate) ?? startDate
        }

        let event = EKEvent(eventStore: eventStore)
        event.title = title
        event.startDate = startDate
        event.endDate = endDate
        event.isAllDay = allDay
        event.calendar = try resolveTargetCalendar(explicit: calendar, config: config)
        if let choice = availability {
            event.availability = choice.eventKit
        }

        if let loc = location {
            event.location = loc
        }
        if let n = notes {
            event.notes = n
        }
        if let urlStr = url, let eventUrl = URL(string: urlStr) {
            event.url = eventUrl
        }

        for minutes in alarm {
            let alarm = EKAlarm(relativeOffset: TimeInterval(-minutes * 60))
            event.addAlarm(alarm)
        }

        // Add recurrence rule if specified
        if let recurrenceJSON = recurrence, let rule = try parseRecurrenceRule(recurrenceJSON) {
            event.addRecurrenceRule(rule)
        }

        // Add attendees if specified
        if let attendeesJSON = attendees {
            try addAttendeesToEvent(event, json: attendeesJSON)
        }

        let targetCalendarID = event.calendar.calendarIdentifier
        try eventStore.save(event, span: .thisEvent)

        let readbackStore = EKEventStore()
        let receipt = verifyCommittedWrite(event: event, lookup: readbackStore.event(withIdentifier:),
            requestedStart: start, requestedEnd: end, requestedCalendar: calendar,
            resolvedStart: startDate, resolvedEnd: endDate, targetCalendarID: targetCalendarID,
            requestedAllDay: allDay ? true : nil, requestedAvailability: availability)
        outputJSON([
            "success": true,
            "message": "Event created successfully",
            "event": receipt.event,
            "verification": receipt.verification
        ])
    }
}

struct UpdateEvent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "update",
        abstract: "Update an existing event",
        discussion: """
            Convert an all-day event to a timed one:
              calendar-cli update --id "<event-id>" --no-all-day \\
                --start "2026-03-20 09:00" --end "2026-03-20 10:00"

            Convert a timed event to all-day:
              calendar-cli update --id "<event-id>" --all-day \\
                --start "2026-03-20" --end "2026-03-20"
            """
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Event ID to update")
    var id: String

    @Option(name: .long, help: "New title")
    var title: String?

    @Option(name: .long, help: "New start date/time")
    var start: String?

    @Option(name: .long, help: "New end date/time")
    var end: String?

    @Option(name: .long, help: "New location")
    var location: String?

    @Option(name: .long, help: "New notes")
    var notes: String?

    @Option(name: .long, help: "New URL")
    var url: String?

    @Flag(name: .long, inversion: .prefixedNo, help: "Make the event all-day, or timed with --no-all-day (default: unchanged)")
    var allDay: Bool?

    @Option(name: .long, help: "New availability: busy, free, tentative, or unavailable")
    var availability: AvailabilityChoice?

    @Option(name: .long, help: "Recurrence rule as JSON (e.g., '{\"frequency\":\"weekly\",\"interval\":1}')")
    var recurrence: String?

    @Option(name: .long, help: "Attendees as JSON array (replaces all existing attendees)")
    var attendees: String?

    @Flag(name: .long, help: "Apply changes to all future events in a recurring series")
    var futureEvents: Bool = false

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        guard let event = eventStore.event(withIdentifier: id) else {
            throw CLIError.notFound("Event not found: \(id)")
        }

        try validateEventAccess(event, config: config)

        if let newTitle = title {
            event.title = newTitle
        }
        let expected = try applyScheduleChanges(to: event, allDay: allDay, start: start, end: end)
        if let choice = availability {
            event.availability = choice.eventKit
        }
        if let newLocation = location {
            event.location = newLocation
        }
        if let newNotes = notes {
            event.notes = newNotes
        }
        if let urlStr = url, let eventUrl = URL(string: urlStr) {
            event.url = eventUrl
        }

        // Update recurrence rule if specified
        if let recurrenceJSON = recurrence {
            // Remove existing recurrence rules
            if let existingRules = event.recurrenceRules {
                for rule in existingRules {
                    event.removeRecurrenceRule(rule)
                }
            }
            // Add new recurrence rule
            if let rule = try parseRecurrenceRule(recurrenceJSON) {
                event.addRecurrenceRule(rule)
            }
        }

        // Update attendees if specified
        if let attendeesJSON = attendees {
            try addAttendeesToEvent(event, json: attendeesJSON)
        }

        // Only use futureEvents span when explicitly requested by user
        let span: EKSpan = futureEvents ? .futureEvents : .thisEvent
        try eventStore.save(event, span: span)

        var result: [String: Any] = [
            "success": true,
            "message": "Event updated successfully",
            "event": eventToDict(event)
        ]

        // Include verification when the schedule, all-day mode or availability was updated
        if start != nil || end != nil || allDay != nil || availability != nil {
            let readbackStore = EKEventStore()
            let receipt = verifyCommittedWrite(event: event, lookup: readbackStore.event(withIdentifier:),
                requestedStart: start ?? ISO8601DateFormatter().string(from: expected.start), requestedEnd: end,
                requestedCalendar: nil, resolvedStart: expected.start, resolvedEnd: expected.end,
                requestedAllDay: allDay, requestedAvailability: availability)
            result["event"] = receipt.event
            result["verification"] = receipt.verification
        }

        outputJSON(result)
    }
}

/// Sets the mode first: EventKit reads the date setters in the event's current all-day mode.
/// Returns the bounds the save should store.
@discardableResult
func applyScheduleChanges(to event: EKEvent, allDay: Bool?, start: String?, end: String?) throws -> (start: Date, end: Date) {
    if let newAllDay = allDay, newAllDay != event.isAllDay {
        event.isAllDay = newAllDay
    }
    var expected: (start: Date, end: Date) = (event.startDate, event.endDate)
    if let newStart = start {
        guard let date = parseDate(newStart) else {
            throw CLIError.invalidInput("Invalid start date: \(newStart)")
        }
        event.startDate = date
        expected.start = date
    }
    if let newEnd = end {
        guard let date = parseDate(newEnd) else {
            throw CLIError.invalidInput("Invalid end date: \(newEnd)")
        }
        event.endDate = date
        expected.end = date
    }
    return expected
}

struct DeleteEvent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete an event"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "Event ID to delete")
    var id: String

    @Flag(name: .long, help: "Delete this and all future events in a recurring series")
    var futureEvents: Bool = false

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)

        guard let event = eventStore.event(withIdentifier: id) else {
            throw CLIError.notFound("Event not found: \(id)")
        }

        try validateEventAccess(event, config: config)

        let eventInfo = eventToDict(event)
        let span: EKSpan = futureEvents ? .futureEvents : .thisEvent
        try eventStore.remove(event, span: span)

        outputJSON([
            "success": true,
            "message": futureEvents ? "Event and future occurrences deleted successfully" : "Event deleted successfully",
            "deletedEvent": eventInfo
        ])
    }
}

// MARK: - Batch Operations

struct BatchEventInput: Codable {
    let title: String
    let start: String
    let end: String?
    let duration: Int?
    let calendar: String?
    let location: String?
    let notes: String?
    let url: String?
    let allDay: Bool?
    let alarm: [Int]?
    let recurrence: RecurrenceJSON?
    let attendees: [AttendeeJSON]?
    var availability: String? = nil
}

extension BatchEventInput {
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        title = try container.decode(String.self, forKey: .title)
        start = try container.decode(String.self, forKey: .start)
        end = try container.decodeIfPresent(String.self, forKey: .end)
        duration = try container.decodeIfPresent(Int.self, forKey: .duration)
        calendar = try container.decodeIfPresent(String.self, forKey: .calendar)
        location = try container.decodeIfPresent(String.self, forKey: .location)
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        url = try container.decodeIfPresent(String.self, forKey: .url)
        allDay = try container.decodeIfPresent(Bool.self, forKey: .allDay)
        alarm = try container.decodeIfPresent([Int].self, forKey: .alarm)
        recurrence = try container.decodeIfPresent(RecurrenceJSON.self, forKey: .recurrence)
        attendees = try container.decodeIfPresent([AttendeeJSON].self, forKey: .attendees)
        do {
            availability = try container.decodeIfPresent(String.self, forKey: .availability)
        } catch DecodingError.typeMismatch {
            // Let parseAvailability report the error for this row.
            availability = "non-string value"
        }
    }
}

func decodeBatchEvents(_ json: String) throws -> [BatchEventInput] {
    guard let data = json.data(using: .utf8),
          let events = try? JSONDecoder().decode([BatchEventInput].self, from: data) else {
        throw CLIError.invalidInput("Invalid JSON format for events array")
    }

    if events.isEmpty {
        throw CLIError.invalidInput("Events array cannot be empty")
    }

    return events
}

func resolveBatchEventDates(_ eventInput: BatchEventInput) throws -> (startDate: Date, endDate: Date) {
    guard let startDate = parseDate(eventInput.start) else {
        throw CLIError.invalidInput("Invalid start date: \(eventInput.start)")
    }

    let endDate: Date
    if let endStr = eventInput.end {
        guard let parsed = parseDate(endStr) else {
            throw CLIError.invalidInput("Invalid end date: \(endStr)")
        }
        endDate = parsed
    } else if let durationMinutes = eventInput.duration {
        endDate = Calendar.current.date(byAdding: .minute, value: durationMinutes, to: startDate) ?? startDate
    } else {
        endDate = Calendar.current.date(byAdding: .hour, value: 1, to: startDate) ?? startDate
    }

    return (startDate, endDate)
}

struct BatchCreateEvent: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "batch-create",
        abstract: "Create multiple calendar events in a single transaction"
    )

    @OptionGroup var pimOptions: PIMOptions

    @Option(name: .long, help: "JSON array of events to create")
    var json: String

    func run() async throws {
        try await requestCalendarAccess()

        let config = pimOptions.loadConfig()
        try checkCalendarsEnabled(config: config)
        let events = try decodeBatchEvents(json)

        var stagedEvents: [(index: Int, event: EKEvent, input: BatchEventInput, start: Date, end: Date, calendarID: String, availability: AvailabilityChoice?)] = []
        var errors: [[String: Any]] = []

        for (index, eventInput) in events.enumerated() {
            do {
                let dates = try resolveBatchEventDates(eventInput)
                let startDate = dates.startDate
                let endDate = dates.endDate

                let event = EKEvent(eventStore: eventStore)
                event.title = eventInput.title
                event.startDate = startDate
                event.endDate = endDate
                event.isAllDay = eventInput.allDay ?? false
                event.calendar = try resolveTargetCalendar(explicit: eventInput.calendar, config: config)
                let requestedAvailability = try eventInput.availability.map(parseAvailability)
                if let choice = requestedAvailability {
                    event.availability = choice.eventKit
                }

                if let loc = eventInput.location {
                    event.location = loc
                }
                if let n = eventInput.notes {
                    event.notes = n
                }
                if let urlStr = eventInput.url, let eventUrl = URL(string: urlStr) {
                    event.url = eventUrl
                }

                if let alarms = eventInput.alarm {
                    for minutes in alarms {
                        let alarm = EKAlarm(relativeOffset: TimeInterval(-minutes * 60))
                        event.addAlarm(alarm)
                    }
                }

                // Add recurrence rule if specified
                if let recurrenceInput = eventInput.recurrence {
                    let recurrenceJSON = try JSONEncoder().encode(recurrenceInput)
                    if let recurrenceStr = String(data: recurrenceJSON, encoding: .utf8),
                       let rule = try parseRecurrenceRule(recurrenceStr) {
                        event.addRecurrenceRule(rule)
                    }
                }

                // Add attendees if specified
                if let attendeeInputs = eventInput.attendees {
                    try addAttendeesToEvent(event, attendees: attendeeInputs)
                }

                // Save with commit: false to batch changes
                try eventStore.save(event, span: .thisEvent, commit: false)
                stagedEvents.append((index, event, eventInput, startDate, endDate,
                    event.calendar.calendarIdentifier, requestedAvailability))
            } catch {
                errors.append([
                    "index": index,
                    "title": eventInput.title,
                    "error": error.localizedDescription
                ])
            }
        }

        // Commit all changes at once
        if !stagedEvents.isEmpty {
            try eventStore.commit()
        }

        // Keep every successfully committed row in `created`, even if readback
        // fails or a calendar declines its requested availability. Retrying the
        // input would create a duplicate. Only unsuccessful pre-commit rows
        // belong in `errors`.
        let readbackStore = EKEventStore()
        let createdEvents = stagedEvents.map { staged -> [String: Any] in
            let receipt = verifyCommittedWrite(event: staged.event, lookup: readbackStore.event(withIdentifier:),
                requestedStart: staged.input.start, requestedEnd: staged.input.end, requestedCalendar: staged.input.calendar,
                resolvedStart: staged.start, resolvedEnd: staged.end, targetCalendarID: staged.calendarID,
                requestedAllDay: staged.input.allDay, requestedAvailability: staged.availability)
            return batchCommittedRow(index: staged.index, receipt: receipt)
        }

        outputJSON([
            "success": errors.isEmpty,
            "message": "Batch create completed",
            "created": createdEvents,
            "createdCount": createdEvents.count,
            "errors": errors,
            "errorCount": errors.count
        ])
    }
}

// MARK: - Config Commands

struct ConfigCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Manage PIM configuration",
        subcommands: [ConfigShow.self, ConfigInit.self]
    )
}

struct ConfigShow: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "show",
        abstract: "Display the resolved configuration (base + profile)"
    )

    @OptionGroup var pimOptions: PIMOptions

    func run() throws {
        let config = pimOptions.loadConfig()
        let ctx = pimOptions.outputContext
        let activeProfile = pimOptions.profile ?? ProcessInfo.processInfo.environment["APPLE_PIM_PROFILE"]

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(config)

        pimOutput(
            [
                "success": true,
                "configPath": ConfigLoader.defaultConfigPath.path,
                "profilesDir": ConfigLoader.profilesDir.path,
                "activeProfile": activeProfile as Any,
                "config": (try? JSONSerialization.jsonObject(with: data)) ?? [:]
            ],
            text: ConfigFormatter.formatConfigShow(
                config: config,
                configPath: ConfigLoader.defaultConfigPath.path,
                profilesDir: ConfigLoader.profilesDir.path,
                activeProfile: activeProfile
            ),
            context: ctx
        )
    }
}

struct ConfigInit: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "init",
        abstract: "List available calendars and reminder lists for configuration setup"
    )

    @OptionGroup var pimOptions: PIMOptions

    func run() async throws {
        try await requestCalendarAccess()
        let ctx = pimOptions.outputContext
        // A disabled domain lists nothing; config show still reports it as disabled.
        let config = pimOptions.loadConfig()

        let calendars = config.calendars.enabled
            ? eventStore.calendars(for: .event).map { calendarToDict($0) } : []

        // Also request reminder access to list those
        if #available(macOS 14.0, *) {
            let _ = try? await eventStore.requestFullAccessToReminders()
        } else {
            let _ = try? await eventStore.requestAccess(to: .reminder)
        }
        let lists = config.reminders.enabled
            ? eventStore.calendars(for: .reminder).map { listToDict($0) } : []

        let defaultCal = config.calendars.enabled ? eventStore.defaultCalendarForNewEvents?.title ?? "" : ""
        let defaultRem = config.reminders.enabled ? eventStore.defaultCalendarForNewReminders()?.title ?? "" : ""

        pimOutput(
            [
                "success": true,
                "configPath": ConfigLoader.defaultConfigPath.path,
                "profilesDir": ConfigLoader.profilesDir.path,
                "availableCalendars": calendars,
                "availableReminderLists": lists,
                "defaultCalendar": defaultCal,
                "defaultReminderList": defaultRem
            ],
            text: ConfigFormatter.formatConfigInit(
                configPath: ConfigLoader.defaultConfigPath.path,
                profilesDir: ConfigLoader.profilesDir.path,
                calendars: calendars,
                reminderLists: lists,
                defaultCalendar: defaultCal,
                defaultReminderList: defaultRem
            ),
            context: ctx
        )
    }
}

func listToDict(_ calendar: EKCalendar) -> [String: Any] {
    return [
        "id": calendar.calendarIdentifier,
        "title": calendar.title,
        "color": calendar.cgColor?.components?.map { Int($0 * 255) } ?? [],
        "allowsModifications": calendar.allowsContentModifications,
        "source": calendar.source?.title ?? "Unknown"
    ]
}

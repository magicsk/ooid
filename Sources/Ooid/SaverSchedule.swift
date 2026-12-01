import Foundation

// The daily window in which the macOS screensaver replaces Ooid's, in minutes
// after local midnight. It may cross midnight (22:00–07:00); equal ends make
// an empty window.
struct SaverSchedule: Equatable {
    var start: Int
    var end: Int

    static let `default` = SaverSchedule(start: 22 * 60, end: 7 * 60)

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let m = Self.minute(of: date, calendar: calendar)
        return start <= end ? (start..<end).contains(m) : (m >= start || m < end)
    }

    // The next time after `date` at which the window opens or closes.
    func nextBoundary(after date: Date, calendar: Calendar = .current) -> Date? {
        guard start != end else { return nil }
        return [start, end].compactMap {
            calendar.nextDate(after: date, matching: DateComponents(hour: $0 / 60, minute: $0 % 60),
                              matchingPolicy: .nextTime)
        }.min()
    }

    // A time of day as a Date for time pickers and formatting, and back. It
    // sits on a fixed day, so a daylight-saving change today can't shift it.
    static func date(atMinute m: Int, calendar: Calendar = .current) -> Date {
        calendar.date(from: DateComponents(year: 2001, month: 1, day: 1, hour: m / 60, minute: m % 60))!
    }
    static func minute(of date: Date, calendar: Calendar = .current) -> Int {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        return c.hour! * 60 + c.minute!
    }

    // "22:00" in the user's own time format.
    static func format(_ minute: Int) -> String { date(atMinute: minute).formatted(date: .omitted, time: .shortened) }
    var summary: String { start == end ? "macOS never" : "macOS \(Self.format(start))–\(Self.format(end))" }
}

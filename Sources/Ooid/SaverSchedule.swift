import Foundation

// The daily window in which the macOS screensaver replaces Ooid's, in minutes
// after local midnight. It may cross midnight (22:00–07:00); equal ends make
// an empty window.
struct SaverSchedule: Equatable {
    var start: Int
    var end: Int

    static let `default` = SaverSchedule(start: 22 * 60, end: 7 * 60)

    func contains(_ date: Date, calendar: Calendar = .current) -> Bool {
        let c = calendar.dateComponents([.hour, .minute], from: date)
        let m = c.hour! * 60 + c.minute!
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

    // "22:00" in the user's own time format.
    static func format(_ minute: Int, calendar: Calendar = .current) -> String {
        let d = calendar.date(bySettingHour: minute / 60, minute: minute % 60, second: 0, of: Date())!
        return d.formatted(date: .omitted, time: .shortened)
    }
    var summary: String { start == end ? "macOS never" : "macOS \(Self.format(start))–\(Self.format(end))" }
}

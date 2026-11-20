import Foundation

/// Date, time and duration texts for the English interface.
public enum Formatting {
    static let locale = Locale(identifier: "en_GB")

    /// "14:05".
    public static func time(_ date: Date, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened, locale: locale)
        style.timeZone = timeZone
        return date.formatted(style)
    }

    /// "Today 14:05", "Yesterday 09:30" or "Wed 18 Nov 10:00".
    public static func day(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = time(date, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return "Today \(time)" }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "Yesterday \(time)"
        }
        var style = Date.FormatStyle(locale: locale).weekday(.abbreviated).day().month(.abbreviated)
        style.timeZone = calendar.timeZone
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return "\(date.formatted(style)) \(time)"
    }

    /// When something happens, to follow "at"-less phrases: "today at 18:15",
    /// "tomorrow at 02:15" or "on Sat 21 Nov at 10:00".
    public static func moment(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
        let time = time(date, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) { return "today at \(time)" }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now), calendar.isDate(date, inSameDayAs: tomorrow) {
            return "tomorrow at \(time)"
        }
        var style = Date.FormatStyle(locale: locale).weekday(.abbreviated).day().month(.abbreviated)
        style.timeZone = calendar.timeZone
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return "on \(date.formatted(style)) at \(time)"
    }

    /// "45 s", "32 min" or "1 h 05 min".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total) s" }
        let minutes = total / 60
        if minutes < 60 { return "\(minutes) min" }
        return String(format: "%d h %02d min", minutes / 60, minutes % 60)
    }

    /// A running clock: "4:07" or "1:02:09".
    public static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let (hours, minutes, secs) = (total / 3600, (total % 3600) / 60, total % 60)
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    /// "1 240 words" style counts with a plain space as the group separator.
    public static func count(_ value: Int, _ noun: String) -> String {
        let number = value.formatted(.number.locale(Locale(identifier: "fi_FI")).grouping(.automatic))
            .replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "\u{202F}", with: " ")
        return "\(number) \(noun)\(value == 1 ? "" : "s")"
    }
}

import Foundation

enum L {
    static let locale = Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    static func text(_ key: String) -> String {
        Bundle.main.localizedString(forKey: key, value: nil, table: nil)
    }
    static func format(_ key: String, _ value: String) -> String {
        String(format: text(key), locale: locale, value)
    }
    static func minutes(_ value: Int) -> String { format("minutes", String(value)) }
    static func hours(_ value: Int) -> String { format("hours", String(value)) }
    static func duration(_ total: Int) -> String {
        if total < 60 { return minutes(total) }
        return hours(total / 60) + (total % 60 == 0 ? "" : " " + minutes(total % 60))
    }
    static let weekday: DateFormatter = {
        let f = DateFormatter()
        f.locale = locale
        f.dateFormat = "EEEEEE"
        return f
    }()
    static let date: DateFormatter = {
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate("MMMMd")
        return f
    }()
}

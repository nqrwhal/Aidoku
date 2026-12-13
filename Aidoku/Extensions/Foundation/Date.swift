//
//  Date.swift
//  Aidoku
//
//  Created by Skitty on 6/17/22.
//

import Foundation

enum DateFormatterCache {
    static let dayComponents: Set<Calendar.Component> = [.day]

    private static let formatCacheKey = "Aidoku.DateFormatterCache.byFormat"
    private static let relativeMediumKey = "Aidoku.DateFormatterCache.relativeMedium"
    private static let mediumDateKey = "Aidoku.DateFormatterCache.mediumDate"
    private static let shortDateKey = "Aidoku.DateFormatterCache.shortDate"
    private static let shortDayComponentsKey = "Aidoku.DateFormatterCache.shortDayComponents"

    static func formatter(forFormat format: String) -> DateFormatter {
        let dict = Thread.current.threadDictionary
        let cache = (dict[formatCacheKey] as? NSMutableDictionary) ?? {
            let newCache = NSMutableDictionary()
            dict[formatCacheKey] = newCache
            return newCache
        }()
        if let existing = cache[format] as? DateFormatter {
            return existing
        }
        if cache.count >= 32 {
            cache.removeAllObjects()
        }
        let formatter = DateFormatter()
        formatter.dateFormat = format
        cache[format] = formatter
        return formatter
    }

    static var relativeMediumFormatter: DateFormatter {
        let dict = Thread.current.threadDictionary
        if let existing = dict[relativeMediumKey] as? DateFormatter {
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.doesRelativeDateFormatting = true
        dict[relativeMediumKey] = formatter
        return formatter
    }

    static var mediumDateFormatter: DateFormatter {
        let dict = Thread.current.threadDictionary
        if let existing = dict[mediumDateKey] as? DateFormatter {
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        dict[mediumDateKey] = formatter
        return formatter
    }

    static var shortDateFormatter: DateFormatter {
        let dict = Thread.current.threadDictionary
        if let existing = dict[shortDateKey] as? DateFormatter {
            return existing
        }
        let formatter = DateFormatter()
        formatter.locale = Locale.autoupdatingCurrent
        formatter.dateStyle = .short
        formatter.timeStyle = .none
        dict[shortDateKey] = formatter
        return formatter
    }

    static var shortDayComponentsFormatter: DateComponentsFormatter {
        let dict = Thread.current.threadDictionary
        if let existing = dict[shortDayComponentsKey] as? DateComponentsFormatter {
            return existing
        }
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .short
        formatter.allowedUnits = .day
        dict[shortDayComponentsKey] = formatter
        return formatter
    }
}

extension Date {
    func dateString(format: String) -> String? {
        DateFormatterCache.formatter(forFormat: format).string(from: self)
    }
}

// for komga extension
extension Date {
//    var year: Int {
//        Calendar.current.component(.year, from: self)
//    }

    static func firstOf(year: Int) -> Date? {
        Calendar.current.date(from: DateComponents(year: year, month: 1, day: 1))
    }

    static func lastOf(year: Int) -> Date? {
        if let firstOfNextYear = Calendar.current.date(from: DateComponents(year: year + 1, month: 1, day: 1)) {
            return Calendar.current.date(byAdding: .day, value: -1, to: firstOfNextYear)
        }
        return nil
    }
}

extension Date {
    static func makeRelativeDate(days: Int) -> String {
        let now = Date()
        let date = now.addingTimeInterval(-86400 * Double(days))

        // today or yesterday
        if days <= 1 {
            return DateFormatterCache.relativeMediumFormatter.string(from: date)
        } else if days <= 7 { // n days ago
            let difference = Calendar.autoupdatingCurrent.dateComponents(DateFormatterCache.dayComponents, from: date, to: now)
            guard let timePhrase = DateFormatterCache.shortDayComponentsFormatter.string(from: difference) else { return "" }
            return String(format: NSLocalizedString("%@_AGO"), timePhrase)
        } else { // mm/dd/yy
            return DateFormatterCache.shortDateFormatter.string(from: date)
        }
    }
}

extension Date {
    static func endOfDay() -> Date {
        let calendar = Calendar.autoupdatingCurrent
        let start = calendar.startOfDay(for: Date())
        return calendar.date(byAdding: .day, value: 1, to: start)!
    }

    static func startOfDay() -> Date {
        let calendar = Calendar.autoupdatingCurrent
        return calendar.startOfDay(for: Date())
    }
}

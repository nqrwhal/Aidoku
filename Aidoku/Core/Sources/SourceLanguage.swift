//
//  SourceLanguage.swift
//  Aidoku
//
//  Created by skitty on 8/25/26.
//

import Foundation

enum SourceLanguage {
    static let multi = "multi"

    private static let cacheLock = NSLock()
    private static var normalizedCache: [String: String] = [:]
    private static var displayNameCache: [String: String] = [:]
    private static var cachedLocaleIdentifier: String = Locale.current.identifier

    static func primaryCode(for languages: [String]) -> String {
        languages.count == 1 ? languages[0] : multi
    }

    static func preferredCodes() -> Set<String> {
        Set([multi] + Locale.preferredLanguages.map(normalized))
    }

    static func compare(_ lhs: [String], _ rhs: [String]) -> ComparisonResult {
        compare(primaryCode(for: lhs), primaryCode(for: rhs))
    }

    static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lhs = normalized(lhs)
        let rhs = normalized(rhs)

        if lhs == rhs {
            return .orderedSame
        }

        if lhs == multi {
            return .orderedAscending
        }
        if rhs == multi {
            return .orderedDescending
        }

        let lhsName = cachedDisplayName(for: lhs)
        let rhsName = cachedDisplayName(for: rhs)

        let result = lhsName.localizedCaseInsensitiveCompare(rhsName)

        if result == .orderedSame {
            return lhs.localizedCaseInsensitiveCompare(rhs)
        }

        return result
    }

    static func displayName(for code: String) -> String {
        if normalized(code) == multi {
            return NSLocalizedString("MULTI_LANGUAGE")
        }
        return cachedDisplayName(for: code)
    }

    private static func cachedDisplayName(for code: String) -> String {
        let locale = Locale.current
        let localeId = locale.identifier

        cacheLock.lock()
        if cachedLocaleIdentifier != localeId {
            cachedLocaleIdentifier = localeId
            displayNameCache.removeAll(keepingCapacity: true)
        }
        if let cached = displayNameCache[code] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let resolved = locale.localizedString(forIdentifier: code) ?? code

        cacheLock.lock()
        if cachedLocaleIdentifier == localeId {
            displayNameCache[code] = resolved
        }
        cacheLock.unlock()

        return resolved
    }

    static func normalized(_ code: String) -> String {
        cacheLock.lock()
        if let cached = normalizedCache[code] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let lower = code.lowercased()
        let result: String
        if lower == multi {
            result = multi
        } else {
            result = Locale(
                identifier: code.replacingOccurrences(of: "-", with: "_")
            )
            .languageCode?
            .lowercased() ?? lower
        }

        cacheLock.lock()
        normalizedCache[code] = result
        cacheLock.unlock()

        return result
    }

    private static func unique(_ values: [String]) -> [String] {
        var seen = Set<String>()

        return values.filter {
            seen.insert($0).inserted
        }
    }
}

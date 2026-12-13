//
//  NSLocalizedString.swift
//  Aidoku (iOS)
//
//  Created by Skitty on 4/23/22.
//

import Foundation

let fallbackBundle = Bundle.main.path(forResource: "en", ofType: "lproj")
    .flatMap { Bundle(path: $0) }

private let missingLocalizationSentinel = "\u{0007}__AIDOKU_MISSING_LOCALIZATION__"

// falls back to english for localized strings
func NSLocalizedString(
    _ key: String,
    tableName _: String? = nil,
    bundle _: Bundle = Bundle.main,
    value _: String = "",
    comment: String = ""
) -> String {
    guard let fallbackBundle else { return key }
    let localized = Bundle.main.localizedString(forKey: key, value: missingLocalizationSentinel, table: nil)
    if localized != missingLocalizationSentinel {
        return localized
    }
    return fallbackBundle.localizedString(forKey: key, value: comment, table: nil)
}

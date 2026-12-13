//
//  SemanticVersion.swift
//  Aidoku
//
//  Created by Skitty on 12/31/22.
//

import Foundation

struct SemanticVersion: Comparable {
    private enum Storage {
        case numeric([Int])
        case mixed([Substring])
    }

    private let storage: Storage

    init(_ string: String) {
        if let ints = Self.parseNumericComponents(string) {
            storage = .numeric(ints)
        } else {
            storage = .mixed(string.split(separator: ".", omittingEmptySubsequences: false))
        }
    }

    private static func parseNumericComponents(_ string: String) -> [Int]? {
        let utf8 = string.utf8
        guard !utf8.isEmpty else { return nil }

        var result: [Int] = []
        result.reserveCapacity(4)
        var current = 0
        var hasDigit = false

        for byte in utf8 {
            if byte == UInt8(ascii: ".") {
                guard hasDigit else { return nil }
                result.append(current)
                current = 0
                hasDigit = false
            } else if byte >= UInt8(ascii: "0"), byte <= UInt8(ascii: "9") {
                let (mul, overflow1) = current.multipliedReportingOverflow(by: 10)
                let (sum, overflow2) = mul.addingReportingOverflow(Int(byte - UInt8(ascii: "0")))
                if overflow1 || overflow2 { return nil }
                current = sum
                hasDigit = true
            } else {
                return nil
            }
        }

        guard hasDigit else { return nil }
        result.append(current)
        return result
    }

    private func compare(to targetVersion: SemanticVersion) -> ComparisonResult {
        switch (storage, targetVersion.storage) {
            case let (.numeric(lhs), .numeric(rhs)):
                let count = max(lhs.count, rhs.count)
                for index in 0..<count {
                    let left = index < lhs.count ? lhs[index] : 0
                    let right = index < rhs.count ? rhs[index] : 0
                    if left != right {
                        return left < right ? .orderedAscending : .orderedDescending
                    }
                }
                return .orderedSame

            case let (.mixed(lhs), .mixed(rhs)):
                let count = max(lhs.count, rhs.count)
                for index in 0..<count {
                    let left = index < lhs.count ? lhs[index] : "0"[...]
                    let right = index < rhs.count ? rhs[index] : "0"[...]
                    let result = left.compare(right, options: .numeric)
                    if result != .orderedSame {
                        return result
                    }
                }
                return .orderedSame

            case let (.numeric(lhs), .mixed(rhs)):
                let count = max(lhs.count, rhs.count)
                for index in 0..<count {
                    let left = index < lhs.count ? String(lhs[index]) : "0"
                    let right = index < rhs.count ? rhs[index] : "0"[...]
                    let result = left.compare(right, options: .numeric)
                    if result != .orderedSame {
                        return result
                    }
                }
                return .orderedSame

            case let (.mixed(lhs), .numeric(rhs)):
                let count = max(lhs.count, rhs.count)
                for index in 0..<count {
                    let left = index < lhs.count ? lhs[index] : "0"[...]
                    let right = index < rhs.count ? String(rhs[index]) : "0"
                    let result = left.compare(right, options: .numeric)
                    if result != .orderedSame {
                        return result
                    }
                }
                return .orderedSame
        }
    }

    static func == (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { lhs.compare(to: rhs) == .orderedSame }
    static func < (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { lhs.compare(to: rhs) == .orderedAscending }
    static func <= (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { lhs.compare(to: rhs) != .orderedDescending }
    static func > (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { lhs.compare(to: rhs) == .orderedDescending }
    static func >= (lhs: SemanticVersion, rhs: SemanticVersion) -> Bool { lhs.compare(to: rhs) != .orderedAscending }
}

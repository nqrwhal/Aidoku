//
//  Sequence.swift
//  Aidoku
//
//  Created by Skitty on 1/3/22.
//

import Foundation

extension Sequence where Self: Sendable, Element: Sendable {
    func concurrentMap<T: Sendable>(
        _ transform: @Sendable @escaping (Element) async throws -> T
    ) async throws -> [T] {
        try await withThrowingTaskGroup(of: (Int, T).self) { group in
            var count = 0
            for (index, element) in enumerated() {
                count += 1
                group.addTask {
                    (index, try await transform(element))
                }
            }

            var results = [T?](repeating: nil, count: count)
            for try await (index, value) in group {
                results[index] = value
            }
            return results.compactMap { $0 }
        }
    }

    func concurrentFilter(
        _ predicate: @Sendable @escaping (Element) async -> Bool
    ) async -> [Element] {
        await withTaskGroup(of: Element?.self) { group in
            for element in self {
                group.addTask {
                    await predicate(element) ? element : nil
                }
            }

            var results: [Element] = []
            results.reserveCapacity(underestimatedCount)
            for await result in group {
                if let value = result {
                    results.append(value)
                }
            }
            return results
        }
    }
}

extension Sequence where Element: Sendable {
    func asyncMap<T>(
        _ transform: @Sendable (Element) async throws -> T
    ) async rethrows -> [T] {
        var values = [T]()
        values.reserveCapacity(underestimatedCount)

        for element in self {
            try await values.append(transform(element))
        }

        return values
    }

    func asyncCompactMap<T>(
        _ transform: @Sendable (Element) async throws -> T?
    ) async rethrows -> [T] {
        var values = [T]()
        values.reserveCapacity(underestimatedCount)

        for element in self {
            let result = try await transform(element)
            if let result {
                values.append(result)
            }
        }

        return values
    }

//    func asyncForEach(
//        _ operation: (Element) async throws -> Void
//    ) async rethrows {
//        for element in self {
//            try await operation(element)
//        }
//    }

//    func concurrentForEach(
//        _ operation: @escaping (Element) async -> Void
//    ) async {
//        // A task group automatically waits for all of its
//        // sub-tasks to complete, while also performing those
//        // tasks in parallel:
//        await withTaskGroup(of: Void.self) { group in
//            for element in self {
//                group.addTask {
//                    await operation(element)
//                }
//            }
//        }
//    }
}

extension Sequence where Iterator.Element: Hashable {
    func unique() -> [Iterator.Element] {
        var seen: Set<Iterator.Element> = []
        return filter { seen.insert($0).inserted }
    }
}

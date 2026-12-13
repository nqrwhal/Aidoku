//
//  UserAgentProvider.swift
//  Aidoku
//
//  Created by Skitty on 3/24/25.
//

import WebKit

actor UserAgentProvider {
    static let shared = UserAgentProvider()

    private final class CachedValue: @unchecked Sendable {
        private let lock = NSLock()
        private var value: String?

        func get() -> String? {
            lock.lock()
            let current = value
            lock.unlock()
            return current
        }

        func set(_ newValue: String) {
            lock.lock()
            value = newValue
            lock.unlock()
        }
    }

    private let cache = CachedValue()
    private var loadTask: Task<String?, Never>?

    private init() {}

    nonisolated func getUserAgent() async -> String? {
        if let cached = cache.get() {
            return cached
        }
        return await loadUserAgent()
    }

    private func loadUserAgent() async -> String? {
        if let cached = cache.get() {
            return cached
        }

        if let loadTask {
            return await loadTask.value
        }

        let task = Task<String?, Never> { @MainActor in
            let webView = WKWebView()

            do {
                return try await webView.evaluateJavaScript(
                    "navigator.userAgent"
                ) as? String
            } catch {
                LogManager.logger.error(
                    "Error getting user agent: \(error)"
                )
                return nil
            }
        }
        loadTask = task

        let userAgent = await task.value

        if let userAgent {
            cache.set(userAgent)
        }
        loadTask = nil

        return userAgent
    }
}

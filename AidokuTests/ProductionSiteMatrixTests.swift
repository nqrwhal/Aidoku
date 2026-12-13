//
//  ProductionSiteMatrixTests.swift
//  AidokuTests
//

import AidokuRunner
import Foundation
import Testing
import WebKit
@testable import Aidoku

private let productionSiteMatrixEnabled = UserDefaults.standard.bool(forKey: "cloudflare.liveIntegrationTests")

@Suite(.enabled(if: productionSiteMatrixEnabled), .serialized)
struct ProductionSiteMatrixTests {
    private enum FixtureError: Error {
        case importFailed(String)
        case missingBackupSettings
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func comix() async throws {
        try await run(sourceId: "en.comix", version: 138, host: "comix.to")
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func mangaDotNet() async throws {
        try await run(sourceId: "en.mangadot", version: 20, host: "mangadot.net")
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func atsumaru() async throws {
        try await run(sourceId: "en.atsumaru", version: 12, host: "atsu.moe")
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func mangaball() async throws {
        try await run(sourceId: "multi.mangaball", version: 12, host: "mangaball.com", additionalHosts: ["api.mangaball.com"])
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func onisaga() async throws {
        try await run(sourceId: "multi.onisaga", version: 12, host: "onisaga.com")
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func madaradex() async throws {
        try await run(sourceId: "en.madaradex", version: 1, host: "madaradex.org")
    }

    @MainActor
    private func removeColdCookies(for host: String) async {
        for cookie in HTTPCookieStorage.shared.allCookies(for: URL(string: "https://\(host)")!) ?? [] {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await store.allCookies() {
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            if domain == host || domain.hasSuffix(".\(host)") {
                await store.deleteCookie(cookie)
            }
        }
    }

    @MainActor
    private func applyBackupSettings(sourceId: String) async {
        let backupURL = BackupManager.directory.appendingPathComponent("test-sources.aib")
        guard let backup = Backup.load(from: backupURL) else {
            print("CFSITE no settings backup; using defaults")
            return
        }
        for (key, value) in backup.settings ?? [:] where key.hasPrefix("\(sourceId).") {
            if let value = value.toRaw() {
                UserDefaults.standard.set(value, forKey: key)
            }
        }
        // Test Aidoku's app-level handling, not each extension's opt-in
        // built-in webview fallback. This setting exists on sources that have it.
        UserDefaults.standard.set("native", forKey: "\(sourceId).transportMode")
        if UserDefaults.standard.bool(forKey: "cloudflare.matrix.forceTransport") {
            var refused = UserDefaults.standard.dictionary(forKey: "cloudflare.refusedHosts") as? [String: Double] ?? [:]
            for host in ["comix.to", "mangadot.net", "atsu.moe", "mangaball.com", "api.mangaball.com", "onisaga.com", "madaradex.org"] {
                refused[host] = Date().timeIntervalSince1970
            }
            UserDefaults.standard.set(refused, forKey: "cloudflare.refusedHosts")
        } else {
            var refused = UserDefaults.standard.dictionary(forKey: "cloudflare.refusedHosts") as? [String: Double] ?? [:]
            for host in ["comix.to", "mangadot.net", "atsu.moe", "mangaball.com", "api.mangaball.com", "onisaga.com", "madaradex.org"] {
                refused.removeValue(forKey: host)
            }
            UserDefaults.standard.set(refused, forKey: "cloudflare.refusedHosts")
        }
    }

    @MainActor
    private func run(sourceId: String, version: Int, host: String, additionalHosts: [String] = []) async throws {
        let pascalName = sourceId.split(separator: ".").last.map(String.init) ?? sourceId
        let packageURL = URL(string: "https://smexhy.github.io/yomu-aidoku-sources/sources/\(sourceId)-v\(version).aix")!
        await removeColdCookies(for: host)
        for additionalHost in additionalHosts {
            await removeColdCookies(for: additionalHost)
        }
        await applyBackupSettings(sourceId: sourceId)
        await LogManager.logger.store.clear()

        let imported = await SourceManager.shared.importSource(from: packageURL)
        let existing = await SourceManager.shared.source(for: sourceId)
        let source = imported ?? existing
        guard let source else { throw FixtureError.importFailed(sourceId) }

        do {
            if sourceId == "multi.onisaga" {
                // Commit the CF root result separately from Livewire parsing.
                let probeURL = URL(string: "https://onisaga.com/")!
                let probeRequest = await AidokuRunner.Source.modify(url: probeURL, request: URLRequest(url: probeURL))
                let (_, probeResponse) = try await CloudflareHandler.shared.perform(request: probeRequest, sourceId: sourceId)
                let status = (probeResponse as? HTTPURLResponse)?.statusCode ?? -1
                LogManager.logger.log("[cloudflare] OniSaga root preflight status=\(status)")
                if status != 200 { throw FixtureError.importFailed("OniSaga root challenge unsolved (\(status))") }
            }
        } catch {
            try await persistFailure(sourceId: sourceId, host: host, error: error)
            throw error
        }

        let coldStart = Date()
        let cold: AidokuRunner.MangaPageResult
        let warm: AidokuRunner.MangaPageResult
        let coldSeconds: TimeInterval
        let warmSeconds: TimeInterval
        do {
            cold = try await source.getSearchMangaList(query: "solo leveling", page: 1, filters: [])
            coldSeconds = -coldStart.timeIntervalSinceNow
            let warmStart = Date()
            warm = try await source.getSearchMangaList(query: "omniscient reader", page: 1, filters: [])
            warmSeconds = -warmStart.timeIntervalSinceNow
        } catch {
            try await persistFailure(sourceId: sourceId, host: host, error: error)
            throw error
        }

        let entries = await LogManager.logger.store.entries
        let messages = entries.map(\.message)
        let starts = messages.filter { $0.hasPrefix("[cloudflare] start") }.count
        let clicks = messages.filter { $0.hasPrefix("[cloudflare] autoclicker: click:") }.count
        let popups = messages.filter { $0.hasPrefix("[cloudflare] show popup") }.count
        let ignoredLateCallbacks = messages.filter { $0.hasPrefix("[cloudflare] finish") && $0.contains("success=false") }.count
        let summary = "CFSITE source=\(pascalName) host=\(host) cold=\(String(format: "%.2f", coldSeconds))s warm=\(String(format: "%.2f", warmSeconds))s coldResults=\(cold.entries.count) warmResults=\(warm.entries.count) solves=\(starts) clicks=\(clicks) popups=\(popups) failedSolves=\(ignoredLateCallbacks)"
        print(summary)
        for message in messages where message.hasPrefix("[cloudflare]") {
            print("CFSITELOG \(message)")
        }
        try await persistSummary(
            host: host,
            sourceId: sourceId,
            coldSeconds: coldSeconds,
            warmSeconds: warmSeconds,
            coldTitles: cold.entries.map(\.title),
            warmTitles: warm.entries.map(\.title),
            starts: starts,
            clicks: clicks,
            popups: popups,
            cloudflareMessages: messages.filter { $0.hasPrefix("[cloudflare]") }
        )

        #expect(!cold.entries.isEmpty, "\(pascalName) cold search returned no titles")
        #expect(!warm.entries.isEmpty, "\(pascalName) warm search returned no titles")
        #expect(popups == 0, "\(pascalName) required manual intervention instead of background solving")
    }

    private func persistSummary(
        host: String,
        sourceId: String,
        coldSeconds: TimeInterval,
        warmSeconds: TimeInterval,
        coldTitles: [String],
        warmTitles: [String],
        starts: Int,
        clicks: Int,
        popups: Int,
        cloudflareMessages: [String]
    ) async throws {
        let summary: [String: Any] = [
            "sourceId": sourceId,
            "host": host,
            "forceWebViewTransport": UserDefaults.standard.bool(forKey: "cloudflare.matrix.forceTransport"),
            "coldSeconds": coldSeconds,
            "warmSeconds": warmSeconds,
            "coldTitles": coldTitles,
            "warmTitles": warmTitles,
            "solveStarts": starts,
            "turnstileClicks": clicks,
            "popupEscalations": popups,
            "cloudflareMessages": cloudflareMessages,
            "recordedAt": Date().timeIntervalSince1970
        ]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
        let endpoint = URL(string: "http://127.0.0.1:8767/report")!
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = data
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw FixtureError.importFailed("Failed to save matrix result for \(host)")
        }
        UserDefaults.standard.set(summary, forKey: "cloudflare.matrix.\(host)")
    }

    private func persistFailure(sourceId: String, host: String, error: Error) async throws {
        let events = await LogManager.logger.store.entries.map(\.message)
        let cloudflareEvents = events.filter { $0.hasPrefix("[cloudflare]") }
        let summary: [String: Any] = [
            "sourceId": sourceId,
            "host": host,
            "error": String(describing: error),
            "cloudflareMessages": cloudflareEvents,
            "failureRecordedAt": Date().timeIntervalSince1970
        ]
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8767/report")!)
        request.httpMethod = "POST"
        request.httpBody = data
        let (_, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else {
            throw FixtureError.importFailed("Failed to save failure result for \(host)")
        }
    }
}

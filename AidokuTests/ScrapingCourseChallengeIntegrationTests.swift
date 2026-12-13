//
//  ScrapingCourseChallengeIntegrationTests.swift
//  AidokuTests
//

import AidokuRunner
import Foundation
import Testing
import WebKit
@testable import Aidoku

@Suite(.enabled(if: UserDefaults.standard.bool(forKey: "cloudflare.liveIntegrationTests")))
struct ScrapingCourseChallengeIntegrationTests {
    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func hostedChallengeReturnsRealContent() async throws {
        let url = URL(string: "https://www.scrapingcourse.com/cloudflare-challenge")!
        for cookie in HTTPCookieStorage.shared.allCookies(for: url) ?? [] where cookie.domain.contains("scrapingcourse.com") {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let webKitCookies = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await webKitCookies.allCookies() where cookie.domain.contains("scrapingcourse.com") {
            await webKitCookies.deleteCookie(cookie)
        }
        await LogManager.logger.store.clear()
        let start = Date()
        let request = await AidokuRunner.Source.modify(url: url, request: URLRequest(url: url))
        let (data, response) = try await CloudflareHandler.shared.perform(request: request)
        let body = String(data: data, encoding: .utf8) ?? ""
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        #expect(status == 200, "Expected hosted challenge content, got \(status)")
        #expect(!body.contains("Just a moment"))
        #expect(!body.contains("Checking your browser"))
        #expect(body.contains("You bypassed the Cloudflare challenge"))
        let events = await LogManager.logger.store.entries.map(\.message)
        let report: [String: Any] = [
            "host": "www.scrapingcourse.com",
            "statusCode": status,
            "seconds": -start.timeIntervalSinceNow,
            "bodyBytes": data.count,
            "serverSuccessText": "You bypassed the Cloudflare challenge! :D",
            "cloudflareMessages": events.filter { $0.hasPrefix("[cloudflare]") }
        ]
        let reportData = try JSONSerialization.data(withJSONObject: report)
        var upload = URLRequest(url: URL(string: "http://127.0.0.1:8767/report")!)
        upload.httpMethod = "POST"
        upload.httpBody = reportData
        _ = try await URLSession.shared.data(for: upload)
        let interactiveClicks = events.filter { $0.hasPrefix("[cloudflare] autoclicker: click:") }.count
        print("CFPRODUCTION host=scrapingcourse.com status=\(status) seconds=\(-start.timeIntervalSinceNow) bodyBytes=\(data.count) clicks=\(interactiveClicks)")
    }
}

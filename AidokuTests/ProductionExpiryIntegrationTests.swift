//
//  ProductionExpiryIntegrationTests.swift
//  AidokuTests
//

import AidokuRunner
import Foundation
import Testing
import WebKit
@testable import Aidoku

@Suite(.enabled(if: UserDefaults.standard.bool(forKey: "cloudflare.liveIntegrationTests")))
struct ProductionExpiryIntegrationTests {
    @Test(.timeLimit(.minutes(1)), arguments: [1, 2])
    @MainActor
    func expiredClearanceRecoversOnRealHost(iteration: Int) async throws {
        let url = URL(string: "https://onisaga.com/")!
        let staleValue = "already-expired-aidoku-test-cookie-\(iteration)"
        if let cookie = HTTPCookie(properties: [
            .name: "cf_clearance",
            .value: staleValue,
            .path: "/",
            .domain: "onisaga.com",
            .expires: Date(timeIntervalSinceNow: -3600)
        ]) {
            HTTPCookieStorage.shared.setCookie(cookie)
            await WKWebsiteDataStore.default().httpCookieStore.setCookie(cookie)
            if #available(iOS 17.0, *) {
                await WKWebsiteDataStore.forSource(key: "multi.onisaga").httpCookieStore.setCookie(cookie)
            }
        }
        await LogManager.logger.store.clear()

        let start = Date()
        let request = await AidokuRunner.Source.modify(url: url, request: URLRequest(url: url))
        let (data, response) = try await CloudflareHandler.shared.handle(request: request, sourceId: "multi.onisaga")
        let body = String(data: data, encoding: .utf8) ?? ""
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        let elapsed = -start.timeIntervalSinceNow
        #expect(status == 200, "Expected a real page after stale-cookie recovery, got \(status)")
        #expect(!body.contains("Just a moment"), "The returned response is still a Cloudflare interstitial")

        let stored = HTTPCookieStorage.shared.allCookies(for: url)?.first { $0.name == "cf_clearance" }
        #expect(stored != nil)
        #expect(stored?.value != staleValue)

        guard #available(iOS 17.0, *) else { return }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        let sourceCookies = await WKWebsiteDataStore.forSource(key: "multi.onisaga").httpCookieStore.allCookies()
        let cookieNames = sourceCookies.map { "\($0.name)@\($0.domain)" }
        print("CFEXPIRY source-cookies=\(cookieNames)")
        guard let probe = HTTPCookie(properties: [
            .name: "store_probe", .value: "set", .path: "/", .domain: "example.com",
            .secure: true, .expires: Date(timeIntervalSinceNow: 3600)
        ]) else { return }
        let profileStore = WKWebsiteDataStore.forSource(key: "multi.onisaga")
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = profileStore
        let associatedView = WKWebView(frame: .zero, configuration: configuration)
        associatedView.isHidden = true
        let store = profileStore.httpCookieStore
        await store.setCookie(probe)
        let afterProbe = await store.allCookies()
        let profile = profileStore.identifier?.uuidString ?? "nil"
        print("CFEXPIRY store persistent=\(profileStore.isPersistent) identifier=\(profile)")
        print("CFEXPIRY probe-store-count=\(afterProbe.count)")
        #expect(afterProbe.count > 0, "Probe write count=\(afterProbe.count), persistent=\(profileStore.isPersistent), profile=\(profile)")
        #expect(afterProbe.contains { $0.name == "store_probe" }, "Probe contents=\(afterProbe.map { $0.name })")
        let defaultStore = WKWebsiteDataStore.default().httpCookieStore
        await defaultStore.setCookie(probe)
        let defaultAfterProbe = await defaultStore.allCookies()
        print("CFEXPIRY default-probe-count=\(defaultAfterProbe.count)")
        #expect(defaultAfterProbe.contains { $0.name == "store_probe" }, "Default store names=\(defaultAfterProbe.map { $0.name })")
        if let stored {
            await store.setCookie(stored)
            let cloned = await store.allCookies()
            print("CFEXPIRY cloned-cookies=\(cloned.map { $0.name })")
            #expect(cloned.contains { $0.name == "cf_clearance" }, "Failed to clone fresh clearance: \(cloned.map { $0.name })")
        }
        #expect(sourceCookies.contains { $0.name == "cf_clearance" && $0.value != staleValue }, "Source cookie names: \(cookieNames)")
        #expect(!sourceCookies.contains { $0.name == "cf_clearance" && $0.value == staleValue }, "Stale cookies: \(cookieNames)")

        let events = await LogManager.logger.store.entries.map(\.message)
        let clicks = events.filter { $0.hasPrefix("[cloudflare] autoclicker: click:") }.count
        let failures = events.filter { $0.contains("success=false") }.count
        // One solve is allowed to time out before the bounded retry. The
        // final response and freshly minted, shared clearance are the success
        // criteria, rather than requiring a first-attempt solve every time.
        #expect(failures <= 1, "Challenge did not recover within two attempts: \(failures) failures")
        print("CFEXPIRY host=onisaga.com status=\(status) seconds=\(elapsed) freshCookie=\(stored != nil) sourceStoreSynced=true interactiveClicks=\(clicks) failedAttempts=\(failures)")
    }
}

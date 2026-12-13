//
//  CloudflareIntegrationTests.swift
//  AidokuTests
//

import AidokuRunner
import Foundation
import Testing
import WebKit
@testable import Aidoku

private enum CloudflareIntegrationSupport {
    // Live tests run against Kagane and two local-only fixtures. The runner
    // enables this only in the simulator while running its fixture servers.
    static let enabled = UserDefaults.standard.bool(forKey: "cloudflare.liveIntegrationTests")
}

@Suite(.enabled(if: CloudflareIntegrationSupport.enabled))
struct CloudflareIntegrationTests {
    @MainActor
    private func kaganePost(query: String) async throws -> (Data, URLResponse) {
        var components = URLComponents(string: "https://kagane.moe/api/v2/search/series")!
        components.queryItems = [URLQueryItem(name: "q", value: query)]
        let url = components.url!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request = await AidokuRunner.Source.modify(url: url, request: request)
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "title": query,
            "age_rating": ["Safe", "FifteenPlus"],
            "is_pornographic": false,
            "translated_language": ["en"]
        ])
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let start = Date()
        let result = try await CloudflareHandler.shared.perform(request: request)
        print("CFQUERY query=\(query) seconds=\(-start.timeIntervalSinceNow) status=\((result.1 as? HTTPURLResponse)?.statusCode ?? -1) bytes=\(result.0.count)")
        return result
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func nativeKaganeSolve() async throws {
        let (data, response) = try await kaganePost(query: "solo leveling")
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: data, encoding: .utf8)?.contains("Solo Leveling: Ragnarok") == true)
        let (_, secondResponse) = try await kaganePost(query: "omniscient reader")
        #expect((secondResponse as? HTTPURLResponse)?.statusCode == 200)
    }

    @Test(.timeLimit(.minutes(2)))
    @MainActor
    func forcedWebViewTransportAndReuse() async throws {
        let previous = UserDefaults.standard.dictionary(forKey: "cloudflare.refusedHosts")
        defer { UserDefaults.standard.set(previous, forKey: "cloudflare.refusedHosts") }
        UserDefaults.standard.set(["kagane.moe": Date().timeIntervalSince1970], forKey: "cloudflare.refusedHosts")
        let (first, response) = try await kaganePost(query: "solo leveling")
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: first, encoding: .utf8)?.contains("Solo Leveling: Ragnarok") == true)
        let (second, secondResponse) = try await kaganePost(query: "omniscient reader")
        #expect((secondResponse as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: second, encoding: .utf8)?.contains("Omniscient Reader") == true)
    }
    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func retriesAfterChallengeTimeout() async throws {
        let url = URL(string: "http://127.0.0.1:8766/retry")!
        let (data, response) = try await CloudflareHandler.shared.handle(request: URLRequest(url: url))
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(String(data: data, encoding: .utf8)?.contains("DETERMINISTIC-RETRY-OK") == true)
    }
}

@MainActor
private final class LocalTurnstileFixture: NSObject, WKScriptMessageHandler {
    var webView: WKWebView?
    var continuation: CheckedContinuation<String, Never>?

    func run() async -> String {
        let url = URL(string: "http://127.0.0.1:8765/index.html")!
        let config = WKWebViewConfiguration()
        config.userContentController.add(
            self,
            name: "aidokuCF"
        )
        config.userContentController.addUserScript(
            WKUserScript(source: TurnstileAutoclicker.script, injectionTime: .atDocumentStart, forMainFrameOnly: false)
        )
        let view = WKWebView(frame: .zero, configuration: config)
        webView = view
        view.customUserAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
        if let parent = UIApplication.shared.appDelegate?.visibleViewController?.view {
            parent.addSubview(view)
            view.frame = parent.bounds
            view.isHidden = true
        }
        return await withCheckedContinuation { continuation in
            self.continuation = continuation
            _ = view.load(URLRequest(url: url))
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let report = message.body as? String else { return }
        print("CFINTERACTIVE \(report)")
        guard report == "solved" || report == "gaveup" || report == "noninteractive" else { return }
        if let continuation {
            self.continuation = nil
            webView?.removeFromSuperview()
            continuation.resume(returning: report)
        }
    }
}

@Suite(.enabled(if: CloudflareIntegrationSupport.enabled))
struct TurnstileFixtureIntegrationTests {
    @Test(.timeLimit(.minutes(1)))
    @MainActor
    func clicksVisibleTurnstileLabel() async {
        let report = await LocalTurnstileFixture().run()
        #expect(report == "solved")
    }
}

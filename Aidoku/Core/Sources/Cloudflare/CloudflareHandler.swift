//
//  CloudflareHandler.swift
//  Aidoku
//
//  Created by Skitty on 6/15/25.
//

import AidokuRunner
import SwiftSoup
import UIKit
import WebKit

actor CloudflareHandler: NSObject {
    static let shared = CloudflareHandler()

    private let blockedStatusCodes: Set<Int> = [403, 429, 503]
    private let autoclickerMessageName = "aidokuCF"

    private struct ChallengeKey: Hashable {
        let host: String

        init?(url: URL?) {
            guard let host = url?.host?.lowercased() else { return nil }
            self.host = host
        }
    }
    private struct ChallengeTask {
        let id: UUID
        let task: Task<Void, Error>
    }
    private var challenges: [ChallengeKey: ChallengeTask] = [:]

    private var shouldTimeout = true
    private var finishContinuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var isChallengeActive = false
    private var challengeWaiters: [CheckedContinuation<Void, Never>] = []

    private var isSilent = false
    private var autoclickFailed = false
    private var autoclickerSeen = false
    private var currentChallengeRequest: URLRequest?
    private var currentSourceId: String?
    private var currentChallengeHost: String?

    private var cfHosts: Set<String> = []
    private var urlSessionRefusedHosts: [String: Date] = [:]
    private let urlSessionRefusedTTL: TimeInterval = 24 * 60 * 60
    private let cfHostsKey = "cloudflare.cfHosts"
    private let refusedHostsKey = "cloudflare.refusedHosts"

    @MainActor private var activeWebView: WKWebView?
    @MainActor private var challengeProxy: Proxy?
    @MainActor private var transportWebViews: [String: WKWebView] = [:]
    @MainActor private var transportWebViewOrder: [String] = []
    private let maxTransportWebViews = 4
    private let maxSolveAttempts = 2

    @MainActor private var popupController: WebViewViewController?
    @MainActor private var popupShown: Bool {
        popupController?.presentingViewController != nil
    }
    @MainActor private var parent: UIViewController? {
        UIApplication.shared.appDelegate?.visibleViewController
    }
    @MainActor private var parentView: UIView? { parent?.view }

    enum HandleError: Error {
        case invalidRequest
        case missingParentView
        case timedOut
        case canceled
        case solveFailed
    }

    override init() {
        cfHosts = Set(UserDefaults.standard.stringArray(forKey: cfHostsKey) ?? [])
        let stored = UserDefaults.standard.dictionary(forKey: refusedHostsKey) as? [String: Double] ?? [:]
        urlSessionRefusedHosts = stored.mapValues { Date(timeIntervalSince1970: $0) }
    }

    nonisolated func shouldHandle(response: HTTPURLResponse, data: Data) -> Bool {
        if response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge" {
            return true
        }
        let server = response.value(forHTTPHeaderField: "Server")
        if !["cloudflare", "cloudflare-nginx"].contains(server) {
            return false
        }
        if !blockedStatusCodes.contains(response.statusCode) {
            return false
        }
        guard let html = String(data: data, encoding: .utf8) else { return false }
        do {
            let doc = try SwiftSoup.parse(html)
            if try doc.getElementById("challenge-error-title") != nil {
                return true
            }
            if try doc.getElementById("challenge-error-text") != nil {
                return true
            }
            if try doc.title().contains("Just a moment") {
                return true
            }
        } catch {}
        return false
    }

    func perform(request: URLRequest, sourceId: String? = nil) async throws -> (Data, URLResponse) {
        if let host = request.url?.host?.lowercased(), isURLSessionRefused(host) {
            return try await handle(request: request, sourceId: sourceId)
        }
        await ensureClearance(for: request, sourceId: sourceId)
        let (data, response) = try await URLSession.shared.data(for: request)
        if
            let httpResponse = response as? HTTPURLResponse,
            shouldHandle(response: httpResponse, data: data)
        {
            return try await handle(request: request, sourceId: sourceId)
        }
        return (data, response)
    }

    func ensureClearance(for request: URLRequest, sourceId: String? = nil) async {
        guard let url = request.url, let host = url.host?.lowercased() else { return }
        guard cfHosts.contains(host) else { return }
        guard !isURLSessionRefused(host) else { return }
        guard !hasValidClearance(for: url) else { return }
        await evictClearance(for: url, sourceId: sourceId)
        try? await awaitChallenge(for: request, silent: true, sourceId: sourceId)
    }

    func handle(request: URLRequest, sourceId: String? = nil) async throws -> (Data, URLResponse) {
        guard let url = request.url, let host = url.host?.lowercased() else {
            throw HandleError.invalidRequest
        }
        markCFHost(host)

        // A host that already rejected native requests with clearance must
        // not pay for a new challenge on every subsequent request.
        if isURLSessionRefused(host) && hasValidClearance(for: url) {
            do {
                let (data, response) = try await fetchViaWebView(request)
                if let httpResponse = response as? HTTPURLResponse,
                   shouldHandle(response: httpResponse, data: data) {
                    throw HandleError.solveFailed
                }
                return (data, response)
            } catch {
                await evictClearance(for: url, sourceId: sourceId)
            }
        }

        await evictClearance(for: url, sourceId: sourceId)
        try await solveWithRetry(for: request, sourceId: sourceId)
        let newRequest = await AidokuRunner.Source.modify(url: url, request: request)

        if isURLSessionRefused(host) {
            return try await fetchViaWebView(newRequest)
        }
        do {
            let (data, response) = try await URLSession.shared.data(for: newRequest)
            if
                let httpResponse = response as? HTTPURLResponse,
                shouldHandle(response: httpResponse, data: data)
            {
                LogManager.logger.log("[cloudflare] urlsession refused for \(host); using webview transport")
                markURLSessionRefused(host)
                return try await fetchViaWebView(newRequest)
            }
            return (data, response)
        } catch let error as URLError where error.code == .cancelled {
            throw error
        } catch {
            // A stalled native retry is the same transport rejection as a
            // 403 after a solve: do not stall every later request again.
            markURLSessionRefused(host)
            return try await fetchViaWebView(newRequest)
        }
    }

    private func solveWithRetry(for request: URLRequest, sourceId: String?) async throws {
        for attempt in 1...maxSolveAttempts {
            do {
                try await awaitChallenge(for: request, silent: false, sourceId: sourceId)
                return
            } catch HandleError.timedOut {
                guard attempt < maxSolveAttempts else { throw HandleError.timedOut }
                LogManager.logger.log("[cloudflare] solve timed out, retrying \(request.url?.host ?? "unknown")")
            }
        }
    }

    private func awaitChallenge(for request: URLRequest, silent: Bool, sourceId: String? = nil) async throws {
        guard let key = ChallengeKey(url: request.url) else {
            throw HandleError.invalidRequest
        }
        if let challenge = challenges[key] {
            return try await challenge.task.value
        }
        let id = UUID()
        let task = Task { [weak self] in
            guard let self else { throw CancellationError() }
            await self.acquire()
            do {
                try Task.checkCancellation()
                try await self.completeChallenge(for: request, silent: silent, sourceId: sourceId)
                await self.release()
            } catch {
                await self.release()
                throw error
            }
        }
        challenges[key] = .init(id: id, task: task)
        do {
            try await task.value
        } catch {
            if challenges[key]?.id == id {
                challenges[key] = nil
            }
            throw error
        }
        if challenges[key]?.id == id {
            challenges[key] = nil
        }
    }

    private func completeChallenge(for request: URLRequest, silent: Bool, sourceId: String?) async throws {
        shouldTimeout = true
        isSilent = silent
        autoclickFailed = false
        autoclickerSeen = false
        currentSourceId = sourceId
        currentChallengeRequest = request
        currentChallengeHost = request.url?.host?.lowercased()
        LogManager.logger.log("[cloudflare] start \(currentChallengeHost ?? "unknown") silent=\(silent)")

        guard await addWebView(for: request) else { throw HandleError.missingParentView }

        let loadRequest = if let url = request.url {
            await AidokuRunner.Source.modify(url: url, request: request)
        } else {
            request
        }
        _ = await activeWebView?.load(loadRequest)

        try await withCheckedThrowingContinuation { continuation in
            self.finishContinuation = continuation
            // Invisible Turnstile can legitimately take longer than 12s on
            // a cold connection. Interactive widgets still surface normally.
            let timeout: UInt64 = silent ? 12_000_000_000 : 20_000_000_000
            timeoutTask = Task {
                try? await Task.sleep(nanoseconds: timeout)
                guard !Task.isCancelled else { return }
                if self.shouldTimeout, finishContinuation != nil {
                    await self.finishChallenge(with: .failure(HandleError.timedOut))
                }
            }
            pollTask = Task { [weak self] in
                var keepGoing = true
                var tick = 0
                while keepGoing, !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    tick += 1
                    guard let self else { return }
                    keepGoing = await self.pollTick(tick)
                }
            }
        }
    }

    private func pollTick(_ tick: Int) async -> Bool {
        guard finishContinuation != nil else { return false }
        if tick >= 20 {
            if !isSilent, !autoclickerSeen, !autoclickFailed, let request = currentChallengeRequest {
                LogManager.logger.log("[cloudflare] no autoclicker report; showing popup")
                await showPopup(for: request)
            }
            return false
        }
        return true
    }

    private func finishChallenge(with result: Result<Void, Error> = .success(())) async {
        guard let continuation = finishContinuation else { return }
        let host = currentChallengeHost
        var succeeded = false
        if case .success = result { succeeded = true }
        LogManager.logger.log("[cloudflare] finish \(host ?? "unknown") success=\(succeeded)")

        timeoutTask?.cancel()
        pollTask?.cancel()
        finishContinuation = nil
        timeoutTask = nil
        pollTask = nil
        currentChallengeRequest = nil
        currentSourceId = nil
        currentChallengeHost = nil
        isSilent = false
        autoclickFailed = false
        autoclickerSeen = false

        await withCheckedContinuation { cleanupContinuation in
            Task { @MainActor in
                if succeeded, let host, let webView = activeWebView {
                    stashTransportWebView(webView, for: host)
                } else {
                    activeWebView?.configuration.userContentController
                        .removeScriptMessageHandler(forName: autoclickerMessageName)
                    activeWebView?.stopLoading()
                    activeWebView?.removeFromSuperview()
                }
                activeWebView = nil
                // Do not treat our own dismissal as the user canceling the
                // next challenge waiting on this host.
                popupController?.handler = nil
                popupController?.dismiss(animated: true)
                popupController = nil
                cleanupContinuation.resume()
            }
        }
        continuation.resume(with: result)
    }

    private func acquire() async {
        guard !isChallengeActive else {
            await withCheckedContinuation { continuation in
                challengeWaiters.append(continuation)
            }
            return
        }
        isChallengeActive = true
    }

    private func release() {
        if !challengeWaiters.isEmpty {
            challengeWaiters.removeFirst().resume()
        } else {
            isChallengeActive = false
        }
    }

    @MainActor
    private func pinOffScreen(_ webView: WKWebView, in parentView: UIView) {
        webView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            webView.widthAnchor.constraint(equalTo: parentView.widthAnchor),
            webView.heightAnchor.constraint(equalTo: parentView.heightAnchor),
            webView.leadingAnchor.constraint(equalTo: parentView.trailingAnchor),
            webView.topAnchor.constraint(equalTo: parentView.topAnchor)
        ])
    }

    @MainActor
    private func addWebView(for request: URLRequest) async -> Bool {
        guard let parentView else { return false }
        let userAgent = request.value(forHTTPHeaderField: "User-Agent")
        let config = WKWebViewConfiguration()
        if let userAgent, userAgent.contains("iPhone") || userAgent.contains("iPad") {
            config.defaultWebpagePreferences.preferredContentMode = .mobile
        }
        config.userContentController.addUserScript(
            WKUserScript(
                source: TurnstileAutoclicker.script,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
        )
        let proxy = Proxy(request: request, handler: self)
        config.userContentController.add(proxy, name: autoclickerMessageName)

        let webView = WKWebView(frame: .zero, configuration: config)
        proxy.webView = webView
        webView.navigationDelegate = proxy
        webView.customUserAgent = userAgent
        webView.isUserInteractionEnabled = false
        parentView.addSubview(webView)
        pinOffScreen(webView, in: parentView)
        activeWebView = webView
        challengeProxy = proxy
        return true
    }

    @MainActor
    private func stashTransportWebView(_ webView: WKWebView, for host: String) {
        guard let parentView else {
            webView.configuration.userContentController
                .removeScriptMessageHandler(forName: autoclickerMessageName)
            webView.stopLoading()
            webView.removeFromSuperview()
            return
        }
        parentView.addSubview(webView)
        pinOffScreen(webView, in: parentView)
        if let old = transportWebViews[host], old !== webView {
            removeTransportWebView(for: host)
        }
        transportWebViews[host] = webView
        transportWebViewOrder.removeAll { $0 == host }
        transportWebViewOrder.append(host)
        while transportWebViewOrder.count > maxTransportWebViews {
            removeTransportWebView(for: transportWebViewOrder[0])
        }
    }

    @MainActor
    private func removeTransportWebView(for host: String) {
        guard let webView = transportWebViews.removeValue(forKey: host) else { return }
        transportWebViewOrder.removeAll { $0 == host }
        webView.configuration.userContentController
            .removeScriptMessageHandler(forName: autoclickerMessageName)
        webView.stopLoading()
        webView.removeFromSuperview()
    }

    @MainActor
    private func transportWebView(for host: String) -> WKWebView? {
        if transportWebViews[host] != nil {
            transportWebViewOrder.removeAll { $0 == host }
            transportWebViewOrder.append(host)
        }
        return transportWebViews[host]
    }

    private func fetchViaWebView(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let host = url.host?.lowercased() else {
            throw HandleError.invalidRequest
        }
        guard let webView = await transportWebView(for: host) else {
            throw HandleError.solveFailed
        }
        var headers: [String: String] = [:]
        for (key, value) in request.allHTTPHeaderFields ?? [:] {
            guard !["Cookie", "User-Agent", "Host", "Content-Length", "Accept-Encoding"].contains(key) else { continue }
            headers[key] = value
        }
        let bodyB64 = request.httpBody?.base64EncodedString()
        let js = """
        try {
            const opts = { method: method, headers: headers, credentials: "include", redirect: "follow" };
            if (bodyB64 !== null) {
                opts.body = Uint8Array.from(atob(bodyB64), c => c.charCodeAt(0));
            }
            const res = await fetch(url, opts);
            const buf = new Uint8Array(await res.arrayBuffer());
            let binary = "";
            const chunk = 0x8000;
            for (let i = 0; i < buf.length; i += chunk) {
                binary += String.fromCharCode.apply(null, buf.subarray(i, i + chunk));
            }
            const responseHeaders = {};
            res.headers.forEach((v, k) => { responseHeaders[k] = v; });
            return { status: res.status, headers: responseHeaders, bodyB64: btoa(binary) };
        } catch (e) {
            return { error: String(e && e.message || e) };
        }
        """
        let raw = try await webView.callAsyncJavaScript(
            js,
            arguments: [
                "url": url.absoluteString,
                "method": request.httpMethod ?? "GET",
                "headers": headers,
                "bodyB64": bodyB64 ?? NSNull()
            ],
            contentWorld: .page
        )
        guard let result = raw as? [String: Any] else { throw HandleError.solveFailed }
        if let error = result["error"] as? String {
            LogManager.logger.error("[cloudflare] webview transport failed: \(error)")
            throw HandleError.solveFailed
        }
        guard
            let status = result["status"] as? Int,
            let bodyB64 = result["bodyB64"] as? String,
            let data = Data(base64Encoded: bodyB64)
        else { throw HandleError.solveFailed }
        let responseHeaders = result["headers"] as? [String: String] ?? [:]
        guard let response = HTTPURLResponse(
            url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: responseHeaders
        ) else { throw HandleError.solveFailed }
        return (data, response)
    }

    nonisolated func navigated(webView: WKWebView, for request: URLRequest) async {
        guard let url = request.url else { return }
        // Cookies and old frames can keep navigating after a solve is
        // replaced. They must not finish the next host's challenge.
        guard await isActiveWebView(webView) else { return }
        let stillChallenged = await isChallengePage(webView)
        guard !stillChallenged else { return }
        await harvestCookies(for: url, sourceId: await currentSourceId)
        await finishChallenge()
    }

    nonisolated func navigationFailed(on webView: WKWebView) async {
        guard await isActiveWebView(webView) else { return }
        await finishChallenge(with: .failure(HandleError.solveFailed))
    }

    nonisolated func canceled(request: URLRequest) async {
        await finishChallenge(with: .failure(HandleError.canceled))
    }

    func autoclickerReported(_ report: String, on webView: WKWebView) async {
        guard await isActiveWebView(webView) else { return }
        LogManager.logger.log("[cloudflare] autoclicker: \(report)")
        guard finishContinuation != nil else { return }
        autoclickerSeen = true
        guard report == "gaveup" else { return }
        autoclickFailed = true
        if !isSilent, let request = currentChallengeRequest {
            await showPopup(for: request)
        }
    }

    @MainActor
    private func isChallengePage(_ webView: WKWebView) async -> Bool {
        let js = """
        (document.title.indexOf("Just a moment") === 0
            || document.getElementById("challenge-error-title") !== null
            || document.getElementById("challenge-error-text") !== null) ? 1 : 0
        """
        guard let result = try? await webView.evaluateJavaScript(js) else { return true }
        guard let value = result as? Int else { return true }
        let challenged = value == 1
        if challenged {
            LogManager.logger.log("[cloudflare] interstitial detected")
        } else if let url = webView.url?.absoluteString {
            LogManager.logger.log("[cloudflare] page loaded \(url)")
        }
        return challenged
    }

    @MainActor
    private func isActiveWebView(_ webView: WKWebView) -> Bool {
        activeWebView === webView
    }

    @MainActor
    private func harvestCookies(for url: URL, sourceId: String? = nil) async {
        guard let host = url.host?.lowercased() else { return }
        let webViewCookies = await WKWebsiteDataStore.default().httpCookieStore.allCookies()
        for cookie in HTTPCookieStorage.shared.allCookies(for: url) ?? [] where cookie.name == "cf_clearance" {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let matching = webViewCookies.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
        HTTPCookieStorage.shared.setCookies(matching, for: url, mainDocumentURL: url)
        if #available(iOS 17.0, *), let sourceId {
            // Source-owned webviews no longer use the default cookie store.
            // Share the new clearance into that source's isolated store.
            let sourceStore = WKWebsiteDataStore.forSource(key: sourceId).httpCookieStore
            for cookie in await sourceStore.allCookies() where cookie.name == "cf_clearance" {
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard host == domain || host.hasSuffix("." + domain) else { continue }
                await sourceStore.deleteCookie(cookie)
            }
            for cookie in matching {
                await sourceStore.setCookie(cookie)
            }
            LogManager.logger.log("[cloudflare] shared clearance with \(sourceId)'s own webview")
        }
        LogManager.logger.log("[cloudflare] saved \(matching.count) cookies for \(host)")
    }

    private func disableTimeout() { shouldTimeout = false }

    @MainActor
    private func showPopup(for request: URLRequest) async {
        guard !popupShown else { return }
        await disableTimeout()
        guard let parent else {
            await self.finishChallenge(with: .failure(HandleError.missingParentView))
            return
        }
        guard let webView = activeWebView else { return }
        LogManager.logger.log("[cloudflare] show popup")
        popupController?.dismiss(animated: true)
        let popup = WebViewViewController(request: request, handler: challengeProxy)
        popupController = popup
        webView.navigationDelegate = popup
        webView.removeFromSuperview()
        popup.view.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.widthAnchor.constraint(equalTo: popup.view.widthAnchor),
            webView.heightAnchor.constraint(equalTo: popup.view.heightAnchor),
            webView.centerXAnchor.constraint(equalTo: popup.view.centerXAnchor),
            webView.centerYAnchor.constraint(equalTo: popup.view.centerYAnchor)
        ])
        parent.present(popup, animated: true)
    }

    private func markCFHost(_ host: String) {
        guard !cfHosts.contains(host) else { return }
        cfHosts.insert(host)
        UserDefaults.standard.set(Array(cfHosts), forKey: cfHostsKey)
    }

    private func markURLSessionRefused(_ host: String) {
        urlSessionRefusedHosts[host] = Date()
        persistRefusedHosts()
    }

    private func isURLSessionRefused(_ host: String) -> Bool {
        guard let marked = urlSessionRefusedHosts[host] else { return false }
        guard Date().timeIntervalSince(marked) < urlSessionRefusedTTL else {
            urlSessionRefusedHosts[host] = nil
            persistRefusedHosts()
            return false
        }
        return true
    }

    private func persistRefusedHosts() {
        UserDefaults.standard.set(urlSessionRefusedHosts.mapValues { $0.timeIntervalSince1970 }, forKey: refusedHostsKey)
    }

    nonisolated private func hasValidClearance(for url: URL) -> Bool {
        let cookies = HTTPCookieStorage.shared.allCookies(for: url) ?? []
        let minimum = Date().addingTimeInterval(60)
        return cookies.contains { $0.name == "cf_clearance" && ($0.expiresDate ?? .distantPast) > minimum }
    }

    nonisolated private func evictClearance(for url: URL, sourceId: String? = nil) async {
        for cookie in HTTPCookieStorage.shared.allCookies(for: url) ?? [] where cookie.name == "cf_clearance" {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        guard let host = url.host?.lowercased() else { return }
        var stores = [WKWebsiteDataStore.default().httpCookieStore]
        if #available(iOS 17.0, *), let sourceId {
            stores.append(WKWebsiteDataStore.forSource(key: sourceId).httpCookieStore)
        }
        for store in stores {
            for cookie in await store.allCookies() {
                guard cookie.name == "cf_clearance" else { continue }
                let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                guard host == domain || host.hasSuffix("." + domain) else { continue }
                await store.deleteCookie(cookie)
            }
        }
    }
}

extension CloudflareHandler {
    @MainActor
    final class Proxy: NSObject, PopupWebViewHandler, WKNavigationDelegate, WKScriptMessageHandler {
        let request: URLRequest
        weak var handler: CloudflareHandler?
        weak var webView: WKWebView?

        init(request: URLRequest, handler: CloudflareHandler) {
            self.request = request
            self.handler = handler
        }

        func navigated(webView: WKWebView, for request: URLRequest) {
            Task { [weak handler] in await handler?.navigated(webView: webView, for: request) }
        }

        func canceled(request: URLRequest) {
            Task { [weak handler] in await handler?.canceled(request: request) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            navigated(webView: webView, for: request)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            Task { [weak handler] in await handler?.navigationFailed(on: webView) }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "aidokuCF", let report = message.body as? String, let webView else { return }
            Task { [weak handler] in await handler?.autoclickerReported(report, on: webView) }
        }
    }
}

extension HTTPCookieStorage {
    func allCookies(for url: URL) -> [HTTPCookie]? {
        guard let host = url.host else { return nil }
        return cookies?.filter { cookie in
            let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return host == domain || host.hasSuffix("." + domain)
        }
    }
}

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

    private final class HostStateCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cfHosts: Set<String>
        private var refusedHosts: [String: Date]

        init(cfHosts: Set<String>, refusedHosts: [String: Date]) {
            self.cfHosts = cfHosts
            self.refusedHosts = refusedHosts
        }

        func status(for host: String, ttl: TimeInterval) -> (isCFHost: Bool, isRefused: Bool, expiredRefused: Bool) {
            lock.lock()
            let isCFHost = cfHosts.contains(host)
            let marked = refusedHosts[host]
            var isRefused = false
            var expiredRefused = false
            if let marked {
                if Date().timeIntervalSince(marked) < ttl {
                    isRefused = true
                } else {
                    refusedHosts[host] = nil
                    expiredRefused = true
                }
            }
            lock.unlock()
            return (isCFHost, isRefused, expiredRefused)
        }

        func insertCFHost(_ host: String) {
            lock.lock()
            cfHosts.insert(host)
            lock.unlock()
        }

        func setRefusedHost(_ host: String, date: Date?) {
            lock.lock()
            refusedHosts[host] = date
            lock.unlock()
        }
    }

    private var cfHosts: Set<String> = []
    private var urlSessionRefusedHosts: [String: Date] = [:]
    private let hostState: HostStateCache
    private let urlSessionRefusedTTL: TimeInterval = 24 * 60 * 60
    private let cfHostsKey = "cloudflare.cfHosts"
    private let refusedHostsKey = "cloudflare.refusedHosts"

    private static let challengeErrorTitleBytes = Data("challenge-error-title".utf8)
    private static let challengeErrorTextBytes = Data("challenge-error-text".utf8)
    private static let justAMomentBytes = Data("Just a moment".utf8)

    private static let strippedFetchHeaders: Set<String> = [
        "Cookie", "User-Agent", "Host", "Content-Length", "Accept-Encoding"
    ]
    private static let fetchJS = """
    try {
        const opts = { method: method, headers: headers, credentials: "include", redirect: "follow" };
        if (bodyB64 !== null) {
            opts.body = Uint8Array.from(atob(bodyB64), c => c.charCodeAt(0));
        }
        const res = await fetch(url, opts);
        const buf = new Uint8Array(await res.arrayBuffer());
        const chunk = 0x8000;
        const chunks = [];
        for (let i = 0; i < buf.length; i += chunk) {
            chunks.push(String.fromCharCode.apply(null, buf.subarray(i, i + chunk)));
        }
        const responseHeaders = {};
        res.headers.forEach((v, k) => { responseHeaders[k] = v; });
        return { status: res.status, headers: responseHeaders, bodyB64: btoa(chunks.join("")) };
    } catch (e) {
        return { error: String(e && e.message || e) };
    }
    """

    @MainActor private static let autoclickerUserScript = WKUserScript(
        source: TurnstileAutoclicker.script,
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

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
        let initialCFHosts = Set(UserDefaults.standard.stringArray(forKey: cfHostsKey) ?? [])
        let stored = UserDefaults.standard.dictionary(forKey: refusedHostsKey) as? [String: Double] ?? [:]
        let initialRefusedHosts = stored.mapValues { Date(timeIntervalSince1970: $0) }
        cfHosts = initialCFHosts
        urlSessionRefusedHosts = initialRefusedHosts
        hostState = HostStateCache(cfHosts: initialCFHosts, refusedHosts: initialRefusedHosts)
    }

    nonisolated func shouldHandle(response: HTTPURLResponse, data: Data) -> Bool {
        if let mitigated = response.value(forHTTPHeaderField: "cf-mitigated"),
           mitigated.caseInsensitiveCompare("challenge") == .orderedSame
        {
            return true
        }
        guard blockedStatusCodes.contains(response.statusCode) else {
            return false
        }
        let server = response.value(forHTTPHeaderField: "Server")
        guard server == "cloudflare" || server == "cloudflare-nginx" else {
            return false
        }
        // Fast raw-byte pre-scan avoids UTF-8 decode and SwiftSoup DOM parsing on non-challenge 403/429/503 responses.
        guard
            data.range(of: Self.challengeErrorTitleBytes) != nil
                || data.range(of: Self.challengeErrorTextBytes) != nil
                || data.range(of: Self.justAMomentBytes) != nil
        else {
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

    nonisolated func perform(
        request: URLRequest,
        sourceId: String? = nil,
        session: URLSession = .shared
    ) async throws -> (Data, URLResponse) {
        if let url = request.url, let host = url.host?.lowercased() {
            let status = hostState.status(for: host, ttl: urlSessionRefusedTTL)
            if status.expiredRefused {
                await clearExpiredRefusedHost(host)
            }
            if status.isRefused {
                return try await handle(request: request, sourceId: sourceId)
            }
            if status.isCFHost && !hasValidClearance(for: url) {
                await ensureClearance(for: request, sourceId: sourceId)
            }
        }
        let (data, response) = try await session.data(for: request)
        if
            let httpResponse = response as? HTTPURLResponse,
            shouldHandle(response: httpResponse, data: data)
        {
            return try await handle(request: request, sourceId: sourceId)
        }
        return (data, response)
    }

    private func clearExpiredRefusedHost(_ host: String) {
        if let marked = urlSessionRefusedHosts[host], Date().timeIntervalSince(marked) >= urlSessionRefusedTTL {
            urlSessionRefusedHosts[host] = nil
            persistRefusedHosts()
        }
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
            if let (data, response) = try? await fetchViaWebView(request) {
                if let httpResponse = response as? HTTPURLResponse,
                   shouldHandle(response: httpResponse, data: data) {
                    // Challenge returned; fall through to evict & re-solve once below.
                } else {
                    return (data, response)
                }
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

        let loadRequest = if let url = request.url {
            await AidokuRunner.Source.modify(url: url, request: request)
        } else {
            request
        }
        guard await addAndLoadWebView(for: request, loadRequest: loadRequest) else {
            throw HandleError.missingParentView
        }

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
            if !silent {
                pollTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 10_000_000_000)
                    guard !Task.isCancelled, let self else { return }
                    await self.showPopupIfAutoclickerUnseen()
                }
            }
        }
    }

    private func showPopupIfAutoclickerUnseen() async {
        guard finishContinuation != nil else { return }
        if !isSilent, !autoclickerSeen, !autoclickFailed, let request = currentChallengeRequest {
            LogManager.logger.log("[cloudflare] no autoclicker report; showing popup")
            await showPopup(for: request)
        }
    }

    private func finishChallenge(with result: Result<Void, Error> = .success(())) async {
        guard let continuation = finishContinuation else { return }
        let host = currentChallengeHost
        let succeeded: Bool
        if case .success = result {
            succeeded = true
        } else {
            succeeded = false
        }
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

        await MainActor.run {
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
    private func addAndLoadWebView(for request: URLRequest, loadRequest: URLRequest) -> Bool {
        guard let parentView else { return false }
        let userAgent = request.value(forHTTPHeaderField: "User-Agent")
        let config = WKWebViewConfiguration()
        if let userAgent, userAgent.contains("iPhone") || userAgent.contains("iPad") {
            config.defaultWebpagePreferences.preferredContentMode = .mobile
        }
        config.userContentController.addUserScript(Self.autoclickerUserScript)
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
        _ = webView.load(loadRequest)
        return true
    }

    @MainActor
    private func stashTransportWebView(_ webView: WKWebView, for host: String) {
        // Transport WebViews only execute fetchViaWebView; release the autoclicker handler & scripts.
        let controller = webView.configuration.userContentController
        controller.removeScriptMessageHandler(forName: autoclickerMessageName)
        controller.removeAllUserScripts()

        guard let parentView else {
            webView.stopLoading()
            webView.removeFromSuperview()
            return
        }
        if webView.superview !== parentView {
            parentView.addSubview(webView)
            pinOffScreen(webView, in: parentView)
        }
        if let old = transportWebViews[host], old !== webView {
            removeTransportWebView(for: host)
        }
        transportWebViews[host] = webView
        if transportWebViewOrder.last != host {
            transportWebViewOrder.removeAll { $0 == host }
            transportWebViewOrder.append(host)
        }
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
        guard let webView = transportWebViews[host] else { return nil }
        if transportWebViewOrder.last != host {
            transportWebViewOrder.removeAll { $0 == host }
            transportWebViewOrder.append(host)
        }
        return webView
    }

    nonisolated private func fetchViaWebView(_ request: URLRequest) async throws -> (Data, URLResponse) {
        guard let url = request.url, let host = url.host?.lowercased() else {
            throw HandleError.invalidRequest
        }
        guard let webView = await transportWebView(for: host) else {
            throw HandleError.solveFailed
        }
        var headers: [String: String] = [:]
        if let allHeaders = request.allHTTPHeaderFields {
            headers.reserveCapacity(allHeaders.count)
            for (key, value) in allHeaders where !Self.strippedFetchHeaders.contains(key) {
                headers[key] = value
            }
        }
        let bodyB64 = request.httpBody?.base64EncodedString()
        let raw = try await webView.callAsyncJavaScript(
            Self.fetchJS,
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
        guard await isActiveAndSolved(webView) else { return }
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
    private func isActiveAndSolved(_ webView: WKWebView) async -> Bool {
        guard activeWebView === webView else { return false }
        return !(await isChallengePage(webView))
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
        let defaultStore = WKWebsiteDataStore.default().httpCookieStore
        let webViewCookies: [HTTPCookie]
        let sourceStore: WKHTTPCookieStore?
        let sourceCookies: [HTTPCookie]
        if #available(iOS 17.0, *), let sourceId {
            let store = WKWebsiteDataStore.forSource(key: sourceId).httpCookieStore
            sourceStore = store
            async let defaultTask = defaultStore.allCookies()
            async let sourceTask = store.allCookies()
            (webViewCookies, sourceCookies) = await (defaultTask, sourceTask)
        } else {
            sourceStore = nil
            webViewCookies = await defaultStore.allCookies()
            sourceCookies = []
        }

        for cookie in HTTPCookieStorage.shared.cookies ?? []
        where cookie.name == "cf_clearance" && HTTPCookieStorage.hostMatches(host, cookieDomain: cookie.domain) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        let matching = webViewCookies.filter { HTTPCookieStorage.hostMatches(host, cookieDomain: $0.domain) }
        HTTPCookieStorage.shared.setCookies(matching, for: url, mainDocumentURL: url)
        if let sourceStore, let sourceId {
            // Source-owned webviews no longer use the default cookie store.
            // Share the new clearance into that source's isolated store.
            let staleClearance = sourceCookies.filter {
                $0.name == "cf_clearance" && HTTPCookieStorage.hostMatches(host, cookieDomain: $0.domain)
            }
            if !staleClearance.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for cookie in staleClearance {
                        group.addTask { @MainActor in
                            await sourceStore.deleteCookie(cookie)
                        }
                    }
                }
            }
            if !matching.isEmpty {
                await withTaskGroup(of: Void.self) { group in
                    for cookie in matching {
                        group.addTask { @MainActor in
                            await sourceStore.setCookie(cookie)
                        }
                    }
                }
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
        hostState.insertCFHost(host)
        UserDefaults.standard.set(Array(cfHosts), forKey: cfHostsKey)
    }

    private func markURLSessionRefused(_ host: String) {
        let now = Date()
        urlSessionRefusedHosts[host] = now
        hostState.setRefusedHost(host, date: now)
        persistRefusedHosts()
    }

    private func isURLSessionRefused(_ host: String) -> Bool {
        guard let marked = urlSessionRefusedHosts[host] else { return false }
        guard Date().timeIntervalSince(marked) < urlSessionRefusedTTL else {
            urlSessionRefusedHosts[host] = nil
            hostState.setRefusedHost(host, date: nil)
            persistRefusedHosts()
            return false
        }
        return true
    }

    private func persistRefusedHosts() {
        UserDefaults.standard.set(urlSessionRefusedHosts.mapValues { $0.timeIntervalSince1970 }, forKey: refusedHostsKey)
    }

    nonisolated private func hasValidClearance(for url: URL) -> Bool {
        guard let host = url.host else { return false }
        let minimum = Date().addingTimeInterval(60)
        for cookie in HTTPCookieStorage.shared.cookies ?? [] where cookie.name == "cf_clearance" {
            if HTTPCookieStorage.hostMatches(host, cookieDomain: cookie.domain),
               (cookie.expiresDate ?? .distantPast) > minimum
            {
                return true
            }
        }
        return false
    }

    nonisolated private func evictClearance(for url: URL, sourceId: String? = nil) async {
        guard let host = url.host?.lowercased() else { return }
        for cookie in HTTPCookieStorage.shared.cookies ?? []
        where cookie.name == "cf_clearance" && HTTPCookieStorage.hostMatches(host, cookieDomain: cookie.domain) {
            HTTPCookieStorage.shared.deleteCookie(cookie)
        }
        await evictWebKitClearance(for: host, sourceId: sourceId)
    }

    @MainActor
    private func evictWebKitClearance(for host: String, sourceId: String?) async {
        var stores = [WKWebsiteDataStore.default().httpCookieStore]
        if #available(iOS 17.0, *), let sourceId {
            stores.append(WKWebsiteDataStore.forSource(key: sourceId).httpCookieStore)
        }
        await withTaskGroup(of: Void.self) { group in
            for store in stores {
                group.addTask { @MainActor in
                    let stale = (await store.allCookies()).filter {
                        $0.name == "cf_clearance" && HTTPCookieStorage.hostMatches(host, cookieDomain: $0.domain)
                    }
                    guard !stale.isEmpty else { return }
                    await withTaskGroup(of: Void.self) { deleteGroup in
                        for cookie in stale {
                            deleteGroup.addTask { @MainActor in
                                await store.deleteCookie(cookie)
                            }
                        }
                    }
                }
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
    static func hostMatches(_ host: String, cookieDomain: String) -> Bool {
        var domain = cookieDomain[...]
        while domain.first == "." { domain = domain.dropFirst() }
        while domain.last == "." { domain = domain.dropLast() }
        guard !domain.isEmpty else { return false }

        let hostUTF8 = host.utf8
        let domainUTF8 = domain.utf8
        let hostCount = hostUTF8.count
        let domainCount = domainUTF8.count
        guard hostCount >= domainCount else { return false }

        var hIdx = hostUTF8.index(hostUTF8.endIndex, offsetBy: -domainCount)
        if hostCount > domainCount {
            let prevIdx = hostUTF8.index(before: hIdx)
            guard hostUTF8[prevIdx] == 0x2E else { return false }
        }
        var dIdx = domainUTF8.startIndex
        while dIdx < domainUTF8.endIndex {
            let hc = hostUTF8[hIdx]
            let dc = domainUTF8[dIdx]
            let hl = (hc >= 0x41 && hc <= 0x5A) ? hc + 32 : hc
            let dl = (dc >= 0x41 && dc <= 0x5A) ? dc + 32 : dc
            if hl != dl { return false }
            hostUTF8.formIndex(after: &hIdx)
            domainUTF8.formIndex(after: &dIdx)
        }
        return true
    }

    func allCookies(for url: URL) -> [HTTPCookie]? {
        guard let host = url.host else { return nil }
        return cookies?.filter { Self.hostMatches(host, cookieDomain: $0.domain) }
    }
}

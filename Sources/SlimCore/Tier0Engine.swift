import Compression
import Foundation

private final class RedirectGuardDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    let hardened: HardenedConfig

    init(hardened: HardenedConfig) {
        self.hardened = hardened
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if hardened.enabled {
            let target = request.url?.absoluteString ?? ""
            if !hardened.isURLAllowed(target) {
                completionHandler(nil)
                return
            }
        }
        completionHandler(request)
    }
}

public actor Tier0Engine {
    private struct TabState {
        var profile: String
        var history: [String]
        var historyIndex: Int
        var snapshot: SemanticSnapshot
        var formAction: String
        var formMethod: String
        var formValues: [String: String] // keyed by ref
    }

    private struct CacheEntry {
        let compressedHTML: Data
        let uncompressedSize: Int
        let finalURL: URL
        let storedAt: Date
        let etag: String?
        let lastModified: String?
    }

    private let vault: SessionVault
    private let hardened: HardenedConfig
    private let redirectDelegate: RedirectGuardDelegate?
    private let session: URLSession
    private var tabs: [String: TabState] = [:]
    private var cache: [String: CacheEntry] = [:]
    private var revalidatingKeys: Set<String> = []
    private var cacheEpoch: UInt64 = 0
    private let cacheTTL: TimeInterval = 45.0
    private let staleTTL: TimeInterval = 300.0
    private let maxCacheEntries = 32
    private let maxConcurrentPerHost = 3
    private var activePerHost: [String: Int] = [:]
    private var hostWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

    public init(vault: SessionVault, hardened: HardenedConfig = .disabled) {
        self.vault = vault
        self.hardened = hardened
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        config.httpMaximumConnectionsPerHost = 16
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpAdditionalHeaders = [
            "User-Agent": Self.userAgent,
            "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9",
            "Accept-Encoding": "gzip, deflate, br",
        ]
        if hardened.enabled {
            let delegate = RedirectGuardDelegate(hardened: hardened)
            self.redirectDelegate = delegate
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        } else {
            self.redirectDelegate = nil
            self.session = URLSession(configuration: config)
        }
    }

    public func prefetch(url: String, profile: String = "default") async -> Bool {
        let normalized = Self.normalizeURL(url)
        if hardened.enabled && !hardened.isURLAllowed(normalized) {
            return false
        }
        guard let targetURL = URL(string: normalized), targetURL.scheme != nil else { return false }
        return (try? await fetch(url: targetURL, profile: profile, method: "GET", body: nil, allowCache: true)) != nil
    }

    public func prefetchedCount() -> Int {
        let now = Date()
        return cache.values.filter { now.timeIntervalSince($0.storedAt) <= cacheTTL }.count
    }

    public func open(tabId: String, url: String, profile: String) async throws -> SemanticSnapshot {
        let normalized = Self.normalizeURL(url)
        if hardened.enabled && !hardened.isURLAllowed(normalized) {
            throw SlimError.invalidURL("Blocked by --bfc-hardened allowlist: \(normalized)")
        }
        guard let targetURL = URL(string: normalized), targetURL.scheme != nil else {
            throw SlimError.invalidURL(url)
        }

        let (html, finalURL, elapsedMs) = try await fetch(url: targetURL, profile: profile, method: "GET", body: nil, allowCache: true)
        let snap = HTMLDistiller.distill(html: html, baseURL: finalURL, tabId: tabId, loadTimeMs: elapsedMs)
        let (formAction, formMethod) = Self.extractPrimaryForm(from: html)

        if var existing = tabs[tabId] {
            if existing.historyIndex < existing.history.count - 1 {
                existing.history = Array(existing.history.prefix(existing.historyIndex + 1))
            }
            if existing.history.last != finalURL.absoluteString {
                existing.history.append(finalURL.absoluteString)
                existing.historyIndex = existing.history.count - 1
            }
            existing.profile = profile
            existing.snapshot = snap
            existing.formAction = formAction
            existing.formMethod = formMethod
            existing.formValues = [:]
            tabs[tabId] = existing
        } else {
            tabs[tabId] = TabState(
                profile: profile,
                history: [finalURL.absoluteString],
                historyIndex: 0,
                snapshot: snap,
                formAction: formAction,
                formMethod: formMethod,
                formValues: [:]
            )
        }
        return snap
    }

    public func snapshot(tabId: String) async throws -> SemanticSnapshot {
        guard let state = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        return state.snapshot
    }

    public func performAction(_ req: PageActionRequest) async throws -> (ok: Bool, message: String, snapshot: SemanticSnapshot) {
        guard var state = tabs[req.tabId] else {
            throw SlimError.tabNotFound(req.tabId)
        }

        switch req.kind {
        case .back:
            guard state.historyIndex > 0 else {
                return (false, "No previous page in history", state.snapshot)
            }
            state.historyIndex -= 1
            let dest = state.history[state.historyIndex]
            tabs[req.tabId] = state
            let snap = try await loadIntoExistingTab(tabId: req.tabId, urlString: dest, pushHistory: false)
            return (true, "Navigated back to \(dest)", snap)

        case .forward:
            guard state.historyIndex + 1 < state.history.count else {
                return (false, "No forward page in history", state.snapshot)
            }
            state.historyIndex += 1
            let dest = state.history[state.historyIndex]
            tabs[req.tabId] = state
            let snap = try await loadIntoExistingTab(tabId: req.tabId, urlString: dest, pushHistory: false)
            return (true, "Navigated forward to \(dest)", snap)

        case .reload:
            let dest = state.history[state.historyIndex]
            cache.removeValue(forKey: cacheKey(profile: state.profile, url: dest))
            let snap = try await loadIntoExistingTab(tabId: req.tabId, urlString: dest, pushHistory: false)
            return (true, "Reloaded \(dest)", snap)

        case .scroll:
            return (true, "Scrolled \(req.direction ?? "down") (Tier 0 full document already distilled)", state.snapshot)

        case .type:
            guard let ref = req.ref else {
                return (false, "Missing ref for type action", state.snapshot)
            }
            let text = req.text ?? ""
            var nodes = state.snapshot.nodes
            guard let idx = nodes.firstIndex(where: { $0.ref == ref }) else {
                return (false, "Element not found: \(ref)", state.snapshot)
            }
            state.formValues[ref] = text
            nodes[idx].value = text
            let updatedSnap = SemanticSnapshot(
                tabId: state.snapshot.tabId,
                url: state.snapshot.url,
                title: state.snapshot.title,
                tier: .tier0,
                nodes: nodes,
                markdown: state.snapshot.markdown,
                rawHTMLLength: state.snapshot.rawHTMLLength,
                needsJS: state.snapshot.needsJS,
                loadTimeMs: 0,
                metadata: state.snapshot.metadata
            )
            state.snapshot = updatedSnap
            tabs[req.tabId] = state

            if req.submit == true {
                let submitted = try await submitForm(tabId: req.tabId, triggerNode: nodes[idx])
                return (true, "Typed into \(ref) and submitted form", submitted)
            }
            return (true, "Typed into \(ref)", updatedSnap)

        case .select:
            guard let ref = req.ref else {
                return (false, "Missing ref for select action", state.snapshot)
            }
            let val = req.text ?? ""
            var nodes = state.snapshot.nodes
            guard let idx = nodes.firstIndex(where: { $0.ref == ref }) else {
                return (false, "Element not found: \(ref)", state.snapshot)
            }
            state.formValues[ref] = val
            nodes[idx].value = val
            let updatedSnap = SemanticSnapshot(
                tabId: state.snapshot.tabId,
                url: state.snapshot.url,
                title: state.snapshot.title,
                tier: .tier0,
                nodes: nodes,
                markdown: state.snapshot.markdown,
                rawHTMLLength: state.snapshot.rawHTMLLength,
                needsJS: state.snapshot.needsJS,
                loadTimeMs: 0,
                metadata: state.snapshot.metadata
            )
            state.snapshot = updatedSnap
            tabs[req.tabId] = state
            return (true, "Selected \"\(val)\" on \(ref)", updatedSnap)

        case .click:
            guard let ref = req.ref else {
                return (false, "Missing ref for click action", state.snapshot)
            }
            guard let node = state.snapshot.nodes.first(where: { $0.ref == ref }) else {
                return (false, "Element not found: \(ref)", state.snapshot)
            }
            if let href = node.href, !href.isEmpty {
                let snap = try await open(tabId: req.tabId, url: href, profile: state.profile)
                return (true, "Navigated to \(href)", snap)
            }
            if node.tag == "button" || node.inputType == "submit" || node.role == "button" {
                let snap = try await submitForm(tabId: req.tabId, triggerNode: node)
                return (true, "Submitted form via \(ref)", snap)
            }
            if node.role == "checkbox" || node.role == "radio" {
                var nodes = state.snapshot.nodes
                if let idx = nodes.firstIndex(where: { $0.ref == ref }) {
                    nodes[idx].checked = !(nodes[idx].checked ?? false)
                    state.formValues[ref] = (nodes[idx].checked == true) ? (nodes[idx].value ?? "on") : ""
                    let updatedSnap = SemanticSnapshot(
                        tabId: state.snapshot.tabId,
                        url: state.snapshot.url,
                        title: state.snapshot.title,
                        tier: .tier0,
                        nodes: nodes,
                        markdown: state.snapshot.markdown,
                        rawHTMLLength: state.snapshot.rawHTMLLength,
                        needsJS: state.snapshot.needsJS,
                        loadTimeMs: 0,
                        metadata: state.snapshot.metadata
                    )
                    state.snapshot = updatedSnap
                    tabs[req.tabId] = state
                    return (true, "Toggled \(ref)", updatedSnap)
                }
            }
            return (false, "Tier 0 cannot execute JS click handlers on \(ref); escalate to Tier 1/2", state.snapshot)
        }
    }

    public func close(tabId: String) {
        tabs.removeValue(forKey: tabId)
    }

    public func hasTab(_ tabId: String) -> Bool {
        tabs[tabId] != nil
    }

    public func currentURL(tabId: String) -> String? {
        tabs[tabId]?.snapshot.url
    }

    // MARK: - Networking & Form Submission

    private func loadIntoExistingTab(tabId: String, urlString: String, pushHistory: Bool) async throws -> SemanticSnapshot {
        guard var state = tabs[tabId], let url = URL(string: urlString) else {
            throw SlimError.tabNotFound(tabId)
        }
        let (html, finalURL, elapsedMs) = try await fetch(url: url, profile: state.profile, method: "GET", body: nil, allowCache: false)
        let snap = HTMLDistiller.distill(html: html, baseURL: finalURL, tabId: tabId, loadTimeMs: elapsedMs)
        let (formAction, formMethod) = Self.extractPrimaryForm(from: html)
        if pushHistory {
            state.history = Array(state.history.prefix(state.historyIndex + 1))
            state.history.append(finalURL.absoluteString)
            state.historyIndex = state.history.count - 1
        }
        state.snapshot = snap
        state.formAction = formAction
        state.formMethod = formMethod
        state.formValues = [:]
        tabs[tabId] = state
        return snap
    }

    private func submitForm(tabId: String, triggerNode: SemanticNode) async throws -> SemanticSnapshot {
        guard let state = tabs[tabId], let baseURL = URL(string: state.snapshot.url) else {
            throw SlimError.tabNotFound(tabId)
        }

        let actionAttr = state.formAction
        let methodAttr = state.formMethod

        let targetURL: URL
        if actionAttr.isEmpty {
            targetURL = baseURL
        } else {
            targetURL = URL(string: actionAttr, relativeTo: baseURL)?.absoluteURL ?? baseURL
        }

        // Collect query/body items from nodes that have values
        var items: [URLQueryItem] = []
        for node in state.snapshot.nodes {
            let fieldName = Self.fieldName(from: node)
            guard !fieldName.isEmpty else { continue }
            if let val = state.formValues[node.ref] ?? node.value {
                items.append(URLQueryItem(name: fieldName, value: val))
            }
        }
        let triggerName = Self.fieldName(from: triggerNode)
        if !triggerName.isEmpty, let triggerVal = triggerNode.value, !items.contains(where: { $0.name == triggerName }) {
            items.append(URLQueryItem(name: triggerName, value: triggerVal))
        }

        let (html, finalURL, elapsedMs): (String, URL, Double)
        if methodAttr == "POST" {
            var comps = URLComponents()
            comps.queryItems = items
            let bodyData = Data((comps.percentEncodedQuery ?? "").utf8)
            (html, finalURL, elapsedMs) = try await fetch(
                url: targetURL,
                profile: state.profile,
                method: "POST",
                body: bodyData,
                allowCache: false
            )
        } else {
            var comps = URLComponents(url: targetURL, resolvingAgainstBaseURL: true)
            if !items.isEmpty {
                comps?.queryItems = items
            }
            let getURL = comps?.url ?? targetURL
            (html, finalURL, elapsedMs) = try await fetch(
                url: getURL,
                profile: state.profile,
                method: "GET",
                body: nil,
                allowCache: false
            )
        }

        let snap = HTMLDistiller.distill(html: html, baseURL: finalURL, tabId: tabId, loadTimeMs: elapsedMs)
        let (nextFormAction, nextFormMethod) = Self.extractPrimaryForm(from: html)
        var updated = state
        updated.history = Array(updated.history.prefix(updated.historyIndex + 1))
        updated.history.append(finalURL.absoluteString)
        updated.historyIndex = updated.history.count - 1
        updated.snapshot = snap
        updated.formAction = nextFormAction
        updated.formMethod = nextFormMethod
        updated.formValues = [:]
        tabs[tabId] = updated
        return snap
    }

    public func clearCache() {
        cacheEpoch &+= 1
        cache.removeAll(keepingCapacity: false)
    }

    private static let formTagRegex = try? NSRegularExpression(pattern: "<form\\b([^>]*)>", options: [.caseInsensitive])

    private static func extractPrimaryForm(from html: String) -> (action: String, method: String) {
        guard let regex = formTagRegex else { return ("", "GET") }
        let ns = html as NSString
        guard let m = regex.firstMatch(in: html, range: NSRange(location: 0, length: min(ns.length, 65536))) else {
            return ("", "GET")
        }
        let attrsStr = ns.substring(with: m.range(at: 1))
        let action = extractAttr("action", from: attrsStr).map { HTMLDistiller.decodeEntities($0) } ?? ""
        let method = (extractAttr("method", from: attrsStr) ?? "GET").uppercased()
        return (action, method.isEmpty ? "GET" : method)
    }

    private static func lz4Compress(_ text: String) -> (Data, Int) {
        let src = Data(text.utf8)
        guard !src.isEmpty else { return (Data(), 0) }
        let dstCap = src.count + 64
        var dst = Data(count: dstCap)
        let written: Int = dst.withUnsafeMutableBytes { dstBuf in
            src.withUnsafeBytes { srcBuf in
                guard let d = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                      let s = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(d, dstCap, s, src.count, nil, COMPRESSION_LZ4)
            }
        }
        if written > 0 && written < src.count {
            dst.count = written
            return (dst, src.count)
        }
        return (src, -src.count) // negative signals uncompressed fallback
    }

    private static func lz4Decompress(_ data: Data, uncompressedSize: Int) -> String? {
        if uncompressedSize == 0 { return "" }
        if uncompressedSize < 0 {
            return String(data: data, encoding: .utf8)
        }
        var dst = Data(count: uncompressedSize)
        let written: Int = dst.withUnsafeMutableBytes { dstBuf in
            data.withUnsafeBytes { srcBuf in
                guard let d = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                      let s = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(d, uncompressedSize, s, data.count, nil, COMPRESSION_LZ4)
            }
        }
        guard written > 0 else { return nil }
        dst.count = written
        return String(data: dst, encoding: .utf8)
    }

    private func acquireHostSlot(_ host: String) async {
        let key = host.lowercased()
        let active = activePerHost[key, default: 0]
        if active < maxConcurrentPerHost {
            activePerHost[key] = active + 1
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            hostWaiters[key, default: []].append(continuation)
        }
    }

    private func releaseHostSlot(_ host: String) {
        let key = host.lowercased()
        if var waiters = hostWaiters[key], !waiters.isEmpty {
            let next = waiters.removeFirst()
            if waiters.isEmpty {
                hostWaiters.removeValue(forKey: key)
            } else {
                hostWaiters[key] = waiters
            }
            next.resume()
        } else {
            let current = activePerHost[key, default: 0]
            if current <= 1 {
                activePerHost.removeValue(forKey: key)
            } else {
                activePerHost[key] = current - 1
            }
        }
    }

    private func performRequestWithSlot(_ request: URLRequest, host: String) async throws -> (Data, URLResponse) {
        await acquireHostSlot(host)
        defer { releaseHostSlot(host) }
        return try await session.data(for: request)
    }

    private static func retryDelaySeconds(from httpResp: HTTPURLResponse?, attempt: Int) -> Double {
        if let raw = httpResp?.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespacesAndNewlines),
           let seconds = Double(raw),
           seconds.isFinite
        {
            return min(max(seconds, 0.2), 5.0)
        }
        return attempt == 0 ? 0.5 : 1.5
    }

    private func fetch(
        url: URL,
        profile: String,
        method: String,
        body: Data?,
        allowCache: Bool
    ) async throws -> (html: String, finalURL: URL, elapsedMs: Double) {
        if hardened.enabled && !hardened.isURLAllowed(url.absoluteString) {
            throw SlimError.invalidURL("Blocked by --bfc-hardened allowlist: \(url.absoluteString)")
        }
        let start = CFAbsoluteTimeGetCurrent()
        let key = cacheKey(profile: profile, url: url.absoluteString)
        if allowCache, method == "GET", let entry = cache[key] {
            let age = Date().timeIntervalSince(entry.storedAt)
            if age < cacheTTL,
               let html = Self.lz4Decompress(entry.compressedHTML, uncompressedSize: entry.uncompressedSize)
            {
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                return (html, entry.finalURL, elapsed)
            } else if age < staleTTL,
                      let html = Self.lz4Decompress(entry.compressedHTML, uncompressedSize: entry.uncompressedSize)
            {
                if revalidatingKeys.insert(key).inserted {
                    let etag = entry.etag
                    let lastModified = entry.lastModified
                    let epoch = cacheEpoch
                    Task(priority: .background) { [weak self] in
                        await self?.revalidateInBackground(
                            key: key,
                            url: url,
                            profile: profile,
                            etag: etag,
                            lastModified: lastModified,
                            epoch: epoch
                        )
                    }
                }
                let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                return (html, entry.finalURL, elapsed)
            }
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.assumesHTTP3Capable = true
        if let body {
            request.httpBody = body
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        }
        if allowCache, method == "GET", let existing = cache[key] {
            if let existingETag = existing.etag, !existingETag.isEmpty {
                request.setValue(existingETag, forHTTPHeaderField: "If-None-Match")
            }
            if let existingLastModified = existing.lastModified, !existingLastModified.isEmpty {
                request.setValue(existingLastModified, forHTTPHeaderField: "If-Modified-Since")
            }
        }

        await attachCookies(to: &request, url: url, profile: profile)

        let host = url.host ?? "unknown"
        let maxRetries = 2
        var data = Data()
        var response: URLResponse!
        var httpResp: HTTPURLResponse?

        for attempt in 0...maxRetries {
            let (respData, resp) = try await performRequestWithSlot(request, host: host)
            data = respData
            response = resp
            httpResp = resp as? HTTPURLResponse

            if let status = httpResp?.statusCode, (status == 429 || status == 503), attempt < maxRetries {
                let delay = Self.retryDelaySeconds(from: httpResp, attempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                continue
            }
            break
        }

        let finalURL = response.url ?? url

        if hardened.enabled {
            if let status = httpResp?.statusCode, (300..<400).contains(status),
               let location = httpResp?.value(forHTTPHeaderField: "Location")
            {
                let resolved = URL(string: location, relativeTo: finalURL)?.absoluteURL.absoluteString ?? location
                if !hardened.isURLAllowed(resolved) {
                    throw SlimError.invalidURL("Blocked redirect by --bfc-hardened allowlist: \(resolved)")
                }
            }
            if !hardened.isURLAllowed(finalURL.absoluteString) {
                throw SlimError.invalidURL("Blocked by --bfc-hardened allowlist: \(finalURL.absoluteString)")
            }
        }

        if let httpResp {
            await persistCookies(from: httpResp, finalURL: finalURL, profile: profile)
        }

        if allowCache, method == "GET", httpResp?.statusCode == 304,
           let existing = cache[key],
           let html = Self.lz4Decompress(existing.compressedHTML, uncompressedSize: existing.uncompressedSize)
        {
            let refreshedETag = httpResp?.value(forHTTPHeaderField: "ETag") ?? existing.etag
            let refreshedLastModified = httpResp?.value(forHTTPHeaderField: "Last-Modified") ?? existing.lastModified
            cache[key] = CacheEntry(
                compressedHTML: existing.compressedHTML,
                uncompressedSize: existing.uncompressedSize,
                finalURL: existing.finalURL,
                storedAt: Date(),
                etag: refreshedETag,
                lastModified: refreshedLastModified
            )
            let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            return (html, existing.finalURL, elapsed)
        }

        let html = String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? String(decoding: data, as: UTF8.self)

        if allowCache && method == "GET" && (httpResp == nil || (200..<300).contains(httpResp!.statusCode)) {
            let etag = httpResp?.value(forHTTPHeaderField: "ETag")
            let lastModified = httpResp?.value(forHTTPHeaderField: "Last-Modified")
            storeCacheEntry(key: key, html: html, finalURL: finalURL, etag: etag, lastModified: lastModified)
        }

        let elapsed = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return (html, finalURL, elapsed)
    }

    private func revalidateInBackground(
        key: String,
        url: URL,
        profile: String,
        etag: String?,
        lastModified: String?,
        epoch: UInt64
    ) async {
        defer { revalidatingKeys.remove(key) }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.assumesHTTP3Capable = true
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }
        await attachCookies(to: &request, url: url, profile: profile)

        let host = url.host ?? "unknown"
        guard let (data, response) = try? await performRequestWithSlot(request, host: host) else { return }
        let finalURL = response.url ?? url
        guard let httpResp = response as? HTTPURLResponse else { return }
        if hardened.enabled {
            if (300..<400).contains(httpResp.statusCode),
               let location = httpResp.value(forHTTPHeaderField: "Location")
            {
                let resolved = URL(string: location, relativeTo: finalURL)?.absoluteURL.absoluteString ?? location
                if !hardened.isURLAllowed(resolved) {
                    return
                }
            }
            if !hardened.isURLAllowed(finalURL.absoluteString) {
                return
            }
        }
        await persistCookies(from: httpResp, finalURL: finalURL, profile: profile)

        guard epoch == cacheEpoch else { return }

        if httpResp.statusCode == 304 {
            if let existing = cache[key] {
                let refreshedETag = httpResp.value(forHTTPHeaderField: "ETag") ?? existing.etag
                let refreshedLastModified = httpResp.value(forHTTPHeaderField: "Last-Modified") ?? existing.lastModified
                cache[key] = CacheEntry(
                    compressedHTML: existing.compressedHTML,
                    uncompressedSize: existing.uncompressedSize,
                    finalURL: existing.finalURL,
                    storedAt: Date(),
                    etag: refreshedETag,
                    lastModified: refreshedLastModified
                )
            }
        } else if (200..<300).contains(httpResp.statusCode) {
            let html = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .isoLatin1)
                ?? String(decoding: data, as: UTF8.self)
            let newETag = httpResp.value(forHTTPHeaderField: "ETag")
            let newLastModified = httpResp.value(forHTTPHeaderField: "Last-Modified")
            storeCacheEntry(key: key, html: html, finalURL: finalURL, etag: newETag, lastModified: newLastModified)
        }
    }

    private func storeCacheEntry(key: String, html: String, finalURL: URL, etag: String?, lastModified: String?) {
        if cache.count >= maxCacheEntries && cache[key] == nil {
            let now = Date()
            cache = cache.filter { now.timeIntervalSince($0.value.storedAt) < staleTTL }
            if cache.count >= maxCacheEntries,
               let oldestKey = cache.min(by: { $0.value.storedAt < $1.value.storedAt })?.key
            {
                cache.removeValue(forKey: oldestKey)
            }
        }
        let (compressed, rawSize) = Self.lz4Compress(html)
        cache[key] = CacheEntry(
            compressedHTML: compressed,
            uncompressedSize: rawSize,
            finalURL: finalURL,
            storedAt: Date(),
            etag: etag,
            lastModified: lastModified
        )
    }

    private func attachCookies(to request: inout URLRequest, url: URL, profile: String) async {
        guard let host = url.host else { return }
        let records = await vault.loadCookies(profile: profile, domain: host)
        let isHTTPS = url.scheme?.lowercased() == "https"
        let matching = records.filter { rec in
            if rec.secure && !isHTTPS { return false }
            let reqPath = url.path.isEmpty ? "/" : url.path
            return reqPath.hasPrefix(rec.path)
        }
        if !matching.isEmpty {
            let cookieHeader = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        }
    }

    private func persistCookies(from httpResp: HTTPURLResponse, finalURL: URL, profile: String) async {
        var stringHeaders: [String: String] = [:]
        for (k, v) in httpResp.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                stringHeaders[ks] = vs
            }
        }
        let httpCookies = HTTPCookie.cookies(withResponseHeaderFields: stringHeaders, for: finalURL)
        if !httpCookies.isEmpty {
            let records = httpCookies.map { CookieRecord(from: $0) }
            await vault.saveCookies(records, profile: profile)
        }
    }

    private func cacheKey(profile: String, url: String) -> String {
        "\(profile)|\(url)"
    }

    private static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") || trimmed.hasPrefix("about:") || trimmed.hasPrefix("data:") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private static func extractAttr(_ name: String, from attrs: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "\\b\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s\"'=<>`]+))",
            options: [.caseInsensitive]
        ) else { return nil }
        let ns = attrs as NSString
        guard let m = regex.firstMatch(in: attrs, range: NSRange(location: 0, length: ns.length)) else { return nil }
        for idx in 1...3 where m.range(at: idx).location != NSNotFound {
            return ns.substring(with: m.range(at: idx))
        }
        return nil
    }

    private static func fieldName(from node: SemanticNode) -> String {
        if let sel = node.selector,
           let range = sel.range(of: "[name=\"")
        {
            let rest = sel[range.upperBound...]
            if let end = rest.firstIndex(of: "\"") {
                return String(rest[..<end])
            }
        }
        return ""
    }
}

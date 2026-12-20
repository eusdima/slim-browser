import Foundation

public actor LightpandaEngine {
    private struct TabSession {
        let targetId: String
        let sessionId: String
        let profile: String
        var url: String
    }

    private struct ExtractPayload: Decodable {
        let title: String
        let url: String
        let nodes: [SemanticNode]
        let markdown: String
        let rawHTMLLength: Int
    }

    private struct ActionPayload: Decodable {
        let ok: Bool
        let message: String
    }

    private struct StoragePayload: Decodable {
        let origin: String
        let localStorage: [String: String]
        let sessionStorage: [String: String]
    }

    private let vault: SessionVault
    private let resolvedBinaryPath: String?
    private let port: UInt16
    private let hardened: HardenedConfig

    private var process: Process?
    private var cdp: LightpandaCDPClient?
    private var browserContexts: [String: String] = [:] // profile -> browserContextId
    private var tabs: [String: TabSession] = [:]        // tabId -> TabSession
    private var warmPool: [TabSession] = []             // pre-created about:blank targets for instant open
    private let targetWarmPoolSize = 1
    private var idleReaperTask: Task<Void, Never>?

    private static let blockedTrackerURLs: [String] = [
        "*doubleclick.net*",
        "*googlesyndication.com*",
        "*google-analytics.com*",
        "*googletagmanager.com*",
        "*connect.facebook.net*",
        "*hotjar.com*",
        "*segment.io*",
        "*mixpanel.com*",
        "*amplitude.com*",
        "*clarity.ms*",
        "*fullstory.com*",
        "*sentry.io*",
        "*datadoghq.com*",
        "*newrelic.com*",
        "*taboola.com*",
        "*outbrain.com*",
        "*criteo.*",
    ]

    public init(
        vault: SessionVault,
        binaryPath: String? = nil,
        port: UInt16 = SlimConstants.defaultLightpandaPort,
        hardened: HardenedConfig = .disabled
    ) {
        self.vault = vault
        self.port = port
        self.hardened = hardened
        self.resolvedBinaryPath = hardened.enabled ? nil : Self.locateBinary(override: binaryPath)
    }

    public nonisolated func isAvailable() -> Bool {
        guard !hardened.enabled else { return false }
        return resolvedBinaryPath != nil
    }

    public func processPID() -> Int32? {
        guard let proc = process, proc.isRunning else { return nil }
        return proc.processIdentifier
    }

    public func ensureRunning() async throws {
        if hardened.enabled {
            throw SlimError.engineUnavailable("Lightpanda CDP disabled in --bfc-hardened mode")
        }
        if let cdp, await cdp.isConnected {
            if process == nil || process?.isRunning == true {
                return
            }
        }

        // Check if a Lightpanda instance is already listening on this port
        if let wsURL = await fetchWebSocketDebuggerURL() {
            let client = LightpandaCDPClient(wsURL: wsURL)
            try await client.connect()
            self.cdp = client
            Task(priority: .utility) { [weak self] in
                await self?.replenishWarmPool(profile: "default")
            }
            return
        }

        guard let binary = resolvedBinaryPath else {
            throw SlimError.engineUnavailable("Lightpanda binary not found")
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: binary)
        proc.arguments = [
            "serve",
            "--host", "127.0.0.1",
            "--port", String(port),
            "--cdp-max-connections", "64",
            "--disable-metrics",
        ]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            throw SlimError.engineUnavailable("Failed to spawn Lightpanda: \(error.localizedDescription)")
        }
        self.process = proc

        // Poll /json/version until ready (up to 5s, 25ms cadence)
        var wsURL: URL?
        for _ in 0..<200 {
            if !proc.isRunning {
                throw SlimError.engineUnavailable("Lightpanda exited prematurely with status \(proc.terminationStatus)")
            }
            if let found = await fetchWebSocketDebuggerURL() {
                wsURL = found
                break
            }
            try await Task.sleep(for: .milliseconds(25))
        }

        guard let wsURL else {
            proc.terminate()
            self.process = nil
            throw SlimError.timeout("Lightpanda CDP endpoint did not become ready on port \(port)")
        }

        let client = LightpandaCDPClient(wsURL: wsURL)
        try await client.connect()
        self.cdp = client
        Task(priority: .utility) { [weak self] in
            await self?.replenishWarmPool(profile: "default")
        }
    }

    public func open(tabId: String, url: String, profile: String) async throws -> SemanticSnapshot {
        cancelIdleReaper()
        let start = CFAbsoluteTimeGetCurrent()
        do {
            return try await openOnce(tabId: tabId, url: url, profile: profile, start: start)
        } catch {
            guard await isDisconnectError(error) else { throw error }
            tabs.removeValue(forKey: tabId)
            try await resetAndReconnectCDP()
            return try await openOnce(tabId: tabId, url: url, profile: profile, start: start)
        }
    }

    private func openOnce(tabId: String, url: String, profile: String, start: CFAbsoluteTime) async throws -> SemanticSnapshot {
        try await ensureRunning()
        guard let cdp else { throw SlimError.engineUnavailable("CDP client unavailable") }

        let normalized = Self.normalizeURL(url)
        guard let targetURL = URL(string: normalized), targetURL.scheme != nil else {
            throw SlimError.invalidURL(url)
        }

        let tab: TabSession
        if let existing = tabs[tabId], existing.profile == profile {
            tab = existing
        } else {
            if tabs[tabId] != nil {
                await close(tabId: tabId)
                cancelIdleReaper()
            }
            if let idx = warmPool.firstIndex(where: { $0.profile == profile }) {
                tab = warmPool.remove(at: idx)
                tabs[tabId] = tab
                Task(priority: .utility) { [weak self] in
                    await self?.replenishWarmPool(profile: profile)
                }
            } else {
                tab = try await createFreshTarget(profile: profile, cdp: cdp)
                tabs[tabId] = tab
                Task(priority: .utility) { [weak self] in
                    await self?.replenishWarmPool(profile: profile)
                }
            }
        }

        // Sync cookies from SessionVault into Lightpanda before navigation
        await injectCookies(for: targetURL, profile: profile, sessionId: tab.sessionId, cdp: cdp)

        // Register navigation completion waiter before calling Page.navigate
        let navWaiter = await cdp.prepareNavigationWait(sessionId: tab.sessionId)
        _ = try await cdp.send(
            method: "Page.navigate",
            params: ["url": normalized],
            sessionId: tab.sessionId
        )
        await cdp.waitForNavigation(waiterId: navWaiter, sessionId: tab.sessionId, timeoutSeconds: 12.0)

        // Restore origin localStorage/sessionStorage if stored in vault
        if let origin = Self.origin(of: targetURL),
           let stored = await vault.loadOriginStorage(profile: profile, origin: origin),
           (!stored.localStorage.isEmpty || !stored.sessionStorage.isEmpty)
        {
            let importJS = SemanticScript.importStorageScript(local: stored.localStorage, session: stored.sessionStorage)
            _ = try? await evalRaw(sessionId: tab.sessionId, script: importJS, cdp: cdp)
        }

        var snap = try await extractSnapshot(tabId: tabId, sessionId: tab.sessionId, fallbackURL: normalized, start: start, cdp: cdp)
        if snap.nodes.isEmpty && snap.markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Single brief retry for async CSR hydration
            try? await Task.sleep(for: .milliseconds(30))
            snap = try await extractSnapshot(tabId: tabId, sessionId: tab.sessionId, fallbackURL: normalized, start: start, cdp: cdp)
        }
        tabs[tabId]?.url = snap.url
        return snap
    }

    public func snapshot(tabId: String) async throws -> SemanticSnapshot {
        let start = CFAbsoluteTimeGetCurrent()
        guard let tab = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        guard let cdp else {
            throw SlimError.engineUnavailable("Lightpanda CDP not connected")
        }
        let snap = try await extractSnapshot(tabId: tabId, sessionId: tab.sessionId, fallbackURL: tab.url, start: start, cdp: cdp)
        tabs[tabId]?.url = snap.url
        return snap
    }

    public func performAction(_ req: PageActionRequest) async throws -> (ok: Bool, message: String, snapshot: SemanticSnapshot) {
        let start = CFAbsoluteTimeGetCurrent()
        do {
            return try await performActionOnce(req, start: start)
        } catch {
            guard await isDisconnectError(error), let savedTab = tabs[req.tabId] else { throw error }
            tabs.removeValue(forKey: req.tabId)
            try await resetAndReconnectCDP()
            _ = try await openOnce(tabId: req.tabId, url: savedTab.url, profile: savedTab.profile, start: start)
            return try await performActionOnce(req, start: start)
        }
    }

    private func performActionOnce(_ req: PageActionRequest, start: CFAbsoluteTime) async throws -> (ok: Bool, message: String, snapshot: SemanticSnapshot) {
        guard let tab = tabs[req.tabId] else {
            throw SlimError.tabNotFound(req.tabId)
        }
        guard let cdp else {
            throw SlimError.engineUnavailable("Lightpanda CDP not connected")
        }

        let isNavAction = (req.kind == .click || req.kind == .back || req.kind == .forward || req.kind == .reload || req.submit == true)
        let navWaiter: UUID? = isNavAction ? await cdp.prepareNavigationWait(sessionId: tab.sessionId) : nil

        let script = SemanticScript.actionScript(
            kind: req.kind,
            ref: req.ref,
            text: req.text,
            submit: req.submit ?? false,
            direction: req.direction
        )
        let rawResult = try await evalRaw(sessionId: tab.sessionId, script: script, cdp: cdp)
        var ok = true
        var message = "Action completed"
        if let data = rawResult.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(ActionPayload.self, from: data)
        {
            ok = decoded.ok
            message = decoded.message
        }

        // Event-driven navigation settle (40ms cap) for nav actions, 15ms micro-settle for input/scroll
        if let navWaiter {
            await cdp.waitForNavigation(waiterId: navWaiter, sessionId: tab.sessionId, timeoutSeconds: 0.04)
        } else {
            try? await Task.sleep(for: .milliseconds(15))
        }

        let snap = try await extractSnapshot(tabId: req.tabId, sessionId: tab.sessionId, fallbackURL: tab.url, start: start, cdp: cdp)
        tabs[req.tabId]?.url = snap.url
        return (ok, message, snap)
    }

    public func evaluate(tabId: String, script: String) async throws -> String {
        guard let tab = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        guard let cdp else {
            throw SlimError.engineUnavailable("Lightpanda CDP not connected")
        }
        return try await evalRaw(sessionId: tab.sessionId, script: script, cdp: cdp)
    }

    public func syncToVault(tabId: String, profile: String) async {
        guard let tab = tabs[tabId], let cdp else { return }

        // Export cookies via CDP Network.getCookies
        let params: [String: any Sendable] = tab.url.hasPrefix("http") ? ["urls": [tab.url]] : [:]
        if let resp = try? await cdp.send(method: "Network.getCookies", params: params, sessionId: tab.sessionId),
           let dict = Self.jsonDict(resp),
           let rawCookies = dict["cookies"] as? [[String: Any]]
        {
            let records: [CookieRecord] = rawCookies.compactMap { c in
                guard let name = c["name"] as? String,
                      let value = c["value"] as? String,
                      let domain = c["domain"] as? String
                else { return nil }
                let path = (c["path"] as? String) ?? "/"
                let expNum = c["expires"] as? Double
                let expires = (expNum != nil && expNum! > 0) ? expNum : nil
                let httpOnly = (c["httpOnly"] as? Bool) ?? false
                let secure = (c["secure"] as? Bool) ?? false
                let sameSite = c["sameSite"] as? String
                return CookieRecord(
                    name: name,
                    value: value,
                    domain: domain,
                    path: path,
                    expires: expires,
                    httpOnly: httpOnly,
                    secure: secure,
                    sameSite: sameSite
                )
            }
            if !records.isEmpty {
                await vault.saveCookies(records, profile: profile)
            }
        }

        // Export localStorage / sessionStorage
        if let rawStorage = try? await evalRaw(sessionId: tab.sessionId, script: SemanticScript.exportStorageScript, cdp: cdp),
           let data = rawStorage.data(using: .utf8),
           let payload = try? JSONDecoder().decode(StoragePayload.self, from: data),
           !payload.origin.isEmpty,
           payload.origin != "null",
           (!payload.localStorage.isEmpty || !payload.sessionStorage.isEmpty)
        {
            let storage = OriginStorage(
                origin: payload.origin,
                localStorage: payload.localStorage,
                sessionStorage: payload.sessionStorage
            )
            await vault.saveOriginStorage(storage, profile: profile)
        }
    }

    public func close(tabId: String) async {
        guard let tab = tabs.removeValue(forKey: tabId) else { return }
        if let cdp {
            _ = try? await cdp.send(method: "Target.closeTarget", params: ["targetId": tab.targetId])
        }
        if tabs.isEmpty {
            scheduleIdleReaperIfNeeded()
        }
    }

    public func shutdown() async {
        cancelIdleReaper()
        let allTabs = tabs
        tabs.removeAll()
        warmPool.removeAll()
        if let cdp {
            for (_, tab) in allTabs {
                _ = try? await cdp.send(method: "Target.closeTarget", params: ["targetId": tab.targetId])
            }
            await cdp.disconnect()
            self.cdp = nil
        }
        browserContexts.removeAll()
        if let proc = process {
            if proc.isRunning {
                proc.terminate()
            }
            self.process = nil
        }
    }

    // MARK: - Idle Reaper & CDP Reconnect

    private func cancelIdleReaper() {
        idleReaperTask?.cancel()
        idleReaperTask = nil
    }

    private func scheduleIdleReaperIfNeeded() {
        guard tabs.isEmpty else { return }
        cancelIdleReaper()
        idleReaperTask = Task(priority: .utility) { [weak self] in
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            await self?.reapIfIdle()
        }
    }

    private func reapIfIdle() async {
        guard tabs.isEmpty else { return }
        idleReaperTask = nil
        await shutdown()
    }

    private func isDisconnectError(_ error: Error) async -> Bool {
        if let cdp = self.cdp, !(await cdp.isConnected) {
            return true
        }
        if case SlimError.engineUnavailable(let msg) = error,
           msg.localizedCaseInsensitiveContains("WebSocket")
           || msg.localizedCaseInsensitiveContains("not connected")
           || msg.localizedCaseInsensitiveContains("disconnected")
        {
            return true
        }
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain || nsErr.domain == NSPOSIXErrorDomain {
            return true
        }
        return false
    }

    private func resetAndReconnectCDP() async throws {
        if let old = cdp {
            await old.disconnect()
        }
        self.cdp = nil
        self.warmPool.removeAll()
        self.browserContexts.removeAll()
        try await ensureRunning()
    }

    // MARK: - Helpers

    private func browserContextId(for profile: String, cdp: LightpandaCDPClient) async throws -> String? {
        if let existing = browserContexts[profile] {
            return existing
        }
        if let resp = try? await cdp.send(method: "Target.createBrowserContext", params: [:]),
           let ctxId = Self.stringValue(resp, at: ["browserContextId"])
        {
            browserContexts[profile] = ctxId
            return ctxId
        }
        return nil
    }

    private func createFreshTarget(profile: String, cdp: LightpandaCDPClient) async throws -> TabSession {
        let ctxId = try await browserContextId(for: profile, cdp: cdp)
        var createParams: [String: any Sendable] = ["url": "about:blank"]
        if let ctxId {
            createParams["browserContextId"] = ctxId
        }
        let createResp = try await cdp.send(method: "Target.createTarget", params: createParams)
        guard let targetId = Self.stringValue(createResp, at: ["targetId"]) else {
            throw SlimError.protocolError("Target.createTarget missing targetId")
        }
        let attachResp = try await cdp.send(
            method: "Target.attachToTarget",
            params: ["targetId": targetId, "flatten": true]
        )
        guard let sessionId = Self.stringValue(attachResp, at: ["sessionId"]) else {
            throw SlimError.protocolError("Target.attachToTarget missing sessionId")
        }
        _ = try? await cdp.send(method: "Page.enable", params: [:], sessionId: sessionId)
        _ = try? await cdp.send(method: "Network.enable", params: [:], sessionId: sessionId)
        _ = try? await cdp.send(
            method: "Network.setBlockedURLs",
            params: ["urls": Self.blockedTrackerURLs],
            sessionId: sessionId
        )
        return TabSession(targetId: targetId, sessionId: sessionId, profile: profile, url: "about:blank")
    }

    public func replenishWarmPool(profile: String = "default") async {
        cancelIdleReaper()
        guard isAvailable() else { return }
        guard (try? await ensureRunning()) != nil, let cdp else { return }
        let current = warmPool.filter { $0.profile == profile }.count
        guard current < targetWarmPoolSize else { return }
        for _ in current..<targetWarmPoolSize {
            if let fresh = try? await createFreshTarget(profile: profile, cdp: cdp) {
                warmPool.append(fresh)
            }
        }
    }

    private func injectCookies(for url: URL, profile: String, sessionId: String, cdp: LightpandaCDPClient) async {
        guard let host = url.host else { return }
        let cookies = await vault.loadCookies(profile: profile, domain: host)
        for c in cookies {
            var params: [String: any Sendable] = [
                "name": c.name,
                "value": c.value,
                "domain": c.domain,
                "path": c.path,
                "httpOnly": c.httpOnly,
                "secure": c.secure,
            ]
            if let exp = c.expires, exp > 0 {
                params["expires"] = exp
            }
            if let sameSite = c.sameSite {
                params["sameSite"] = sameSite
            }
            _ = try? await cdp.send(method: "Network.setCookie", params: params, sessionId: sessionId)
        }
    }

    private func extractSnapshot(
        tabId: String,
        sessionId: String,
        fallbackURL: String,
        start: CFAbsoluteTime,
        cdp: LightpandaCDPClient
    ) async throws -> SemanticSnapshot {
        let raw = try await evalRaw(sessionId: sessionId, script: SemanticScript.extractScript, cdp: cdp)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        guard let data = raw.data(using: .utf8),
              let payload = try? JSONDecoder().decode(ExtractPayload.self, from: data)
        else {
            return SemanticSnapshot(
                tabId: tabId,
                url: fallbackURL,
                title: "",
                tier: .tier1,
                nodes: [],
                markdown: raw,
                rawHTMLLength: raw.utf8.count,
                needsJS: false,
                loadTimeMs: elapsedMs
            )
        }

        return SemanticSnapshot(
            tabId: tabId,
            url: payload.url.isEmpty ? fallbackURL : payload.url,
            title: payload.title,
            tier: .tier1,
            nodes: payload.nodes,
            markdown: payload.markdown,
            rawHTMLLength: payload.rawHTMLLength,
            needsJS: false,
            loadTimeMs: elapsedMs
        )
    }

    private func evalRaw(sessionId: String, script: String, cdp: LightpandaCDPClient) async throws -> String {
        let respData = try await cdp.send(
            method: "Runtime.evaluate",
            params: [
                "expression": script,
                "returnByValue": true,
                "awaitPromise": true,
            ],
            sessionId: sessionId
        )
        guard let dict = Self.jsonDict(respData) else { return "" }
        if let exception = dict["exceptionDetails"] as? [String: Any] {
            let text = (exception["text"] as? String) ?? "JS evaluation exception"
            throw SlimError.actionFailed(text)
        }
        guard let resultObj = dict["result"] as? [String: Any] else { return "" }
        if let val = resultObj["value"] {
            if let str = val as? String { return str }
            if let num = val as? NSNumber { return num.stringValue }
            if let jsonData = try? JSONSerialization.data(withJSONObject: val),
               let jsonStr = String(data: jsonData, encoding: .utf8)
            {
                return jsonStr
            }
            return String(describing: val)
        }
        return (resultObj["description"] as? String) ?? ""
    }

    private func fetchWebSocketDebuggerURL() async -> URL? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/json/version") else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 0.8
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let dict = Self.jsonDict(data),
              let wsStr = dict["webSocketDebuggerUrl"] as? String,
              let wsURL = URL(string: wsStr)
        else { return nil }
        return wsURL
    }

    private static func locateBinary(override: String?) -> String? {
        let fm = FileManager.default
        var candidates: [String] = []
        if let override, !override.isEmpty {
            candidates.append(override)
        }
        if let envPath = ProcessInfo.processInfo.environment["SLIM_LIGHTPANDA_PATH"], !envPath.isEmpty {
            candidates.append(envPath)
        }
        candidates.append(fm.currentDirectoryPath + "/bin/lightpanda")
        if let exePath = Bundle.main.executablePath {
            let exeURL = URL(fileURLWithPath: exePath).resolvingSymlinksInPath()
            let exeDir = exeURL.deletingLastPathComponent().path
            candidates.append(exeDir + "/lightpanda")
            candidates.append(exeDir + "/bin/lightpanda")
            candidates.append(exeURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("bin/lightpanda").path)
        }
        let appSupportPath = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/slim-browser/lightpanda").path
        candidates.append(appSupportPath)
        candidates.append("/opt/homebrew/bin/lightpanda")
        candidates.append("/usr/local/bin/lightpanda")
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                candidates.append(String(dir) + "/lightpanda")
            }
        }
        for path in candidates {
            if fm.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    private static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") || trimmed.hasPrefix("about:") || trimmed.hasPrefix("data:") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private static func origin(of url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private static func jsonDict(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func stringValue(_ data: Data, at path: [String]) -> String? {
        guard var cur = jsonDict(data) else { return nil }
        for (i, key) in path.enumerated() {
            if i == path.count - 1 {
                return cur[key] as? String
            }
            guard let next = cur[key] as? [String: Any] else { return nil }
            cur = next
        }
        return nil
    }
}

// MARK: - Native URLSessionWebSocketTask Multiplexed CDP Client

private actor LightpandaCDPClient {
    private let wsURL: URL
    private let session: URLSession
    private var task: URLSessionWebSocketTask?
    private var receiveLoopTask: Task<Void, Never>?
    private var nextId: Int = 1

    private var pendingRPC: [Int: CheckedContinuation<Data, Error>] = [:]
    private var navWaiters: [String: [UUID: CheckedContinuation<Void, Never>]] = [:]
    private var navCompletedEarly: Set<String> = []
    private var navActiveSessions: Set<String> = []

    var isConnected: Bool {
        task != nil
    }

    init(wsURL: URL) {
        self.wsURL = wsURL
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        self.session = URLSession(configuration: config)
    }

    func connect() async throws {
        disconnect()
        let wsTask = session.webSocketTask(with: wsURL)
        wsTask.maximumMessageSize = 16 * 1024 * 1024
        wsTask.resume()
        self.task = wsTask

        self.receiveLoopTask = Task { [weak self] in
            await self?.runReceiveLoop(wsTask: wsTask)
        }
    }

    func disconnect() {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil

        let err = SlimError.engineUnavailable("CDP WebSocket disconnected")
        for (_, cont) in pendingRPC {
            cont.resume(throwing: err)
        }
        pendingRPC.removeAll()

        for (_, map) in navWaiters {
            for (_, cont) in map {
                cont.resume()
            }
        }
        navWaiters.removeAll()
        navCompletedEarly.removeAll()
        navActiveSessions.removeAll()
    }

    func send(method: String, params: [String: any Sendable] = [:], sessionId: String? = nil) async throws -> Data {
        guard let task else {
            throw SlimError.engineUnavailable("CDP WebSocket is not connected")
        }
        let id = nextId
        nextId += 1

        var payload: [String: Any] = [
            "id": id,
            "method": method,
        ]
        if !params.isEmpty {
            payload["params"] = params
        }
        if let sessionId {
            payload["sessionId"] = sessionId
        }

        let jsonData = try JSONSerialization.data(withJSONObject: payload)
        guard let jsonText = String(data: jsonData, encoding: .utf8) else {
            throw SlimError.protocolError("Failed to encode CDP request")
        }

        return try await withCheckedThrowingContinuation { cont in
            pendingRPC[id] = cont
            Task {
                do {
                    try await task.send(.string(jsonText))
                } catch {
                    self.failPending(id: id, error: error)
                }
            }
        }
    }

    func prepareNavigationWait(sessionId: String) -> UUID {
        navCompletedEarly.remove(sessionId)
        navActiveSessions.insert(sessionId)
        return UUID()
    }

    func waitForNavigation(waiterId: UUID, sessionId: String, timeoutSeconds: Double) async {
        if navCompletedEarly.remove(sessionId) != nil {
            return
        }

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            var map = navWaiters[sessionId] ?? [:]
            map[waiterId] = cont
            navWaiters[sessionId] = map

            Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                await self?.completeNavWaiter(sessionId: sessionId, waiterId: waiterId)
            }
        }
    }

    private func completeNavWaiter(sessionId: String, waiterId: UUID) {
        if let cont = navWaiters[sessionId]?.removeValue(forKey: waiterId) {
            if navWaiters[sessionId]?.isEmpty == true {
                navWaiters.removeValue(forKey: sessionId)
                navActiveSessions.remove(sessionId)
            }
            cont.resume()
        }
    }

    private func failPending(id: Int, error: Error) {
        if let cont = pendingRPC.removeValue(forKey: id) {
            cont.resume(throwing: error)
        }
    }

    private func runReceiveLoop(wsTask: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await wsTask.receive()
                let data: Data
                switch message {
                case .string(let text):
                    data = Data(text.utf8)
                case .data(let raw):
                    data = raw
                @unknown default:
                    continue
                }
                handleIncoming(data: data)
            } catch {
                disconnect()
                return
            }
        }
    }

    private func handleIncoming(data: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return
        }

        if let id = obj["id"] as? Int {
            guard let cont = pendingRPC.removeValue(forKey: id) else { return }
            if let errObj = obj["error"] as? [String: Any] {
                let msg = (errObj["message"] as? String) ?? "CDP error"
                cont.resume(throwing: SlimError.protocolError(msg))
                return
            }
            let resultObj = obj["result"] ?? [String: Any]()
            let resultData = (try? JSONSerialization.data(withJSONObject: resultObj)) ?? Data("{}".utf8)
            cont.resume(returning: resultData)
            return
        }

        if let method = obj["method"] as? String,
           let sessionId = obj["sessionId"] as? String,
           (method == "Page.domContentEventFired"
            || method == "Page.loadEventFired"
            || method == "Page.frameStoppedLoading")
        {
            if let map = navWaiters.removeValue(forKey: sessionId), !map.isEmpty {
                navActiveSessions.remove(sessionId)
                for (_, cont) in map {
                    cont.resume()
                }
            } else if navActiveSessions.remove(sessionId) != nil {
                navCompletedEarly.insert(sessionId)
            }
        }
    }
}

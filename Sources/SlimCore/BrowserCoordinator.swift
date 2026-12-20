import Foundation
import UserNotifications

// MARK: - Browser Coordinator (Unified Tier Routing, HITL & RAM Governor)

public actor BrowserCoordinator {
    public let vault: SessionVault
    public let memoryMonitor: MemoryMonitor
    public let hardened: HardenedConfig

    private let tier0: Tier0Engine
    private let lightpanda: LightpandaEngine
    private let webkit: WebKitEngine
    private let prewarmEngine: PrewarmEngine

    private var tabs: [String: TabInfo] = [:]
    private var lastSnapshots: [String: SemanticSnapshot] = [:]
    private var takeoverContinuations: [String: CheckedContinuation<TakeoverResponse, Never>] = [:]
    private var takeoverTimeouts: [String: Task<Void, Never>] = [:]
    private var onStateChanged: (@Sendable () -> Void)?

    public init(
        vault: SessionVault,
        memoryMonitor: MemoryMonitor,
        webkit: WebKitEngine,
        lightpandaBinaryPath: String? = nil,
        lightpandaPort: UInt16 = SlimConstants.defaultLightpandaPort,
        hardened: HardenedConfig = .disabled
    ) {
        self.vault = vault
        self.memoryMonitor = memoryMonitor
        self.hardened = hardened
        self.tier0 = Tier0Engine(vault: vault, hardened: hardened)
        self.lightpanda = LightpandaEngine(vault: vault, binaryPath: lightpandaBinaryPath, port: lightpandaPort, hardened: hardened)
        self.webkit = webkit
        self.prewarmEngine = PrewarmEngine()
    }

    public static func create(
        dbPath: String = SessionVault.defaultDBPath(),
        ramBudgetMB: UInt64 = SlimConstants.defaultRAMBudgetMB,
        lightpandaBinaryPath: String? = nil,
        lightpandaPort: UInt16 = SlimConstants.defaultLightpandaPort,
        hardened: HardenedConfig = .disabled
    ) async throws -> BrowserCoordinator {
        let vault = try SessionVault(dbPath: dbPath)
        let monitor = MemoryMonitor(ramBudgetMB: ramBudgetMB)
        let webkit = await MainActor.run { WebKitEngine(vault: vault, hardened: hardened) }
        let coordinator = BrowserCoordinator(
            vault: vault,
            memoryMonitor: monitor,
            webkit: webkit,
            lightpandaBinaryPath: lightpandaBinaryPath,
            lightpandaPort: lightpandaPort,
            hardened: hardened
        )
        await coordinator.start()
        return coordinator
    }

    public func setStateChangeHandler(_ handler: (@Sendable () -> Void)?) {
        self.onStateChanged = handler
    }

    public func start() async {
        // Restore previously hibernated tabs lazily (0 MB RAM!)
        let hibernated = await vault.loadAllHibernatedTabs()
        for item in hibernated {
            tabs[item.tabId] = TabInfo(
                id: item.tabId,
                profile: item.profile,
                url: item.url,
                title: item.title,
                tier: item.tier,
                status: .hibernated,
                pauseReason: nil,
                createdAt: item.updatedAt,
                lastAccessedAt: item.updatedAt,
                accessCount: 1,
                estimatedMemoryBytes: 0
            )
        }

        // Hook macOS kernel memory pressure notifications -> automatic RAM governance
        memoryMonitor.startMemoryPressureMonitor { [weak self] in
            guard let self else { return }
            Task {
                await self.enforceRAMBudget(excludingTabId: nil)
            }
        }

        // Auto-prewarm persisted routes in the background on E-cores (.utility QoS)
        let rawSavedRoutes = await prewarmEngine.getPersistedRoutes()
        let savedRoutes = hardened.enabled ? rawSavedRoutes.filter { hardened.isURLAllowed($0) } : rawSavedRoutes
        if !savedRoutes.isEmpty {
            Task(priority: .utility) { [weak self] in
                _ = await self?.prewarm(PrewarmRequest(urls: savedRoutes, prefetchTier0: true, persist: false))
            }
        }
        notifyStateChanged()
    }

    // MARK: - Open & Smart Tier Routing

    public func open(_ req: OpenRequest) async throws -> OpenResponse {
        let normalizedURL = Self.normalizeURL(req.url)
        if hardened.enabled && !hardened.isURLAllowed(normalizedURL) {
            throw SlimError.invalidURL("Blocked by --bfc-hardened allowlist: \(normalizedURL)")
        }
        guard URL(string: normalizedURL)?.scheme != nil else {
            throw SlimError.invalidURL(req.url)
        }

        let tabId = req.tabId ?? String(UUID().uuidString.prefix(8)).lowercased()
        let profile = (req.profile?.isEmpty == false) ? req.profile! : "default"
        let requested = req.tier ?? .auto
        let previousURL = tabs[tabId]?.url

        // If reusing an existing tab, clean up any old engine state if switching tiers
        if let existing = tabs[tabId], existing.status == .hibernated {
            await vault.deleteHibernatedTab(tabId: tabId)
        }

        let snapshot: SemanticSnapshot
        switch requested {
        case .auto:
            let t0Snap = try await tier0.open(tabId: tabId, url: normalizedURL, profile: profile)
            if t0Snap.needsJS {
                await tier0.close(tabId: tabId)
                if lightpanda.isAvailable() {
                    do {
                        snapshot = try await lightpanda.open(tabId: tabId, url: normalizedURL, profile: profile)
                    } catch {
                        await lightpanda.close(tabId: tabId)
                        snapshot = try await webkit.open(tabId: tabId, url: normalizedURL, profile: profile, interactionState: nil)
                    }
                } else {
                    snapshot = try await webkit.open(tabId: tabId, url: normalizedURL, profile: profile, interactionState: nil)
                }
            } else {
                snapshot = t0Snap
            }

        case .tier0:
            await closeFromOtherEngines(tabId: tabId, keeping: .tier0)
            snapshot = try await tier0.open(tabId: tabId, url: normalizedURL, profile: profile)

        case .tier1:
            if lightpanda.isAvailable() {
                await closeFromOtherEngines(tabId: tabId, keeping: .tier1)
                do {
                    snapshot = try await lightpanda.open(tabId: tabId, url: normalizedURL, profile: profile)
                } catch {
                    await lightpanda.close(tabId: tabId)
                    snapshot = try await webkit.open(tabId: tabId, url: normalizedURL, profile: profile, interactionState: nil)
                }
            } else {
                await closeFromOtherEngines(tabId: tabId, keeping: .tier2)
                snapshot = try await webkit.open(tabId: tabId, url: normalizedURL, profile: profile, interactionState: nil)
            }

        case .tier2:
            await closeFromOtherEngines(tabId: tabId, keeping: .tier2)
            snapshot = try await webkit.open(tabId: tabId, url: normalizedURL, profile: profile, interactionState: nil)
        }

        if let prevURL = previousURL, !prevURL.isEmpty, prevURL != normalizedURL {
            await prewarmEngine.recordTransition(from: prevURL, to: normalizedURL)
        }

        let now = Date()
        let existingCount = tabs[tabId]?.accessCount ?? 0
        let info = TabInfo(
            id: tabId,
            profile: profile,
            url: snapshot.url,
            title: snapshot.title,
            tier: snapshot.tier,
            status: .active,
            pauseReason: nil,
            createdAt: tabs[tabId]?.createdAt ?? now,
            lastAccessedAt: now,
            accessCount: existingCount + 1,
            estimatedMemoryBytes: Self.estimatedMemory(for: snapshot.tier)
        )
        tabs[tabId] = info
        lastSnapshots[tabId] = snapshot

        await enforceRAMBudget(excludingTabId: tabId)
        notifyStateChanged()

        // Index distilled tab content into FTS5 asynchronously on E-cores
        let vaultForIndex = self.vault
        let indexTabId = tabId
        let indexURL = snapshot.url
        let indexTitle = snapshot.title
        let indexContent = snapshot.markdown
        Task.detached(priority: .utility) {
            await vaultForIndex.indexTabContent(
                tabId: indexTabId,
                url: indexURL,
                title: indexTitle,
                content: indexContent
            )
        }

        // Smart predictive prefetch on E-cores: Markov transitions + high-signal link ranking (up to 4 links, never blocks open())
        let prewarmEngine = self.prewarmEngine
        let tier0 = self.tier0
        let currentSnapshot = snapshot
        Task.detached(priority: .background) {
            let predicted = await prewarmEngine.predictNext(from: currentSnapshot.url, limit: 2)
            let prefetchCandidates = Self.extractPrefetchCandidates(
                from: currentSnapshot,
                prioritizedURLs: predicted,
                limit: 4
            )
            guard !prefetchCandidates.isEmpty else { return }
            await withTaskGroup(of: Void.self) { group in
                for candidate in prefetchCandidates {
                    group.addTask(priority: .background) {
                        _ = await prewarmEngine.resolveDNS(host: candidate.host)
                        _ = await tier0.prefetch(url: candidate.url, profile: profile)
                    }
                }
            }
        }

        return OpenResponse(
            tab: info,
            snapshot: (req.returnSnapshot == false) ? nil : snapshot
        )
    }

    public func batchOpen(_ req: BatchOpenRequest) async -> BatchOpenResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let maxConcurrency = max(1, min(req.concurrency ?? 16, 64))
        let tier = req.tier ?? .auto
        let profile = req.profile ?? "default"

        let indexedURLs = Array(req.urls.enumerated())
        var results = Array<BatchOpenItem?>(repeating: nil, count: indexedURLs.count)

        await withTaskGroup(of: (Int, BatchOpenItem).self) { group in
            var nextIndex = 0

            func enqueue(_ idx: Int, _ url: String) {
                group.addTask {
                    do {
                        let openResp = try await self.open(
                            OpenRequest(url: url, tier: tier, profile: profile, tabId: nil, returnSnapshot: true)
                        )
                        let snap = openResp.snapshot
                        let item = BatchOpenItem(
                            tabId: openResp.tab.id,
                            url: snap?.url ?? openResp.tab.url,
                            title: snap?.title ?? openResp.tab.title,
                            tier: openResp.tab.tier,
                            loadTimeMs: snap?.loadTimeMs ?? 0,
                            nodeCount: snap?.nodes.count ?? 0,
                            estimatedTokens: snap?.estimatedTokens ?? 0,
                            rawHTMLLength: snap?.rawHTMLLength ?? 0,
                            error: nil
                        )
                        return (idx, item)
                    } catch {
                        let item = BatchOpenItem(
                            tabId: "",
                            url: url,
                            title: "",
                            tier: .tier0,
                            loadTimeMs: 0,
                            nodeCount: 0,
                            estimatedTokens: 0,
                            rawHTMLLength: 0,
                            error: error.localizedDescription
                        )
                        return (idx, item)
                    }
                }
            }

            while nextIndex < indexedURLs.count && nextIndex < maxConcurrency {
                let (idx, url) = indexedURLs[nextIndex]
                enqueue(idx, url)
                nextIndex += 1
            }

            for await (idx, item) in group {
                results[idx] = item
                if nextIndex < indexedURLs.count {
                    let (nIdx, nUrl) = indexedURLs[nextIndex]
                    enqueue(nIdx, nUrl)
                    nextIndex += 1
                }
            }
        }

        let wallMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let currentStats = await stats()
        let footprintMB = Double(currentStats.totalFootprintBytes) / (1024.0 * 1024.0)

        return BatchOpenResponse(
            items: results.compactMap { $0 },
            totalWallTimeMs: wallMs,
            totalFootprintMB: footprintMB
        )
    }

    // MARK: - Snapshot, Action, Eval, Screenshot

    public func snapshot(tabId: String, diff: Bool = false) async throws -> (snapshot: SemanticSnapshot, diff: SnapshotDiff?) {
        let tab = try await wakeIfHibernated(tabId: tabId)
        let current: SemanticSnapshot

        switch tab.tier {
        case .tier0:
            current = try await tier0.snapshot(tabId: tabId)
        case .tier1:
            current = try await lightpanda.snapshot(tabId: tabId)
        case .tier2:
            current = try await webkit.snapshot(tabId: tabId)
        }

        let computedDiff: SnapshotDiff?
        if diff, let previous = lastSnapshots[tabId] {
            computedDiff = SnapshotDiffer.diff(previous: previous, current: current)
        } else {
            computedDiff = nil
        }

        lastSnapshots[tabId] = current
        touchTab(tabId: tabId, url: current.url, title: current.title)
        return (current, computedDiff)
    }

    public func performAction(_ req: PageActionRequest) async throws -> ActionResponse {
        let tab = try await wakeIfHibernated(tabId: req.tabId)
        let previous = lastSnapshots[req.tabId]

        let result: (ok: Bool, message: String, snapshot: SemanticSnapshot)
        switch tab.tier {
        case .tier0:
            result = try await tier0.performAction(req)
        case .tier1:
            result = try await lightpanda.performAction(req)
        case .tier2:
            result = try await webkit.performAction(req)
        }

        let diff: SnapshotDiff?
        if req.returnDiff != false, let previous {
            diff = SnapshotDiffer.diff(previous: previous, current: result.snapshot)
        } else {
            diff = nil
        }

        lastSnapshots[req.tabId] = result.snapshot
        touchTab(tabId: req.tabId, url: result.snapshot.url, title: result.snapshot.title)
        notifyStateChanged()

        let vaultForIndex = self.vault
        let indexTabId = req.tabId
        let indexURL = result.snapshot.url
        let indexTitle = result.snapshot.title
        let indexContent = result.snapshot.markdown
        Task.detached(priority: .utility) {
            await vaultForIndex.indexTabContent(
                tabId: indexTabId,
                url: indexURL,
                title: indexTitle,
                content: indexContent
            )
        }

        return ActionResponse(
            tabId: req.tabId,
            ok: result.ok,
            message: result.message,
            diff: diff,
            snapshot: (req.returnDiff == false || diff == nil) ? result.snapshot : nil
        )
    }

    public func evaluate(_ req: EvalRequest) async throws -> EvalResponse {
        var tab = try await wakeIfHibernated(tabId: req.tabId)

        // Tier 0 has no JS runtime: automatically escalate to Tier 1 (or Tier 2)
        if tab.tier == .tier0 {
            if lightpanda.isAvailable() {
                tab = try await escalateTab(tabId: req.tabId, to: .tier1)
            } else {
                tab = try await escalateTab(tabId: req.tabId, to: .tier2)
            }
        }

        let output: String
        switch tab.tier {
        case .tier0:
            throw SlimError.engineUnavailable("Tier 0 does not support JavaScript evaluation")
        case .tier1:
            output = try await lightpanda.evaluate(tabId: req.tabId, script: req.script)
        case .tier2:
            output = try await webkit.evaluate(tabId: req.tabId, script: req.script)
        }

        touchTab(tabId: req.tabId)
        return EvalResponse(tabId: req.tabId, result: output)
    }

    public func screenshot(tabId: String) async throws -> ScreenshotResponse {
        var tab = try await wakeIfHibernated(tabId: tabId)
        if tab.tier != .tier2 {
            tab = try await escalateTab(tabId: tabId, to: .tier2)
        }
        touchTab(tabId: tab.id)
        return try await webkit.screenshot(tabId: tab.id)
    }

    public func consoleLogs(tabId: String) async -> [ConsoleEntry] {
        await webkit.consoleLogs(tabId: tabId)
    }

    public func networkLogs(tabId: String) async -> [NetworkEntry] {
        await webkit.networkLogs(tabId: tabId)
    }

    // MARK: - Human-in-the-Loop (HITL) Takeover

    public func requestTakeover(_ req: TakeoverRequest) async throws -> TakeoverResponse {
        var tab = try await wakeIfHibernated(tabId: req.tabId)

        // Seamlessly escalate Tier 0 / Tier 1 -> Tier 2 (WebKit) syncing cookies + storage via SessionVault
        if tab.tier != .tier2 {
            tab = try await escalateTab(tabId: req.tabId, to: .tier2)
        }

        let reason = (req.reason?.isEmpty == false) ? req.reason! : "Manual review requested"
        tabs[req.tabId]?.status = .waitingForHuman
        tabs[req.tabId]?.pauseReason = reason
        notifyStateChanged()

        postTakeoverNotification(tabId: req.tabId, reason: reason, url: tab.url)

        try await webkit.presentTakeoverWindow(
            tabId: req.tabId,
            reason: reason,
            onResume: { [weak self] in
                guard let self else { return }
                Task {
                    _ = try? await self.resumeTakeover(tabId: req.tabId, aborted: false)
                }
            },
            onAbort: { [weak self] in
                guard let self else { return }
                Task {
                    _ = try? await self.resumeTakeover(tabId: req.tabId, aborted: true)
                }
            }
        )

        if req.wait == false {
            return TakeoverResponse(
                tabId: req.tabId,
                resumed: false,
                aborted: false,
                snapshot: lastSnapshots[req.tabId],
                message: "Takeover window presented for tab \(req.tabId)"
            )
        }

        let timeout = max(5.0, req.timeoutSeconds ?? 300.0)
        return await withCheckedContinuation { continuation in
            // If there was already a waiting continuation for this tab, resolve it cleanly
            if let prior = takeoverContinuations.removeValue(forKey: req.tabId) {
                prior.resume(returning: TakeoverResponse(
                    tabId: req.tabId,
                    resumed: false,
                    aborted: true,
                    snapshot: nil,
                    message: "Superseded by a newer takeover request"
                ))
            }
            takeoverContinuations[req.tabId] = continuation
            takeoverTimeouts[req.tabId]?.cancel()
            takeoverTimeouts[req.tabId] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard let self else { return }
                await self.handleTakeoverTimeout(tabId: req.tabId, timeoutSeconds: timeout)
            }
        }
    }

    public func resumeTakeover(tabId: String, aborted: Bool = false) async throws -> TakeoverResponse {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }

        takeoverTimeouts.removeValue(forKey: tabId)?.cancel()
        await webkit.dismissTakeoverWindow(tabId: tabId)

        tabs[tabId]?.status = .active
        tabs[tabId]?.pauseReason = nil

        var freshSnap: SemanticSnapshot?
        if !aborted {
            freshSnap = try? await webkit.snapshot(tabId: tabId)
            if let snap = freshSnap {
                lastSnapshots[tabId] = snap
                touchTab(tabId: tabId, url: snap.url, title: snap.title)
            }
        }

        let response = TakeoverResponse(
            tabId: tabId,
            resumed: !aborted,
            aborted: aborted,
            snapshot: freshSnap,
            message: aborted ? "Takeover aborted by human" : "Human handed control back to agent"
        )

        if let cont = takeoverContinuations.removeValue(forKey: tabId) {
            cont.resume(returning: response)
        }

        notifyStateChanged()
        return response
    }

    private func handleTakeoverTimeout(tabId: String, timeoutSeconds: Double) async {
        guard let cont = takeoverContinuations.removeValue(forKey: tabId) else { return }
        takeoverTimeouts.removeValue(forKey: tabId)
        await webkit.dismissTakeoverWindow(tabId: tabId)
        tabs[tabId]?.status = .active
        tabs[tabId]?.pauseReason = nil
        notifyStateChanged()

        cont.resume(returning: TakeoverResponse(
            tabId: tabId,
            resumed: false,
            aborted: true,
            snapshot: lastSnapshots[tabId],
            message: "Human takeover timed out after \(Int(timeoutSeconds))s"
        ))
    }

    // MARK: - Hibernation & RAM Governor

    public func hibernateTab(tabId: String) async throws {
        guard var tab = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        guard tab.status != .hibernated else { return }
        if tab.status == .waitingForHuman {
            throw SlimError.actionFailed("Cannot hibernate tab \(tabId) while waiting for human takeover")
        }

        let hibernatedData: HibernatedTabData
        switch tab.tier {
        case .tier0:
            let md = lastSnapshots[tabId]?.markdown
            await tier0.close(tabId: tabId)
            hibernatedData = HibernatedTabData(
                tabId: tabId,
                profile: tab.profile,
                url: tab.url,
                title: tab.title,
                tier: .tier0,
                interactionState: nil,
                markdownSnapshot: md
            )
        case .tier1:
            let md = lastSnapshots[tabId]?.markdown
            await lightpanda.syncToVault(tabId: tabId, profile: tab.profile)
            await lightpanda.close(tabId: tabId)
            hibernatedData = HibernatedTabData(
                tabId: tabId,
                profile: tab.profile,
                url: tab.url,
                title: tab.title,
                tier: .tier1,
                interactionState: nil,
                markdownSnapshot: md
            )
        case .tier2:
            hibernatedData = try await webkit.hibernate(tabId: tabId, profile: tab.profile)
        }

        await vault.saveHibernatedTab(hibernatedData)
        lastSnapshots.removeValue(forKey: tabId)
        tab.status = .hibernated
        tab.estimatedMemoryBytes = 0
        tabs[tabId] = tab
        notifyStateChanged()
    }

    public func hibernateAllIdle() async -> Int {
        let candidates = tabs.values.filter { $0.status != .hibernated && $0.status != .waitingForHuman }
        var count = 0
        for tab in candidates {
            if (try? await hibernateTab(tabId: tab.id)) != nil {
                lastSnapshots.removeValue(forKey: tab.id)
                count += 1
            }
        }
        return count
    }

    public func enforceRAMBudget(excludingTabId: String? = nil) async {
        let budget = memoryMonitor.getRAMBudgetBytes()
        guard budget > 0 else { return }

        let lpPID = await lightpanda.processPID()
        let tree = memoryMonitor.collectProcessTree(lightpandaPID: lpPID)
        if tree.totalBytes > UInt64(Double(budget) * 0.85) {
            await tier0.clearCache()
        }
        guard tree.totalBytes > budget else { return }

        let now = Date()
        let evictable = tabs.values
            .filter { $0.id != excludingTabId && $0.status != .hibernated && $0.status != .waitingForHuman }
            .sorted { lhs, rhs in
                let lhsIdle = max(1.0, now.timeIntervalSince(lhs.lastAccessedAt))
                let rhsIdle = max(1.0, now.timeIntervalSince(rhs.lastAccessedAt))
                let lhsScore = Double(max(lhs.estimatedMemoryBytes, 1_048_576)) * lhsIdle / Double(max(lhs.accessCount, 1))
                let rhsScore = Double(max(rhs.estimatedMemoryBytes, 1_048_576)) * rhsIdle / Double(max(rhs.accessCount, 1))
                return lhsScore > rhsScore
            }

        var estimatedFreed: UInt64 = 0
        let excess = tree.totalBytes > budget ? (tree.totalBytes - budget) : 0

        for candidate in evictable {
            if estimatedFreed >= excess { break }
            let mem = max(candidate.estimatedMemoryBytes, 2 * 1024 * 1024)
            if (try? await hibernateTab(tabId: candidate.id)) != nil {
                estimatedFreed += mem
            }
        }
    }

    // MARK: - Inspection, Budget, Close & Shutdown

    public func stats() async -> ResourceStats {
        let lpPID = await lightpanda.processPID()
        let lpAvailable = lightpanda.isAvailable()
        let tree = memoryMonitor.collectProcessTree(lightpandaPID: lpPID)

        let allTabs = Array(tabs.values)
        let tier0Count = allTabs.filter { $0.tier == .tier0 && $0.status != .hibernated }.count
        let tier1Count = allTabs.filter { $0.tier == .tier1 && $0.status != .hibernated }.count
        let tier2Count = allTabs.filter { $0.tier == .tier2 && $0.status != .hibernated }.count
        let hibernatedCount = allTabs.filter { $0.status == .hibernated }.count
        let waitingCount = allTabs.filter { $0.status == .waitingForHuman }.count

        return ResourceStats(
            daemonPID: getpid(),
            daemonFootprintBytes: tree.daemonBytes,
            lightpandaFootprintBytes: tree.lightpandaBytes,
            webkitFootprintBytes: tree.webkitBytes,
            totalFootprintBytes: tree.totalBytes,
            ramBudgetBytes: memoryMonitor.getRAMBudgetBytes(),
            totalTabs: allTabs.count,
            tier0Tabs: tier0Count,
            tier1Tabs: tier1Count,
            tier2Tabs: tier2Count,
            hibernatedTabs: hibernatedCount,
            waitingForHumanTabs: waitingCount,
            lightpandaAvailable: lpAvailable,
            processes: tree.processes
        )
    }

    public func listTabs() async -> [TabInfo] {
        tabs.values.sorted { $0.lastAccessedAt > $1.lastAccessedAt }
    }

    public func listProfiles() async -> [String] {
        var set = Set(await vault.listProfiles())
        set.insert("default")
        for tab in tabs.values {
            set.insert(tab.profile)
        }
        return set.sorted()
    }

    public func setRAMBudgetMB(_ mb: UInt64) async {
        memoryMonitor.setRAMBudgetMB(mb)
        await enforceRAMBudget(excludingTabId: nil)
        notifyStateChanged()
    }

    public func closeTab(tabId: String) async {
        takeoverTimeouts.removeValue(forKey: tabId)?.cancel()
        if let cont = takeoverContinuations.removeValue(forKey: tabId) {
            cont.resume(returning: TakeoverResponse(
                tabId: tabId,
                resumed: false,
                aborted: true,
                snapshot: nil,
                message: "Tab closed"
            ))
        }

        await tier0.close(tabId: tabId)
        await lightpanda.close(tabId: tabId)
        await webkit.close(tabId: tabId)
        await vault.deleteHibernatedTab(tabId: tabId)
        await vault.removeIndexedTab(tabId: tabId)

        tabs.removeValue(forKey: tabId)
        lastSnapshots.removeValue(forKey: tabId)
        notifyStateChanged()
    }

    public func shutdown() async {
        memoryMonitor.stopMemoryPressureMonitor()
        for (_, task) in takeoverTimeouts { task.cancel() }
        takeoverTimeouts.removeAll()
        for (tabId, cont) in takeoverContinuations {
            cont.resume(returning: TakeoverResponse(
                tabId: tabId,
                resumed: false,
                aborted: true,
                snapshot: nil,
                message: "Daemon shutting down"
            ))
        }
        takeoverContinuations.removeAll()

        // Gracefully hibernate active tabs so sessions survive daemon restart
        _ = await hibernateAllIdle()
        await webkit.closeAll()
        await lightpanda.shutdown()
    }

    // MARK: - Internal Helpers

    private func wakeIfHibernated(tabId: String) async throws -> TabInfo {
        guard let tab = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        guard tab.status == .hibernated else {
            return tab
        }

        let stored = await vault.loadHibernatedTab(tabId: tabId)
        let url = stored?.url ?? tab.url
        let snap: SemanticSnapshot

        switch tab.tier {
        case .tier0:
            snap = try await tier0.open(tabId: tabId, url: url, profile: tab.profile)
        case .tier1:
            if lightpanda.isAvailable() {
                do {
                    snap = try await lightpanda.open(tabId: tabId, url: url, profile: tab.profile)
                } catch {
                    await lightpanda.close(tabId: tabId)
                    snap = try await webkit.open(tabId: tabId, url: url, profile: tab.profile, interactionState: nil)
                }
            } else {
                snap = try await webkit.open(tabId: tabId, url: url, profile: tab.profile, interactionState: nil)
            }
        case .tier2:
            snap = try await webkit.open(tabId: tabId, url: url, profile: tab.profile, interactionState: stored?.interactionState)
        }

        await vault.deleteHibernatedTab(tabId: tabId)

        var updated = tab
        updated.tier = snap.tier
        updated.url = snap.url
        updated.title = snap.title
        updated.status = .active
        updated.lastAccessedAt = Date()
        updated.accessCount += 1
        updated.estimatedMemoryBytes = Self.estimatedMemory(for: snap.tier)
        tabs[tabId] = updated
        lastSnapshots[tabId] = snap

        await enforceRAMBudget(excludingTabId: tabId)
        notifyStateChanged()

        // Index distilled tab content into FTS5 asynchronously on E-cores
        let vaultForIndex = self.vault
        let indexTabId = tabId
        let indexURL = snap.url
        let indexTitle = snap.title
        let indexContent = snap.markdown
        Task.detached(priority: .utility) {
            await vaultForIndex.indexTabContent(
                tabId: indexTabId,
                url: indexURL,
                title: indexTitle,
                content: indexContent
            )
        }
        return updated
    }

    private func escalateTab(tabId: String, to targetTier: EngineTier) async throws -> TabInfo {
        guard var tab = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        if tab.tier == targetTier { return tab }

        // Sync state from old engine to SessionVault before closing
        switch tab.tier {
        case .tier0:
            await tier0.close(tabId: tabId)
        case .tier1:
            await lightpanda.syncToVault(tabId: tabId, profile: tab.profile)
            await lightpanda.close(tabId: tabId)
        case .tier2:
            await webkit.syncToVault(tabId: tabId, profile: tab.profile)
            await webkit.close(tabId: tabId)
        }

        let snap: SemanticSnapshot
        switch targetTier {
        case .tier0:
            snap = try await tier0.open(tabId: tabId, url: tab.url, profile: tab.profile)
        case .tier1:
            snap = try await lightpanda.open(tabId: tabId, url: tab.url, profile: tab.profile)
        case .tier2:
            snap = try await webkit.open(tabId: tabId, url: tab.url, profile: tab.profile, interactionState: nil)
        }

        tab.tier = snap.tier
        tab.url = snap.url
        tab.title = snap.title
        tab.status = .active
        tab.lastAccessedAt = Date()
        tab.estimatedMemoryBytes = Self.estimatedMemory(for: snap.tier)
        tabs[tabId] = tab
        lastSnapshots[tabId] = snap
        notifyStateChanged()
        return tab
    }

    private func closeFromOtherEngines(tabId: String, keeping: EngineTier) async {
        if keeping != .tier0 { await tier0.close(tabId: tabId) }
        if keeping != .tier1 { await lightpanda.close(tabId: tabId) }
        if keeping != .tier2 { await webkit.close(tabId: tabId) }
    }

    private func touchTab(tabId: String, url: String? = nil, title: String? = nil) {
        guard var tab = tabs[tabId] else { return }
        tab.lastAccessedAt = Date()
        tab.accessCount += 1
        if let url, !url.isEmpty { tab.url = url }
        if let title, !title.isEmpty { tab.title = title }
        tabs[tabId] = tab
    }

    // MARK: - 1-Command Multi-Step Pipeline, Element Finder, FTS5 Search & Page Outline

    public func searchContent(_ req: SearchRequest) async -> SearchResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let limit = max(1, min(req.limit ?? 10, 100))
        let hits = await vault.searchContent(query: req.query, tabId: req.tabId, limit: limit)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return SearchResponse(query: req.query, hits: hits, elapsedMs: elapsedMs)
    }

    public func findElements(_ req: FindRequest) async throws -> FindResponse {
        let (snap, _) = try await snapshot(tabId: req.tabId, diff: false)
        let q = (req.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let r = (req.role ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantRegion = (req.region ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantColor = (req.color ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let words = (req.anyWords ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty }
        let limit = max(1, min(req.limit ?? 15, 100))

        let scored: [(score: Int, node: SemanticNode)] = snap.nodes.compactMap { node in
            if !r.isEmpty && node.role.lowercased() != r && node.tag.lowercased() != r {
                return nil
            }
            if !wantRegion.isEmpty {
                let nr = (node.region ?? "").lowercased()
                if nr.isEmpty || (nr != wantRegion && !nr.contains(wantRegion)) {
                    return nil
                }
            }
            if !wantColor.isEmpty {
                let nc = (node.color ?? "").lowercased()
                if nc != wantColor { return nil }
            }

            let hayName = node.name.lowercased()
            let hayPh = (node.placeholder ?? "").lowercased()
            let hayHref = (node.href ?? "").lowercased()
            let hayVal = (node.value ?? "").lowercased()
            let combined = "\(hayName) \(hayPh) \(hayVal) \(hayHref)"

            var score = 0
            if !words.isEmpty {
                var matchedAny = false
                for w in words where combined.contains(w) {
                    matchedAny = true
                    score += hayName.contains(w) ? 50 : 25
                }
                if !matchedAny { return nil }
            }

            if !q.isEmpty {
                if hayName == q { score += 100 }
                else if hayName.hasPrefix(q) { score += 60 }
                else if hayName.contains(q) { score += 40 }
                if hayPh.contains(q) { score += 30 }
                if hayVal.contains(q) { score += 20 }
                if hayHref.contains(q) { score += 15 }
                if score == 0 { return nil }
            } else if words.isEmpty {
                score = 1
            }

            if !wantRegion.isEmpty, node.region?.lowercased() == wantRegion { score += 25 }
            if !wantColor.isEmpty, node.color?.lowercased() == wantColor { score += 25 }
            return (score, node)
        }

        let top = scored.sorted { $0.score > $1.score }.prefix(limit).map { $0.node }
        return FindResponse(tabId: req.tabId, url: snap.url, totalNodes: snap.nodes.count, matches: top)
    }

    public func inspectPage(tabId: String) async throws -> PageOutline {
        let (snap, _) = try await snapshot(tabId: tabId, diff: false)
        let headings = snap.markdown
            .components(separatedBy: .newlines)
            .filter { $0.hasPrefix("#") }
            .prefix(15)
            .map { String($0) }
        let inputs = snap.nodes.filter {
            ["textbox", "searchbox", "combobox", "checkbox", "radio", "select"].contains($0.role)
                || ["input", "textarea", "select"].contains($0.tag)
        }
        let buttons = snap.nodes.filter { $0.role == "button" || $0.tag == "button" }
        let topLinks = snap.nodes.filter { $0.role == "link" && !$0.name.isEmpty }
        let preview = String(snap.markdown.prefix(900))
        return PageOutline(
            tabId: tabId,
            url: snap.url,
            title: snap.title,
            tier: snap.tier,
            headings: headings,
            inputs: Array(inputs.prefix(20)),
            buttons: Array(buttons.prefix(20)),
            topLinks: Array(topLinks.prefix(20)),
            totalNodes: snap.nodes.count,
            markdownPreview: preview
        )
    }

    public func runPipeline(_ req: PipelineRequest) async throws -> PipelineResponse {
        let pipelineStart = CFAbsoluteTimeGetCurrent()
        let profile = req.profile ?? "default"
        var currentTabId = req.tabId ?? String(UUID().uuidString.prefix(8)).lowercased()
        let hasVisualOp = req.steps.contains {
            let op = $0.op.lowercased()
            return op == "print" || op == "screenshot" || op == "viewport" || op == "takeover" || op == "pdf"
        }

        let outDir = req.outDir ?? "/tmp/slim-prints-\(currentTabId)"
        var allPrints: [PrintArtifact] = []
        var stepResults: [PipelineStepResult] = []
        var allOK = true
        var finalURL = ""
        var vars: [String: String] = [:]

        func substituteVars(_ raw: String?) -> String? {
            guard var s = raw, !vars.isEmpty, s.contains("{{") else { return raw }
            for (k, v) in vars {
                s = s.replacingOccurrences(of: "{{\(k)}}", with: v)
            }
            return s
        }

        for (idx, step) in req.steps.enumerated() {
            let stepStart = CFAbsoluteTimeGetCurrent()
            let op = step.op.lowercased()
            let stepURL = substituteVars(step.url)
            let stepText = substituteVars(step.text)
            let stepMatch = substituteVars(step.match)
            let stepOut = step.out?.map { substituteVars($0) ?? $0 }
            let stepQuery = substituteVars(step.query)
            do {
                switch op {
                case "goto", "open", "navigate":
                    guard let url = stepURL, !url.isEmpty else {
                        throw SlimError.invalidURL("Missing url in goto step")
                    }
                    // If pipeline includes print/viewport, open directly in Tier 2 to avoid escalation reload!
                    let requestedTier: RequestedTier = step.tier ?? (hasVisualOp ? .tier2 : .auto)
                    let opened = try await open(OpenRequest(
                        url: url,
                        tier: requestedTier,
                        profile: profile,
                        tabId: currentTabId,
                        returnSnapshot: true
                    ))
                    currentTabId = opened.tab.id
                    finalURL = opened.tab.url
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(
                        index: idx, op: op, ok: true, elapsedMs: ms,
                        detail: "[\(opened.tab.tier.label)] \(opened.tab.url) (\(opened.snapshot?.nodes.count ?? 0) refs)"
                    ))

                case "print", "screenshot":
                    // Ensure tab is on Tier 2
                    if let tab = tabs[currentTabId], tab.tier != .tier2 {
                        _ = try await escalateTab(tabId: currentTabId, to: .tier2)
                    }
                    let vpNames = (step.viewports?.isEmpty == false) ? step.viewports! : ["desktop"]
                    let specs = vpNames.map { ViewportSpec.parse($0) }
                    let fmt = step.format ?? "png"
                    let ext = (fmt.lowercased() == "jpg" || fmt.lowercased() == "jpeg") ? "jpg" : "png"
                    let paths: [String] = specs.enumerated().map { (i, sp) in
                        if let explicit = stepOut, i < explicit.count, !explicit[i].isEmpty {
                            return explicit[i].hasPrefix("/") ? explicit[i] : "\(outDir)/\(explicit[i])"
                        }
                        return "\(outDir)/step\(idx + 1)-\(sp.name).\(ext)"
                    }
                    let prints = try await webkit.printViewports(
                        tabId: currentTabId,
                        viewports: specs,
                        outPaths: paths,
                        format: fmt
                    )
                    allPrints.append(contentsOf: prints)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    let names = prints.map { URL(fileURLWithPath: $0.path).lastPathComponent }.joined(separator: ", ")
                    stepResults.append(PipelineStepResult(
                        index: idx, op: op, ok: true, elapsedMs: ms,
                        detail: "Captured \(prints.count) viewport(s): [\(names)]",
                        prints: prints
                    ))

                case "pdf":
                    let pdfTab = try await wakeIfHibernated(tabId: currentTabId)
                    if pdfTab.tier != .tier2 {
                        _ = try await escalateTab(tabId: currentTabId, to: .tier2)
                    }
                    let pdfPath: String
                    if let explicit = stepOut?.first, !explicit.isEmpty {
                        pdfPath = explicit.hasPrefix("/") ? explicit : "\(outDir)/\(explicit)"
                    } else {
                        pdfPath = "\(outDir)/step\(idx + 1).pdf"
                    }
                    let artifact = try await webkit.createPDF(tabId: currentTabId, outPath: pdfPath)
                    allPrints.append(artifact)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(
                        index: idx, op: op, ok: true, elapsedMs: ms,
                        detail: "Saved PDF: \(URL(fileURLWithPath: artifact.path).lastPathComponent) (\(artifact.bytes) bytes)",
                        prints: [artifact]
                    ))

                case "download":
                    let targetURL = try await resolveDownloadURL(
                        step: step,
                        resolvedURL: stepURL,
                        resolvedMatch: stepMatch,
                        resolvedText: stepText,
                        tabId: currentTabId
                    )
                    if let tab = tabs[currentTabId] {
                        if tab.tier == .tier2 {
                            await webkit.syncToVault(tabId: currentTabId, profile: profile)
                        } else if tab.tier == .tier1 {
                            await lightpanda.syncToVault(tabId: currentTabId, profile: profile)
                        }
                    }
                    var urlReq = URLRequest(url: targetURL)
                    urlReq.httpMethod = "GET"
                    urlReq.timeoutInterval = Double(step.timeoutMs ?? 30_000) / 1000.0
                    urlReq.setValue(
                        "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                        forHTTPHeaderField: "User-Agent"
                    )
                    if let host = targetURL.host {
                        let records = await vault.loadCookies(profile: profile, domain: host)
                        let isHTTPS = targetURL.scheme?.lowercased() == "https"
                        let reqPath = targetURL.path.isEmpty ? "/" : targetURL.path
                        let matching = records.filter { rec in
                            if rec.secure && !isHTTPS { return false }
                            return reqPath.hasPrefix(rec.path)
                        }
                        if !matching.isEmpty {
                            let cookieHeader = matching.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                            urlReq.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
                        }
                    }
                    let dlConfig = URLSessionConfiguration.ephemeral
                    dlConfig.httpShouldSetCookies = false
                    dlConfig.httpCookieAcceptPolicy = .never
                    let dlSession = URLSession(configuration: dlConfig)
                    defer { dlSession.invalidateAndCancel() }
                    let (data, response) = try await dlSession.data(for: urlReq)
                    if let httpResp = response as? HTTPURLResponse, httpResp.statusCode >= 400 {
                        throw SlimError.actionFailed("Download failed with HTTP \(httpResp.statusCode) for \(targetURL.absoluteString)")
                    }
                    let rawFilename = response.suggestedFilename ?? targetURL.lastPathComponent
                    let safeFilename = rawFilename
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .replacingOccurrences(of: "/", with: "_")
                    let finalName = (safeFilename.isEmpty || safeFilename == "." || safeFilename == "..") ? "download.bin" : safeFilename
                    let dlPath: String
                    if let explicit = stepOut?.first, !explicit.isEmpty {
                        dlPath = explicit.hasPrefix("/") ? explicit : "\(outDir)/\(explicit)"
                    } else {
                        dlPath = "\(outDir)/step\(idx + 1)-\(finalName)"
                    }
                    let fileURL = URL(fileURLWithPath: dlPath)
                    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try data.write(to: fileURL, options: .atomic)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    let artifact = PrintArtifact(
                        path: fileURL.path,
                        viewport: "download",
                        width: 0,
                        height: 0,
                        bytes: data.count,
                        captureMs: ms
                    )
                    allPrints.append(artifact)
                    stepResults.append(PipelineStepResult(
                        index: idx, op: op, ok: true, elapsedMs: ms,
                        detail: "Downloaded \(fileURL.lastPathComponent) (\(data.count) bytes) from \(targetURL.absoluteString)",
                        prints: [artifact]
                    ))

                case "viewport":
                    if let tab = tabs[currentTabId], tab.tier != .tier2 {
                        _ = try await escalateTab(tabId: currentTabId, to: .tier2)
                    }
                    let vp = ViewportSpec.parse(step.viewports?.first ?? stepText ?? "desktop")
                    try await webkit.setViewport(tabId: currentTabId, width: vp.width, height: vp.height)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: "Viewport \(vp.width)x\(vp.height)"))

                case "click", "type", "select", "scroll", "back", "forward", "reload":
                    let kind = PageActionKind(rawValue: op) ?? .click
                    var resolvedRef = step.ref
                    let hasSpatialOrWordFilter = (step.region?.isEmpty == false)
                        || (step.color?.isEmpty == false)
                        || (step.anyWords?.isEmpty == false)
                    let fuzzy = stepMatch ?? (op == "click" ? stepText : nil)
                    if resolvedRef == nil, (op == "click" || op == "type"),
                       (fuzzy?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false || hasSpatialOrWordFilter) {
                        let found = try await findElements(FindRequest(
                            tabId: currentTabId,
                            query: fuzzy,
                            role: step.role,
                            region: step.region,
                            color: step.color,
                            anyWords: step.anyWords,
                            limit: 1
                        ))
                        guard let best = found.matches.first else {
                            let desc = fuzzy ?? step.region ?? step.color ?? step.anyWords?.joined(separator: ",") ?? ""
                            throw SlimError.actionFailed("No element matching '\(desc)' for \(op)")
                        }
                        resolvedRef = best.ref
                    }
                    let resp = try await performAction(PageActionRequest(
                        tabId: currentTabId,
                        kind: kind,
                        ref: resolvedRef,
                        text: stepText,
                        submit: step.submit,
                        direction: step.direction,
                        returnDiff: true
                    ))
                    finalURL = tabs[currentTabId]?.url ?? finalURL
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: resp.ok, elapsedMs: ms, detail: resp.message))

                case "wait":
                    let timeout = step.timeoutMs ?? 5000
                    var matched = true
                    if tabs[currentTabId]?.tier == .tier2 {
                        matched = try await webkit.waitFor(tabId: currentTabId, text: stepText, selector: step.selector, timeoutMs: timeout)
                    } else if stepText == nil && step.selector == nil {
                        try? await Task.sleep(for: .milliseconds(min(timeout, 5000)))
                    }
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: matched, elapsedMs: ms, detail: matched ? "Condition met" : "Wait timed out"))

                case "find":
                    let found = try await findElements(FindRequest(
                        tabId: currentTabId,
                        query: stepQuery ?? stepText,
                        role: step.role,
                        region: step.region,
                        color: step.color,
                        anyWords: step.anyWords,
                        limit: 10
                    ))
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: found.compactText()))

                case "extract":
                    let key = (step.extractKey ?? stepQuery ?? stepText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !key.isEmpty else {
                        throw SlimError.protocolError("extract step requires extractKey (e.g. 'url', 'title', or a metadata key)")
                    }
                    let snap = lastSnapshots[currentTabId]
                    let extracted: String?
                    switch key.lowercased() {
                    case "url":
                        extracted = snap?.url ?? tabs[currentTabId]?.url
                    case "title":
                        extracted = snap?.title ?? tabs[currentTabId]?.title
                    default:
                        extracted = snap?.metadata?[key]
                            ?? snap?.metadata?.first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value
                    }
                    guard let value = extracted, !value.isEmpty else {
                        throw SlimError.actionFailed("extract could not find key '\(key)' on current page")
                    }
                    let varName = step.asVar?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let targetVar = (varName?.isEmpty == false) ? varName! : key
                    vars[targetVar] = value
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: "\(targetVar) = \(value)"))

                case "inspect":
                    let outline = try await inspectPage(tabId: currentTabId)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: outline.compactText()))

                case "snap", "snapshot":
                    let (snap, _) = try await snapshot(tabId: currentTabId, diff: false)
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: snap.compactText(includeMarkdown: true, maxNodes: 40, maxMarkdownChars: 1200)))

                case "eval":
                    let res = try await evaluate(EvalRequest(tabId: currentTabId, script: step.script ?? stepText ?? "''"))
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: true, elapsedMs: ms, detail: res.result))

                case "takeover":
                    let tr = try await requestTakeover(TakeoverRequest(tabId: currentTabId, reason: step.reason ?? stepText, wait: true, timeoutSeconds: 300))
                    let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                    stepResults.append(PipelineStepResult(index: idx, op: op, ok: tr.resumed && !tr.aborted, elapsedMs: ms, detail: tr.message))

                default:
                    throw SlimError.protocolError("Unknown pipeline op: \(step.op)")
                }
            } catch {
                allOK = false
                let ms = (CFAbsoluteTimeGetCurrent() - stepStart) * 1000.0
                stepResults.append(PipelineStepResult(index: idx, op: op, ok: false, elapsedMs: ms, detail: "Error: \(error.localizedDescription)"))
                break
            }
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - pipelineStart) * 1000.0
        let secStr = String(format: "%.2fs", totalMs / 1000.0)
        let printList = allPrints.map { $0.path }.joined(separator: ", ")
        let summary = allPrints.isEmpty
            ? "Done in \(secStr) (\(stepResults.count) steps, tab=\(currentTabId))"
            : "Done in \(secStr) — prints (\(allPrints.count)): [\(printList)]"

        return PipelineResponse(
            tabId: currentTabId,
            ok: allOK,
            totalTimeMs: totalMs,
            prints: allPrints,
            steps: stepResults,
            finalURL: finalURL,
            summary: summary
        )
    }

    private func resolveDownloadURL(
        step: PipelineStep,
        resolvedURL: String?,
        resolvedMatch: String?,
        resolvedText: String?,
        tabId: String
    ) async throws -> URL {
        let baseURL = tabs[tabId].flatMap { URL(string: $0.url) }

        if let rawURL = resolvedURL?.trimmingCharacters(in: .whitespacesAndNewlines), !rawURL.isEmpty {
            if rawURL.contains("://"), let direct = URL(string: rawURL) {
                return direct
            }
            if let baseURL, let resolved = URL(string: rawURL, relativeTo: baseURL)?.absoluteURL {
                return resolved
            }
            let normalized = Self.normalizeURL(rawURL)
            if let direct = URL(string: normalized) {
                return direct
            }
            throw SlimError.invalidURL(rawURL)
        }

        if let ref = step.ref?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            let (snap, _) = try await snapshot(tabId: tabId, diff: false)
            guard let node = snap.nodes.first(where: { $0.ref == ref }) else {
                throw SlimError.actionFailed("Download ref '\(ref)' not found")
            }
            guard let href = node.href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else {
                throw SlimError.actionFailed("Element '\(ref)' has no href to download")
            }
            let snapBase = URL(string: snap.url) ?? baseURL
            guard let resolved = URL(string: href, relativeTo: snapBase)?.absoluteURL ?? URL(string: href) else {
                throw SlimError.invalidURL(href)
            }
            return resolved
        }

        let hasSpatialOrWordFilter = (step.region?.isEmpty == false)
            || (step.color?.isEmpty == false)
            || (step.anyWords?.isEmpty == false)
        let fuzzy = (resolvedMatch ?? resolvedText)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if (fuzzy?.isEmpty == false) || hasSpatialOrWordFilter {
            if let f = fuzzy, f.hasPrefix("http://") || f.hasPrefix("https://"), let direct = URL(string: f) {
                return direct
            }
            let found = try await findElements(FindRequest(
                tabId: tabId,
                query: (fuzzy?.isEmpty == false) ? fuzzy : nil,
                role: step.role,
                region: step.region,
                color: step.color,
                anyWords: step.anyWords,
                limit: 5
            ))
            guard let node = found.matches.first(where: { $0.href?.isEmpty == false }) ?? found.matches.first else {
                throw SlimError.actionFailed("No element matching '\(fuzzy ?? step.region ?? step.color ?? "")' for download")
            }
            guard let href = node.href?.trimmingCharacters(in: .whitespacesAndNewlines), !href.isEmpty else {
                throw SlimError.actionFailed("Matched element '\(node.ref)' has no href to download")
            }
            let foundBase = URL(string: found.url) ?? baseURL
            guard let resolved = URL(string: href, relativeTo: foundBase)?.absoluteURL ?? URL(string: href) else {
                throw SlimError.invalidURL(href)
            }
            return resolved
        }

        throw SlimError.protocolError("download step requires url, ref, match, or text")
    }

    public func runBatchPipelines(_ req: BatchPipelineRequest) async -> BatchPipelineResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let maxConcurrency = max(1, min(req.concurrency ?? 6, 32))
        let indexedJobs = Array(req.jobs.enumerated())
        var results = Array<PipelineResponse?>(repeating: nil, count: indexedJobs.count)

        await withTaskGroup(of: (Int, PipelineResponse).self) { group in
            var nextIndex = 0

            func enqueue(_ idx: Int, _ job: PipelineRequest) {
                group.addTask {
                    do {
                        let resp = try await self.runPipeline(job)
                        return (idx, resp)
                    } catch {
                        let failed = PipelineResponse(
                            tabId: job.tabId ?? "",
                            ok: false,
                            totalTimeMs: 0,
                            prints: [],
                            steps: [],
                            finalURL: "",
                            summary: "Error: \(error.localizedDescription)"
                        )
                        return (idx, failed)
                    }
                }
            }

            while nextIndex < indexedJobs.count && nextIndex < maxConcurrency {
                let (idx, job) = indexedJobs[nextIndex]
                enqueue(idx, job)
                nextIndex += 1
            }

            for await (idx, resp) in group {
                results[idx] = resp
                if nextIndex < indexedJobs.count {
                    let (nIdx, nJob) = indexedJobs[nextIndex]
                    enqueue(nIdx, nJob)
                    nextIndex += 1
                }
            }
        }

        let finalResults = results.compactMap { $0 }
        let wallMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let okCount = finalResults.filter { $0.ok }.count
        let totalArtifacts = finalResults.reduce(0) { $0 + $1.prints.count }
        let summary = String(
            format: "Ran %d pipelines (%d ok, %d artifacts) in %.2fs",
            finalResults.count, okCount, totalArtifacts, wallMs / 1000.0
        )
        return BatchPipelineResponse(
            results: finalResults,
            totalWallTimeMs: wallMs,
            summary: summary
        )
    }

    // MARK: - Site Recipes (Agent Workflow Memory)

    public func saveRecipe(_ recipe: SiteRecipe) async -> SiteRecipe {
        await vault.saveRecipe(recipe)
        return recipe
    }

    public func listRecipes() async -> [SiteRecipe] {
        await vault.listRecipes()
    }

    public func matchRecipes(url: String) async -> [SiteRecipe] {
        await vault.matchRecipes(forURL: url)
    }

    public func deleteRecipe(id: String) async {
        await vault.deleteRecipe(id: id)
    }

    public func runRecipe(_ req: RecipeRunRequest) async throws -> PipelineResponse {
        let recipe: SiteRecipe?
        if let recipeId = req.recipeId, !recipeId.isEmpty {
            recipe = await vault.listRecipes().first { $0.id == recipeId }
        } else {
            recipe = await vault.matchRecipes(forURL: req.url).first
        }

        guard let recipe else {
            throw SlimError.actionFailed("No matching site recipe for \(req.url)")
        }

        var resolvedSteps: [PipelineStep] = recipe.steps.map { step in
            let replacedURL = step.url?.replacingOccurrences(of: "{{url}}", with: req.url)
            return PipelineStep(
                op: step.op,
                url: replacedURL,
                ref: step.ref,
                match: step.match,
                text: step.text,
                submit: step.submit,
                direction: step.direction,
                viewports: step.viewports,
                out: step.out,
                format: step.format,
                query: step.query,
                role: step.role,
                region: step.region,
                color: step.color,
                anyWords: step.anyWords,
                selector: step.selector,
                timeoutMs: step.timeoutMs,
                script: step.script,
                reason: step.reason,
                tier: step.tier,
                extractKey: step.extractKey,
                asVar: step.asVar
            )
        }

        let firstOp = resolvedSteps.first?.op.lowercased() ?? ""
        if firstOp != "goto" && firstOp != "open" {
            resolvedSteps.insert(PipelineStep(op: "goto", url: req.url), at: 0)
        }

        let resp = try await runPipeline(PipelineRequest(
            tabId: req.tabId,
            profile: req.profile,
            outDir: req.outDir,
            steps: resolvedSteps
        ))

        if resp.ok {
            await vault.bumpRecipeSuccess(id: recipe.id)
        }
        return resp
    }

    // MARK: - DNS Cache & Route Prewarming

    public func prewarm(_ req: PrewarmRequest) async -> PrewarmResponse {
        let start = CFAbsoluteTimeGetCurrent()
        let doPrefetch = req.prefetchTier0 ?? true
        if req.persist == true {
            let normalized = req.urls.map { Self.normalizeURL($0) }
            await prewarmEngine.addPersistedRoutes(normalized)
        }

        // Replenish Tier 1 Lightpanda warm target pool in background
        if lightpanda.isAvailable() {
            Task(priority: .utility) { [lightpanda] in
                await lightpanda.replenishWarmPool(profile: "default")
            }
        }

        var results: [PrewarmRouteResult] = []
        await withTaskGroup(of: PrewarmRouteResult.self) { group in
            for raw in req.urls {
                let normalized = Self.normalizeURL(raw)
                group.addTask(priority: .utility) { [prewarmEngine, tier0] in
                    guard let url = URL(string: normalized), let host = url.host else {
                        return PrewarmRouteResult(
                            url: raw, host: "", dnsMs: 0, dnsCacheHit: false,
                            addresses: [], preconnectMs: 0, prefetched: false,
                            error: "Invalid URL"
                        )
                    }
                    let dns = await prewarmEngine.resolveDNS(host: host)
                    let preconnectMs = await prewarmEngine.preconnect(url: url)
                    var prefetched = false
                    if doPrefetch {
                        prefetched = await tier0.prefetch(url: normalized, profile: "default")
                    }
                    return PrewarmRouteResult(
                        url: normalized,
                        host: host,
                        dnsMs: dns.ms,
                        dnsCacheHit: dns.hit,
                        addresses: dns.addresses,
                        preconnectMs: preconnectMs,
                        prefetched: prefetched,
                        error: nil
                    )
                }
            }
            for await r in group {
                results.append(r)
            }
        }

        let totalMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        return PrewarmResponse(results: results, totalWallTimeMs: totalMs)
    }

    public func prewarmStats() async -> PrewarmStats {
        let prefetched = await tier0.prefetchedCount()
        return await prewarmEngine.stats(prefetchedCount: prefetched)
    }

    private func notifyStateChanged() {
        onStateChanged?()
    }

    private func postTakeoverNotification(tabId: String, reason: String, url: String) {
        // UNUserNotificationCenter throws an ObjC exception in unbundled CLI executables
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "Slim Browser — Human Takeover Needed"
        content.subtitle = "Tab [\(tabId)]"
        content.body = "\(reason) (\(url))"
        content.sound = .default
        let request = UNNotificationRequest(identifier: "slim-takeover-\(tabId)", content: content, trigger: nil)
        center.add(request, withCompletionHandler: nil)
    }

    private static func extractPrefetchCandidates(
        from snapshot: SemanticSnapshot,
        prioritizedURLs: [String] = [],
        limit: Int = 4
    ) -> [(url: String, host: String)] {
        let baseURL = URL(string: snapshot.url)
        let baseHost = baseURL?.host?.lowercased()
        var seen = Set<String>()
        if let currentCanonical = canonicalURLWithoutFragment(snapshot.url) {
            seen.insert(currentCanonical)
        }

        var candidates: [(url: String, host: String)] = []
        candidates.reserveCapacity(limit)

        // 1. Prioritize historically followed Markov transition targets first
        for raw in prioritizedURLs {
            guard candidates.count < limit else { break }
            guard let resolved = URL(string: raw, relativeTo: baseURL)?.absoluteURL,
                  let scheme = resolved.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = resolved.host, !host.isEmpty else {
                continue
            }
            let cleanURL = canonicalURLWithoutFragment(resolved.absoluteString) ?? resolved.absoluteString
            guard seen.insert(cleanURL).inserted else { continue }
            candidates.append((url: cleanURL, host: host))
        }

        guard candidates.count < limit else { return candidates }

        // 2. Score remaining links from DOM, downranking footer/legal/auth noise and boosting main/article/nav links
        let lowSignalTokens = [
            "privacy", "terms", "cookie", "legal", "disclaimer", "copyright", "dmca",
            "accessibility", "gdpr", "imprint", "license", "sitemap", "footer", "unsubscribe"
        ]
        let authTokens = [
            "login", "log-in", "signin", "sign-in", "logout", "log-out",
            "signout", "sign-out", "signup", "sign-up", "register", "forgot-password"
        ]
        let highSignalPaths = [
            "/article", "/post", "/blog", "/docs", "/guide", "/item", "/product",
            "/repo", "/issues", "/pull", "/wiki", "/news", "/story", "/p/", "/r/", "/nav"
        ]

        let totalNodes = max(1, snapshot.nodes.count)
        var scored: [(score: Int, order: Int, url: String, host: String)] = []

        for (idx, node) in snapshot.nodes.enumerated() {
            guard let rawHref = node.href else { continue }
            let trimmed = rawHref.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            let lowerHref = trimmed.lowercased()
            if lowerHref.hasPrefix("javascript:") || lowerHref.hasPrefix("mailto:") || lowerHref.hasPrefix("tel:") || lowerHref.hasPrefix("data:") {
                continue
            }

            guard let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
                  let scheme = resolved.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  let host = resolved.host, !host.isEmpty else {
                continue
            }

            let cleanURL = canonicalURLWithoutFragment(resolved.absoluteString) ?? resolved.absoluteString
            guard seen.insert(cleanURL).inserted else { continue }

            var score = 50
            let lowerURL = cleanURL.lowercased()
            let lowerName = node.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let lowerPath = resolved.path.lowercased()

            if let baseHost, host.lowercased() == baseHost {
                score += 25
            }

            if highSignalPaths.contains(where: { lowerPath.contains($0) }) {
                score += 20
            }

            if lowerName.count >= 12 && lowerName.count <= 120 {
                score += 15
            } else if lowerName.count >= 3 && lowerName.count < 12 {
                score += 5
            } else if lowerName.isEmpty {
                score -= 10
            }

            let positionRatio = Double(idx) / Double(totalNodes)
            if positionRatio < 0.30 {
                score += 10
            } else if positionRatio > 0.80 {
                score -= 20
            }

            if lowSignalTokens.contains(where: { lowerPath.contains($0) || lowerName.contains($0) }) {
                score -= 45
            }
            if authTokens.contains(where: { lowerPath.contains($0) || lowerName.contains($0) }) {
                score -= 50
            }
            if lowerURL.contains("twitter.com/intent") || lowerURL.contains("facebook.com/sharer") || lowerURL.contains("linkedin.com/share") {
                score -= 60
            }

            scored.append((score: score, order: idx, url: cleanURL, host: host))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            return lhs.order < rhs.order
        }

        let remaining = limit - candidates.count
        for item in scored.prefix(remaining) {
            candidates.append((url: item.url, host: item.host))
        }

        return candidates
    }

    private static func canonicalURLWithoutFragment(_ raw: String) -> String? {
        guard var comps = URLComponents(string: raw) else { return nil }
        comps.fragment = nil
        return comps.string
    }

    private static func normalizeURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.contains("://") || trimmed.hasPrefix("about:") || trimmed.hasPrefix("data:") || trimmed.hasPrefix("file:") {
            return trimmed
        }
        return "https://\(trimmed)"
    }

    private static func estimatedMemory(for tier: EngineTier) -> UInt64 {
        switch tier {
        case .tier0: return 2 * 1024 * 1024      // ~2 MB
        case .tier1: return 6 * 1024 * 1024      // ~6 MB
        case .tier2: return 45 * 1024 * 1024     // ~45 MB
        }
    }
}

import AppKit
import CryptoKit
import Foundation
import WebKit

// MARK: - WebKit Engine (Tier 2: Full Fidelity + <10ms Human Takeover)

@MainActor
public final class WebKitEngine: NSObject, WKNavigationDelegate, WKScriptMessageHandler, NSWindowDelegate {

    @MainActor
    private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
        weak var target: (any WKScriptMessageHandler)?
        init(_ target: any WKScriptMessageHandler) {
            self.target = target
        }
        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) {
            target?.userContentController(userContentController, didReceive: message)
        }
    }

    private static let domReadyMessageName = "slimDomReady"
    private static let domReadyUserScriptSource =
        "try{window.webkit.messageHandlers.slimDomReady.postMessage(location.href);}catch(e){}"
    private static let telemetryMessageName = "slimTelemetry"
    private static let maxTelemetryEntries = 50
    private static let telemetryUserScriptSource = """
    (function(){
      if (window.__slimTelemetryInstalled) return;
      window.__slimTelemetryInstalled = true;
      const post = (payload) => {
        try { window.webkit.messageHandlers.slimTelemetry.postMessage(payload); } catch(e) {}
      };
      const fmt = (args) => {
        try {
          return Array.from(args).map(a => {
            if (typeof a === 'string') return a;
            if (a instanceof Error) return a.stack || a.message || String(a);
            try { return JSON.stringify(a); } catch(_) { return String(a); }
          }).join(' ').slice(0, 1500);
        } catch(_) { return ''; }
      };
      for (const lvl of ['error', 'warn']) {
        const orig = console[lvl];
        if (typeof orig === 'function') {
          console[lvl] = function(...args) {
            post({ kind: 'console', level: lvl, message: fmt(args), timestamp: Date.now() / 1000 });
            return orig.apply(this, args);
          };
        }
      }
      window.addEventListener('error', (ev) => {
        const msg = (ev && (ev.message || (ev.error && ev.error.message))) || 'Script error';
        post({ kind: 'console', level: 'error', message: String(msg).slice(0, 1500), timestamp: Date.now() / 1000 });
      });
      window.addEventListener('unhandledrejection', (ev) => {
        const r = ev && ev.reason;
        const msg = (r && (r.stack || r.message)) ? String(r.stack || r.message) : String(r || 'Unhandled rejection');
        post({ kind: 'console', level: 'error', message: ('UnhandledRejection: ' + msg).slice(0, 1500), timestamp: Date.now() / 1000 });
      });
      const origFetch = window.fetch;
      if (typeof origFetch === 'function') {
        window.fetch = function(input, init) {
          const t0 = performance.now();
          const url = typeof input === 'string' ? input : (input && input.url ? input.url : String(input || ''));
          const method = ((init && init.method) || (input && input.method) || 'GET').toUpperCase();
          return origFetch.apply(this, arguments).then((resp) => {
            const dur = performance.now() - t0;
            const ct = (resp.headers && resp.headers.get && resp.headers.get('content-type')) || '';
            if (ct.toLowerCase().includes('json')) {
              try {
                resp.clone().text().then((txt) => {
                  post({ kind: 'network', method, url, status: resp.status || 0, durationMs: dur, bodyPreview: txt.slice(0, 1500) });
                }).catch(() => {
                  post({ kind: 'network', method, url, status: resp.status || 0, durationMs: dur });
                });
              } catch(_) {
                post({ kind: 'network', method, url, status: resp.status || 0, durationMs: dur });
              }
            } else {
              post({ kind: 'network', method, url, status: resp.status || 0, durationMs: dur });
            }
            return resp;
          }, (err) => {
            const dur = performance.now() - t0;
            post({ kind: 'network', method, url, status: 0, durationMs: dur, bodyPreview: String(err && err.message ? err.message : err).slice(0, 1500) });
            throw err;
          });
        };
      }
    })();
    """

    private struct ManagedTab {
        let tabId: String
        let profile: String
        let webView: WKWebView
        let dataStore: WKWebsiteDataStore
        var hasHeadlessDiet: Bool
        var lastMarkdown: String?
        var takeoverWindow: NSWindow?
        var addressField: NSTextField?
        var backButton: NSButton?
        var forwardButton: NSButton?
        var onResume: (@Sendable () -> Void)?
        var onAbort: (@Sendable () -> Void)?
        var takeoverHandled: Bool = false
        var lastActiveAt: Date = Date()
        var isFrozen: Bool = false
        var consoleLogs: [ConsoleEntry] = []
        var networkLogs: [NetworkEntry] = []
    }

    private let vault: SessionVault
    private let hardened: HardenedConfig
    private var offscreenWindow: NSWindow?
    private var tabs: [String: ManagedTab] = [:]
    private var webViewToTabId: [ObjectIdentifier: String] = [:]
    private var windowToTabId: [ObjectIdentifier: String] = [:]
    private var navContinuations: [ObjectIdentifier: CheckedContinuation<Void, Error>] = [:]
    private var navTimeouts: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var navTargetURLs: [ObjectIdentifier: String] = [:]

    private var warmDefaultWebView: WKWebView?
    private var warmDefaultHasHeadlessDiet = false
    private var warmReplenishTask: Task<Void, Never>?
    private var warmReaperTask: Task<Void, Never>?
    private var idleFreezeTask: Task<Void, Never>?

    private var adblockRuleList: WKContentRuleList?
    private var headlessDietRuleList: WKContentRuleList?
    private var bfcAllowlistRuleList: WKContentRuleList?
    private var rulesCompiled = false

    public init(vault: SessionVault, hardened: HardenedConfig = .disabled) {
        self.vault = vault
        self.hardened = hardened
        super.init()
    }

    // MARK: - Offscreen Host Window & Content Rules

    private func ensureOffscreenWindow() -> NSWindow {
        if let existing = offscreenWindow {
            return existing
        }
        let window = NSWindow(
            contentRect: NSRect(x: -10000, y: -10000, width: 1280, height: 800),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.collectionBehavior = [.ignoresCycle, .stationary]
        window.isReleasedWhenClosed = false
        window.orderOut(nil)
        self.offscreenWindow = window
        return window
    }

    private func ensureRuleListsCompiled() async {
        guard !rulesCompiled else { return }
        rulesCompiled = true
        let store = WKContentRuleListStore.default()

        if let existing = try? await store?.contentRuleList(forIdentifier: "slim-adblock-v2") {
            self.adblockRuleList = existing
        } else {
            self.adblockRuleList = try? await store?.compileContentRuleList(
                forIdentifier: "slim-adblock-v2",
                encodedContentRuleList: Self.adblockRulesJSON
            )
        }

        if let existing = try? await store?.contentRuleList(forIdentifier: "slim-headless-diet") {
            self.headlessDietRuleList = existing
        } else {
            self.headlessDietRuleList = try? await store?.compileContentRuleList(
                forIdentifier: "slim-headless-diet",
                encodedContentRuleList: Self.headlessDietRulesJSON
            )
        }

        if hardened.enabled {
            let escapedHost = hardened.allowedHost.replacingOccurrences(of: ".", with: "\\\\.")
            let allowlistJSON = """
            [
              {"trigger":{"url-filter":".*"},"action":{"type":"block"}},
              {"trigger":{"url-filter":"^https?://\(escapedHost):\(hardened.allowedPort)(/|$)"},"action":{"type":"ignore-previous-rules"}}
            ]
            """
            self.bfcAllowlistRuleList = try? await store?.compileContentRuleList(
                forIdentifier: "slim-bfc-allowlist",
                encodedContentRuleList: allowlistJSON
            )
        }
    }

    private func dataStore(for profile: String) -> WKWebsiteDataStore {
        if profile.isEmpty || profile == "default" {
            return WKWebsiteDataStore.default()
        }
        let uuid = Self.deterministicUUID(for: profile)
        return WKWebsiteDataStore(forIdentifier: uuid)
    }

    private static func deterministicUUID(for profile: String) -> UUID {
        let digest = SHA256.hash(data: Data("slim-browser-profile:\(profile)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        return UUID(uuid: tuple)
    }

    // MARK: - Public Engine API

    public func hasTab(_ tabId: String) -> Bool {
        tabs[tabId] != nil
    }

    public func currentURL(tabId: String) -> String? {
        tabs[tabId]?.webView.url?.absoluteString
    }

    public func consoleLogs(tabId: String) -> [ConsoleEntry] {
        tabs[tabId]?.consoleLogs ?? []
    }

    public func networkLogs(tabId: String) -> [NetworkEntry] {
        tabs[tabId]?.networkLogs ?? []
    }

    public func open(
        tabId: String,
        url: String,
        profile: String = "default",
        interactionState: Data? = nil
    ) async throws -> SemanticSnapshot {
        if hardened.enabled && !hardened.isURLAllowed(url) {
            throw SlimError.invalidURL("Blocked by --bfc-hardened allowlist: \(url)")
        }
        guard let parsedURL = URL(string: url), parsedURL.scheme != nil else {
            throw SlimError.invalidURL(url)
        }

        let start = CFAbsoluteTimeGetCurrent()
        await ensureRuleListsCompiled()

        let managed: ManagedTab
        if let existing = tabs[tabId], existing.profile == profile {
            ensureAttachedToOffscreen(tabId)
            managed = tabs[tabId] ?? existing
        } else {
            if tabs[tabId] != nil {
                await close(tabId: tabId)
            }
            managed = try await createWebViewTab(tabId: tabId, profile: profile, targetURL: parsedURL)
            tabs[tabId] = managed
            webViewToTabId[ObjectIdentifier(managed.webView)] = tabId
        }
        cancelWarmReaper()
        scheduleIdleFreezeCheck()

        // Sync cookies from SessionVault into WKHTTPCookieStore before navigation
        let cookies = await vault.loadCookies(profile: profile, domain: nil)
        for record in cookies {
            if let httpCookie = record.toHTTPCookie() {
                await managed.dataStore.httpCookieStore.setCookie(httpCookie)
            }
        }

        // Inject origin storage if available in SessionVault
        if let origin = Self.originString(for: parsedURL),
           let originStorage = await vault.loadOriginStorage(profile: profile, origin: origin),
           (!originStorage.localStorage.isEmpty || !originStorage.sessionStorage.isEmpty) {
            let importJS = SemanticScript.importStorageScript(
                local: originStorage.localStorage,
                session: originStorage.sessionStorage
            )
            let guardedJS = """
            if (window.location && window.location.origin === \(Self.jsStringLiteral(origin))) {
                \(importJS)
            }
            """
            let script = WKUserScript(
                source: guardedJS,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
            managed.webView.configuration.userContentController.addUserScript(script)
        }

        // Restore interaction state if waking from hibernation, otherwise navigate
        if let state = interactionState {
            managed.webView.interactionState = state
            try? await Task.sleep(for: .milliseconds(30))
            if managed.webView.url == nil || managed.webView.url?.absoluteString == "about:blank" {
                try await navigate(webView: managed.webView, to: parsedURL)
            }
        } else {
            try await navigate(webView: managed.webView, to: parsedURL)
        }

        // Minimal settle for SPA hydration; retry once only if DOM extraction is empty
        try? await Task.sleep(for: .milliseconds(10))

        var snap = try await extractSnapshot(
            tabId: tabId,
            loadTimeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        )
        if snap.nodes.isEmpty && snap.markdown.isEmpty {
            try? await Task.sleep(for: .milliseconds(40))
            snap = try await extractSnapshot(
                tabId: tabId,
                loadTimeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )
        }
        tabs[tabId]?.lastMarkdown = snap.markdown
        await syncToVault(tabId: tabId, profile: profile)
        return snap
    }

    public func snapshot(tabId: String) async throws -> SemanticSnapshot {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        let start = CFAbsoluteTimeGetCurrent()
        let snap = try await extractSnapshot(tabId: tabId, loadTimeMs: (CFAbsoluteTimeGetCurrent() - start) * 1000.0)
        tabs[tabId]?.lastMarkdown = snap.markdown
        scheduleIdleFreezeCheck()
        return snap
    }

    public func performAction(_ req: PageActionRequest) async throws -> (ok: Bool, message: String, snapshot: SemanticSnapshot) {
        guard tabs[req.tabId] != nil else {
            throw SlimError.tabNotFound(req.tabId)
        }
        ensureAttachedToOffscreen(req.tabId)
        guard let managed = tabs[req.tabId] else {
            throw SlimError.tabNotFound(req.tabId)
        }

        let start = CFAbsoluteTimeGetCurrent()
        var ok = true
        var message = "ok"

        switch req.kind {
        case .back:
            if managed.webView.canGoBack {
                managed.webView.goBack()
                try? await Task.sleep(for: .milliseconds(60))
                message = "Navigated back"
            } else {
                ok = false
                message = "Cannot go back"
            }
        case .forward:
            if managed.webView.canGoForward {
                managed.webView.goForward()
                try? await Task.sleep(for: .milliseconds(60))
                message = "Navigated forward"
            } else {
                ok = false
                message = "Cannot go forward"
            }
        case .reload:
            managed.webView.reload()
            try? await Task.sleep(for: .milliseconds(60))
            message = "Reloaded"
        case .click, .type, .select, .scroll:
            let js = SemanticScript.actionScript(
                kind: req.kind,
                ref: req.ref,
                text: req.text,
                submit: req.submit ?? false,
                direction: req.direction
            )
            let raw = try await managed.webView.evaluateJavaScript(js)
            let parsed = Self.parseActionResult(raw)
            ok = parsed.ok
            message = parsed.message
            let settleMs = (req.kind == .click) ? 60 : 20
            try? await Task.sleep(for: .milliseconds(settleMs))
        }

        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        let snap = try await extractSnapshot(tabId: req.tabId, loadTimeMs: elapsedMs)
        tabs[req.tabId]?.lastMarkdown = snap.markdown
        await syncToVault(tabId: req.tabId, profile: managed.profile)
        scheduleIdleFreezeCheck()
        return (ok, message, snap)
    }

    public func evaluate(tabId: String, script: String) async throws -> String {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        let result = try await managed.webView.evaluateJavaScript(script)
        scheduleIdleFreezeCheck()
        return Self.stringifyJSResult(result)
    }

    public func syncToVault(tabId: String, profile: String) async {
        guard let managed = tabs[tabId] else { return }

        // 1. Sync all cookies (including HttpOnly) from WKHTTPCookieStore
        let httpCookies = await managed.dataStore.httpCookieStore.allCookies()
        if !httpCookies.isEmpty {
            let records = httpCookies.map { CookieRecord(from: $0) }
            await vault.saveCookies(records, profile: profile)
        }

        // 2. Sync localStorage + sessionStorage for current origin
        if let raw = try? await managed.webView.evaluateJavaScript(SemanticScript.exportStorageScript),
           let storage = Self.parseOriginStorage(raw, fallbackURL: managed.webView.url) {
            await vault.saveOriginStorage(storage, profile: profile)
        }
    }

    public func suspend(tabId: String) async {
        guard var managed = tabs[tabId] else { return }
        if managed.takeoverWindow == nil {
            managed.webView.removeFromSuperview()
        }
        await managed.webView.setAllMediaPlaybackSuspended(true)
        managed.isFrozen = true
        tabs[tabId] = managed
    }

    /// Detaches idle Tier 2 tabs from the offscreen host window and suspends media playback
    /// so WebKit's `inactiveSchedulingPolicy = .suspend` pauses JS & layout to 0.0% CPU.
    public func freezeIdleTabs(idleSeconds: Double = 20) async {
        let now = Date()
        let idsToFreeze = tabs.values.compactMap { managed -> String? in
            guard managed.takeoverWindow == nil,
                  !managed.isFrozen,
                  now.timeIntervalSince(managed.lastActiveAt) >= idleSeconds else {
                return nil
            }
            return managed.tabId
        }
        for id in idsToFreeze {
            await suspend(tabId: id)
        }
    }

    private func ensureAttachedToOffscreen(_ tabId: String) {
        guard var managed = tabs[tabId] else { return }
        managed.lastActiveAt = Date()
        if managed.takeoverWindow == nil && managed.webView.superview == nil {
            let host = ensureOffscreenWindow()
            managed.webView.translatesAutoresizingMaskIntoConstraints = true
            if managed.webView.frame.width <= 0 || managed.webView.frame.height <= 0 {
                managed.webView.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
            }
            host.contentView?.addSubview(managed.webView)
        }
        managed.isFrozen = false
        tabs[tabId] = managed
    }

    private func scheduleIdleFreezeCheck(idleSeconds: Double = 20) {
        guard idleFreezeTask == nil else { return }
        let hasActiveOffscreenTab = tabs.values.contains { $0.takeoverWindow == nil && !$0.isFrozen }
        guard hasActiveOffscreenTab else { return }

        idleFreezeTask = Task(priority: .utility) { @MainActor [weak self] in
            defer { self?.idleFreezeTask = nil }
            while let self, !Task.isCancelled {
                let now = Date()
                let activeTabs = self.tabs.values.filter { $0.takeoverWindow == nil && !$0.isFrozen }
                guard !activeTabs.isEmpty else { return }

                let earliestActive = activeTabs.map(\.lastActiveAt).min() ?? now
                let elapsed = now.timeIntervalSince(earliestActive)
                let remaining = max(0.5, idleSeconds - elapsed)
                try? await Task.sleep(for: .seconds(remaining))
                guard !Task.isCancelled else { return }
                await self.freezeIdleTabs(idleSeconds: idleSeconds)
            }
        }
    }

    public func hibernate(tabId: String, profile: String) async throws -> HibernatedTabData {
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }

        await syncToVault(tabId: tabId, profile: profile)
        await managed.webView.setAllMediaPlaybackSuspended(true)

        let interactionData = managed.webView.interactionState as? Data
        let url = managed.webView.url?.absoluteString ?? "about:blank"
        let title = managed.webView.title ?? ""
        let lastMarkdown = managed.lastMarkdown

        // Close any active takeover window cleanly
        if let win = managed.takeoverWindow {
            windowToTabId.removeValue(forKey: ObjectIdentifier(win))
            win.delegate = nil
            win.orderOut(nil)
            win.close()
        }

        // Destroy WKWebView -> terminates its WebContent process -> 0 MB RAM
        let wvId = ObjectIdentifier(managed.webView)
        cancelPendingNavigation(for: wvId)
        managed.webView.stopLoading()
        managed.webView.navigationDelegate = nil
        managed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.domReadyMessageName)
        managed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.telemetryMessageName)
        managed.webView.removeFromSuperview()
        webViewToTabId.removeValue(forKey: wvId)
        tabs.removeValue(forKey: tabId)
        if tabs.isEmpty {
            idleFreezeTask?.cancel()
            idleFreezeTask = nil
            scheduleWarmReaperIfIdle()
        }

        return HibernatedTabData(
            tabId: tabId,
            profile: profile,
            url: url,
            title: title,
            tier: .tier2,
            interactionState: interactionData,
            markdownSnapshot: lastMarkdown,
            updatedAt: Date()
        )
    }

    // MARK: - Instant <10ms Human Takeover Window

    public func presentTakeoverWindow(
        tabId: String,
        reason: String,
        onResume: @escaping @Sendable () -> Void,
        onAbort: @escaping @Sendable () -> Void
    ) async throws {
        guard var managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }

        // If already presented, just bring to front
        if let existingWindow = managed.takeoverWindow {
            managed.onResume = onResume
            managed.onAbort = onAbort
            managed.takeoverHandled = false
            tabs[tabId] = managed
            NSApp.activate(ignoringOtherApps: true)
            existingWindow.makeKeyAndOrderFront(nil)
            return
        }

        // Remove headless diet so images, fonts, and CAPTCHAs render cleanly for the human
        var shouldReloadForMedia = false
        if managed.hasHeadlessDiet, let diet = headlessDietRuleList {
            managed.webView.configuration.userContentController.remove(diet)
            managed.hasHeadlessDiet = false
            shouldReloadForMedia = true
        }

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 852),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Slim Browser — Human Takeover [\(tabId)]"
        window.isReleasedWhenClosed = false
        window.center()
        window.delegate = self

        let rootView = NSView(frame: window.contentLayoutRect)
        rootView.autoresizingMask = [.width, .height]
        window.contentView = rootView

        // Sleek native macOS Navigation Bar + Agent Takeover Controls
        let banner = NSVisualEffectView()
        banner.material = .headerView
        banner.blendingMode = .withinWindow
        banner.state = .active
        banner.translatesAutoresizingMaskIntoConstraints = false

        let bannerBorder = NSBox()
        bannerBorder.boxType = .separator
        bannerBorder.translatesAutoresizingMaskIntoConstraints = false

        let backButton = NSButton(title: "◀", target: self, action: #selector(handleBackClicked(_:)))
        backButton.bezelStyle = .texturedRounded
        backButton.keyEquivalent = "["
        backButton.keyEquivalentModifierMask = [.command]
        backButton.toolTip = "Back (⌘[)"
        backButton.isEnabled = managed.webView.canGoBack
        backButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        backButton.translatesAutoresizingMaskIntoConstraints = false

        let forwardButton = NSButton(title: "▶", target: self, action: #selector(handleForwardClicked(_:)))
        forwardButton.bezelStyle = .texturedRounded
        forwardButton.keyEquivalent = "]"
        forwardButton.keyEquivalentModifierMask = [.command]
        forwardButton.toolTip = "Forward (⌘])"
        forwardButton.isEnabled = managed.webView.canGoForward
        forwardButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        forwardButton.translatesAutoresizingMaskIntoConstraints = false

        let reloadButton = NSButton(title: "↻", target: self, action: #selector(handleReloadClicked(_:)))
        reloadButton.bezelStyle = .texturedRounded
        reloadButton.keyEquivalent = "r"
        reloadButton.keyEquivalentModifierMask = [.command]
        reloadButton.toolTip = "Reload (⌘R)"
        reloadButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        reloadButton.translatesAutoresizingMaskIntoConstraints = false

        let urlText = managed.webView.url?.absoluteString ?? ""
        let addressField = NSTextField(string: urlText)
        addressField.placeholderString = "Enter URL or search..."
        addressField.font = NSFont.systemFont(ofSize: 13)
        addressField.bezelStyle = .roundedBezel
        addressField.focusRingType = .default
        addressField.target = self
        addressField.action = #selector(handleAddressSubmitted(_:))
        addressField.identifier = NSUserInterfaceItemIdentifier(tabId)
        addressField.translatesAutoresizingMaskIntoConstraints = false

        let focusAddressButton = NSButton(title: "", target: self, action: #selector(handleFocusAddress(_:)))
        focusAddressButton.isTransparent = true
        focusAddressButton.keyEquivalent = "l"
        focusAddressButton.keyEquivalentModifierMask = [.command]
        focusAddressButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        focusAddressButton.translatesAutoresizingMaskIntoConstraints = false

        let abortButton = NSButton(title: "Abort", target: self, action: #selector(handleAbortClicked(_:)))
        abortButton.bezelStyle = .rounded
        abortButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        abortButton.translatesAutoresizingMaskIntoConstraints = false

        let resumeButton = NSButton(title: "Resume (⌘↩)", target: self, action: #selector(handleResumeClicked(_:)))
        resumeButton.bezelStyle = .rounded
        resumeButton.keyEquivalent = "\r"
        resumeButton.keyEquivalentModifierMask = [.command]
        resumeButton.contentTintColor = .controlAccentColor
        resumeButton.identifier = NSUserInterfaceItemIdentifier(tabId)
        resumeButton.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(backButton)
        banner.addSubview(forwardButton)
        banner.addSubview(reloadButton)
        banner.addSubview(addressField)
        banner.addSubview(focusAddressButton)
        banner.addSubview(abortButton)
        banner.addSubview(resumeButton)

        // Reparent live WKWebView from offscreen host into Takeover Window (<10ms!)
        let webView = managed.webView
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false

        rootView.addSubview(banner)
        rootView.addSubview(bannerBorder)
        rootView.addSubview(webView)

        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: rootView.topAnchor),
            banner.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            banner.heightAnchor.constraint(equalToConstant: 44),

            backButton.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 10),
            backButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 30),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 4),
            forwardButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 30),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 4),
            reloadButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 30),

            addressField.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 10),
            addressField.centerYAnchor.constraint(equalTo: banner.centerYAnchor),
            addressField.trailingAnchor.constraint(equalTo: abortButton.leadingAnchor, constant: -10),

            focusAddressButton.widthAnchor.constraint(equalToConstant: 1),
            focusAddressButton.heightAnchor.constraint(equalToConstant: 1),
            focusAddressButton.leadingAnchor.constraint(equalTo: banner.leadingAnchor),
            focusAddressButton.topAnchor.constraint(equalTo: banner.topAnchor),

            resumeButton.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -10),
            resumeButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            abortButton.trailingAnchor.constraint(equalTo: resumeButton.leadingAnchor, constant: -6),
            abortButton.centerYAnchor.constraint(equalTo: banner.centerYAnchor),

            bannerBorder.topAnchor.constraint(equalTo: banner.bottomAnchor),
            bannerBorder.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            bannerBorder.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),

            webView.topAnchor.constraint(equalTo: bannerBorder.bottomAnchor),
            webView.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            webView.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),
        ])

        managed.takeoverWindow = window
        managed.addressField = addressField
        managed.backButton = backButton
        managed.forwardButton = forwardButton
        managed.onResume = onResume
        managed.onAbort = onAbort
        managed.takeoverHandled = false
        managed.lastActiveAt = Date()
        managed.isFrozen = false
        tabs[tabId] = managed
        windowToTabId[ObjectIdentifier(window)] = tabId

        if shouldReloadForMedia {
            webView.reload()
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    public func dismissTakeoverWindow(tabId: String) async {
        guard var managed = tabs[tabId] else { return }

        let window = managed.takeoverWindow
        managed.takeoverWindow = nil
        managed.onResume = nil
        managed.onAbort = nil
        managed.takeoverHandled = true

        // Reparent WKWebView back to hidden offscreen host
        let host = ensureOffscreenWindow()
        let webView = managed.webView
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.frame = NSRect(x: 0, y: 0, width: 1280, height: 800)
        host.contentView?.addSubview(webView)

        // Re-enable headless diet for subsequent agent browsing
        if !managed.hasHeadlessDiet, let diet = headlessDietRuleList {
            webView.configuration.userContentController.add(diet)
            managed.hasHeadlessDiet = true
        }

        managed.lastActiveAt = Date()
        managed.isFrozen = false
        tabs[tabId] = managed
        scheduleIdleFreezeCheck()

        if let window {
            windowToTabId.removeValue(forKey: ObjectIdentifier(window))
            window.delegate = nil
            window.orderOut(nil)
            window.close()
        }

        await syncToVault(tabId: tabId, profile: managed.profile)
    }

    @objc private func handleBackClicked(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue, let managed = tabs[tabId] else { return }
        if managed.webView.canGoBack {
            managed.webView.goBack()
        }
    }

    @objc private func handleForwardClicked(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue, let managed = tabs[tabId] else { return }
        if managed.webView.canGoForward {
            managed.webView.goForward()
        }
    }

    @objc private func handleReloadClicked(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue, let managed = tabs[tabId] else { return }
        if managed.webView.isLoading {
            managed.webView.stopLoading()
        } else {
            managed.webView.reload()
        }
    }

    @objc private func handleFocusAddress(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue,
              let managed = tabs[tabId],
              let field = managed.addressField else { return }
        managed.takeoverWindow?.makeFirstResponder(field)
        field.selectText(nil)
    }

    @objc private func handleAddressSubmitted(_ sender: NSTextField) {
        guard let tabId = sender.identifier?.rawValue, let managed = tabs[tabId] else { return }
        let raw = sender.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let urlString: String
        if raw.contains("://") {
            urlString = raw
        } else if raw.contains(".") && !raw.contains(" ") {
            urlString = "https://\(raw)"
        } else {
            let q = raw.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? raw
            urlString = "https://www.google.com/search?q=\(q)"
        }
        if hardened.enabled && !hardened.isURLAllowed(urlString) {
            return
        }
        if let url = URL(string: urlString) {
            managed.webView.load(URLRequest(url: url))
            managed.takeoverWindow?.makeFirstResponder(managed.webView)
        }
    }

    private func syncTakeoverChrome(for webView: WKWebView) {
        guard let tabId = webViewToTabId[ObjectIdentifier(webView)],
              let managed = tabs[tabId],
              managed.takeoverWindow != nil else { return }
        if let urlStr = webView.url?.absoluteString,
           managed.takeoverWindow?.firstResponder !== managed.addressField?.currentEditor() {
            managed.addressField?.stringValue = urlStr
        }
        managed.backButton?.isEnabled = webView.canGoBack
        managed.forwardButton?.isEnabled = webView.canGoForward
        if let title = webView.title, !title.isEmpty {
            managed.takeoverWindow?.title = "\(title) — Slim [\(tabId)]"
        }
    }

    @objc private func handleResumeClicked(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue else { return }
        finishTakeoverInteraction(tabId: tabId, aborted: false)
    }

    @objc private func handleAbortClicked(_ sender: NSButton) {
        guard let tabId = sender.identifier?.rawValue else { return }
        finishTakeoverInteraction(tabId: tabId, aborted: true)
    }

    public func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              let tabId = windowToTabId[ObjectIdentifier(window)] else { return }
        finishTakeoverInteraction(tabId: tabId, aborted: false)
    }

    private func finishTakeoverInteraction(tabId: String, aborted: Bool) {
        guard var managed = tabs[tabId], !managed.takeoverHandled else { return }
        managed.takeoverHandled = true
        let callback = aborted ? managed.onAbort : managed.onResume
        managed.onResume = nil
        managed.onAbort = nil
        tabs[tabId] = managed

        Task { @MainActor in
            await self.dismissTakeoverWindow(tabId: tabId)
            callback?()
        }
    }

    // MARK: - Screenshot & Lifecycle

    public func screenshot(tabId: String) async throws -> ScreenshotResponse {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        let config = WKSnapshotConfiguration()
        config.rect = managed.webView.bounds
        let image = try await managed.webView.takeSnapshot(configuration: config)

        guard let tiffData = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiffData),
              let jpegData = bitmap.representation(using: .jpeg, properties: [NSBitmapImageRep.PropertyKey.compressionFactor: 0.78]) else {
            throw SlimError.actionFailed("Failed to encode WebKit snapshot as JPEG")
        }

        scheduleIdleFreezeCheck()
        return ScreenshotResponse(
            tabId: tabId,
            mimeType: "image/jpeg",
            base64: jpegData.base64EncodedString(),
            width: Int(image.size.width),
            height: Int(image.size.height)
        )
    }

    public func setViewport(tabId: String, width: Int, height: Int) async throws {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        managed.webView.frame = rect
        managed.webView.layoutSubtreeIfNeeded()
        _ = try? await managed.webView.callAsyncJavaScript(
            "return await new Promise(r => requestAnimationFrame(() => r('ok')));",
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        scheduleIdleFreezeCheck()
    }

    /// 1-pass multi-viewport screenshot capture without reloading between viewports.
    public func printViewports(
        tabId: String,
        viewports: [ViewportSpec],
        outPaths: [String],
        format: String = "png"
    ) async throws -> [PrintArtifact] {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard var managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }

        // Lift headless image/font diet once if active so visual prints render full media/styles
        if managed.hasHeadlessDiet, let diet = headlessDietRuleList {
            managed.webView.configuration.userContentController.remove(diet)
            managed.hasHeadlessDiet = false
            tabs[tabId] = managed
            if let currentURL = managed.webView.url {
                try await navigate(webView: managed.webView, to: currentURL, timeoutSeconds: 12.0)
                try? await Task.sleep(for: .milliseconds(30))
            }
        }

        let originalFrame = managed.webView.frame
        let defaultFmt = FastImageFormat.parse(format)
        var artifacts: [PrintArtifact] = []

        for (idx, vp) in viewports.enumerated() {
            let capStart = CFAbsoluteTimeGetCurrent()
            let targetPath = idx < outPaths.count ? outPaths[idx] : "/tmp/slim-\(tabId)-\(vp.name).\(defaultFmt.fileExtension)"
            let ext = URL(fileURLWithPath: targetPath).pathExtension.lowercased()
            let imgFmt: FastImageFormat = ext.isEmpty ? defaultFmt : FastImageFormat.parse(ext)

            // Resize live WKWebView in-place (instant CSS media-query reflow, zero reload!)
            let rect = NSRect(x: 0, y: 0, width: vp.width, height: vp.height)
            managed.webView.frame = rect
            managed.webView.layoutSubtreeIfNeeded()
            _ = try? await managed.webView.callAsyncJavaScript(
                "return await new Promise(r => requestAnimationFrame(() => r('ok')));",
                arguments: [:],
                in: nil,
                contentWorld: .page
            )

            let config = WKSnapshotConfiguration()
            config.rect = NSRect(x: 0, y: 0, width: vp.width, height: vp.height)
            config.snapshotWidth = NSNumber(value: vp.width)
            let image = try await managed.webView.takeSnapshot(configuration: config)

            let cgImage: CGImage? = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                ?? image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.cgImage }
            guard let cgImage else {
                throw SlimError.actionFailed("Failed to rasterize viewport \(vp.name)")
            }

            let written = try await Self.encodeAndWriteFastImage(
                cgImage,
                to: targetPath,
                format: imgFmt,
                viewportName: vp.name
            )

            let capMs = (CFAbsoluteTimeGetCurrent() - capStart) * 1000.0
            artifacts.append(PrintArtifact(
                path: written.path,
                viewport: vp.name,
                width: vp.width,
                height: vp.height,
                bytes: written.bytes,
                captureMs: capMs
            ))
        }

        // Restore original offscreen frame
        managed.webView.frame = originalFrame
        managed.webView.layoutSubtreeIfNeeded()
        scheduleIdleFreezeCheck()
        return artifacts
    }

    public func createPDF(tabId: String, outPath: String) async throws -> PrintArtifact {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard var managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }

        // Lift headless image/font diet once if active so PDF renders full media/styles
        if managed.hasHeadlessDiet, let diet = headlessDietRuleList {
            managed.webView.configuration.userContentController.remove(diet)
            managed.hasHeadlessDiet = false
            tabs[tabId] = managed
            if let currentURL = managed.webView.url {
                try await navigate(webView: managed.webView, to: currentURL, timeoutSeconds: 12.0)
                try? await Task.sleep(for: .milliseconds(30))
            }
        }

        let capStart = CFAbsoluteTimeGetCurrent()
        let pdfData = try await managed.webView.pdf(configuration: WKPDFConfiguration())
        let fileURL = URL(fileURLWithPath: outPath)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try pdfData.write(to: fileURL, options: .atomic)
        let capMs = (CFAbsoluteTimeGetCurrent() - capStart) * 1000.0

        scheduleIdleFreezeCheck()
        return PrintArtifact(
            path: fileURL.path,
            viewport: "pdf",
            width: 0,
            height: 0,
            bytes: pdfData.count,
            captureMs: capMs
        )
    }

    private nonisolated static func encodeAndWriteFastImage(
        _ cgImage: CGImage,
        to targetPath: String,
        format: FastImageFormat,
        viewportName: String
    ) async throws -> (path: String, bytes: Int) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    guard let fileData = FastImageEncoder.encode(cgImage: cgImage, format: format, quality: 0.78) else {
                        throw SlimError.actionFailed("Failed to encode \(format.rawValue) for viewport \(viewportName)")
                    }
                    let fileURL = URL(fileURLWithPath: targetPath)
                    try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fileData.write(to: fileURL, options: .atomic)
                    continuation.resume(returning: (fileURL.path, fileData.count))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func waitFor(tabId: String, text: String?, selector: String?, timeoutMs: Int = 5000) async throws -> Bool {
        guard tabs[tabId] != nil else {
            throw SlimError.tabNotFound(tabId)
        }
        ensureAttachedToOffscreen(tabId)
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        let textJSON = (try? String(data: JSONEncoder().encode(text ?? ""), encoding: .utf8)) ?? "\"\""
        let selJSON = (try? String(data: JSONEncoder().encode(selector ?? ""), encoding: .utf8)) ?? "\"\""
        let script = """
        new Promise((resolve) => {
          const wantText = \(textJSON);
          const wantSel = \(selJSON);
          const check = () => {
            if (wantSel && document.querySelector(wantSel)) return true;
            if (wantText && document.body && (document.body.innerText || '').includes(wantText)) return true;
            return !wantSel && !wantText;
          };
          if (check()) { resolve('true'); return; }
          const obs = new MutationObserver(() => {
            if (check()) { obs.disconnect(); clearTimeout(t); resolve('true'); }
          });
          obs.observe(document.documentElement || document.body, { childList: true, subtree: true, characterData: true, attributes: true });
          const t = setTimeout(() => { obs.disconnect(); resolve('false'); }, \(max(100, min(timeoutMs, 30000))));
        })
        """
        let res = try await managed.webView.callAsyncJavaScript(
            "return await " + script,
            arguments: [:],
            in: nil,
            contentWorld: .page
        )
        return (res as? String) == "true"
    }

    public func close(tabId: String) async {
        guard let managed = tabs[tabId] else { return }

        if let win = managed.takeoverWindow {
            windowToTabId.removeValue(forKey: ObjectIdentifier(win))
            win.delegate = nil
            win.orderOut(nil)
            win.close()
        }

        let wvId = ObjectIdentifier(managed.webView)
        cancelPendingNavigation(for: wvId)
        managed.webView.stopLoading()
        managed.webView.navigationDelegate = nil
        managed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.domReadyMessageName)
        managed.webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.telemetryMessageName)
        managed.webView.removeFromSuperview()
        webViewToTabId.removeValue(forKey: wvId)
        tabs.removeValue(forKey: tabId)
        if tabs.isEmpty {
            idleFreezeTask?.cancel()
            idleFreezeTask = nil
            scheduleWarmReaperIfIdle()
        }
    }

    public func closeAll() async {
        idleFreezeTask?.cancel()
        idleFreezeTask = nil
        discardWarmDefaultWebView()
        let ids = Array(tabs.keys)
        for id in ids {
            await close(tabId: id)
        }
    }

    // MARK: - WKWebView Construction, Pre-Warmed Pool & Navigation

    private func buildConfiguredWebView(store: WKWebsiteDataStore) -> (webView: WKWebView, hasHeadlessDiet: Bool) {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        config.preferences.inactiveSchedulingPolicy = .suspend
        config.upgradeKnownHostsToHTTPS = true
        config.mediaTypesRequiringUserActionForPlayback = .all

        let ucc = config.userContentController
        let tamerScript = WKUserScript(
            source: SemanticScript.runtimeTamerScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: false
        )
        ucc.addUserScript(tamerScript)

        let domReadyScript = WKUserScript(
            source: Self.domReadyUserScriptSource,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        ucc.addUserScript(domReadyScript)
        ucc.add(WeakScriptMessageHandler(self), name: Self.domReadyMessageName)

        let telemetryScript = WKUserScript(
            source: Self.telemetryUserScriptSource,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        ucc.addUserScript(telemetryScript)
        ucc.add(WeakScriptMessageHandler(self), name: Self.telemetryMessageName)

        if let adblock = adblockRuleList {
            ucc.add(adblock)
        }
        var hasDiet = false
        if let diet = headlessDietRuleList {
            ucc.add(diet)
            hasDiet = true
        }
        if hardened.enabled, let allowlist = bfcAllowlistRuleList {
            ucc.add(allowlist)
        }

        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1280, height: 800), configuration: config)
        webView.isInspectable = true
        webView.navigationDelegate = self

        let host = ensureOffscreenWindow()
        host.contentView?.addSubview(webView)

        return (webView, hasDiet)
    }

    private func scheduleWarmDefaultReplenish() {
        guard warmDefaultWebView == nil, warmReplenishTask == nil else { return }
        warmReplenishTask = Task(priority: .utility) { @MainActor [weak self] in
            defer { self?.warmReplenishTask = nil }
            guard let self, !Task.isCancelled else { return }
            await self.ensureRuleListsCompiled()
            guard !Task.isCancelled, self.warmDefaultWebView == nil else { return }

            let store = WKWebsiteDataStore.default()
            let built = self.buildConfiguredWebView(store: store)
            if let blankURL = URL(string: "about:blank") {
                built.webView.load(URLRequest(url: blankURL))
            }
            self.warmDefaultWebView = built.webView
            self.warmDefaultHasHeadlessDiet = built.hasHeadlessDiet
            if self.tabs.isEmpty {
                self.scheduleWarmReaperIfIdle()
            }
        }
    }

    private func cancelWarmReaper() {
        warmReaperTask?.cancel()
        warmReaperTask = nil
    }

    private func scheduleWarmReaperIfIdle() {
        warmReaperTask?.cancel()
        warmReaperTask = nil
        guard tabs.isEmpty, (warmDefaultWebView != nil || warmReplenishTask != nil) else { return }
        warmReaperTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(45))
            guard let self, !Task.isCancelled else { return }
            self.warmReaperTask = nil
            if self.tabs.isEmpty {
                self.discardWarmDefaultWebView()
            }
        }
    }

    private func discardWarmDefaultWebView() {
        warmReaperTask?.cancel()
        warmReaperTask = nil
        warmReplenishTask?.cancel()
        warmReplenishTask = nil
        if let warmWV = warmDefaultWebView {
            warmDefaultWebView = nil
            warmDefaultHasHeadlessDiet = false
            let wvId = ObjectIdentifier(warmWV)
            cancelPendingNavigation(for: wvId)
            warmWV.stopLoading()
            warmWV.navigationDelegate = nil
            warmWV.configuration.userContentController.removeScriptMessageHandler(forName: Self.domReadyMessageName)
            warmWV.configuration.userContentController.removeScriptMessageHandler(forName: Self.telemetryMessageName)
            warmWV.removeFromSuperview()
        }
    }

    private func createWebViewTab(tabId: String, profile: String, targetURL: URL) async throws -> ManagedTab {
        let isDefault = profile.isEmpty || profile == "default"
        let store = dataStore(for: profile)

        // Pop pre-warmed WKWebView in <1 ms for the default profile and replenish asynchronously
        if isDefault, let warmWV = warmDefaultWebView {
            warmDefaultWebView = nil
            let hasDiet = warmDefaultHasHeadlessDiet
            warmDefaultHasHeadlessDiet = false
            scheduleWarmDefaultReplenish()

            return ManagedTab(
                tabId: tabId,
                profile: profile,
                webView: warmWV,
                dataStore: store,
                hasHeadlessDiet: hasDiet
            )
        }

        let built = buildConfiguredWebView(store: store)
        if isDefault {
            scheduleWarmDefaultReplenish()
        }

        return ManagedTab(
            tabId: tabId,
            profile: profile,
            webView: built.webView,
            dataStore: store,
            hasHeadlessDiet: built.hasHeadlessDiet
        )
    }

    private func navigate(webView: WKWebView, to url: URL, timeoutSeconds: Double = 25.0) async throws {
        let wvId = ObjectIdentifier(webView)
        cancelPendingNavigation(for: wvId)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            navContinuations[wvId] = continuation
            navTargetURLs[wvId] = url.absoluteString
            navTimeouts[wvId] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(timeoutSeconds))
                guard let self, let cont = self.navContinuations.removeValue(forKey: wvId) else { return }
                self.navTimeouts.removeValue(forKey: wvId)
                self.navTargetURLs.removeValue(forKey: wvId)
                cont.resume(throwing: SlimError.timeout("WebKit navigation timed out after \(Int(timeoutSeconds))s"))
            }
            var request = URLRequest(url: url)
            request.timeoutInterval = timeoutSeconds
            webView.load(request)
        }
    }

    private func resolvePendingNavigation(for wvId: ObjectIdentifier) {
        navTimeouts.removeValue(forKey: wvId)?.cancel()
        navTargetURLs.removeValue(forKey: wvId)
        if let cont = navContinuations.removeValue(forKey: wvId) {
            cont.resume()
        }
    }

    private func failPendingNavigation(for wvId: ObjectIdentifier, error: any Error) {
        navTimeouts.removeValue(forKey: wvId)?.cancel()
        navTargetURLs.removeValue(forKey: wvId)
        if let cont = navContinuations.removeValue(forKey: wvId) {
            cont.resume(throwing: error)
        }
    }

    private func cancelPendingNavigation(for wvId: ObjectIdentifier) {
        navTimeouts.removeValue(forKey: wvId)?.cancel()
        navTargetURLs.removeValue(forKey: wvId)
        if let cont = navContinuations.removeValue(forKey: wvId) {
            cont.resume(throwing: CancellationError())
        }
    }

    // MARK: - WKScriptMessageHandler (DOMContentLoaded Fast-Path & Telemetry)

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        if message.name == Self.telemetryMessageName {
            guard let webView = message.webView,
                  let tabId = webViewToTabId[ObjectIdentifier(webView)],
                  var managed = tabs[tabId],
                  let dict = message.body as? [String: Any],
                  let kind = dict["kind"] as? String else { return }
            if kind == "console" {
                let level = (dict["level"] as? String) ?? "error"
                let msg = (dict["message"] as? String) ?? ""
                let ts = (dict["timestamp"] as? Double) ?? Date().timeIntervalSince1970
                managed.consoleLogs.append(ConsoleEntry(level: level, message: msg, timestamp: ts))
                if managed.consoleLogs.count > Self.maxTelemetryEntries {
                    managed.consoleLogs.removeFirst(managed.consoleLogs.count - Self.maxTelemetryEntries)
                }
                tabs[tabId] = managed
            } else if kind == "network" {
                let method = (dict["method"] as? String) ?? "GET"
                let url = (dict["url"] as? String) ?? ""
                let status = (dict["status"] as? Int) ?? (dict["status"] as? NSNumber)?.intValue ?? 0
                let durationMs = (dict["durationMs"] as? Double) ?? (dict["durationMs"] as? NSNumber)?.doubleValue ?? 0
                let bodyPreview = dict["bodyPreview"] as? String
                managed.networkLogs.append(NetworkEntry(
                    method: method,
                    url: url,
                    status: status,
                    durationMs: durationMs,
                    bodyPreview: bodyPreview
                ))
                if managed.networkLogs.count > Self.maxTelemetryEntries {
                    managed.networkLogs.removeFirst(managed.networkLogs.count - Self.maxTelemetryEntries)
                }
                tabs[tabId] = managed
            }
            return
        }

        guard message.name == Self.domReadyMessageName,
              message.frameInfo.isMainFrame,
              let webView = message.webView else { return }
        let wvId = ObjectIdentifier(webView)
        if let href = message.body as? String,
           href == "about:blank",
           navTargetURLs[wvId] != "about:blank" {
            return
        }
        resolvePendingNavigation(for: wvId)
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
    ) {
        if hardened.enabled {
            let urlString = navigationAction.request.url?.absoluteString ?? ""
            if urlString != "about:blank" && !hardened.isURLAllowed(urlString) {
                decisionHandler(.cancel)
                return
            }
        }
        decisionHandler(.allow)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        syncTakeoverChrome(for: webView)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncTakeoverChrome(for: webView)
        resolvePendingNavigation(for: ObjectIdentifier(webView))
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        let nsErr = error as NSError
        // Ignore NSURLErrorCancelled (-999) caused by rapid redirects
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        failPendingNavigation(for: ObjectIdentifier(webView), error: error)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        let nsErr = error as NSError
        if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled { return }
        failPendingNavigation(for: ObjectIdentifier(webView), error: error)
    }

    // MARK: - Snapshot & JS Result Parsing

    private func extractSnapshot(tabId: String, loadTimeMs: Double) async throws -> SemanticSnapshot {
        guard let managed = tabs[tabId] else {
            throw SlimError.tabNotFound(tabId)
        }
        let raw = try await managed.webView.evaluateJavaScript(SemanticScript.extractScript)
        let fallbackURL = managed.webView.url?.absoluteString ?? "about:blank"
        let fallbackTitle = managed.webView.title ?? ""
        return Self.parseSnapshot(
            raw: raw,
            tabId: tabId,
            fallbackURL: fallbackURL,
            fallbackTitle: fallbackTitle,
            loadTimeMs: loadTimeMs
        )
    }

    private static func parseSnapshot(
        raw: Any?,
        tabId: String,
        fallbackURL: String,
        fallbackTitle: String,
        loadTimeMs: Double
    ) -> SemanticSnapshot {
        var dict: [String: Any]?
        if let str = raw as? String, let data = str.data(using: .utf8) {
            dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        } else if let d = raw as? [String: Any] {
            dict = d
        }

        guard let d = dict else {
            return SemanticSnapshot(
                tabId: tabId,
                url: fallbackURL,
                title: fallbackTitle,
                tier: .tier2,
                nodes: [],
                markdown: "",
                rawHTMLLength: 0,
                needsJS: false,
                loadTimeMs: loadTimeMs
            )
        }

        let url = (d["url"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackURL
        let title = (d["title"] as? String) ?? fallbackTitle
        let markdown = (d["markdown"] as? String) ?? ""
        let rawHTMLLength = (d["rawHTMLLength"] as? Int) ?? (d["htmlLength"] as? Int) ?? 0
        let needsJS = (d["needsJS"] as? Bool) ?? false

        var nodes: [SemanticNode] = []
        if let rawNodes = d["nodes"] as? [[String: Any]] {
            nodes.reserveCapacity(rawNodes.count)
            for item in rawNodes {
                let ref = (item["ref"] as? String) ?? ""
                let role = (item["role"] as? String) ?? "generic"
                let name = (item["name"] as? String) ?? ""
                let tag = (item["tag"] as? String) ?? ""
                guard !ref.isEmpty else { continue }
                nodes.append(
                    SemanticNode(
                        ref: ref,
                        role: role,
                        name: name,
                        tag: tag,
                        value: item["value"] as? String,
                        href: item["href"] as? String,
                        placeholder: item["placeholder"] as? String,
                        inputType: item["inputType"] as? String,
                        checked: item["checked"] as? Bool,
                        disabled: item["disabled"] as? Bool,
                        selector: item["selector"] as? String
                    )
                )
            }
        }

        return SemanticSnapshot(
            tabId: tabId,
            url: url,
            title: title,
            tier: .tier2,
            nodes: nodes,
            markdown: markdown,
            rawHTMLLength: rawHTMLLength,
            needsJS: needsJS,
            loadTimeMs: loadTimeMs
        )
    }

    private static func parseActionResult(_ raw: Any?) -> (ok: Bool, message: String) {
        var dict: [String: Any]?
        if let str = raw as? String, let data = str.data(using: .utf8) {
            dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            if dict == nil {
                return (true, str)
            }
        } else if let d = raw as? [String: Any] {
            dict = d
        }
        if let d = dict {
            let ok = (d["ok"] as? Bool) ?? true
            let msg = (d["message"] as? String) ?? (d["error"] as? String) ?? (ok ? "ok" : "action failed")
            return (ok, msg)
        }
        return (true, "ok")
    }

    private static func parseOriginStorage(_ raw: Any?, fallbackURL: URL?) -> OriginStorage? {
        var dict: [String: Any]?
        if let str = raw as? String, let data = str.data(using: .utf8) {
            dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        } else if let d = raw as? [String: Any] {
            dict = d
        }
        guard let d = dict else { return nil }
        let origin = (d["origin"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? fallbackURL.flatMap { originString(for: $0) }
        guard let origin, !origin.isEmpty, origin != "null" else { return nil }

        let local = (d["localStorage"] as? [String: String]) ?? (d["local"] as? [String: String]) ?? [:]
        let session = (d["sessionStorage"] as? [String: String]) ?? (d["session"] as? [String: String]) ?? [:]
        if local.isEmpty && session.isEmpty { return nil }
        return OriginStorage(origin: origin, localStorage: local, sessionStorage: session)
    }

    private static func stringifyJSResult(_ value: Any?) -> String {
        guard let value else { return "null" }
        if value is NSNull { return "null" }
        if let str = value as? String { return str }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
           let json = String(data: data, encoding: .utf8) {
            return json
        }
        return String(describing: value)
    }

    private static func originString(for url: URL) -> String? {
        guard let scheme = url.scheme, let host = url.host else { return nil }
        if let port = url.port {
            return "\(scheme)://\(host):\(port)"
        }
        return "\(scheme)://\(host)"
    }

    private static func jsStringLiteral(_ str: String) -> String {
        if let data = try? JSONEncoder().encode(str), let encoded = String(data: data, encoding: .utf8) {
            return encoded
        }
        return "\"\""
    }

    // MARK: - Native C++ DFA Content Blocker Rules

    private static let adblockRulesJSON: String = """
    [
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(doubleclick\\\\.net|googlesyndication\\\\.com|googleadservices\\\\.com|google-analytics\\\\.com|googletagmanager\\\\.com|googletagservices\\\\.com|adservice\\\\.google\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(connect\\\\.facebook\\\\.net|analytics\\\\.tiktok\\\\.com|ads\\\\.twitter\\\\.com|ads-twitter\\\\.com|static\\\\.ads-twitter\\\\.com|snap\\\\.licdn\\\\.com|px\\\\.ads\\\\.linkedin\\\\.com|ct\\\\.pinterest\\\\.com|sc-static\\\\.net|alb\\\\.reddit\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(hotjar\\\\.com|segment\\\\.io|segment\\\\.com|mixpanel\\\\.com|amplitude\\\\.com|clarity\\\\.ms|fullstory\\\\.com|heapanalytics\\\\.com|pendo\\\\.io|posthog\\\\.com|plausible\\\\.io|logrocket\\\\.com|mouseflow\\\\.com|crazyegg\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(adsrvr\\\\.org|criteo\\\\.com|criteo\\\\.net|taboola\\\\.com|outbrain\\\\.com|adnxs\\\\.com|pubmatic\\\\.com|rubiconproject\\\\.com|openx\\\\.net|casalemedia\\\\.com|amazon-adsystem\\\\.com|moatads\\\\.com|adroll\\\\.com|mediavine\\\\.com|adthrive\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(scorecardresearch\\\\.com|quantserve\\\\.com|sentry\\\\.io|newrelic\\\\.com|nr-data\\\\.net|datadoghq\\\\.com|bugsnag\\\\.com|rollbar\\\\.com|optimizely\\\\.com|launchdarkly\\\\.com|static\\\\.cloudflareinsights\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?(js\\\\.hs-scripts\\\\.com|js\\\\.hs-analytics\\\\.net|js\\\\.hubspot\\\\.com|widget\\\\.intercom\\\\.io|api-iam\\\\.intercom\\\\.io|js\\\\.driftt\\\\.com|client\\\\.crisp\\\\.chat|static\\\\.zdassets\\\\.com|cdn\\\\.cookielaw\\\\.org|consent\\\\.cookiebot\\\\.com)/"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?youtube\\\\.com/(pagead|ptracking|api/stats/ads|api/stats/qoe|youtubei/v1/log_event)"},"action":{"type":"block"}},
      {"trigger":{"url-filter":"^https?://([^/]+\\\\.)?facebook\\\\.com/tr(\\\\?|$)"},"action":{"type":"block"}}
    ]
    """

    private static let headlessDietRulesJSON: String = """
    [
      {"trigger":{"url-filter":".*","resource-type":["image","font","media"]},"action":{"type":"block"}}
    ]
    """
}

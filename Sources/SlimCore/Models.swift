import Darwin
import Foundation

// MARK: - Core Enums & Identifiers

public enum EngineTier: Int, Codable, Sendable, Comparable, CaseIterable {
    case tier0 = 0  // Native HTTP/3 + HTML/MD Distiller (~1-2 MB, 0 JS)
    case tier1 = 1  // Lightpanda Zig + V8 Headless CDP (~4 MB/tab, 0 GPU)
    case tier2 = 2  // Native macOS WKWebView + JSC (Full fidelity & <10ms Human Takeover)

    public static func < (lhs: EngineTier, rhs: EngineTier) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var label: String {
        switch self {
        case .tier0: return "T0"
        case .tier1: return "T1"
        case .tier2: return "T2"
        }
    }

    public var displayName: String {
        switch self {
        case .tier0: return "Tier 0 (HTTP/3)"
        case .tier1: return "Tier 1 (Lightpanda V8)"
        case .tier2: return "Tier 2 (WebKit Visual)"
        }
    }
}

public enum RequestedTier: String, Codable, Sendable {
    case auto
    case tier0 = "0"
    case tier1 = "1"
    case tier2 = "2"
}

public enum TabStatus: String, Codable, Sendable {
    case active
    case suspended
    case hibernated
    case waitingForHuman = "waiting_for_human"
}

// MARK: - Tab Metadata

public struct TabInfo: Codable, Sendable, Identifiable {
    public let id: String
    public var profile: String
    public var url: String
    public var title: String
    public var tier: EngineTier
    public var status: TabStatus
    public var pauseReason: String?
    public var createdAt: Date
    public var lastAccessedAt: Date
    public var accessCount: Int
    public var estimatedMemoryBytes: UInt64

    public init(
        id: String = String(UUID().uuidString.prefix(8)).lowercased(),
        profile: String = "default",
        url: String = "about:blank",
        title: String = "",
        tier: EngineTier = .tier0,
        status: TabStatus = .active,
        pauseReason: String? = nil,
        createdAt: Date = Date(),
        lastAccessedAt: Date = Date(),
        accessCount: Int = 1,
        estimatedMemoryBytes: UInt64 = 0
    ) {
        self.id = id
        self.profile = profile
        self.url = url
        self.title = title
        self.tier = tier
        self.status = status
        self.pauseReason = pauseReason
        self.createdAt = createdAt
        self.lastAccessedAt = lastAccessedAt
        self.accessCount = accessCount
        self.estimatedMemoryBytes = estimatedMemoryBytes
    }
}

// MARK: - Semantic Snapshot & Diffs (Token-Optimized for AI Agents)

public struct SemanticNode: Codable, Sendable, Equatable {
    public let ref: String            // e.g. "e1", "e2"
    public let role: String           // button, link, textbox, checkbox, select, heading, etc.
    public let name: String           // accessible name / label / visible text
    public let tag: String            // a, button, input, textarea, select, h1, etc.
    public var value: String?         // current input value
    public var href: String?          // resolved href for links
    public var placeholder: String?
    public var inputType: String?
    public var checked: Bool?
    public var disabled: Bool?
    public var selector: String?      // fallback CSS selector
    public var region: String?        // 9-zone viewport region: top-left, top-right, center, bottom-right, etc.
    public var color: String?         // dominant color bucket: red, blue, green, orange, yellow, purple, black, white, gray

    public init(
        ref: String,
        role: String,
        name: String,
        tag: String,
        value: String? = nil,
        href: String? = nil,
        placeholder: String? = nil,
        inputType: String? = nil,
        checked: Bool? = nil,
        disabled: Bool? = nil,
        selector: String? = nil,
        region: String? = nil,
        color: String? = nil
    ) {
        self.ref = ref
        self.role = role
        self.name = name
        self.tag = tag
        self.value = value
        self.href = href
        self.placeholder = placeholder
        self.inputType = inputType
        self.checked = checked
        self.disabled = disabled
        self.selector = selector
        self.region = region
        self.color = color
    }

    public func compactLine() -> String {
        var parts = ["[\(ref)] \(role)"]
        if let inputType, !inputType.isEmpty, role == "textbox" || tag == "input" {
            parts[0] += "[\(inputType)]"
        }
        if !name.isEmpty {
            let trimmed = name.count > 100 ? String(name.prefix(100)) + "…" : name
            parts.append("\"\(trimmed)\"")
        }
        if let value, !value.isEmpty {
            let trimmed = value.count > 60 ? String(value.prefix(60)) + "…" : value
            parts.append("val=\"\(trimmed)\"")
        }
        if let placeholder, !placeholder.isEmpty, (value == nil || value?.isEmpty == true) {
            parts.append("ph=\"\(placeholder)\"")
        }
        if let href, !href.isEmpty {
            let trimmed = href.count > 90 ? String(href.prefix(90)) + "…" : href
            parts.append("-> \(trimmed)")
        }
        if checked == true { parts.append("[checked]") }
        if disabled == true { parts.append("[disabled]") }
        return parts.joined(separator: " ")
    }
}

public struct SemanticSnapshot: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let title: String
    public let tier: EngineTier
    public let nodes: [SemanticNode]
    public let markdown: String
    public let rawHTMLLength: Int
    public let estimatedTokens: Int
    public let needsJS: Bool
    public let loadTimeMs: Double
    public let timestamp: Date
    public let metadata: [String: String]?

    public init(
        tabId: String,
        url: String,
        title: String,
        tier: EngineTier,
        nodes: [SemanticNode],
        markdown: String,
        rawHTMLLength: Int = 0,
        needsJS: Bool = false,
        loadTimeMs: Double = 0,
        timestamp: Date = Date(),
        metadata: [String: String]? = nil
    ) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.tier = tier
        self.nodes = nodes
        self.markdown = markdown
        self.rawHTMLLength = rawHTMLLength
        let metaLen = metadata?.reduce(0) { $0 + $1.key.count + $1.value.count + 5 } ?? 0
        let textLen = title.count + url.count + metaLen + markdown.count + nodes.reduce(0) { $0 + $1.compactLine().count + 1 }
        self.estimatedTokens = max(1, textLen / 4)
        self.needsJS = needsJS
        self.loadTimeMs = loadTimeMs
        self.timestamp = timestamp
        self.metadata = metadata
    }

    public func compactText(includeMarkdown: Bool = true, maxNodes: Int = 120, maxMarkdownChars: Int = 3500) -> String {
        var lines: [String] = []
        lines.append("# \(title.isEmpty ? "(untitled)" : title)")
        lines.append("URL: \(url) | Tier: \(tier.label) | Load: \(Int(loadTimeMs))ms | Refs: \(min(nodes.count, maxNodes))/\(nodes.count)")
        if let metadata, !metadata.isEmpty {
            let sortedKeys = metadata.keys.sorted().filter { !(metadata[$0]?.isEmpty ?? true) }
            if !sortedKeys.isEmpty {
                lines.append("")
                lines.append("## Metadata")
                for key in sortedKeys.prefix(15) {
                    if let value = metadata[key] {
                        lines.append("- \(key): \(value)")
                    }
                }
            }
        }
        if !nodes.isEmpty {
            lines.append("")
            lines.append("## Interactive Elements")
            for node in nodes.prefix(maxNodes) {
                lines.append(node.compactLine())
            }
        }
        if includeMarkdown, !markdown.isEmpty {
            lines.append("")
            lines.append("## Content")
            if markdown.count > maxMarkdownChars {
                lines.append(String(markdown.prefix(maxMarkdownChars)) + "\n…[truncated]")
            } else {
                lines.append(markdown)
            }
        }
        return lines.joined(separator: "\n")
    }
}

public struct SnapshotDiff: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let urlChanged: Bool
    public let titleChanged: Bool
    public let title: String
    public let added: [SemanticNode]
    public let removed: [String]      // refs removed
    public let changed: [SemanticNode]
    public let markdownChanged: Bool
    public let markdownSnippet: String?
    public let estimatedTokens: Int

    public init(
        tabId: String,
        url: String,
        urlChanged: Bool,
        titleChanged: Bool,
        title: String,
        added: [SemanticNode],
        removed: [String],
        changed: [SemanticNode],
        markdownChanged: Bool,
        markdownSnippet: String?
    ) {
        self.tabId = tabId
        self.url = url
        self.urlChanged = urlChanged
        self.titleChanged = titleChanged
        self.title = title
        self.added = added
        self.removed = removed
        self.changed = changed
        self.markdownChanged = markdownChanged
        self.markdownSnippet = markdownSnippet
        let text = Self.formatText(
            url: url, urlChanged: urlChanged, title: title, titleChanged: titleChanged,
            added: added, removed: removed, changed: changed, markdownSnippet: markdownSnippet
        )
        self.estimatedTokens = max(1, text.count / 4)
    }

    public func compactText() -> String {
        Self.formatText(
            url: url, urlChanged: urlChanged, title: title, titleChanged: titleChanged,
            added: added, removed: removed, changed: changed, markdownSnippet: markdownSnippet
        )
    }

    private static func formatText(
        url: String, urlChanged: Bool, title: String, titleChanged: Bool,
        added: [SemanticNode], removed: [String], changed: [SemanticNode], markdownSnippet: String?
    ) -> String {
        var lines: [String] = []
        if urlChanged { lines.append("~ URL: \(url)") }
        if titleChanged { lines.append("~ Title: \(title)") }
        for n in added { lines.append("+ \(n.compactLine())") }
        for n in changed { lines.append("~ \(n.compactLine())") }
        if !removed.isEmpty { lines.append("- removed: \(removed.joined(separator: ", "))") }
        if let snippet = markdownSnippet, !snippet.isEmpty {
            lines.append("")
            lines.append("## New Content")
            lines.append(snippet)
        }
        if lines.isEmpty { return "(no changes)" }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Session Vault Types (Cookies, Storage, Hibernation)

public struct CookieRecord: Codable, Sendable, Equatable {
    public let name: String
    public let value: String
    public let domain: String
    public let path: String
    public let expires: Double?       // Unix timestamp (seconds), nil = session cookie
    public let httpOnly: Bool
    public let secure: Bool
    public let sameSite: String?      // "Lax", "Strict", "None"

    public init(
        name: String,
        value: String,
        domain: String,
        path: String = "/",
        expires: Double? = nil,
        httpOnly: Bool = false,
        secure: Bool = false,
        sameSite: String? = nil
    ) {
        self.name = name
        self.value = value
        self.domain = domain
        self.path = path
        self.expires = expires
        self.httpOnly = httpOnly
        self.secure = secure
        self.sameSite = sameSite
    }

    public func toHTTPCookie() -> HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name,
            .value: value,
            .domain: domain,
            .path: path,
        ]
        if let expires, expires > 0 {
            props[.expires] = Date(timeIntervalSince1970: expires)
        }
        if secure {
            props[.secure] = "TRUE"
        }
        if httpOnly {
            props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE"
        }
        if let sameSite {
            props[.sameSitePolicy] = sameSite
        }
        return HTTPCookie(properties: props)
    }

    public init(from cookie: HTTPCookie) {
        self.name = cookie.name
        self.value = cookie.value
        self.domain = cookie.domain
        self.path = cookie.path
        self.expires = cookie.expiresDate?.timeIntervalSince1970
        self.httpOnly = cookie.isHTTPOnly
        self.secure = cookie.isSecure
        self.sameSite = cookie.sameSitePolicy?.rawValue
    }
}

public struct OriginStorage: Codable, Sendable {
    public let origin: String
    public var localStorage: [String: String]
    public var sessionStorage: [String: String]

    public init(origin: String, localStorage: [String: String] = [:], sessionStorage: [String: String] = [:]) {
        self.origin = origin
        self.localStorage = localStorage
        self.sessionStorage = sessionStorage
    }
}

public struct HibernatedTabData: Sendable {
    public let tabId: String
    public let profile: String
    public let url: String
    public let title: String
    public let tier: EngineTier
    public let interactionState: Data?
    public let markdownSnapshot: String?
    public let updatedAt: Date

    public init(
        tabId: String,
        profile: String,
        url: String,
        title: String,
        tier: EngineTier,
        interactionState: Data? = nil,
        markdownSnapshot: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.tabId = tabId
        self.profile = profile
        self.url = url
        self.title = title
        self.tier = tier
        self.interactionState = interactionState
        self.markdownSnapshot = markdownSnapshot
        self.updatedAt = updatedAt
    }
}

// MARK: - Actions & Resource Telemetry

public enum PageActionKind: String, Codable, Sendable {
    case click
    case type
    case select
    case scroll
    case back
    case forward
    case reload
}

public struct PageActionRequest: Codable, Sendable {
    public let tabId: String
    public let kind: PageActionKind
    public let ref: String?
    public let text: String?
    public let submit: Bool?
    public let direction: String?
    public let returnDiff: Bool?

    public init(
        tabId: String,
        kind: PageActionKind,
        ref: String? = nil,
        text: String? = nil,
        submit: Bool? = nil,
        direction: String? = nil,
        returnDiff: Bool? = true
    ) {
        self.tabId = tabId
        self.kind = kind
        self.ref = ref
        self.text = text
        self.submit = submit
        self.direction = direction
        self.returnDiff = returnDiff
    }
}

public struct ProcessMemoryInfo: Codable, Sendable {
    public let pid: Int32
    public let name: String
    public let physFootprintBytes: UInt64
    public let residentBytes: UInt64

    public init(pid: Int32, name: String, physFootprintBytes: UInt64, residentBytes: UInt64) {
        self.pid = pid
        self.name = name
        self.physFootprintBytes = physFootprintBytes
        self.residentBytes = residentBytes
    }
}

public struct ResourceStats: Codable, Sendable {
    public let daemonPID: Int32
    public let daemonFootprintBytes: UInt64
    public let lightpandaFootprintBytes: UInt64
    public let webkitFootprintBytes: UInt64
    public let totalFootprintBytes: UInt64
    public let ramBudgetBytes: UInt64
    public let totalTabs: Int
    public let tier0Tabs: Int
    public let tier1Tabs: Int
    public let tier2Tabs: Int
    public let hibernatedTabs: Int
    public let waitingForHumanTabs: Int
    public let lightpandaAvailable: Bool
    public let processes: [ProcessMemoryInfo]

    public init(
        daemonPID: Int32,
        daemonFootprintBytes: UInt64,
        lightpandaFootprintBytes: UInt64,
        webkitFootprintBytes: UInt64,
        totalFootprintBytes: UInt64,
        ramBudgetBytes: UInt64,
        totalTabs: Int,
        tier0Tabs: Int,
        tier1Tabs: Int,
        tier2Tabs: Int,
        hibernatedTabs: Int,
        waitingForHumanTabs: Int,
        lightpandaAvailable: Bool,
        processes: [ProcessMemoryInfo]
    ) {
        self.daemonPID = daemonPID
        self.daemonFootprintBytes = daemonFootprintBytes
        self.lightpandaFootprintBytes = lightpandaFootprintBytes
        self.webkitFootprintBytes = webkitFootprintBytes
        self.totalFootprintBytes = totalFootprintBytes
        self.ramBudgetBytes = ramBudgetBytes
        self.totalTabs = totalTabs
        self.tier0Tabs = tier0Tabs
        self.tier1Tabs = tier1Tabs
        self.tier2Tabs = tier2Tabs
        self.hibernatedTabs = hibernatedTabs
        self.waitingForHumanTabs = waitingForHumanTabs
        self.lightpandaAvailable = lightpandaAvailable
        self.processes = processes
    }
}

// MARK: - API Request / Response Payloads

public struct OpenRequest: Codable, Sendable {
    public let url: String
    public let tier: RequestedTier?
    public let profile: String?
    public let tabId: String?
    public let returnSnapshot: Bool?

    public init(url: String, tier: RequestedTier? = .auto, profile: String? = "default", tabId: String? = nil, returnSnapshot: Bool? = true) {
        self.url = url
        self.tier = tier
        self.profile = profile
        self.tabId = tabId
        self.returnSnapshot = returnSnapshot
    }
}

public struct BatchOpenRequest: Codable, Sendable {
    public let urls: [String]
    public let tier: RequestedTier?
    public let profile: String?
    public let concurrency: Int?
    public let includeMarkdown: Bool?

    public init(urls: [String], tier: RequestedTier? = .auto, profile: String? = "default", concurrency: Int? = 16, includeMarkdown: Bool? = false) {
        self.urls = urls
        self.tier = tier
        self.profile = profile
        self.concurrency = concurrency
        self.includeMarkdown = includeMarkdown
    }
}

public struct BatchOpenItem: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let title: String
    public let tier: EngineTier
    public let loadTimeMs: Double
    public let nodeCount: Int
    public let estimatedTokens: Int
    public let rawHTMLLength: Int
    public let error: String?

    public init(tabId: String, url: String, title: String, tier: EngineTier, loadTimeMs: Double, nodeCount: Int, estimatedTokens: Int, rawHTMLLength: Int = 0, error: String? = nil) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.tier = tier
        self.loadTimeMs = loadTimeMs
        self.nodeCount = nodeCount
        self.estimatedTokens = estimatedTokens
        self.rawHTMLLength = rawHTMLLength
        self.error = error
    }
}

public struct BatchOpenResponse: Codable, Sendable {
    public let items: [BatchOpenItem]
    public let totalWallTimeMs: Double
    public let totalFootprintMB: Double

    public init(items: [BatchOpenItem], totalWallTimeMs: Double, totalFootprintMB: Double) {
        self.items = items
        self.totalWallTimeMs = totalWallTimeMs
        self.totalFootprintMB = totalFootprintMB
    }
}

public struct EvalRequest: Codable, Sendable {
    public let tabId: String
    public let script: String

    public init(tabId: String, script: String) {
        self.tabId = tabId
        self.script = script
    }
}

public struct EvalResponse: Codable, Sendable {
    public let tabId: String
    public let result: String
}

public struct TakeoverRequest: Codable, Sendable {
    public let tabId: String
    public let reason: String?
    public let wait: Bool?
    public let timeoutSeconds: Double?

    public init(tabId: String, reason: String? = nil, wait: Bool? = true, timeoutSeconds: Double? = 300) {
        self.tabId = tabId
        self.reason = reason
        self.wait = wait
        self.timeoutSeconds = timeoutSeconds
    }
}

public struct TakeoverResponse: Codable, Sendable {
    public let tabId: String
    public let resumed: Bool
    public let aborted: Bool
    public let snapshot: SemanticSnapshot?
    public let message: String

    public init(tabId: String, resumed: Bool, aborted: Bool = false, snapshot: SemanticSnapshot? = nil, message: String = "") {
        self.tabId = tabId
        self.resumed = resumed
        self.aborted = aborted
        self.snapshot = snapshot
        self.message = message
    }
}

public struct ActionResponse: Codable, Sendable {
    public let tabId: String
    public let ok: Bool
    public let message: String
    public let diff: SnapshotDiff?
    public let snapshot: SemanticSnapshot?

    public init(tabId: String, ok: Bool, message: String, diff: SnapshotDiff? = nil, snapshot: SemanticSnapshot? = nil) {
        self.tabId = tabId
        self.ok = ok
        self.message = message
        self.diff = diff
        self.snapshot = snapshot
    }
}

public struct OpenResponse: Codable, Sendable {
    public let tab: TabInfo
    public let snapshot: SemanticSnapshot?

    public init(tab: TabInfo, snapshot: SemanticSnapshot? = nil) {
        self.tab = tab
        self.snapshot = snapshot
    }
}

public struct ScreenshotResponse: Codable, Sendable {
    public let tabId: String
    public let mimeType: String
    public let base64: String
    public let width: Int
    public let height: Int

    public init(tabId: String, mimeType: String = "image/jpeg", base64: String, width: Int, height: Int) {
        self.tabId = tabId
        self.mimeType = mimeType
        self.base64 = base64
        self.width = width
        self.height = height
    }
}

// MARK: - Full-Text Search (FTS5)

public struct SearchRequest: Codable, Sendable {
    public let query: String
    public let tabId: String?
    public let limit: Int?

    public init(query: String, tabId: String? = nil, limit: Int? = 10) {
        self.query = query
        self.tabId = tabId
        self.limit = limit
    }
}

public struct SearchHit: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let title: String
    public let rank: Double
    public let snippet: String

    public init(tabId: String, url: String, title: String, rank: Double, snippet: String) {
        self.tabId = tabId
        self.url = url
        self.title = title
        self.rank = rank
        self.snippet = snippet
    }
}

public struct SearchResponse: Codable, Sendable {
    public let query: String
    public let hits: [SearchHit]
    public let elapsedMs: Double

    public init(query: String, hits: [SearchHit], elapsedMs: Double) {
        self.query = query
        self.hits = hits
        self.elapsedMs = elapsedMs
    }

    public func compactText() -> String {
        var lines: [String] = []
        lines.append("# Search: \"\(query)\" (\(hits.count) hit\(hits.count == 1 ? "" : "s"), \(String(format: "%.1f", elapsedMs))ms)")
        if hits.isEmpty {
            lines.append("(no matches)")
            return lines.joined(separator: "\n")
        }
        for (idx, hit) in hits.enumerated() {
            let heading = hit.title.isEmpty ? "(untitled)" : hit.title
            lines.append("\(idx + 1). [\(hit.tabId)] \(heading)")
            lines.append("   URL: \(hit.url) | Score: \(String(format: "%.2f", hit.rank))")
            if !hit.snippet.isEmpty {
                lines.append("   \(hit.snippet)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Shared Engine Errors & Constants

public enum SlimError: Error, LocalizedError, Sendable {
    case tabNotFound(String)
    case invalidURL(String)
    case engineUnavailable(String)
    case actionFailed(String)
    case timeout(String)
    case humanAborted(String)
    case protocolError(String)

    public var errorDescription: String? {
        switch self {
        case .tabNotFound(let id): return "Tab not found: \(id)"
        case .invalidURL(let u): return "Invalid URL: \(u)"
        case .engineUnavailable(let msg): return "Engine unavailable: \(msg)"
        case .actionFailed(let msg): return "Action failed: \(msg)"
        case .timeout(let msg): return "Timed out: \(msg)"
        case .humanAborted(let msg): return "Aborted by human: \(msg)"
        case .protocolError(let msg): return "Protocol error: \(msg)"
        }
    }
}

public enum SlimConstants {
    public static let defaultSocketPath = "/tmp/slim-browser.sock"
    public static let defaultHTTPPort: UInt16 = 9444
    public static let defaultRAMBudgetMB: UInt64 = 512
    public static let defaultLightpandaPort: UInt16 = 9229
}

// MARK: - Hardened BFC Browser Configuration

public struct HardenedConfig: Sendable, Equatable {
    public let enabled: Bool
    public let bearerToken: String?
    public let allowedHost: String
    public let allowedPort: Int

    public static let disabled = HardenedConfig(enabled: false, bearerToken: nil)

    public static var defaultTokenPath: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/slim-browser/bfc.token")
            .path
    }

    public init(
        enabled: Bool,
        bearerToken: String?,
        allowedHost: String = "127.0.0.1",
        allowedPort: Int = 4176
    ) {
        self.enabled = enabled
        self.bearerToken = bearerToken
        self.allowedHost = allowedHost
        self.allowedPort = allowedPort
    }

    public static func fromEnvironment(arguments: [String] = CommandLine.arguments) -> HardenedConfig {
        let env = ProcessInfo.processInfo.environment
        let isEnabled = arguments.contains("--bfc-hardened") || env["SLIM_BFC_HARDENED"] == "1"
        guard isEnabled else {
            return .disabled
        }

        let token: String
        if let envToken = env["SLIM_BFC_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !envToken.isEmpty {
            token = envToken
        } else {
            token = generateRandomHexToken(byteCount: 32)
            saveToken(token, to: defaultTokenPath)
        }

        return HardenedConfig(
            enabled: true,
            bearerToken: token,
            allowedHost: "127.0.0.1",
            allowedPort: 4176
        )
    }

    public func isURLAllowed(_ raw: String) -> Bool {
        guard enabled else { return true }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed) else { return false }
        guard let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        guard components.user == nil, components.password == nil else {
            return false
        }
        guard components.host == allowedHost, components.port == allowedPort else {
            return false
        }
        return true
    }

    public func matchesBearerToken(_ authorizationHeader: String?) -> Bool {
        guard enabled else { return true }
        guard let expected = bearerToken, !expected.isEmpty else { return false }
        guard let header = authorizationHeader, header.hasPrefix("Bearer ") else { return false }
        let provided = String(header.dropFirst("Bearer ".count))
        return Self.constantTimeEquals(provided, expected)
    }

    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        let maxLen = max(a.count, b.count)
        var diff: UInt8 = a.count == b.count ? 0 : 1
        for i in 0..<maxLen {
            let x: UInt8 = i < a.count ? a[i] : 0
            let y: UInt8 = i < b.count ? b[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0
    }

    private static func generateRandomHexToken(byteCount: Int) -> String {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: byteCount)
        for i in 0..<byteCount {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func saveToken(_ token: String, to path: String) {
        let fileURL = URL(fileURLWithPath: path)
        let dirURL = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: dirURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_TRUNC, mode_t(0o600))
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = Darwin.fchmod(fd, mode_t(0o600))
        let payload = Array((token + "\n").utf8)
        payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < payload.count {
                let n = Darwin.write(fd, base.advanced(by: written), payload.count - written)
                if n <= 0 { break }
                written += n
            }
        }
    }
}

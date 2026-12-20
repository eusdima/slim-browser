import Foundation

// MARK: - Viewport Presets (1-Pass Multi-Viewport Rendering)

public struct ViewportSpec: Codable, Sendable, Equatable {
    public let name: String
    public let width: Int
    public let height: Int

    public init(name: String, width: Int, height: Int) {
        self.name = name
        self.width = width
        self.height = height
    }

    public static func parse(_ raw: String) -> ViewportSpec {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "mobile", "phone", "iphone":
            return ViewportSpec(name: "mobile", width: 390, height: 844)
        case "mobile-sm", "se":
            return ViewportSpec(name: "mobile-sm", width: 375, height: 667)
        case "tablet", "ipad":
            return ViewportSpec(name: "tablet", width: 768, height: 1024)
        case "desktop", "web", "laptop":
            return ViewportSpec(name: "desktop", width: 1440, height: 900)
        case "wide", "4k", "hd":
            return ViewportSpec(name: "wide", width: 1920, height: 1080)
        default:
            let parts = lower.split(separator: "x")
            if parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w >= 200, h >= 200 {
                return ViewportSpec(name: "\(w)x\(h)", width: min(w, 3840), height: min(h, 3840))
            }
            return ViewportSpec(name: "desktop", width: 1440, height: 900)
        }
    }
}

// MARK: - 1-Command Multi-Step Pipeline Models

public struct PipelineStep: Codable, Sendable {
    public let op: String                 // goto, print, pdf, download, click, type, select, scroll, wait, find, snap, inspect, eval, viewport, back, forward, reload, takeover
    public let url: String?
    public let ref: String?
    public let match: String?             // fuzzy text/label target for click, type, download
    public let text: String?
    public let submit: Bool?
    public let direction: String?
    public let viewports: [String]?       // e.g. ["mobile", "desktop"]
    public let out: [String]?             // explicit output filenames/paths matching viewports
    public let format: String?            // "png" (default) or "jpeg"
    public let query: String?             // for find
    public let role: String?              // for find / fuzzy click
    public let region: String?            // spatial filter: top-right, top-left, bottom-right, center, top, right, etc.
    public let color: String?             // color filter: red, blue, green, orange, yellow, purple, black, white, gray
    public let anyWords: [String]?        // match if element contains ANY of these words
    public let selector: String?          // for wait
    public let timeoutMs: Int?            // for wait
    public let script: String?            // for eval
    public let reason: String?            // for takeover
    public let tier: RequestedTier?       // optional override for goto
    public let extractKey: String?        // for extract: metadata key, 'url', or 'title'
    public let asVar: String?             // for extract: variable name for {{var}} chaining

    public init(
        op: String,
        url: String? = nil,
        ref: String? = nil,
        match: String? = nil,
        text: String? = nil,
        submit: Bool? = nil,
        direction: String? = nil,
        viewports: [String]? = nil,
        out: [String]? = nil,
        format: String? = nil,
        query: String? = nil,
        role: String? = nil,
        region: String? = nil,
        color: String? = nil,
        anyWords: [String]? = nil,
        selector: String? = nil,
        timeoutMs: Int? = nil,
        script: String? = nil,
        reason: String? = nil,
        tier: RequestedTier? = nil,
        extractKey: String? = nil,
        asVar: String? = nil
    ) {
        self.op = op
        self.url = url
        self.ref = ref
        self.match = match
        self.text = text
        self.submit = submit
        self.direction = direction
        self.viewports = viewports
        self.out = out
        self.format = format
        self.query = query
        self.role = role
        self.region = region
        self.color = color
        self.anyWords = anyWords
        self.selector = selector
        self.timeoutMs = timeoutMs
        self.script = script
        self.reason = reason
        self.tier = tier
        self.extractKey = extractKey
        self.asVar = asVar
    }
}

public struct PipelineRequest: Codable, Sendable {
    public let tabId: String?
    public let profile: String?
    public let outDir: String?
    public let steps: [PipelineStep]

    public init(tabId: String? = nil, profile: String? = "default", outDir: String? = nil, steps: [PipelineStep]) {
        self.tabId = tabId
        self.profile = profile
        self.outDir = outDir
        self.steps = steps
    }
}

public struct PrintArtifact: Codable, Sendable {
    public let path: String
    public let viewport: String
    public let width: Int
    public let height: Int
    public let bytes: Int
    public let captureMs: Double

    public init(path: String, viewport: String, width: Int, height: Int, bytes: Int, captureMs: Double) {
        self.path = path
        self.viewport = viewport
        self.width = width
        self.height = height
        self.bytes = bytes
        self.captureMs = captureMs
    }
}

public struct PipelineStepResult: Codable, Sendable {
    public let index: Int
    public let op: String
    public let ok: Bool
    public let elapsedMs: Double
    public let detail: String
    public let prints: [PrintArtifact]?

    public init(index: Int, op: String, ok: Bool, elapsedMs: Double, detail: String, prints: [PrintArtifact]? = nil) {
        self.index = index
        self.op = op
        self.ok = ok
        self.elapsedMs = elapsedMs
        self.detail = detail
        self.prints = prints
    }
}

public struct PipelineResponse: Codable, Sendable {
    public let tabId: String
    public let ok: Bool
    public let totalTimeMs: Double
    public let prints: [PrintArtifact]
    public let steps: [PipelineStepResult]
    public let finalURL: String
    public let summary: String

    public init(
        tabId: String,
        ok: Bool,
        totalTimeMs: Double,
        prints: [PrintArtifact],
        steps: [PipelineStepResult],
        finalURL: String,
        summary: String
    ) {
        self.tabId = tabId
        self.ok = ok
        self.totalTimeMs = totalTimeMs
        self.prints = prints
        self.steps = steps
        self.finalURL = finalURL
        self.summary = summary
    }
}

public struct BatchPipelineRequest: Codable, Sendable {
    public let jobs: [PipelineRequest]
    public let concurrency: Int?

    public init(jobs: [PipelineRequest], concurrency: Int? = 6) {
        self.jobs = jobs
        self.concurrency = concurrency
    }
}

public struct BatchPipelineResponse: Codable, Sendable {
    public let results: [PipelineResponse]
    public let totalWallTimeMs: Double
    public let summary: String

    public init(results: [PipelineResponse], totalWallTimeMs: Double, summary: String) {
        self.results = results
        self.totalWallTimeMs = totalWallTimeMs
        self.summary = summary
    }
}

// MARK: - Smart Element Finder & Structured Page Outline (Hyper-Optimized MCP)

public struct FindRequest: Codable, Sendable {
    public let tabId: String
    public let query: String?
    public let role: String?
    public let region: String?
    public let color: String?
    public let anyWords: [String]?
    public let limit: Int?

    public init(
        tabId: String,
        query: String? = nil,
        role: String? = nil,
        region: String? = nil,
        color: String? = nil,
        anyWords: [String]? = nil,
        limit: Int? = 15
    ) {
        self.tabId = tabId
        self.query = query
        self.role = role
        self.region = region
        self.color = color
        self.anyWords = anyWords
        self.limit = limit
    }
}

public struct FindResponse: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let totalNodes: Int
    public let matches: [SemanticNode]

    public init(tabId: String, url: String, totalNodes: Int, matches: [SemanticNode]) {
        self.tabId = tabId
        self.url = url
        self.totalNodes = totalNodes
        self.matches = matches
    }

    public func compactText() -> String {
        if matches.isEmpty {
            return "No matching elements on \(url) (\(totalNodes) total refs)."
        }
        var lines = ["Matches (\(matches.count)/\(totalNodes)) on \(url):"]
        for m in matches {
            lines.append(m.compactLine())
        }
        return lines.joined(separator: "\n")
    }
}

public struct PageOutline: Codable, Sendable {
    public let tabId: String
    public let url: String
    public let title: String
    public let tier: EngineTier
    public let headings: [String]
    public let inputs: [SemanticNode]
    public let buttons: [SemanticNode]
    public let topLinks: [SemanticNode]
    public let totalNodes: Int
    public let markdownPreview: String

    public func compactText() -> String {
        var lines = ["# \(title.isEmpty ? "(untitled)" : title) [\(tier.label)]", "URL: \(url) | Total refs: \(totalNodes)"]
        if !headings.isEmpty {
            lines.append("\n## Outline")
            for h in headings.prefix(12) { lines.append("  \(h)") }
        }
        if !inputs.isEmpty {
            lines.append("\n## Inputs & Forms (\(inputs.count))")
            for n in inputs.prefix(15) { lines.append("  \(n.compactLine())") }
        }
        if !buttons.isEmpty {
            lines.append("\n## Actions / Buttons (\(buttons.count))")
            for n in buttons.prefix(15) { lines.append("  \(n.compactLine())") }
        }
        if !topLinks.isEmpty {
            lines.append("\n## Key Links (\(topLinks.count))")
            for n in topLinks.prefix(15) { lines.append("  \(n.compactLine())") }
        }
        if !markdownPreview.isEmpty {
            lines.append("\n## Summary Text")
            lines.append(markdownPreview)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Reusable Site Recipes (Agent Workflow Memory)

public struct SiteRecipe: Codable, Sendable, Identifiable {
    public let id: String
    public let domainPattern: String
    public let name: String
    public let description: String
    public let steps: [PipelineStep]
    public let successCount: Int
    public let updatedAt: Date

    public init(
        id: String = String(UUID().uuidString.prefix(8)).lowercased(),
        domainPattern: String,
        name: String,
        description: String = "",
        steps: [PipelineStep],
        successCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.domainPattern = domainPattern
        self.name = name
        self.description = description
        self.steps = steps
        self.successCount = successCount
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, domainPattern, name, description, steps, successCount, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let rawId = try c.decodeIfPresent(String.self, forKey: .id)
        self.id = (rawId?.isEmpty == false) ? rawId! : String(UUID().uuidString.prefix(8)).lowercased()
        self.domainPattern = try c.decode(String.self, forKey: .domainPattern)
        self.name = try c.decode(String.self, forKey: .name)
        self.description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
        self.steps = try c.decode([PipelineStep].self, forKey: .steps)
        self.successCount = try c.decodeIfPresent(Int.self, forKey: .successCount) ?? 0
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }
}

public struct RecipeRunRequest: Codable, Sendable {
    public let recipeId: String?
    public let url: String
    public let tabId: String?
    public let profile: String?
    public let outDir: String?

    public init(
        recipeId: String? = nil,
        url: String,
        tabId: String? = nil,
        profile: String? = "default",
        outDir: String? = nil
    ) {
        self.recipeId = recipeId
        self.url = url
        self.tabId = tabId
        self.profile = profile
        self.outDir = outDir
    }
}

// MARK: - Console & Network Telemetry Models

public struct ConsoleEntry: Codable, Sendable {
    public let level: String
    public let message: String
    public let timestamp: Double

    public init(level: String, message: String, timestamp: Double) {
        self.level = level
        self.message = message
        self.timestamp = timestamp
    }
}

public struct NetworkEntry: Codable, Sendable {
    public let method: String
    public let url: String
    public let status: Int
    public let durationMs: Double
    public let bodyPreview: String?

    public init(method: String, url: String, status: Int, durationMs: Double, bodyPreview: String? = nil) {
        self.method = method
        self.url = url
        self.status = status
        self.durationMs = durationMs
        self.bodyPreview = bodyPreview
    }
}

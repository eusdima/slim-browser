import Darwin
import Foundation
import SlimCore

// MARK: - Lightweight Synchronous HTTP/1.1 Client (Unix Socket + TCP Fallback)

struct DaemonClient {
    let socketPath: String
    let host: String
    let port: UInt16
    let bearerToken: String?

    init(
        socketPath: String = ProcessInfo.processInfo.environment["SLIM_SOCKET_PATH"] ?? SlimConstants.defaultSocketPath,
        host: String = "127.0.0.1",
        port: UInt16 = UInt16(ProcessInfo.processInfo.environment["SLIM_HTTP_PORT"] ?? "") ?? SlimConstants.defaultHTTPPort,
        bearerToken: String? = DaemonClient.resolveBearerToken()
    ) {
        self.socketPath = socketPath
        self.host = host
        self.port = port
        self.bearerToken = bearerToken
    }

    private static func resolveBearerToken() -> String? {
        let env = ProcessInfo.processInfo.environment
        if let token = env["SLIM_BFC_TOKEN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty {
            return token
        }
        if env["SLIM_BFC_HARDENED"] == "1" {
            let tokenPath = HardenedConfig.defaultTokenPath
            if let contents = try? String(contentsOfFile: tokenPath, encoding: .utf8) {
                let trimmed = contents.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    static var jsonEncoder: JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        return enc
    }

    static var jsonDecoder: JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    func isHealthy() -> (ok: Bool, pid: Int32?) {
        guard let resp = try? rawRequest(method: "GET", path: "/v1/health", body: nil, timeoutSec: 1) else {
            return (false, nil)
        }
        guard resp.status == 200,
              let obj = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
              (obj["ok"] as? Bool) == true else {
            return (false, nil)
        }
        let pid = (obj["pid"] as? NSNumber)?.int32Value
        return (true, pid)
    }

    func ensureDaemonRunning() throws {
        if isHealthy().ok { return }
        try spawnDaemon()
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if isHealthy().ok { return }
            Thread.sleep(forTimeInterval: 0.08)
        }
        throw SlimError.engineUnavailable("Failed to start slimd within 3 seconds")
    }

    func spawnDaemon() throws {
        guard let daemonPath = findDaemonBinary() else {
            throw SlimError.engineUnavailable("Could not locate slimd binary next to slim or in PATH")
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: daemonPath)
        if ProcessInfo.processInfo.environment["SLIM_BFC_HARDENED"] == "1" {
            proc.arguments = ["--bfc-hardened"]
        }
        proc.standardInput = FileHandle.nullDevice
        let logPath = "/tmp/slimd.log"
        if !FileManager.default.fileExists(atPath: logPath) {
            FileManager.default.createFile(atPath: logPath, contents: nil)
        }
        if let logHandle = FileHandle(forWritingAtPath: logPath) {
            logHandle.seekToEndOfFile()
            proc.standardOutput = logHandle
            proc.standardError = logHandle
        } else {
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
        }
        try proc.run()
    }

    private func findDaemonBinary() -> String? {
        let exePath = CommandLine.arguments[0]
        let exeURL = URL(fileURLWithPath: exePath).resolvingSymlinksInPath()
        let sibling = exeURL.deletingLastPathComponent().appendingPathComponent("slimd").path
        if FileManager.default.isExecutableFile(atPath: sibling) {
            return sibling
        }
        let candidates = [
            "/usr/local/bin/slimd",
            "/opt/homebrew/bin/slimd",
            FileManager.default.currentDirectoryPath + "/.build/release/slimd",
            FileManager.default.currentDirectoryPath + "/.build/debug/slimd",
        ]
        for c in candidates where FileManager.default.isExecutableFile(atPath: c) {
            return c
        }
        return nil
    }

    func requestJSON<T: Decodable>(
        method: String,
        path: String,
        body: Data? = nil,
        timeoutSec: Int = 360,
        autoStart: Bool = true
    ) throws -> T {
        let data = try requestData(method: method, path: path, body: body, timeoutSec: timeoutSec, autoStart: autoStart)
        return try Self.jsonDecoder.decode(T.self, from: data)
    }

    func requestData(
        method: String,
        path: String,
        body: Data? = nil,
        timeoutSec: Int = 360,
        autoStart: Bool = true
    ) throws -> Data {
        if autoStart {
            try ensureDaemonRunning()
        }
        let resp = try rawRequest(method: method, path: path, body: body, timeoutSec: timeoutSec)
        if resp.status >= 400 {
            if let errObj = try? JSONSerialization.jsonObject(with: resp.body) as? [String: Any],
               let msg = errObj["error"] as? String {
                throw SlimError.actionFailed(msg)
            }
            let text = String(data: resp.body, encoding: .utf8) ?? "HTTP \(resp.status)"
            throw SlimError.actionFailed(text)
        }
        return resp.body
    }

    private func rawRequest(method: String, path: String, body: Data?, timeoutSec: Int) throws -> (status: Int, body: Data) {
        let fd: Int32
        if let unixFD = connectUnix(path: socketPath, timeoutSec: timeoutSec) {
            fd = unixFD
        } else if let tcpFD = connectTCP(host: host, port: port, timeoutSec: timeoutSec) {
            fd = tcpFD
        } else {
            throw SlimError.engineUnavailable("Cannot connect to slimd at \(socketPath) or \(host):\(port)")
        }
        defer { Darwin.close(fd) }

        let bodyData = body ?? Data()
        var header = "\(method) \(path) HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
        if let token = bearerToken, !token.isEmpty {
            header += "Authorization: Bearer \(token)\r\n"
        }
        if !bodyData.isEmpty {
            header += "Content-Type: application/json\r\nContent-Length: \(bodyData.count)\r\n"
        }
        header += "\r\n"

        var wire = Data(header.utf8)
        wire.append(bodyData)

        try sendAll(fd: fd, data: wire)
        let responseData = try recvAll(fd: fd)
        return try parseHTTPResponse(responseData)
    }

    private func connectUnix(path: String, timeoutSec: Int) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        applyTimeouts(fd: fd, seconds: timeoutSec)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            Darwin.close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, b) in pathBytes.enumerated() {
                rawBuf[i] = b
            }
            rawBuf[pathBytes.count] = 0
        }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if res == 0 { return fd }
        Darwin.close(fd)
        return nil
    }

    private func connectTCP(host: String, port: UInt16, timeoutSec: Int) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        applyTimeouts(fd: fd, seconds: timeoutSec)

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        _ = host.withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res == 0 { return fd }
        Darwin.close(fd)
        return nil
    }

    private func applyTimeouts(fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    private func sendAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < data.count {
                let n = Darwin.send(fd, base.advanced(by: sent), data.count - sent, 0)
                if n <= 0 {
                    throw SlimError.protocolError("Socket send failed (errno=\(errno))")
                }
                sent += n
            }
        }
    }

    private func recvAll(fd: Int32) throws -> Data {
        var acc = Data()
        var buf = [UInt8](repeating: 0, count: 65536)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                acc.append(buf, count: n)
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                throw SlimError.protocolError("Socket recv failed (errno=\(errno))")
            }
        }
        return acc
    }

    private func parseHTTPResponse(_ data: Data) throws -> (status: Int, body: Data) {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = data.range(of: delimiter) else {
            throw SlimError.protocolError("Malformed HTTP response from slimd")
        }
        let headerStr = String(data: data[..<range.lowerBound], encoding: .utf8) ?? ""
        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let status = parts.count >= 2 ? (Int(parts[1]) ?? 500) : 500
        let body = Data(data[range.upperBound...])
        return (status, body)
    }
}

// MARK: - Snapshot API Envelope

private struct SnapshotAPIResponse: Codable {
    let snapshot: SemanticSnapshot
    let diff: SnapshotDiff?
    let compactText: String
}

// MARK: - MCP JSON-RPC 2.0 Server (stdin/stdout)

final class MCPServer {
    private let client: DaemonClient

    init(client: DaemonClient) {
        self.client = client
    }

    func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let data = trimmed.data(using: .utf8),
                  let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": NSNull(),
                    "error": ["code": -32700, "message": "Parse error"],
                ])
                continue
            }

            let method = req["method"] as? String ?? ""
            let id = req["id"]

            // Notifications have no id -> no response
            if id == nil {
                continue
            }

            switch method {
            case "initialize":
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id!,
                    "result": [
                        "protocolVersion": "2024-11-05",
                        "capabilities": ["tools": [:]],
                        "serverInfo": ["name": "slim-browser", "version": "0.1.0"],
                    ],
                ])

            case "tools/list":
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id!,
                    "result": ["tools": Self.toolDefinitions],
                ])

            case "tools/call":
                let params = req["params"] as? [String: Any] ?? [:]
                let name = params["name"] as? String ?? ""
                let args = params["arguments"] as? [String: Any] ?? [:]
                let toolResult = handleToolCall(name: name, args: args)
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id!,
                    "result": toolResult,
                ])

            default:
                writeJSON([
                    "jsonrpc": "2.0",
                    "id": id!,
                    "error": ["code": -32601, "message": "Method not found: \(method)"],
                ])
            }
        }
    }

    private func handleToolCall(name: String, args: [String: Any]) -> [String: Any] {
        do {
            switch name {
            case "browser_open":
                guard let url = args["url"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: url")
                }
                let tier = (args["tier"] as? String).flatMap { RequestedTier(rawValue: $0) } ?? .auto
                let profile = args["profile"] as? String ?? "default"
                let tabId = args["tabId"] as? String
                let body = try DaemonClient.jsonEncoder.encode(OpenRequest(url: url, tier: tier, profile: profile, tabId: tabId, returnSnapshot: true))
                let resp: OpenResponse = try client.requestJSON(method: "POST", path: "/v1/open", body: body)
                var text = "Opened tabId=\(resp.tab.id) [\(resp.tab.tier.label)]\n"
                if let snap = resp.snapshot {
                    text += snap.compactText()
                }
                return textResult(text)

            case "browser_batch_open":
                guard let urls = args["urls"] as? [String] else {
                    throw SlimError.protocolError("Missing required parameter: urls")
                }
                let tier = (args["tier"] as? String).flatMap { RequestedTier(rawValue: $0) } ?? .auto
                let concurrency = (args["concurrency"] as? NSNumber)?.intValue ?? 16
                let profile = args["profile"] as? String ?? "default"
                let body = try DaemonClient.jsonEncoder.encode(BatchOpenRequest(urls: urls, tier: tier, profile: profile, concurrency: concurrency))
                let resp: BatchOpenResponse = try client.requestJSON(method: "POST", path: "/v1/batch_open", body: body)
                var lines = [String(format: "Batch opened %d URLs in %.0fms (Total RAM: %.1f MB)", resp.items.count, resp.totalWallTimeMs, resp.totalFootprintMB)]
                for item in resp.items {
                    if let err = item.error {
                        lines.append("- [ERR] \(item.url): \(err)")
                    } else {
                        lines.append("- [\(item.tabId)] [\(item.tier.label)] \(Int(item.loadTimeMs))ms | \(item.nodeCount) refs | ~\(item.estimatedTokens) tok | \(item.title) (\(item.url))")
                    }
                }
                return textResult(lines.joined(separator: "\n"))

            case "browser_snapshot":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let diff = (args["diff"] as? Bool) ?? false
                let md = (args["markdown"] as? Bool) ?? true
                let maxNodes = (args["maxNodes"] as? NSNumber)?.intValue ?? 120
                let q = "/v1/snapshot?tabId=\(urlEncode(tabId))&diff=\(diff)&markdown=\(md)&maxNodes=\(maxNodes)"
                let resp: SnapshotAPIResponse = try client.requestJSON(method: "GET", path: q)
                return textResult(resp.compactText)

            case "browser_click":
                guard let tabId = args["tabId"] as? String, let ref = args["ref"] as? String else {
                    throw SlimError.protocolError("Missing required parameters: tabId, ref")
                }
                let returnDiff = (args["full"] as? Bool) == true ? false : true
                let body = try DaemonClient.jsonEncoder.encode(PageActionRequest(tabId: tabId, kind: .click, ref: ref, returnDiff: returnDiff))
                let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
                return textResult(formatActionResponse(resp))

            case "browser_type":
                guard let tabId = args["tabId"] as? String,
                      let ref = args["ref"] as? String,
                      let text = args["text"] as? String else {
                    throw SlimError.protocolError("Missing required parameters: tabId, ref, text")
                }
                let submit = (args["submit"] as? Bool) ?? false
                let returnDiff = (args["full"] as? Bool) == true ? false : true
                let body = try DaemonClient.jsonEncoder.encode(PageActionRequest(tabId: tabId, kind: .type, ref: ref, text: text, submit: submit, returnDiff: returnDiff))
                let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
                return textResult(formatActionResponse(resp))

            case "browser_scroll":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let direction = (args["direction"] as? String) ?? "down"
                let body = try DaemonClient.jsonEncoder.encode(PageActionRequest(tabId: tabId, kind: .scroll, direction: direction, returnDiff: true))
                let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
                return textResult(formatActionResponse(resp))

            case "browser_eval":
                guard let tabId = args["tabId"] as? String, let script = args["script"] as? String else {
                    throw SlimError.protocolError("Missing required parameters: tabId, script")
                }
                let body = try DaemonClient.jsonEncoder.encode(EvalRequest(tabId: tabId, script: script))
                let resp: EvalResponse = try client.requestJSON(method: "POST", path: "/v1/eval", body: body)
                return textResult(resp.result)

            case "browser_screenshot":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let resp: ScreenshotResponse = try client.requestJSON(method: "GET", path: "/v1/screenshot?tabId=\(urlEncode(tabId))")
                return [
                    "content": [
                        ["type": "image", "data": resp.base64, "mimeType": resp.mimeType],
                        ["type": "text", "text": "Captured \(resp.width)x\(resp.height) screenshot of tab \(resp.tabId)"],
                    ],
                ]

            case "browser_request_human_intervention":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let reason = (args["reason"] as? String) ?? "Human verification required"
                let wait = (args["wait"] as? Bool) ?? true
                let timeout = (args["timeoutSeconds"] as? NSNumber)?.doubleValue ?? 300.0
                let body = try DaemonClient.jsonEncoder.encode(TakeoverRequest(tabId: tabId, reason: reason, wait: wait, timeoutSeconds: timeout))
                let resp: TakeoverResponse = try client.requestJSON(method: "POST", path: "/v1/takeover", body: body, timeoutSec: Int(timeout) + 30)
                var text = "Takeover result: resumed=\(resp.resumed), aborted=\(resp.aborted) — \(resp.message)"
                if let snap = resp.snapshot {
                    text += "\n\n" + snap.compactText()
                }
                return textResult(text)

            case "browser_tabs":
                let tabs: [TabInfo] = try client.requestJSON(method: "GET", path: "/v1/tabs")
                return textResult(formatTabsTable(tabs))

            case "browser_hibernate":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let body = try JSONSerialization.data(withJSONObject: ["tabId": tabId])
                _ = try client.requestData(method: "POST", path: "/v1/hibernate", body: body)
                return textResult("Hibernated tab \(tabId) (0 MB RAM)")

            case "browser_close":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let body = try JSONSerialization.data(withJSONObject: ["tabId": tabId])
                _ = try client.requestData(method: "POST", path: "/v1/close", body: body)
                return textResult("Closed tab \(tabId)")

            case "browser_stats":
                let stats: ResourceStats = try client.requestJSON(method: "GET", path: "/v1/stats")
                return textResult(formatStats(stats))

            case "browser_prewarm":
                guard let urls = args["urls"] as? [String], !urls.isEmpty else {
                    throw SlimError.protocolError("Missing required parameter: urls")
                }
                let req = PrewarmRequest(
                    urls: urls,
                    prefetchTier0: (args["prefetchTier0"] as? Bool) ?? true,
                    persist: (args["persist"] as? Bool) ?? false
                )
                let body = try JSONEncoder().encode(req)
            let resp: PrewarmResponse = try client.requestJSON(method: "POST", path: "/v1/prewarm", body: body)
                var lines = ["Prewarmed \(resp.results.count) routes in \(Int(resp.totalWallTimeMs))ms:"]
                for r in resp.results {
                    let hit = r.dnsCacheHit ? "cache-hit" : "\(String(format: "%.1f", r.dnsMs))ms"
                    lines.append("  \(r.url) | DNS: \(hit) (\(r.addresses.first ?? "-")) | TLS/H3: \(Int(r.preconnectMs))ms | prefetch: \(r.prefetched)")
                }
                return textResult(lines.joined(separator: "\n"))

            case "browser_run":
                guard let rawSteps = args["steps"] as? [[String: Any]], !rawSteps.isEmpty else {
                    throw SlimError.protocolError("Missing required parameter: steps (array of step objects)")
                }
                var payloadObj: [String: Any] = ["steps": rawSteps]
                if let tabId = args["tabId"] as? String { payloadObj["tabId"] = tabId }
                if let profile = args["profile"] as? String { payloadObj["profile"] = profile }
                if let outDir = args["outDir"] as? String { payloadObj["outDir"] = outDir }
                let body = try JSONSerialization.data(withJSONObject: payloadObj)
                let resp: PipelineResponse = try client.requestJSON(method: "POST", path: "/v1/run", body: body, timeoutSec: 180)
                var lines = [resp.summary]
                for s in resp.steps {
                    lines.append("  \(s.index + 1). [\(s.ok ? "OK" : "FAIL")] \(s.op) (\(Int(s.elapsedMs))ms): \(s.detail)")
                }
                return textResult(lines.joined(separator: "\n"))

            case "browser_find":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let anyWords: [String]?
                if let arr = args["anyWords"] as? [String] {
                    anyWords = arr
                } else if let csv = args["anyWords"] as? String {
                    anyWords = csv.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                } else {
                    anyWords = nil
                }
                let req = FindRequest(
                    tabId: tabId,
                    query: args["query"] as? String,
                    role: args["role"] as? String,
                    region: args["region"] as? String,
                    color: args["color"] as? String,
                    anyWords: anyWords,
                    limit: (args["limit"] as? NSNumber)?.intValue
                )
                let body = try JSONEncoder().encode(req)
                let resp: FindResponse = try client.requestJSON(method: "POST", path: "/v1/find", body: body)
                return textResult(resp.compactText())

            case "browser_console":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let logs: [ConsoleEntry] = try client.requestJSON(method: "GET", path: "/v1/console?tabId=\(urlEncode(tabId))")
                return textResult(formatConsoleLogs(logs))

            case "browser_network":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let logs: [NetworkEntry] = try client.requestJSON(method: "GET", path: "/v1/network?tabId=\(urlEncode(tabId))")
                return textResult(formatNetworkLogs(logs))

            case "browser_inspect":
                guard let tabId = args["tabId"] as? String else {
                    throw SlimError.protocolError("Missing required parameter: tabId")
                }
                let outline: PageOutline = try client.requestJSON(method: "GET", path: "/v1/inspect?tabId=\(urlEncode(tabId))")
                return textResult(outline.compactText())

            case "browser_search":
                guard let query = args["query"] as? String, !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw SlimError.protocolError("Missing required parameter: query")
                }
                let tabId = args["tabId"] as? String
                let limit = (args["limit"] as? NSNumber)?.intValue ?? 10
                let body = try DaemonClient.jsonEncoder.encode(SearchRequest(query: query, tabId: tabId, limit: limit))
                let resp: SearchResponse = try client.requestJSON(method: "POST", path: "/v1/search", body: body)
                return textResult(resp.compactText())

            case "browser_batch_run":
                guard let rawJobs = args["jobs"] as? [[String: Any]], !rawJobs.isEmpty else {
                    throw SlimError.protocolError("Missing required parameter: jobs (array of pipeline request objects)")
                }
                var payloadObj: [String: Any] = ["jobs": rawJobs]
                if let concurrency = (args["concurrency"] as? NSNumber)?.intValue {
                    payloadObj["concurrency"] = concurrency
                }
                let body = try JSONSerialization.data(withJSONObject: payloadObj)
                let resp: BatchPipelineResponse = try client.requestJSON(method: "POST", path: "/v1/batch_run", body: body, timeoutSec: 360)
                var lines = [resp.summary]
                for (idx, r) in resp.results.enumerated() {
                    lines.append("  [\(idx + 1)] [\(r.ok ? "OK" : "FAIL")] tab=\(r.tabId) \(r.summary)")
                }
                return textResult(lines.joined(separator: "\n"))

            case "browser_recipe":
                guard let action = (args["action"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      !action.isEmpty else {
                    throw SlimError.protocolError("Missing required parameter: action (save|list|match|run|delete)")
                }
                switch action {
                case "list":
                    let recipes: [SiteRecipe] = try client.requestJSON(method: "GET", path: "/v1/recipes")
                    return textResult(formatRecipesTable(recipes))

                case "match":
                    guard let url = args["url"] as? String, !url.isEmpty else {
                        throw SlimError.protocolError("Missing required parameter: url")
                    }
                    let recipes: [SiteRecipe] = try client.requestJSON(method: "GET", path: "/v1/recipes?url=\(urlEncode(url))")
                    return textResult(formatRecipesTable(recipes))

                case "run":
                    guard let url = args["url"] as? String, !url.isEmpty else {
                        throw SlimError.protocolError("Missing required parameter: url")
                    }
                    let req = RecipeRunRequest(
                        recipeId: args["id"] as? String,
                        url: url,
                        tabId: args["tabId"] as? String,
                        profile: args["profile"] as? String,
                        outDir: args["outDir"] as? String
                    )
                    let body = try DaemonClient.jsonEncoder.encode(req)
                    let resp: PipelineResponse = try client.requestJSON(method: "POST", path: "/v1/recipes/run", body: body, timeoutSec: 180)
                    var lines = [resp.summary]
                    for s in resp.steps {
                        lines.append("  \(s.index + 1). [\(s.ok ? "OK" : "FAIL")] \(s.op) (\(Int(s.elapsedMs))ms): \(s.detail)")
                    }
                    return textResult(lines.joined(separator: "\n"))

                case "save":
                    guard let recipeName = args["name"] as? String, !recipeName.isEmpty,
                          let domainPattern = args["domainPattern"] as? String, !domainPattern.isEmpty else {
                        throw SlimError.protocolError("Missing required parameters for save: name, domainPattern, steps")
                    }
                    let steps: [PipelineStep]
                    if let rawSteps = args["steps"] as? [[String: Any]], !rawSteps.isEmpty {
                        let stepsData = try JSONSerialization.data(withJSONObject: rawSteps)
                        steps = try DaemonClient.jsonDecoder.decode([PipelineStep].self, from: stepsData)
                    } else if let stepStrings = args["steps"] as? [String], !stepStrings.isEmpty {
                        steps = stepStrings.map(parsePipelineStep)
                    } else {
                        throw SlimError.protocolError("Missing required parameter for save: steps")
                    }
                    let recipe = SiteRecipe(
                        id: (args["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? String(UUID().uuidString.prefix(8)).lowercased(),
                        domainPattern: domainPattern,
                        name: recipeName,
                        description: (args["description"] as? String) ?? "",
                        steps: steps
                    )
                    let body = try DaemonClient.jsonEncoder.encode(recipe)
                    let saved: SiteRecipe = try client.requestJSON(method: "POST", path: "/v1/recipes", body: body)
                    return textResult("Saved recipe [\(saved.id)] '\(saved.name)' for \(saved.domainPattern) (\(saved.steps.count) steps)")

                case "delete":
                    guard let id = args["id"] as? String, !id.isEmpty else {
                        throw SlimError.protocolError("Missing required parameter: id")
                    }
                    let body = try JSONSerialization.data(withJSONObject: ["id": id])
                    _ = try client.requestData(method: "POST", path: "/v1/recipes/delete", body: body)
                    return textResult("Deleted recipe \(id)")

                default:
                    throw SlimError.protocolError("Unknown browser_recipe action: \(action). Use save, list, match, run, or delete.")
                }

            default:
                return errorResult("Unknown tool: \(name)")
            }
        } catch {
            return errorResult(error.localizedDescription)
        }
    }

    private func textResult(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]]]
    }

    private func errorResult(_ msg: String) -> [String: Any] {
        ["content": [["type": "text", "text": "Error: \(msg)"]], "isError": true]
    }

    private func writeJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              var str = String(data: data, encoding: .utf8) else { return }
        str += "\n"
        if let out = str.data(using: .utf8) {
            FileHandle.standardOutput.write(out)
        }
    }

    private static var toolDefinitions: [[String: Any]] { [
        tool("browser_open", "Open a URL in Slim Browser with automatic 3-tier routing (Tier 0 HTTP/3 -> Tier 1 Lightpanda V8 -> Tier 2 WebKit).", [
            "url": prop("string", "URL to navigate to"),
            "tier": prop("string", "Requested tier: auto, 0, 1, or 2"),
            "profile": prop("string", "Isolated session profile name (default: default)"),
            "tabId": prop("string", "Optional existing tabId to navigate"),
        ], required: ["url"]),
        tool("browser_batch_open", "Open multiple URLs concurrently using bounded parallelism.", [
            "urls": ["type": "array", "items": ["type": "string"], "description": "List of URLs to open"],
            "tier": prop("string", "Requested tier: auto, 0, 1, or 2"),
            "concurrency": prop("integer", "Max concurrent opens (default: 16)"),
            "profile": prop("string", "Session profile name"),
        ], required: ["urls"]),
        tool("browser_snapshot", "Get a token-optimized semantic snapshot or incremental diff of a tab.", [
            "tabId": prop("string", "Tab ID"),
            "diff": prop("boolean", "Return only changes since last snapshot"),
            "markdown": prop("boolean", "Include distilled page markdown (default: true)"),
            "maxNodes": prop("integer", "Max interactive refs to include (default: 120)"),
        ], required: ["tabId"]),
        tool("browser_click", "Click an interactive element by its ref (e.g. e1, e2).", [
            "tabId": prop("string", "Tab ID"),
            "ref": prop("string", "Element ref from snapshot"),
            "full": prop("boolean", "Return full snapshot instead of diff"),
        ], required: ["tabId", "ref"]),
        tool("browser_type", "Type text into an input/textarea by ref.", [
            "tabId": prop("string", "Tab ID"),
            "ref": prop("string", "Element ref from snapshot"),
            "text": prop("string", "Text to type"),
            "submit": prop("boolean", "Press Enter / submit form after typing"),
            "full": prop("boolean", "Return full snapshot instead of diff"),
        ], required: ["tabId", "ref", "text"]),
        tool("browser_scroll", "Scroll the page up or down.", [
            "tabId": prop("string", "Tab ID"),
            "direction": prop("string", "down or up"),
        ], required: ["tabId"]),
        tool("browser_eval", "Evaluate JavaScript in a tab (auto-escalates from Tier 0 if needed).", [
            "tabId": prop("string", "Tab ID"),
            "script": prop("string", "JavaScript source to evaluate"),
        ], required: ["tabId", "script"]),
        tool("browser_screenshot", "Capture a visual JPEG screenshot of a tab (escalates to WebKit if needed).", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_request_human_intervention", "Pause agent and pop open a native macOS window (<10ms) for a human to handle login, 2FA, CAPTCHA, or checkout, then seamlessly resume.", [
            "tabId": prop("string", "Tab ID"),
            "reason": prop("string", "Short explanation shown to the human"),
            "wait": prop("boolean", "Wait until human clicks Resume Agent (default: true)"),
            "timeoutSeconds": prop("number", "Timeout in seconds (default: 300)"),
        ], required: ["tabId"]),
        tool("browser_tabs", "List all open and hibernated tabs.", [:], required: []),
        tool("browser_hibernate", "Hibernate a tab to disk (0 MB RAM) while preserving session state.", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_close", "Close a tab and release its memory.", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_stats", "Get live physical RAM footprint and tab telemetry.", [:], required: []),
        tool("browser_prewarm", "Prewarm DNS cache, TLS 1.3/HTTP3 connections, and Tier 0 prefetch cache for upcoming URLs while thinking.", [
            "urls": ["type": "array", "items": ["type": "string"], "description": "List of URLs to prewarm"],
            "prefetchTier0": prop("boolean", "Also prefetch HTML into Tier 0 RAM cache (default: true)"),
            "persist": prop("boolean", "Save routes to auto-prewarm on slimd startup (default: false)"),
        ], required: ["urls"]),
        tool("browser_run", "Execute a multi-step browser pipeline in ONE single call (goto, print mobile+desktop in 1 pass, pdf vector export, download linked files with session cookies, fuzzy/spatial/color click/type via match/region/color/anyWords, extract metadata into {{var}} variables, wait, find, snap, inspect, eval, takeover). Minimizes LLM round-trips and captures multiple viewports without reloading.", [
            "tabId": prop("string", "Optional existing tabId to reuse"),
            "profile": prop("string", "Session profile name (default: default)"),
            "outDir": prop("string", "Output directory for print/pdf/download artifacts (default: /tmp/slim-prints-<tabId>)"),
            "steps": [
                "type": "array",
                "description": "Ordered list of step objects: {op: 'goto'|'print'|'pdf'|'download'|'click'|'type'|'select'|'scroll'|'wait'|'find'|'extract'|'inspect'|'snap'|'eval'|'viewport'|'takeover', url?, ref?, match?: 'fuzzy label for click/type/download', text?, submit?, viewports?: ['mobile','desktop','tablet','WxH'], out?: ['a.png','b.png' or 'out.pdf'], format?: 'png'|'jpeg', query?, role?, region?: 'top-right|top-left|bottom-right|center|top|right|...', color?: 'red|blue|green|orange|yellow|purple|black|white|gray', anyWords?: ['word1','word2'], extractKey?: 'metadata key or url|title', asVar?: 'var name for {{var}} substitution in url/text/match/out', selector?, timeoutMs?, script?, reason?}",
                "items": ["type": "object"],
            ],
        ], required: ["steps"]),
        tool("browser_batch_run", "Run multiple multi-step browser pipelines concurrently in ONE MCP call with bounded parallelism.", [
            "jobs": [
                "type": "array",
                "description": "Array of pipeline request objects: {tabId?, profile?, outDir?, steps: [...]}",
                "items": ["type": "object"],
            ],
            "concurrency": prop("integer", "Max concurrent pipelines (default: 6)"),
        ], required: ["jobs"]),
        tool("browser_search", "FTS5 BM25 full-text prose search across a single tab or ALL open/hibernated tabs (<1 ms).", [
            "query": prop("string", "Full-text search query"),
            "tabId": prop("string", "Optional tabId to scope search to one tab (omit to search all tabs)"),
            "limit": prop("integer", "Max results (default: 10)"),
        ], required: ["query"]),
        tool("browser_find", "Find interactive elements on a page by text/placeholder/role/region/color/anyWords and return only matching @eN refs (~40 tokens instead of full page).", [
            "tabId": prop("string", "Tab ID"),
            "query": prop("string", "Text, label, placeholder, or URL substring to match"),
            "role": prop("string", "Optional role filter: button, link, textbox, combobox, checkbox, select"),
            "region": prop("string", "Optional spatial region filter: top-right, top-left, bottom-right, center, top, right, etc."),
            "color": prop("string", "Optional color filter: red, blue, green, orange, yellow, purple, black, white, gray"),
            "anyWords": ["type": "array", "items": ["type": "string"], "description": "Match if element contains ANY of these words"],
            "limit": prop("integer", "Max results (default: 15)"),
        ], required: ["tabId"]),
        tool("browser_console", "Get captured console errors, warnings, and uncaught exceptions for a WebKit tab (up to 50 recent entries).", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_network", "Get captured fetch() network requests, status codes, durations, and JSON response previews for a WebKit tab (up to 50 recent entries).", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_inspect", "Get a compact structured page outline (headings, inputs/forms, action buttons, top links, and text summary) to understand a page in ~150 tokens.", [
            "tabId": prop("string", "Tab ID"),
        ], required: ["tabId"]),
        tool("browser_recipe", "Manage and run reusable site workflow recipes (save, list, match, run, delete).", [
            "action": prop("string", "Action: save, list, match, run, or delete"),
            "id": prop("string", "Recipe ID (for delete, optional for save/run)"),
            "name": prop("string", "Recipe name (for save)"),
            "domainPattern": prop("string", "Domain/path glob pattern, e.g. arxiv.org/abs/* (for save)"),
            "description": prop("string", "Optional recipe description (for save)"),
            "url": prop("string", "Target URL (for match or run)"),
            "steps": [
                "type": "array",
                "description": "Ordered pipeline step objects or step strings (for save)",
                "items": ["type": "object"],
            ],
            "outDir": prop("string", "Optional output directory for artifacts (for run)"),
        ], required: ["action"]),
    ] }

    private static func tool(_ name: String, _ desc: String, _ props: [String: Any], required: [String]) -> [String: Any] {
        [
            "name": name,
            "description": desc,
            "inputSchema": [
                "type": "object",
                "properties": props,
                "required": required,
            ],
        ]
    }

    private static func prop(_ type: String, _ desc: String) -> [String: Any] {
        ["type": type, "description": desc]
    }
}

// MARK: - Formatting Helpers

private func urlEncode(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
}

private func formatActionResponse(_ resp: ActionResponse) -> String {
    var lines = ["[\(resp.ok ? "OK" : "FAIL")] \(resp.message)"]
    if let diff = resp.diff {
        lines.append(diff.compactText())
    } else if let snap = resp.snapshot {
        lines.append(snap.compactText())
    }
    return lines.joined(separator: "\n")
}

private func formatTabsTable(_ tabs: [TabInfo]) -> String {
    if tabs.isEmpty { return "No tabs." }
    var lines: [String] = []
    for t in tabs {
        lines.append("\(t.id)  [\(t.tier.label)]  \(t.status.rawValue.padding(toLength: 17, withPad: " ", startingAt: 0))  profile=\(t.profile)  \(t.title.isEmpty ? t.url : t.title) (\(t.url))")
    }
    return lines.joined(separator: "\n")
}

private func formatRecipesTable(_ recipes: [SiteRecipe]) -> String {
    if recipes.isEmpty { return "No site recipes." }
    var lines: [String] = []
    for r in recipes {
        let desc = r.description.isEmpty ? "" : " — \(r.description)"
        lines.append("[\(r.id)] \(r.name) | pattern=\(r.domainPattern) | steps=\(r.steps.count) | runs=\(r.successCount)\(desc)")
    }
    return lines.joined(separator: "\n")
}

private func formatConsoleLogs(_ logs: [ConsoleEntry]) -> String {
    if logs.isEmpty { return "No console errors or warnings captured." }
    return logs.map { "[\($0.level.uppercased())] \($0.message)" }.joined(separator: "\n")
}

private func formatNetworkLogs(_ logs: [NetworkEntry]) -> String {
    if logs.isEmpty { return "No network requests captured." }
    var lines: [String] = []
    for e in logs {
        var line = "[\(e.status)] \(e.method) \(e.url) (\(Int(e.durationMs))ms)"
        if let preview = e.bodyPreview, !preview.isEmpty {
            let trimmed = preview.replacingOccurrences(of: "\n", with: " ")
            line += "\n  body: \(String(trimmed.prefix(240)))"
        }
        lines.append(line)
    }
    return lines.joined(separator: "\n")
}

private func parsePipelineStep(_ line: String) -> PipelineStep {
    let parts = line.split(separator: " ", maxSplits: 2).map(String.init)
    let op = (parts.first ?? "").lowercased()
    let arg1 = parts.count > 1 ? parts[1] : nil
    let arg2 = parts.count > 2 ? parts[2] : nil
    switch op {
    case "goto", "open", "navigate":
        return PipelineStep(op: "goto", url: arg1)
    case "print", "screenshot":
        let vps = (arg1 ?? "mobile,desktop").split(separator: ",").map(String.init)
        let outs = arg2?.split(separator: ",").map(String.init)
        return PipelineStep(op: "print", viewports: vps, out: outs)
    case "pdf":
        let outs = arg1.map { [$0] }
        return PipelineStep(op: "pdf", out: outs)
    case "download":
        if let a1 = arg1, a1.hasPrefix("http://") || a1.hasPrefix("https://") {
            return PipelineStep(op: "download", url: a1, out: arg2.map { [$0] })
        } else if let a1 = arg1, a1.hasPrefix("match:") {
            let fuzzy = String(a1.dropFirst("match:".count))
            return PipelineStep(op: "download", match: fuzzy, out: arg2.map { [$0] })
        } else if let a2 = arg2, !a2.contains(" "), (a2.contains(".") || a2.contains("/")) {
            return PipelineStep(op: "download", match: arg1, out: [a2])
        } else {
            let fuzzy = [arg1, arg2].compactMap { $0 }.joined(separator: " ")
            return PipelineStep(op: "download", match: fuzzy.isEmpty ? nil : fuzzy)
        }
    case "click":
        let restAfterOp = line.dropFirst(op.count).trimmingCharacters(in: .whitespaces)
        if restAfterOp.hasPrefix("match:") {
            let fuzzy = String(restAfterOp.dropFirst("match:".count)).trimmingCharacters(in: .whitespaces)
            return PipelineStep(op: "click", match: fuzzy)
        }
        return PipelineStep(op: "click", ref: arg1)
    case "type":
        if let a1 = arg1, a1.hasPrefix("match:") {
            let fuzzy = String(a1.dropFirst("match:".count))
            return PipelineStep(op: "type", match: fuzzy, text: arg2)
        }
        return PipelineStep(op: "type", ref: arg1, text: arg2)
    case "scroll":
        return PipelineStep(op: "scroll", direction: arg1 ?? "down")
    case "wait":
        return PipelineStep(op: "wait", text: arg1)
    case "find":
        return PipelineStep(op: "find", query: arg1)
    case "extract":
        return PipelineStep(op: "extract", extractKey: arg1, asVar: arg2)
    case "viewport":
        return PipelineStep(op: "viewport", viewports: [arg1 ?? "desktop"])
    case "takeover":
        return PipelineStep(op: "takeover", reason: [arg1, arg2].compactMap { $0 }.joined(separator: " "))
    case "eval":
        return PipelineStep(op: "eval", script: [arg1, arg2].compactMap { $0 }.joined(separator: " "))
    default:
        return PipelineStep(op: op, text: arg1)
    }
}

private func formatStats(_ s: ResourceStats) -> String {
    let mb = 1024.0 * 1024.0
    return String(
        format: """
        slimd PID: %d
        Total RAM: %.1f MB / %.0f MB budget
          Daemon:     %.1f MB
          Lightpanda: %.1f MB (available: %@)
          WebKit:     %.1f MB
        Tabs: %d total (T0: %d, T1: %d, T2: %d, hibernated: %d, waiting_for_human: %d)
        """,
        s.daemonPID,
        Double(s.totalFootprintBytes) / mb,
        Double(s.ramBudgetBytes) / mb,
        Double(s.daemonFootprintBytes) / mb,
        Double(s.lightpandaFootprintBytes) / mb,
        s.lightpandaAvailable ? "yes" : "no",
        Double(s.webkitFootprintBytes) / mb,
        s.totalTabs, s.tier0Tabs, s.tier1Tabs, s.tier2Tabs, s.hibernatedTabs, s.waitingForHumanTabs
    )
}

private func printJSON<T: Encodable>(_ value: T) {
    let enc = DaemonClient.jsonEncoder
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

private func printUsage() {
    print("""
    slim — Fast macOS AI-Native Browser CLI & MCP Server

    Usage:
      slim daemon start|stop|status
      slim open <url> [--tier auto|0|1|2] [--profile default] [--tab <id>] [--json]
      slim run [--out <dir>] [--tab <id>] [--profile default] [--json] "<step1>" "<step2>" ...
          Step syntax: "goto <url>", "print mobile,desktop [a.png,b.png]", "pdf [out.pdf]",
                       "download <fuzzy-or-url> [out.pdf]", "click <ref|match:<fuzzy>>",
                       "type <ref|match:<fuzzy>> <text>", "wait <text>", "find <query>",
                       "inspect", "snap", "takeover [reason]"
      slim recipe list [--json]
      slim recipe match <url> [--json]
      slim recipe run <url> [--id <recipeId>] [--out <dir>] [--json]
      slim recipe save <name> <domainPattern> "<step1>" "<step2>" ...
      slim recipe delete <id>
      slim search <query> [--tab <id>] [--limit 10] [--json]
      slim find <tabId> [query] [--role button|link|textbox] [--region top-right] [--color blue] [--any w1,w2] [--json]
      slim console <tabId> [--json]
      slim network <tabId> [--json]
      slim inspect <tabId> [--json]
      slim batch <url1> <url2> ... [--tier auto|0|1|2] [--concurrency 16] [--json]
      slim snap <tabId> [--diff] [--no-markdown] [--max-nodes 120] [--json]
      slim click <tabId> <ref> [--full] [--json]
      slim type <tabId> <ref> <text> [--submit] [--full] [--json]
      slim scroll <tabId> [down|up] [--json]
      slim eval <tabId> <js> [--json]
      slim takeover <tabId> [--reason "..."] [--no-wait] [--timeout 300] [--json]
      slim resume <tabId> [--abort] [--json]
      slim hibernate <tabId>
      slim close <id1> [id2 ...] | --all
      slim screenshot <tabId> [-o out.jpg]
      slim tabs [--json]
      slim stats [--json]
      slim prewarm <url1> [url2 ...] [--persist] [--no-prefetch] [--json]
      slim prewarm stats [--json]
      slim budget <mb>
      slim mcp
    """)
}

// MARK: - CLI Argument Parsing & Execution

func runCLI() throws {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        printUsage()
        return
    }
    let rest = Array(args.dropFirst())
    if cmd == "-h" || cmd == "--help" || cmd == "help" || rest.contains("--help") || rest.contains("-h") {
        printUsage()
        return
    }
    let client = DaemonClient()

    func flagValue(_ name: String, in list: [String]) -> String? {
        guard let idx = list.firstIndex(of: name), idx + 1 < list.count else { return nil }
        return list[idx + 1]
    }
    let wantJSON = rest.contains("--json")

    switch cmd {
    case "-h", "--help", "help":
        printUsage()

    case "run":
        try client.ensureDaemonRunning()
        let outDir = flagValue("--out", in: rest)
        let tabId = flagValue("--tab", in: rest)
        let profile = flagValue("--profile", in: rest) ?? "default"
        var rawStepStrings: [String] = []
        var i = 0
        while i < rest.count {
            let tok = rest[i]
            if tok == "--out" || tok == "--tab" || tok == "--profile" {
                i += 2; continue
            }
            if tok == "--json" {
                i += 1; continue
            }
            rawStepStrings.append(tok)
            i += 1
        }
        guard !rawStepStrings.isEmpty else {
            throw SlimError.protocolError("Usage: slim run [--out /tmp/dir] \"goto https://example.com\" \"print mobile,desktop\"")
        }
        let steps: [PipelineStep] = rawStepStrings.map(parsePipelineStep)
        let req = PipelineRequest(tabId: tabId, profile: profile, outDir: outDir, steps: steps)
        let body = try JSONEncoder().encode(req)
        let resp: PipelineResponse = try client.requestJSON(method: "POST", path: "/v1/run", body: body, timeoutSec: 180)
        if wantJSON {
            printJSON(resp)
        } else {
            print(resp.summary)
            for s in resp.steps {
                print("  \(s.index + 1). [\(s.ok ? "OK" : "FAIL")] \(s.op) (\(Int(s.elapsedMs))ms): \(s.detail)")
            }
        }

    case "recipe":
        try client.ensureDaemonRunning()
        guard let sub = rest.first?.lowercased() else {
            throw SlimError.protocolError("Usage: slim recipe list|match|run|save|delete ...")
        }
        let subRest = Array(rest.dropFirst())
        switch sub {
        case "list":
            let recipes: [SiteRecipe] = try client.requestJSON(method: "GET", path: "/v1/recipes")
            if wantJSON { printJSON(recipes) } else { print(formatRecipesTable(recipes)) }

        case "match":
            guard let url = subRest.first(where: { !$0.hasPrefix("--") }) else {
                throw SlimError.protocolError("Usage: slim recipe match <url> [--json]")
            }
            let recipes: [SiteRecipe] = try client.requestJSON(method: "GET", path: "/v1/recipes?url=\(urlEncode(url))")
            if wantJSON { printJSON(recipes) } else { print(formatRecipesTable(recipes)) }

        case "run":
            let recipeId = flagValue("--id", in: subRest)
            let outDir = flagValue("--out", in: subRest)
            let tabId = flagValue("--tab", in: subRest)
            let profile = flagValue("--profile", in: subRest)
            var positional: [String] = []
            var idx = 0
            while idx < subRest.count {
                let tok = subRest[idx]
                if tok == "--id" || tok == "--out" || tok == "--tab" || tok == "--profile" {
                    idx += 2; continue
                }
                if tok == "--json" {
                    idx += 1; continue
                }
                positional.append(tok)
                idx += 1
            }
            guard let url = positional.first else {
                throw SlimError.protocolError("Usage: slim recipe run <url> [--id <recipeId>] [--out <dir>] [--json]")
            }
            let req = RecipeRunRequest(recipeId: recipeId, url: url, tabId: tabId, profile: profile, outDir: outDir)
            let body = try DaemonClient.jsonEncoder.encode(req)
            let resp: PipelineResponse = try client.requestJSON(method: "POST", path: "/v1/recipes/run", body: body, timeoutSec: 180)
            if wantJSON {
                printJSON(resp)
            } else {
                print(resp.summary)
                for s in resp.steps {
                    print("  \(s.index + 1). [\(s.ok ? "OK" : "FAIL")] \(s.op) (\(Int(s.elapsedMs))ms): \(s.detail)")
                }
            }

        case "save":
            let explicitId = flagValue("--id", in: subRest)
            let desc = flagValue("--description", in: subRest) ?? ""
            var positional: [String] = []
            var idx = 0
            while idx < subRest.count {
                let tok = subRest[idx]
                if tok == "--id" || tok == "--description" {
                    idx += 2; continue
                }
                if tok == "--json" {
                    idx += 1; continue
                }
                positional.append(tok)
                idx += 1
            }
            guard positional.count >= 3 else {
                throw SlimError.protocolError("Usage: slim recipe save <name> <domainPattern> \"<step1>\" \"<step2>\" ...")
            }
            let name = positional[0]
            let domainPattern = positional[1]
            let steps = positional.dropFirst(2).map(parsePipelineStep)
            let recipe = SiteRecipe(
                id: explicitId ?? String(UUID().uuidString.prefix(8)).lowercased(),
                domainPattern: domainPattern,
                name: name,
                description: desc,
                steps: steps
            )
            let body = try DaemonClient.jsonEncoder.encode(recipe)
            let saved: SiteRecipe = try client.requestJSON(method: "POST", path: "/v1/recipes", body: body)
            if wantJSON {
                printJSON(saved)
            } else {
                print("Saved recipe [\(saved.id)] '\(saved.name)' for \(saved.domainPattern) (\(saved.steps.count) steps)")
            }

        case "delete":
            guard let id = subRest.first(where: { !$0.hasPrefix("--") }) else {
                throw SlimError.protocolError("Usage: slim recipe delete <id>")
            }
            let body = try JSONSerialization.data(withJSONObject: ["id": id])
            _ = try client.requestData(method: "POST", path: "/v1/recipes/delete", body: body)
            print("Deleted recipe \(id)")

        default:
            throw SlimError.protocolError("Unknown recipe subcommand: \(sub). Use list, match, run, save, or delete.")
        }

    case "search":
        try client.ensureDaemonRunning()
        let tabId = flagValue("--tab", in: rest)
        let limit = Int(flagValue("--limit", in: rest) ?? "10") ?? 10
        var queryParts: [String] = []
        var idx = 0
        while idx < rest.count {
            let tok = rest[idx]
            if tok == "--tab" || tok == "--limit" {
                idx += 2; continue
            }
            if tok == "--json" {
                idx += 1; continue
            }
            queryParts.append(tok)
            idx += 1
        }
        let query = queryParts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw SlimError.protocolError("Usage: slim search <query> [--tab <id>] [--limit 10] [--json]")
        }
        let body = try DaemonClient.jsonEncoder.encode(SearchRequest(query: query, tabId: tabId, limit: limit))
        let resp: SearchResponse = try client.requestJSON(method: "POST", path: "/v1/search", body: body)
        if wantJSON {
            printJSON(resp)
        } else {
            print(resp.compactText())
        }

    case "find":
        try client.ensureDaemonRunning()
        guard let tabId = rest.first else {
            throw SlimError.protocolError("Usage: slim find <tabId> [query] [--role button|link|textbox] [--region top-right] [--color blue] [--any w1,w2]")
        }
        let role = flagValue("--role", in: rest)
        let region = flagValue("--region", in: rest)
        let color = flagValue("--color", in: rest)
        let anyWords = flagValue("--any", in: rest)?
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var queryParts: [String] = []
        var idx = 1
        while idx < rest.count {
            let tok = rest[idx]
            if tok == "--role" || tok == "--region" || tok == "--color" || tok == "--any" {
                idx += 2; continue
            }
            if tok == "--json" { idx += 1; continue }
            queryParts.append(tok)
            idx += 1
        }
        let req = FindRequest(
            tabId: tabId,
            query: queryParts.isEmpty ? nil : queryParts.joined(separator: " "),
            role: role,
            region: region,
            color: color,
            anyWords: anyWords,
            limit: 20
        )
        let body = try JSONEncoder().encode(req)
        let resp: FindResponse = try client.requestJSON(method: "POST", path: "/v1/find", body: body)
        if wantJSON {
            printJSON(resp)
        } else {
            print(resp.compactText())
        }

    case "console":
        try client.ensureDaemonRunning()
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim console <tabId> [--json]")
        }
        let logs: [ConsoleEntry] = try client.requestJSON(method: "GET", path: "/v1/console?tabId=\(urlEncode(tabId))")
        if wantJSON {
            printJSON(logs)
        } else {
            print(formatConsoleLogs(logs))
        }

    case "network":
        try client.ensureDaemonRunning()
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim network <tabId> [--json]")
        }
        let logs: [NetworkEntry] = try client.requestJSON(method: "GET", path: "/v1/network?tabId=\(urlEncode(tabId))")
        if wantJSON {
            printJSON(logs)
        } else {
            print(formatNetworkLogs(logs))
        }

    case "inspect":
        try client.ensureDaemonRunning()
        guard let tabId = rest.first else {
            throw SlimError.protocolError("Usage: slim inspect <tabId>")
        }
        let outline: PageOutline = try client.requestJSON(method: "GET", path: "/v1/inspect?tabId=\(urlEncode(tabId))")
        if wantJSON {
            printJSON(outline)
        } else {
            print(outline.compactText())
        }

    case "prewarm":
        try client.ensureDaemonRunning()
        if rest.first == "stats" || rest.first == "list" || rest.isEmpty {
            let stats: PrewarmStats = try client.requestJSON(method: "GET", path: "/v1/prewarm")
            if wantJSON {
                printJSON(stats)
            } else {
                print("DNS Cache: \(stats.cachedHosts) hosts (\(stats.dnsHits) hits, \(stats.dnsMisses) misses) | Prefetched URLs: \(stats.prefetchedURLs)")
                if !stats.prewarmedRoutes.isEmpty {
                    print("Persisted auto-prewarm routes: \(stats.prewarmedRoutes.joined(separator: ", "))")
                }
                for e in stats.entries {
                    print("  \(e.host) -> \(e.addresses.prefix(2).joined(separator: ", ")) (\(String(format: "%.1f", e.resolveTimeMs))ms)")
                }
            }
        } else {
            let persist = rest.contains("--persist")
            let noPrefetch = rest.contains("--no-prefetch")
            let urls = rest.filter { !$0.hasPrefix("--") }
            guard !urls.isEmpty else {
                throw SlimError.protocolError("Usage: slim prewarm <url1> [url2 ...] [--persist] [--no-prefetch]")
            }
            let req = PrewarmRequest(urls: urls, prefetchTier0: !noPrefetch, persist: persist)
            let body = try JSONEncoder().encode(req)
            let resp: PrewarmResponse = try client.requestJSON(method: "POST", path: "/v1/prewarm", body: body)
            if wantJSON {
                printJSON(resp)
            } else {
                print("Prewarmed \(resp.results.count) routes in \(Int(resp.totalWallTimeMs))ms:")
                for r in resp.results {
                    let dnsStr = r.dnsCacheHit ? "HIT" : String(format: "%.1fms", r.dnsMs)
                    print("  \(r.url) | DNS: \(dnsStr) (\(r.addresses.first ?? "-")) | TLS/H3: \(Int(r.preconnectMs))ms | prefetch: \(r.prefetched ? "yes" : "no")")
                }
            }
        }

    case "daemon":
        let sub = rest.first ?? "status"
        switch sub {
        case "start":
            try client.ensureDaemonRunning()
            let health = client.isHealthy()
            print("slimd running (pid=\(health.pid ?? 0))")
        case "stop":
            let health = client.isHealthy()
            if let pid = health.pid, pid > 0 {
                kill(pid, SIGTERM)
                print("Sent SIGTERM to slimd (pid=\(pid))")
            } else {
                print("slimd is not running")
            }
        case "status":
            let health = client.isHealthy()
            if health.ok {
                print("slimd is running (pid=\(health.pid ?? 0))")
            } else {
                print("slimd is not running")
                exit(1)
            }
        default:
            throw SlimError.protocolError("Unknown daemon subcommand: \(sub)")
        }

    case "open":
        guard let url = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim open <url> [--tier auto|0|1|2] [--profile default] [--tab <id>]")
        }
        let tierStr = flagValue("--tier", in: rest) ?? "auto"
        let tier = RequestedTier(rawValue: tierStr) ?? .auto
        let profile = flagValue("--profile", in: rest) ?? "default"
        let tabId = flagValue("--tab", in: rest)
        let body = try DaemonClient.jsonEncoder.encode(OpenRequest(url: url, tier: tier, profile: profile, tabId: tabId, returnSnapshot: true))
        let resp: OpenResponse = try client.requestJSON(method: "POST", path: "/v1/open", body: body)
        if wantJSON {
            printJSON(resp)
        } else {
            print("tabId: \(resp.tab.id) | tier: \(resp.tab.tier.label) | status: \(resp.tab.status.rawValue)")
            if let snap = resp.snapshot {
                print(snap.compactText())
            }
        }

    case "batch":
        var urls: [String] = []
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a == "--tier" || a == "--concurrency" || a == "--profile" {
                i += 2
                continue
            } else if a == "--json" {
                i += 1
                continue
            }
            urls.append(a)
            i += 1
        }
        guard !urls.isEmpty else {
            throw SlimError.protocolError("Usage: slim batch <url1> <url2> ... [--tier auto|0|1|2] [--concurrency 16]")
        }
        let tier = RequestedTier(rawValue: flagValue("--tier", in: rest) ?? "auto") ?? .auto
        let concurrency = Int(flagValue("--concurrency", in: rest) ?? "16") ?? 16
        let profile = flagValue("--profile", in: rest) ?? "default"
        let body = try DaemonClient.jsonEncoder.encode(BatchOpenRequest(urls: urls, tier: tier, profile: profile, concurrency: concurrency))
        let resp: BatchOpenResponse = try client.requestJSON(method: "POST", path: "/v1/batch_open", body: body)
        if wantJSON {
            printJSON(resp)
        } else {
            print(String(format: "Opened %d URLs in %.0fms (Total RAM: %.1f MB)", resp.items.count, resp.totalWallTimeMs, resp.totalFootprintMB))
            for item in resp.items {
                if let err = item.error {
                    print("  [ERR] \(item.url): \(err)")
                } else {
                    print("  [\(item.tabId)] [\(item.tier.label)] \(Int(item.loadTimeMs))ms | \(item.nodeCount) refs | ~\(item.estimatedTokens) tok | \(item.title)")
                }
            }
        }

    case "snap":
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim snap <tabId> [--diff] [--no-markdown] [--max-nodes 120]")
        }
        let diff = rest.contains("--diff")
        let md = !rest.contains("--no-markdown")
        let maxNodes = Int(flagValue("--max-nodes", in: rest) ?? "120") ?? 120
        let path = "/v1/snapshot?tabId=\(urlEncode(tabId))&diff=\(diff)&markdown=\(md)&maxNodes=\(maxNodes)"
        let resp: SnapshotAPIResponse = try client.requestJSON(method: "GET", path: path)
        if wantJSON {
            printJSON(resp)
        } else {
            print(resp.compactText)
        }

    case "click":
        let positional = rest.filter { !$0.hasPrefix("--") }
        guard positional.count >= 2 else {
            throw SlimError.protocolError("Usage: slim click <tabId> <ref> [--full]")
        }
        let body = try DaemonClient.jsonEncoder.encode(
            PageActionRequest(tabId: positional[0], kind: .click, ref: positional[1], returnDiff: !rest.contains("--full"))
        )
        let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
        if wantJSON { printJSON(resp) } else { print(formatActionResponse(resp)) }

    case "type":
        let positional = rest.filter { !$0.hasPrefix("--") }
        guard positional.count >= 3 else {
            throw SlimError.protocolError("Usage: slim type <tabId> <ref> <text> [--submit] [--full]")
        }
        let text = positional.dropFirst(2).joined(separator: " ")
        let body = try DaemonClient.jsonEncoder.encode(
            PageActionRequest(
                tabId: positional[0],
                kind: .type,
                ref: positional[1],
                text: text,
                submit: rest.contains("--submit"),
                returnDiff: !rest.contains("--full")
            )
        )
        let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
        if wantJSON { printJSON(resp) } else { print(formatActionResponse(resp)) }

    case "scroll":
        let positional = rest.filter { !$0.hasPrefix("--") }
        guard let tabId = positional.first else {
            throw SlimError.protocolError("Usage: slim scroll <tabId> [down|up]")
        }
        let dir = positional.count >= 2 ? positional[1] : "down"
        let body = try DaemonClient.jsonEncoder.encode(
            PageActionRequest(tabId: tabId, kind: .scroll, direction: dir, returnDiff: true)
        )
        let resp: ActionResponse = try client.requestJSON(method: "POST", path: "/v1/action", body: body)
        if wantJSON { printJSON(resp) } else { print(formatActionResponse(resp)) }

    case "eval":
        let positional = rest.filter { !$0.hasPrefix("--") }
        guard positional.count >= 2 else {
            throw SlimError.protocolError("Usage: slim eval <tabId> <js>")
        }
        let script = positional.dropFirst().joined(separator: " ")
        let body = try DaemonClient.jsonEncoder.encode(EvalRequest(tabId: positional[0], script: script))
        let resp: EvalResponse = try client.requestJSON(method: "POST", path: "/v1/eval", body: body)
        if wantJSON { printJSON(resp) } else { print(resp.result) }

    case "takeover":
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim takeover <tabId> [--reason \"...\"] [--no-wait] [--timeout 300]")
        }
        let reason = flagValue("--reason", in: rest) ?? "Human takeover requested via CLI"
        let wait = !rest.contains("--no-wait")
        let timeout = Double(flagValue("--timeout", in: rest) ?? "300") ?? 300.0
        let body = try DaemonClient.jsonEncoder.encode(TakeoverRequest(tabId: tabId, reason: reason, wait: wait, timeoutSeconds: timeout))
        let resp: TakeoverResponse = try client.requestJSON(method: "POST", path: "/v1/takeover", body: body, timeoutSec: Int(timeout) + 30)
        if wantJSON {
            printJSON(resp)
        } else {
            print("Takeover [\(resp.tabId)]: resumed=\(resp.resumed), aborted=\(resp.aborted) — \(resp.message)")
            if let snap = resp.snapshot {
                print(snap.compactText())
            }
        }

    case "resume":
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim resume <tabId> [--abort]")
        }
        let payload: [String: Any] = ["tabId": tabId, "aborted": rest.contains("--abort")]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let resp: TakeoverResponse = try client.requestJSON(method: "POST", path: "/v1/resume", body: body)
        if wantJSON { printJSON(resp) } else { print(resp.message) }

    case "hibernate":
        guard let tabId = rest.first(where: { !$0.hasPrefix("--") }) else {
            throw SlimError.protocolError("Usage: slim hibernate <tabId>")
        }
        let body = try JSONSerialization.data(withJSONObject: ["tabId": tabId])
        _ = try client.requestData(method: "POST", path: "/v1/hibernate", body: body)
        print("Hibernated tab \(tabId)")

    case "close":
        if rest.contains("--all") {
            let tabs: [TabInfo] = try client.requestJSON(method: "GET", path: "/v1/tabs")
            if tabs.isEmpty {
                print("No tabs to close.")
            } else {
                for tab in tabs {
                    let body = try JSONSerialization.data(withJSONObject: ["tabId": tab.id])
                    _ = try client.requestData(method: "POST", path: "/v1/close", body: body)
                    print("Closed tab \(tab.id)")
                }
            }
        } else {
            let tabIds = rest.filter { !$0.hasPrefix("-") }
            guard !tabIds.isEmpty else {
                throw SlimError.protocolError("Usage: slim close <id1> [id2 ...] | --all")
            }
            for tabId in tabIds {
                let body = try JSONSerialization.data(withJSONObject: ["tabId": tabId])
                _ = try client.requestData(method: "POST", path: "/v1/close", body: body)
                print("Closed tab \(tabId)")
            }
        }

    case "screenshot":
        let positional = rest.filter { !$0.hasPrefix("-") }
        guard let tabId = positional.first else {
            throw SlimError.protocolError("Usage: slim screenshot <tabId> [-o out.jpg]")
        }
        let resp: ScreenshotResponse = try client.requestJSON(method: "GET", path: "/v1/screenshot?tabId=\(urlEncode(tabId))")
        if let outPath = flagValue("-o", in: rest) ?? flagValue("--output", in: rest) {
            guard let imgData = Data(base64Encoded: resp.base64) else {
                throw SlimError.actionFailed("Invalid base64 screenshot data")
            }
            try imgData.write(to: URL(fileURLWithPath: outPath))
            print("Saved \(resp.width)x\(resp.height) screenshot to \(outPath)")
        } else if wantJSON {
            printJSON(resp)
        } else {
            print("Captured \(resp.width)x\(resp.height) (\(resp.base64.count) base64 chars). Pass -o out.jpg to save.")
        }

    case "tabs":
        let tabs: [TabInfo] = try client.requestJSON(method: "GET", path: "/v1/tabs")
        if wantJSON { printJSON(tabs) } else { print(formatTabsTable(tabs)) }

    case "stats":
        let stats: ResourceStats = try client.requestJSON(method: "GET", path: "/v1/stats")
        if wantJSON { printJSON(stats) } else { print(formatStats(stats)) }

    case "budget":
        guard let mbStr = rest.first, let mb = UInt64(mbStr) else {
            throw SlimError.protocolError("Usage: slim budget <mb>")
        }
        let body = try JSONSerialization.data(withJSONObject: ["ramBudgetMB": mb])
        _ = try client.requestData(method: "POST", path: "/v1/budget", body: body)
        print("Updated RAM budget to \(mb) MB")

    case "mcp":
        MCPServer(client: client).run()

    default:
        throw SlimError.protocolError("Unknown command: \(cmd)")
    }
}

do {
    try runCLI()
} catch {
    fputs("Error: \(error.localizedDescription)\n", stderr)
    exit(1)
}

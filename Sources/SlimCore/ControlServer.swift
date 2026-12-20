import Foundation
import Network

// MARK: - Native Network.framework HTTP/1.1 Control Server (Unix Socket + Localhost TCP)

public final class ControlServer: @unchecked Sendable {
    private let coordinator: BrowserCoordinator
    private let socketPath: String
    private let httpPort: UInt16
    private let queue = DispatchQueue(label: "com.slim.controlserver", qos: .userInitiated)

    private var unixListener: NWListener?
    private var tcpListener: NWListener?

    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        coordinator: BrowserCoordinator,
        socketPath: String = SlimConstants.defaultSocketPath,
        httpPort: UInt16 = SlimConstants.defaultHTTPPort
    ) {
        self.coordinator = coordinator
        self.socketPath = socketPath
        self.httpPort = httpPort

        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        self.decoder = dec
    }

    public func start() throws {
        // 1. Unix domain socket listener
        unlink(socketPath)
        let unixParams = NWParameters.tcp
        unixParams.allowLocalEndpointReuse = true
        unixParams.requiredLocalEndpoint = .unix(path: socketPath)

        let uListener = try NWListener(using: unixParams)
        uListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        uListener.start(queue: queue)
        self.unixListener = uListener

        // 2. TCP localhost listener
        if let port = NWEndpoint.Port(rawValue: httpPort) {
            let tcpParams = NWParameters.tcp
            tcpParams.allowLocalEndpointReuse = true
            tcpParams.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)

            let tListener = try NWListener(using: tcpParams)
            tListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }
            tListener.start(queue: queue)
            self.tcpListener = tListener
        }
    }

    public func stop() {
        unixListener?.cancel()
        tcpListener?.cancel()
        unixListener = nil
        tcpListener = nil
        unlink(socketPath)
    }

    // MARK: - Connection & HTTP/1.1 Framing

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveLoop(connection: connection, buffer: Data())
    }

    private func receiveLoop(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262_144) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            var acc = buffer
            if let content {
                acc.append(content)
            }

            if let parsed = Self.parseHTTPRequest(from: acc) {
                Task {
                    let responseData = await self.dispatch(parsed)
                    self.sendResponse(responseData, on: connection)
                }
                return
            }

            if isComplete || error != nil {
                connection.cancel()
                return
            }

            self.receiveLoop(connection: connection, buffer: acc)
        }
    }

    private func sendResponse(_ data: Data, on connection: NWConnection) {
        connection.send(content: data, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - HTTP Request Parser

    private struct HTTPRequest: Sendable {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private static func parseHTTPRequest(from data: Data) -> HTTPRequest? {
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        guard let headerRange = data.range(of: delimiter) else {
            return nil
        }

        let headerData = data[..<headerRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            return nil
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let bodyStart = headerRange.upperBound
        let availableBodyCount = data.count - bodyStart
        if availableBodyCount < contentLength {
            return nil // Wait for remaining chunks
        }

        let body = contentLength > 0
            ? Data(data[bodyStart..<(bodyStart + contentLength)])
            : Data()

        var path = rawTarget
        var query: [String: String] = [:]
        if let components = URLComponents(string: "http://localhost\(rawTarget)") {
            path = components.path
            for item in components.queryItems ?? [] {
                query[item.name] = item.value ?? ""
            }
        }

        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    // MARK: - Route Dispatcher

    private func dispatch(_ req: HTTPRequest) async -> Data {
        do {
            switch (req.method, req.path) {
            case ("GET", "/v1/health"):
                struct HealthPayload: Codable {
                    let ok: Bool
                    let pid: Int32
                    let version: String
                }
                return jsonResponse(status: 200, body: HealthPayload(ok: true, pid: getpid(), version: "0.1.0"))

            case ("GET", "/v1/stats"):
                let stats = await coordinator.stats()
                return jsonResponse(status: 200, body: stats)

            case ("GET", "/v1/tabs"):
                let tabs = await coordinator.listTabs()
                return jsonResponse(status: 200, body: tabs)

            case ("GET", "/v1/profiles"):
                let profiles = await coordinator.listProfiles()
                return jsonResponse(status: 200, body: profiles)

            case ("POST", "/v1/open"):
                let payload = try decoder.decode(OpenRequest.self, from: req.body)
                let resp = try await coordinator.open(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/batch_open"):
                let payload = try decoder.decode(BatchOpenRequest.self, from: req.body)
                let resp = await coordinator.batchOpen(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/action"):
                let payload = try decoder.decode(PageActionRequest.self, from: req.body)
                let resp = try await coordinator.performAction(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/eval"):
                let payload = try decoder.decode(EvalRequest.self, from: req.body)
                let resp = try await coordinator.evaluate(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/takeover"):
                let payload = try decoder.decode(TakeoverRequest.self, from: req.body)
                let resp = try await coordinator.requestTakeover(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/resume"):
                struct ResumeReq: Codable {
                    let tabId: String
                    let aborted: Bool?
                }
                let payload = try decoder.decode(ResumeReq.self, from: req.body)
                let resp = try await coordinator.resumeTakeover(tabId: payload.tabId, aborted: payload.aborted ?? false)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/hibernate"):
                struct TabIdReq: Codable { let tabId: String }
                struct OkTab: Codable { let ok: Bool; let tabId: String }
                let payload = try decoder.decode(TabIdReq.self, from: req.body)
                try await coordinator.hibernateTab(tabId: payload.tabId)
                return jsonResponse(status: 200, body: OkTab(ok: true, tabId: payload.tabId))

            case ("POST", "/v1/hibernate_idle"):
                struct HibernatedResp: Codable { let ok: Bool; let hibernated: Int }
                let count = await coordinator.hibernateAllIdle()
                return jsonResponse(status: 200, body: HibernatedResp(ok: true, hibernated: count))

            case ("POST", "/v1/close"):
                struct TabIdReq: Codable { let tabId: String }
                struct OkTab: Codable { let ok: Bool; let tabId: String }
                let payload = try decoder.decode(TabIdReq.self, from: req.body)
                await coordinator.closeTab(tabId: payload.tabId)
                return jsonResponse(status: 200, body: OkTab(ok: true, tabId: payload.tabId))

            case ("POST", "/v1/budget"):
                struct BudgetReq: Codable { let ramBudgetMB: UInt64 }
                struct BudgetResp: Codable { let ok: Bool; let ramBudgetMB: UInt64 }
                let payload = try decoder.decode(BudgetReq.self, from: req.body)
                await coordinator.setRAMBudgetMB(payload.ramBudgetMB)
                return jsonResponse(status: 200, body: BudgetResp(ok: true, ramBudgetMB: payload.ramBudgetMB))

            case ("GET", "/v1/snapshot"):
                guard let tabId = req.query["tabId"], !tabId.isEmpty else {
                    return errorResponse(status: 400, message: "Missing required query parameter: tabId")
                }
                let wantDiff = (req.query["diff"] == "true" || req.query["diff"] == "1")
                let includeMarkdown = (req.query["markdown"] != "false" && req.query["markdown"] != "0")
                let maxNodes = Int(req.query["maxNodes"] ?? "120") ?? 120

                let (snap, diff) = try await coordinator.snapshot(tabId: tabId, diff: wantDiff)
                let compact = diff?.compactText() ?? snap.compactText(includeMarkdown: includeMarkdown, maxNodes: maxNodes)

                struct SnapshotAPIResponse: Codable {
                    let snapshot: SemanticSnapshot
                    let diff: SnapshotDiff?
                    let compactText: String
                }
                return jsonResponse(status: 200, body: SnapshotAPIResponse(snapshot: snap, diff: diff, compactText: compact))

            case ("GET", "/v1/screenshot"):
                guard let tabId = req.query["tabId"], !tabId.isEmpty else {
                    return errorResponse(status: 400, message: "Missing required query parameter: tabId")
                }
                let shot = try await coordinator.screenshot(tabId: tabId)
                return jsonResponse(status: 200, body: shot)

            case ("GET", "/v1/console"):
                guard let tabId = req.query["tabId"], !tabId.isEmpty else {
                    return errorResponse(status: 400, message: "Missing required query parameter: tabId")
                }
                let logs = await coordinator.consoleLogs(tabId: tabId)
                return jsonResponse(status: 200, body: logs)

            case ("GET", "/v1/network"):
                guard let tabId = req.query["tabId"], !tabId.isEmpty else {
                    return errorResponse(status: 400, message: "Missing required query parameter: tabId")
                }
                let logs = await coordinator.networkLogs(tabId: tabId)
                return jsonResponse(status: 200, body: logs)

            case ("POST", "/v1/prewarm"):
                let payload = try decoder.decode(PrewarmRequest.self, from: req.body)
                let resp = await coordinator.prewarm(payload)
                return jsonResponse(status: 200, body: resp)

            case ("GET", "/v1/prewarm"):
                let stats = await coordinator.prewarmStats()
                return jsonResponse(status: 200, body: stats)

            case ("POST", "/v1/run"):
                let payload = try decoder.decode(PipelineRequest.self, from: req.body)
                let resp = try await coordinator.runPipeline(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/batch_run"):
                let payload = try decoder.decode(BatchPipelineRequest.self, from: req.body)
                let resp = await coordinator.runBatchPipelines(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/search"):
                let payload = try decoder.decode(SearchRequest.self, from: req.body)
                let resp = await coordinator.searchContent(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/find"):
                let payload = try decoder.decode(FindRequest.self, from: req.body)
                let resp = try await coordinator.findElements(payload)
                return jsonResponse(status: 200, body: resp)

            case ("GET", "/v1/inspect"):
                guard let tabId = req.query["tabId"], !tabId.isEmpty else {
                    return errorResponse(status: 400, message: "Missing required query parameter: tabId")
                }
                let outline = try await coordinator.inspectPage(tabId: tabId)
                return jsonResponse(status: 200, body: outline)

            case ("GET", "/v1/recipes"):
                if let url = req.query["url"], !url.isEmpty {
                    let recipes = await coordinator.matchRecipes(url: url)
                    return jsonResponse(status: 200, body: recipes)
                } else {
                    let recipes = await coordinator.listRecipes()
                    return jsonResponse(status: 200, body: recipes)
                }

            case ("POST", "/v1/recipes"):
                let payload = try decoder.decode(SiteRecipe.self, from: req.body)
                let saved = await coordinator.saveRecipe(payload)
                return jsonResponse(status: 200, body: saved)

            case ("POST", "/v1/recipes/run"):
                let payload = try decoder.decode(RecipeRunRequest.self, from: req.body)
                let resp = try await coordinator.runRecipe(payload)
                return jsonResponse(status: 200, body: resp)

            case ("POST", "/v1/recipes/delete"):
                struct DeleteRecipeReq: Codable { let id: String }
                struct OkRecipe: Codable { let ok: Bool; let id: String }
                let payload = try decoder.decode(DeleteRecipeReq.self, from: req.body)
                await coordinator.deleteRecipe(id: payload.id)
                return jsonResponse(status: 200, body: OkRecipe(ok: true, id: payload.id))

            default:
                return errorResponse(status: 404, message: "Not found: \(req.method) \(req.path)")
            }
        } catch let err as SlimError {
            let status: Int
            switch err {
            case .tabNotFound: status = 404
            case .invalidURL, .protocolError: status = 400
            case .timeout: status = 408
            default: status = 500
            }
            return errorResponse(status: status, message: err.localizedDescription)
        } catch {
            return errorResponse(status: 500, message: error.localizedDescription)
        }
    }

    // MARK: - HTTP Response Formatting

    private func jsonResponse<T: Encodable>(status: Int, body: T) -> Data {
        let jsonData = (try? encoder.encode(body)) ?? Data("{}".utf8)
        return buildHTTPResponse(status: status, contentType: "application/json", body: jsonData)
    }

    private func errorResponse(status: Int, message: String) -> Data {
        struct ErrorBody: Codable {
            let ok: Bool
            let error: String
        }
        return jsonResponse(status: status, body: ErrorBody(ok: false, error: message))
    }

    private func buildHTTPResponse(status: Int, contentType: String, body: Data) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 400: reason = "Bad Request"
        case 404: reason = "Not Found"
        case 408: reason = "Request Timeout"
        default: reason = "Internal Server Error"
        }

        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        return response
    }
}

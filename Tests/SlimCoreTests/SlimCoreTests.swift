import CoreGraphics
import Darwin
import Foundation
import ImageIO
import XCTest
@testable import SlimCore

final class SlimCoreTests: XCTestCase {

    // MARK: - 1. HTMLDistiller Landmarks, Metadata, Entities & SPA Detection

    func testHTMLDistillerLandmarksAndMetadata() {
        let html = """
        <!DOCTYPE html>
        <html>
        <head>
            <title>Attention &amp; Fast Distillation &mdash; Slim</title>
            <meta property="og:title" content="Attention &amp; Fast Distillation">
            <meta name="citation_pdf_url" content="https://arxiv.org/pdf/1706.03762.pdf">
            <script type="application/ld+json">
            {
                "@context": "https://schema.org",
                "@type": "ScholarlyArticle",
                "name": "Attention Is All You Need",
                "author": [{"@type": "Person", "name": "Ashish Vaswani"}, {"@type": "Person", "name": "Noam Shazeer"}],
                "isbn": "978-0-123456-78-9"
            }
            </script>
        </head>
        <body>
            <header>
                <nav>
                    <a href="/home">Home Nav</a>
                    <a href="/pricing">Pricing Nav</a>
                </nav>
            </header>
            <main>
                <article>
                    <h1>Primary Research Article</h1>
                    <p>This article explains fast single-pass UTF-8 distillation with zero regex backtracking,
                    prioritizing semantic landmarks over navigation chrome and preserving entities like 5 &lt; 10 &amp; 20 &gt; 15.
                    By streaming bytes directly into a compact markdown buffer and extracting structured OpenGraph, citation,
                    and JSON-LD metadata in one pass, AI agents receive dense, high-signal context with minimal token overhead.</p>
                    <a href="/pdf/paper.pdf">Download PDF</a>
                    <button>Cite Paper</button>
                </article>
            </main>
            <footer>
                <a href="/privacy">Privacy Policy</a>
            </footer>
        </body>
        </html>
        """

        let baseURL = URL(string: "https://arxiv.org/abs/1706.03762")!
        let snap = HTMLDistiller.distill(html: html, baseURL: baseURL, tabId: "t1", loadTimeMs: 12.5)

        // Entity decoding in title & content
        XCTAssertTrue(snap.title.contains("Attention & Fast Distillation"))
        XCTAssertTrue(snap.markdown.contains("5 < 10 & 20 > 15"))
        XCTAssertFalse(snap.needsJS)

        // <main>/<article> interactive nodes prioritized ahead of <nav>/<header>/<footer>
        XCTAssertGreaterThanOrEqual(snap.nodes.count, 5)
        XCTAssertEqual(snap.nodes[0].ref, "e1")
        XCTAssertEqual(snap.nodes[0].name, "Download PDF")
        XCTAssertEqual(snap.nodes[0].href, "https://arxiv.org/pdf/paper.pdf")
        XCTAssertEqual(snap.nodes[1].ref, "e2")
        XCTAssertEqual(snap.nodes[1].name, "Cite Paper")

        // Main markdown prioritized over nav chrome
        XCTAssertTrue(snap.markdown.contains("Primary Research Article"))
        XCTAssertFalse(snap.markdown.contains("Pricing Nav"))

        // JSON-LD + OpenGraph + citation_pdf_url metadata
        let meta = snap.metadata ?? [:]
        XCTAssertEqual(meta["og:title"], "Attention & Fast Distillation")
        XCTAssertEqual(meta["citation_pdf_url"], "https://arxiv.org/pdf/1706.03762.pdf")
        XCTAssertEqual(meta["ld:type"], "ScholarlyArticle")
        XCTAssertEqual(meta["ld:author"], "Ashish Vaswani, Noam Shazeer")
        XCTAssertEqual(meta["isbn"], "978-0-123456-78-9")

        // SPA needsJS detection
        let spaHTML = """
        <!DOCTYPE html>
        <html>
        <head><title>App Shell</title></head>
        <body>
            <div id="root"></div>
            <noscript>You need to enable JavaScript to run this app.</noscript>
            <script src="/bundle.js"></script>
            <script src="/vendor.js"></script>
        </body>
        </html>
        """
        let spaSnap = HTMLDistiller.distill(
            html: spaHTML,
            baseURL: URL(string: "https://app.example.com")!,
            tabId: "t2",
            loadTimeMs: 8.0
        )
        XCTAssertTrue(spaSnap.needsJS, "Empty SPA root with noscript/scripts should trigger needsJS")
    }

    // MARK: - 2. HTMLDistiller Large Document Throughput (~500 KB < 50 ms)

    func testHTMLDistillerLargeDocSpeed() {
        let paragraph = "<p>Apple Silicon NEON single-pass UTF-8 HTML distillation avoids regex catastrophic backtracking and keeps token counts minimal.</p><a href=\"/item\">Inspect Item</a>\n"
        let repeatCount = max(1, 512_000 / paragraph.utf8.count)
        var html = "<!DOCTYPE html><html><head><title>Large Synthetic Doc</title></head><body><main><h1>Benchmark</h1>"
        html.reserveCapacity(540_000)
        for _ in 0..<repeatCount {
            html.append(paragraph)
        }
        html.append("</main></body></html>")
        XCTAssertGreaterThanOrEqual(html.utf8.count, 500_000)

        let baseURL = URL(string: "https://bench.local/large")!
        // Warm up once, then measure
        _ = HTMLDistiller.distill(html: "<p>warmup</p>", baseURL: baseURL, tabId: "w", loadTimeMs: 0)

        let start = CFAbsoluteTimeGetCurrent()
        let snap = HTMLDistiller.distill(html: html, baseURL: baseURL, tabId: "bench", loadTimeMs: 1.0)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        XCTAssertEqual(snap.title, "Large Synthetic Doc")
        XCTAssertEqual(snap.nodes.count, 200)
        #if DEBUG
        let budgetMs = 500.0
        #else
        let budgetMs = 50.0
        #endif
        XCTAssertLessThan(elapsedMs, budgetMs, "Expected ~500 KB HTML distillation < \(budgetMs)ms, took \(String(format: "%.2f", elapsedMs))ms")
    }

    // MARK: - 3. SnapshotDiffer

    func testSnapshotDiffer() {
        let prev = SemanticSnapshot(
            tabId: "tab1",
            url: "https://example.com/search",
            title: "Search",
            tier: .tier1,
            nodes: [
                SemanticNode(ref: "e1", role: "textbox", name: "Query", tag: "input", value: "", selector: "#q"),
                SemanticNode(ref: "e2", role: "button", name: "Go", tag: "button", selector: "#go"),
                SemanticNode(ref: "e3", role: "link", name: "Old Link", tag: "a", href: "https://example.com/old", selector: "#old"),
            ],
            markdown: "# Search\nEnter a query."
        )

        let curr = SemanticSnapshot(
            tabId: "tab1",
            url: "https://example.com/search?q=swift",
            title: "Search Results",
            tier: .tier1,
            nodes: [
                SemanticNode(ref: "e1", role: "textbox", name: "Query", tag: "input", value: "swift", selector: "#q"),
                SemanticNode(ref: "e2", role: "button", name: "Go", tag: "button", selector: "#go"),
                SemanticNode(ref: "e4", role: "link", name: "Swift.org", tag: "a", href: "https://swift.org", selector: "#res1"),
            ],
            markdown: "# Search\nEnter a query.\nResult 1: Swift.org"
        )

        let diff = SnapshotDiffer.diff(previous: prev, current: curr)

        XCTAssertTrue(diff.urlChanged)
        XCTAssertTrue(diff.titleChanged)
        XCTAssertEqual(diff.changed.map(\.ref), ["e1"])
        XCTAssertEqual(diff.changed.first?.value, "swift")
        XCTAssertEqual(diff.added.map(\.ref), ["e4"])
        XCTAssertEqual(diff.removed, ["e3"])
        XCTAssertTrue(diff.markdownChanged)
        XCTAssertEqual(diff.markdownSnippet, "Result 1: Swift.org")

        let compact = diff.compactText()
        XCTAssertTrue(compact.contains("~ URL: https://example.com/search?q=swift"))
        XCTAssertTrue(compact.contains("~ Title: Search Results"))
        XCTAssertTrue(compact.contains("+ [e4] link \"Swift.org\""))
        XCTAssertTrue(compact.contains("~ [e1] textbox \"Query\" val=\"swift\""))
        XCTAssertTrue(compact.contains("- removed: e3"))
        XCTAssertTrue(compact.contains("Result 1: Swift.org"))
    }

    // MARK: - 4. SessionVault (Cookies, Origin Storage, LZFSE Hibernation, FTS5 BM25, Site Recipes)

    func testSessionVaultCookiesStorageFTS5AndRecipes() async throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("slim-tests-\(UUID().uuidString)", isDirectory: true)
        let dbPath = tmpDir.appendingPathComponent("vault.sqlite").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try SessionVault(dbPath: dbPath)

        // 1) HttpOnly & domain-scoped cookies
        let futureExpiry = Date().timeIntervalSince1970 + 3600
        let cookie = CookieRecord(
            name: "sid",
            value: "secret-token-42",
            domain: ".example.com",
            path: "/",
            expires: futureExpiry,
            httpOnly: true,
            secure: true,
            sameSite: "Lax"
        )
        await vault.saveCookies([cookie], profile: "work")

        let loadedCookies = await vault.loadCookies(profile: "work", domain: "api.example.com")
        XCTAssertEqual(loadedCookies.count, 1)
        XCTAssertEqual(loadedCookies[0].name, "sid")
        XCTAssertEqual(loadedCookies[0].value, "secret-token-42")
        XCTAssertTrue(loadedCookies[0].httpOnly)
        XCTAssertTrue(loadedCookies[0].secure)
        XCTAssertEqual(loadedCookies[0].sameSite, "Lax")

        let unrelatedCookies = await vault.loadCookies(profile: "work", domain: "other.org")
        XCTAssertTrue(unrelatedCookies.isEmpty)

        // 2) Origin storage
        let storage = OriginStorage(
            origin: "https://app.example.com",
            localStorage: ["theme": "dark", "jwt": "abc.def.ghi"],
            sessionStorage: ["draft": "hello"]
        )
        await vault.saveOriginStorage(storage, profile: "work")
        let loadedStorage = await vault.loadOriginStorage(profile: "work", origin: "https://app.example.com")
        XCTAssertEqual(loadedStorage?.localStorage["theme"], "dark")
        XCTAssertEqual(loadedStorage?.sessionStorage["draft"], "hello")

        // 3) LZFSE hibernated tab round-trip
        let rawState = Data(String(repeating: "scrollY=420&form=active;", count: 40).utf8)
        let rawMarkdown = String(repeating: "# Hibernated Tab\nFast LZFSE compression keeps RAM near zero.\n", count: 20)
        let hib = HibernatedTabData(
            tabId: "hib-1",
            profile: "work",
            url: "https://docs.example.com/guide",
            title: "Guide",
            tier: .tier2,
            interactionState: rawState,
            markdownSnapshot: rawMarkdown
        )
        await vault.saveHibernatedTab(hib)
        let restored = await vault.loadHibernatedTab(tabId: "hib-1")
        XCTAssertNotNil(restored)
        XCTAssertEqual(restored?.url, "https://docs.example.com/guide")
        XCTAssertEqual(restored?.tier, .tier2)
        XCTAssertEqual(restored?.interactionState, rawState)
        XCTAssertEqual(restored?.markdownSnapshot, rawMarkdown)

        // 4) FTS5 BM25 searchContent (including punctuation-safe queries)
        await vault.indexTabContent(
            tabId: "doc-1",
            url: "https://arxiv.org/abs/1706.03762",
            title: "Attention Is All You Need",
            content: "Transformer architecture replaces recurrence with multi-head self-attention for sequence transduction."
        )
        await vault.indexTabContent(
            tabId: "doc-2",
            url: "https://swift.org/documentation",
            title: "Swift Concurrency",
            content: "Actors isolate mutable state safely across tasks in Swift 6."
        )

        let hits = await vault.searchContent(query: "self-attention: (transformer)!!", tabId: nil, limit: 5)
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits[0].tabId, "doc-1")
        XCTAssertFalse(hits[0].snippet.isEmpty)

        let scopedHits = await vault.searchContent(query: "actors", tabId: "doc-2", limit: 5)
        XCTAssertEqual(scopedHits.count, 1)
        XCTAssertEqual(scopedHits[0].tabId, "doc-2")

        // 5) site_recipes save / glob-match / bump / delete
        let recipe = SiteRecipe(
            id: "arxiv-pdf",
            domainPattern: "arxiv.org/abs/*",
            name: "Download arXiv PDF",
            description: "Fetches the PDF directly from an arXiv abstract page",
            steps: [
                PipelineStep(op: "goto", url: "{{url}}"),
                PipelineStep(op: "download", match: "PDF")
            ]
        )
        await vault.saveRecipe(recipe)

        let matched = await vault.matchRecipes(forURL: "https://arxiv.org/abs/2401.00001")
        XCTAssertEqual(matched.map(\.id), ["arxiv-pdf"])
        let unmatched = await vault.matchRecipes(forURL: "https://arxiv.org/list/cs.AI/recent")
        XCTAssertTrue(unmatched.isEmpty)

        await vault.bumpRecipeSuccess(id: "arxiv-pdf")
        let afterBump = await vault.listRecipes()
        XCTAssertEqual(afterBump.first(where: { $0.id == "arxiv-pdf" })?.successCount, 1)

        await vault.deleteRecipe(id: "arxiv-pdf")
        let afterDelete = await vault.listRecipes()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    // MARK: - 5. FastImageEncoder (HEIC, JPEG, PNG & vImage Rescale)

    func testFastImageEncoderHEICJPEGPNGAndRescale() throws {
        let width = 200
        let height = 100
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
        ) else {
            XCTFail("Failed to create CGContext")
            return
        }

        // Draw deterministic color gradient blocks
        ctx.setFillColor(red: 0.12, green: 0.45, blue: 0.88, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(red: 0.95, green: 0.35, blue: 0.20, alpha: 1.0)
        ctx.fill(CGRect(x: 20, y: 20, width: 80, height: 60))

        let cgImage = try XCTUnwrap(ctx.makeImage())

        // Verify HEIC, JPEG, PNG encoding
        for format in [FastImageFormat.heic, .jpeg, .png] {
            let encoded = try XCTUnwrap(
                FastImageEncoder.encode(cgImage: cgImage, format: format, quality: 0.8),
                "Failed to encode format \(format.rawValue)"
            )
            XCTAssertGreaterThan(encoded.count, 32, "Encoded \(format.rawValue) data unexpectedly small")

            let source = try XCTUnwrap(CGImageSourceCreateWithData(encoded as CFData, nil))
            XCTAssertGreaterThan(CGImageSourceGetCount(source), 0)
        }

        // Verify Accelerate vImage rescale produces exact target width & proportional height
        let scaled = try XCTUnwrap(FastImageEncoder.rescaleVImage(cgImage, targetWidth: 100))
        XCTAssertEqual(scaled.width, 100)
        XCTAssertEqual(scaled.height, 50)
    }

    // MARK: - 6. ViewportSpec & PrewarmEngine Markov Predictor

    func testViewportSpecAndMarkovPredictor() async {
        // ViewportSpec.parse
        let mobile = ViewportSpec.parse("mobile")
        XCTAssertEqual(mobile, ViewportSpec(name: "mobile", width: 390, height: 844))

        let desktop = ViewportSpec.parse("desktop")
        XCTAssertEqual(desktop, ViewportSpec(name: "desktop", width: 1440, height: 900))

        let custom = ViewportSpec.parse("800x600")
        XCTAssertEqual(custom, ViewportSpec(name: "800x600", width: 800, height: 600))

        // PrewarmEngine Markov predictor (isolated in temp directory)
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("slim-prewarm-\(UUID().uuidString)", isDirectory: true)
        let routesPath = tmpDir.appendingPathComponent("routes.json").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let engine = PrewarmEngine(routesPath: routesPath)
        await engine.recordTransition(from: "https://news.ycombinator.com/", to: "https://news.ycombinator.com/item?id=1")
        await engine.recordTransition(from: "https://news.ycombinator.com/", to: "https://news.ycombinator.com/item?id=2")
        await engine.recordTransition(from: "https://news.ycombinator.com/", to: "https://news.ycombinator.com/item?id=2")
        await engine.recordTransition(from: "https://news.ycombinator.com/", to: "https://news.ycombinator.com/newest")

        let predicted = await engine.predictNext(from: "https://news.ycombinator.com/", limit: 2)
        XCTAssertEqual(predicted.count, 2)
        XCTAssertEqual(predicted[0], "https://news.ycombinator.com/item?id=2")
        XCTAssertEqual(predicted[1], "https://news.ycombinator.com/item?id=1")
    }

    // MARK: - 7. Hardened BFC Browser Mode Tests

    func testHardenedURLAllowlist() {
        let cfg = HardenedConfig(enabled: true, bearerToken: "test-secret")

        XCTAssertTrue(cfg.isURLAllowed("http://127.0.0.1:4176/board"))
        XCTAssertTrue(cfg.isURLAllowed("https://127.0.0.1:4176/api/v1"))
        XCTAssertTrue(cfg.isURLAllowed("http://127.0.0.1:4176"))

        XCTAssertFalse(cfg.isURLAllowed("https://example.com"))
        XCTAssertFalse(cfg.isURLAllowed("http://localhost:4176"))
        XCTAssertFalse(cfg.isURLAllowed("http://127.0.0.1:4177"))
        XCTAssertFalse(cfg.isURLAllowed("http://127.0.0.1:4176@evil.com"))
        XCTAssertFalse(cfg.isURLAllowed("http://user:pass@127.0.0.1:4176/board"))
        XCTAssertFalse(cfg.isURLAllowed("file:///etc/passwd"))
        XCTAssertFalse(cfg.isURLAllowed("javascript:alert(1)"))

        // Non-hardened mode allows any URL
        XCTAssertTrue(HardenedConfig.disabled.isURLAllowed("https://example.com"))
        XCTAssertTrue(HardenedConfig.disabled.isURLAllowed("file:///etc/passwd"))

        // Constant-time bearer token check
        XCTAssertTrue(cfg.matchesBearerToken("Bearer test-secret"))
        XCTAssertFalse(cfg.matchesBearerToken("Bearer wrong-secret"))
        XCTAssertFalse(cfg.matchesBearerToken("test-secret"))
        XCTAssertFalse(cfg.matchesBearerToken(nil))
    }

    func testHardenedLightpandaDisabled() async throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("slim-lp-\(UUID().uuidString)", isDirectory: true)
        let dbPath = tmpDir.appendingPathComponent("vault.sqlite").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try SessionVault(dbPath: dbPath)
        let cfg = HardenedConfig(enabled: true, bearerToken: "test-token")
        // Pass an existing executable path to confirm hardened mode disables Lightpanda unconditionally
        let lp = LightpandaEngine(vault: vault, binaryPath: "/bin/sh", hardened: cfg)

        XCTAssertFalse(lp.isAvailable(), "Lightpanda must report unavailable in hardened mode")

        do {
            try await lp.ensureRunning()
            XCTFail("Expected ensureRunning() to throw in hardened mode")
        } catch let err as SlimError {
            if case .engineUnavailable(let msg) = err {
                XCTAssertTrue(msg.contains("--bfc-hardened"))
            } else {
                XCTFail("Expected SlimError.engineUnavailable, got \(err)")
            }
        }
    }

    func testHardenedControlServerAuthSocketPermissionsAndNoTCP() async throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("slim-cs-\(UUID().uuidString)", isDirectory: true)
        let dbPath = tmpDir.appendingPathComponent("vault.sqlite").path
        let sockPath = "/tmp/slim-h-\(UUID().uuidString.prefix(8)).sock"
        defer {
            unlink(sockPath)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        let token = "bfc-unit-test-token-0123456789abcdef"
        let cfg = HardenedConfig(enabled: true, bearerToken: token)
        let coord = try await BrowserCoordinator.create(dbPath: dbPath, hardened: cfg)

        // Pick an unused TCP port to verify hardened mode does NOT listen on TCP
        let unusedPort = try Self.pickUnusedLocalTCPPort()
        let server = ControlServer(coordinator: coord, socketPath: sockPath, httpPort: unusedPort, hardened: cfg)
        try server.start()
        defer { server.stop() }

        // 1. Verify Unix socket permissions are 0660
        var st = stat()
        XCTAssertEqual(stat(sockPath, &st), 0, "Expected Unix socket to exist at \(sockPath)")
        XCTAssertEqual(st.st_mode & 0o777, mode_t(0o660), "Expected Unix socket mode 0660")

        // 2. Verify TCP port is NOT listening
        XCTAssertFalse(Self.canConnectLocalTCP(port: unusedPort), "Hardened ControlServer must NOT listen on TCP")

        // 3. Unauthenticated request -> 401 Unauthorized
        let unauth = try Self.sendUnixHTTP(
            socketPath: sockPath,
            rawRequest: "GET /v1/health HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n"
        )
        XCTAssertEqual(unauth.status, 401)

        // 4. Wrong bearer token -> 401 Unauthorized
        let badAuth = try Self.sendUnixHTTP(
            socketPath: sockPath,
            rawRequest: "GET /v1/health HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer wrong-token\r\nConnection: close\r\n\r\n"
        )
        XCTAssertEqual(badAuth.status, 401)

        // 5. Valid bearer token over Unix socket (same-UID LOCAL_PEERCRED) -> 200 OK
        let validAuth = try Self.sendUnixHTTP(
            socketPath: sockPath,
            rawRequest: "GET /v1/health HTTP/1.1\r\nHost: localhost\r\nAuthorization: Bearer \(token)\r\nConnection: close\r\n\r\n"
        )
        XCTAssertEqual(validAuth.status, 200)
        XCTAssertTrue(validAuth.body.contains("\"ok\":true"), "Expected health payload ok:true, got: \(validAuth.body)")

        await coord.shutdown()
    }

    func testHardenedTier0BlocksDisallowedURLAndRedirect() async throws {
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("slim-t0-\(UUID().uuidString)", isDirectory: true)
        let dbPath = tmpDir.appendingPathComponent("vault.sqlite").path
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let vault = try SessionVault(dbPath: dbPath)

        // Start a tiny local HTTP server on 127.0.0.1:<ephemeralPort>
        let server = try LocalTestHTTPServer()
        defer { server.stop() }

        let port = Int(server.port)
        let cfg = HardenedConfig(
            enabled: true,
            bearerToken: "test-token",
            allowedHost: "127.0.0.1",
            allowedPort: port
        )
        let tier0 = Tier0Engine(vault: vault, hardened: cfg)

        // 1. Disallowed external URL must be rejected immediately
        do {
            _ = try await tier0.open(tabId: "t-ext", url: "https://example.com", profile: "default")
            XCTFail("Expected disallowed URL https://example.com to throw")
        } catch let err as SlimError {
            if case .invalidURL(let msg) = err {
                XCTAssertTrue(msg.contains("--bfc-hardened"))
            } else {
                XCTFail("Expected SlimError.invalidURL, got \(err)")
            }
        }

        // 2. Disallowed port on 127.0.0.1 must be rejected
        do {
            _ = try await tier0.open(tabId: "t-port", url: "http://127.0.0.1:\(port + 1)/ok", profile: "default")
            XCTFail("Expected disallowed port to throw")
        } catch let err as SlimError {
            if case .invalidURL = err {
                // expected
            } else {
                XCTFail("Expected SlimError.invalidURL, got \(err)")
            }
        }

        // 3. Allowed URL returns 200 OK
        let okSnap = try await tier0.open(tabId: "t-ok", url: "http://127.0.0.1:\(port)/ok", profile: "default")
        XCTAssertEqual(okSnap.title, "BFC OK")

        // 4. HTTP 302 redirect to disallowed target must be blocked (not followed)
        do {
            _ = try await tier0.open(tabId: "t-redir", url: "http://127.0.0.1:\(port)/redir", profile: "default")
            XCTFail("Expected 302 redirect to disallowed target to throw")
        } catch let err as SlimError {
            if case .invalidURL(let msg) = err {
                XCTAssertTrue(msg.contains("--bfc-hardened"))
            } else {
                XCTFail("Expected SlimError.invalidURL on blocked redirect, got \(err)")
            }
        }

        // 5. HTTP 302 redirect to allowed target succeeds
        let redirOK = try await tier0.open(tabId: "t-redir-ok", url: "http://127.0.0.1:\(port)/redir-allowed", profile: "default")
        XCTAssertEqual(redirOK.title, "BFC OK")
    }

    // MARK: - Test Socket Helpers

    private static func pickUnusedLocalTCPPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SlimError.protocolError("socket() failed") }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else { throw SlimError.protocolError("bind() failed") }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        guard nameRes == 0 else { throw SlimError.protocolError("getsockname() failed") }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    private static func canConnectLocalTCP(port: UInt16) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return res == 0
    }

    private static func sendUnixHTTP(socketPath: String, rawRequest: String) throws -> (status: Int, body: String) {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SlimError.protocolError("AF_UNIX socket failed") }
        defer { Darwin.close(fd) }

        var tv = timeval(tv_sec: 5, tv_usec: 0)
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for (i, b) in pathBytes.enumerated() {
                rawBuf[i] = b
            }
            rawBuf[pathBytes.count] = 0
        }

        let connRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connRes == 0 else {
            throw SlimError.protocolError("AF_UNIX connect failed (errno=\(errno))")
        }

        let reqBytes = Array(rawRequest.utf8)
        reqBytes.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < reqBytes.count {
                let n = Darwin.send(fd, base.advanced(by: sent), reqBytes.count - sent, 0)
                if n <= 0 { break }
                sent += n
            }
        }

        var respData = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n > 0 {
                respData.append(buf, count: n)
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                break
            }
        }

        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A])
        guard let range = respData.range(of: delimiter) else {
            throw SlimError.protocolError("Malformed HTTP response")
        }
        let headerStr = String(data: respData[..<range.lowerBound], encoding: .utf8) ?? ""
        let firstLine = headerStr.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let status = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        let body = String(data: respData[range.upperBound...], encoding: .utf8) ?? ""
        return (status, body)
    }
}

// MARK: - Minimal Local POSIX HTTP Test Server for Redirect Verification

private final class LocalTestHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let queue = DispatchQueue(label: "com.slim.test.httpserver", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SlimError.protocolError("test server socket() failed") }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        _ = "127.0.0.1".withCString { inet_pton(AF_INET, $0, &addr.sin_addr) }

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            Darwin.close(fd)
            throw SlimError.protocolError("test server bind() failed")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &len)
            }
        }
        let boundPort = UInt16(bigEndian: boundAddr.sin_port)

        guard Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw SlimError.protocolError("test server listen() failed")
        }

        self.listenFD = fd
        self.port = boundPort

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        lock.lock()
        let alreadyStopped = stopped
        stopped = true
        lock.unlock()
        if !alreadyStopped {
            Darwin.shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }
    }

    private func acceptLoop() {
        while true {
            var peer = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &peer) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &len)
                }
            }
            if clientFD < 0 {
                lock.lock()
                let isStopped = stopped
                lock.unlock()
                if isStopped || errno == EBADF || errno == EINVAL { break }
                continue
            }

            var buf = [UInt8](repeating: 0, count: 4096)
            let n = Darwin.recv(clientFD, &buf, buf.count, 0)
            let reqStr = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""
            let firstLine = reqStr.components(separatedBy: "\r\n").first ?? ""
            let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

            let response: String
            if path == "/redir" {
                response = "HTTP/1.1 302 Found\r\nLocation: https://example.com/blocked\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else if path == "/redir-allowed" {
                response = "HTTP/1.1 302 Found\r\nLocation: http://127.0.0.1:\(port)/ok\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            } else {
                let html = "<!DOCTYPE html><html><head><title>BFC OK</title></head><body><main><h1>Allowed</h1></main></body></html>"
                response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
            }

            let bytes = Array(response.utf8)
            bytes.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { return }
                var sent = 0
                while sent < bytes.count {
                    let w = Darwin.send(clientFD, base.advanced(by: sent), bytes.count - sent, 0)
                    if w <= 0 { break }
                    sent += w
                }
            }
            Darwin.close(clientFD)
        }
    }
}

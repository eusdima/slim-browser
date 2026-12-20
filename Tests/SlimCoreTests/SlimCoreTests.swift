import CoreGraphics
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
}

import Foundation
import simd

public enum HTMLDistiller {
    public static func distill(
        html: String,
        baseURL: URL,
        tabId: String,
        loadTimeMs: Double
    ) -> SemanticSnapshot {
        var copy = html
        let scanResult: ScanResult = copy.withUTF8 { buf in
            scanHTML(buf, baseURL: baseURL, nodeLimit: 200)
        }

        let needsJS = detectNeedsJS(
            hasEmptySPARoot: scanResult.hasEmptySPARoot,
            markdown: scanResult.markdown,
            scriptCount: scanResult.scriptCount,
            noscriptBlocks: scanResult.noscriptBlocks,
            nodeCount: scanResult.nodes.count,
            hasHashRouteLink: scanResult.hasHashRouteLink
        )

        return SemanticSnapshot(
            tabId: tabId,
            url: baseURL.absoluteString,
            title: scanResult.title,
            tier: .tier0,
            nodes: scanResult.nodes,
            markdown: scanResult.markdown,
            rawHTMLLength: scanResult.rawLen,
            needsJS: needsJS,
            loadTimeMs: loadTimeMs,
            metadata: scanResult.metadata.isEmpty ? nil : scanResult.metadata
        )
    }

    // MARK: - Single-Pass UTF-8 HTML Scanner

    private static let maxMetadataEntries = 20
    private static let maxMetadataValueLen = 200
    private static let maxJSONLDBytes = 65_536

    private enum TagKind: UInt8 {
        case other
        case a, button, input, textarea, select, option
        case script, style, noscript, svg, template
        case title, head, body, meta
        case h1, h2, h3, h4, h5, h6
        case pre, code, li, blockquote, br
        case p, div, section, article, header, footer, main, nav, aside, tr, ul, ol, dl, dt, dd, table, form

        @inline(__always)
        var headingLevel: Int {
            switch self {
            case .h1: return 1
            case .h2: return 2
            case .h3: return 3
            case .h4: return 4
            case .h5: return 5
            case .h6: return 6
            default: return 0
            }
        }
    }

    private struct OpenInteractive {
        let kind: TagKind
        let attrStart: Int
        let attrEnd: Int
        let innerStart: Int
        let inMain: Bool
    }

    private struct ScanResult {
        let rawLen: Int
        let title: String
        let nodes: [SemanticNode]
        let markdown: String
        let scriptCount: Int
        let noscriptBlocks: [String]
        let hasEmptySPARoot: Bool
        let hasHashRouteLink: Bool
        let metadata: [String: String]
    }

    private static func scanHTML(
        _ bytes: UnsafeBufferPointer<UInt8>,
        baseURL: URL,
        nodeLimit: Int
    ) -> ScanResult {
        let n = bytes.count
        var i = 0

        var scriptCount = 0
        var noscriptBlocks: [String] = []
        var hasEmptySPARoot = false
        var hasHashRouteLink = false
        var title = ""
        var metadata: [String: String] = [:]

        var mainNodes: [SemanticNode] = []
        mainNodes.reserveCapacity(min(nodeLimit, 64))
        var otherNodes: [SemanticNode] = []
        otherNodes.reserveCapacity(min(nodeLimit, 64))
        var openInteractives: [OpenInteractive] = []
        openInteractives.reserveCapacity(8)

        let mdCap = min(max(n / 3, 256), 262_144)
        var bodyMd = MarkdownBuilder(capacity: mdCap)
        var mainMd = MarkdownBuilder(capacity: min(mdCap, 65_536))
        var inHead = false
        var sawBody = false
        var pastBody = false
        var insidePre = false
        var mainDepth = 0
        var chromeDepth = 0

        @inline(__always)
        var shouldEmitMarkdown: Bool {
            !inHead && !pastBody
        }

        @inline(__always)
        var inMainContent: Bool {
            mainDepth > 0 && chromeDepth == 0
        }

        while i < n {
            // Fast bulk scan for next '<' or '&' or whitespace
            let b = bytes[i]
            if b != 0x3C { // not '<'
                if shouldEmitMarkdown {
                    let startIdx = i
                    i = bodyMd.appendTextRun(from: bytes, start: startIdx, preservePre: insidePre)
                    if inMainContent {
                        _ = mainMd.appendTextRun(from: bytes, start: startIdx, preservePre: insidePre)
                    }
                } else {
                    // Skip rapidly to next '<' using 16-byte NEON SIMD chunks
                    i += 1
                    if let base = bytes.baseAddress {
                        let rawBase = UnsafeRawPointer(base)
                        let ltVec = SIMD16<UInt8>(repeating: 0x3C)
                        while i + 16 <= n {
                            let chunk = rawBase.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                            if any(chunk .== ltVec) {
                                break
                            }
                            i += 16
                        }
                    }
                    while i < n && bytes[i] != 0x3C {
                        i += 1
                    }
                }
                continue
            }

            // b == '<'
            if i + 1 >= n {
                if shouldEmitMarkdown {
                    bodyMd.appendLiteralByte(0x3C)
                    if inMainContent { mainMd.appendLiteralByte(0x3C) }
                }
                break
            }

            let next = bytes[i + 1]

            // Comment <!-- ... --> or <!DOCTYPE ...> or <![CDATA[...]]>
            if next == 0x21 { // '!'
                if i + 3 < n && bytes[i + 2] == 0x2D && bytes[i + 3] == 0x2D {
                    // HTML comment: advance past "-->"
                    i = findCommentEnd(in: bytes, from: i + 4)
                } else {
                    i = findTagEndSimple(in: bytes, from: i + 2)
                }
                continue
            }

            // Processing instruction <? ... ?>
            if next == 0x3F { // '?'
                i = findTagEndSimple(in: bytes, from: i + 2)
                continue
            }

            // Closing tag </name ...>
            if next == 0x2F { // '/'
                let nameStart = i + 2
                if nameStart >= n || !isASCIIAlpha(bytes[nameStart]) {
                    if shouldEmitMarkdown {
                        bodyMd.appendLiteralByte(0x3C)
                        if inMainContent { mainMd.appendLiteralByte(0x3C) }
                    }
                    i += 1
                    continue
                }
                var nameEnd = nameStart + 1
                while nameEnd < n && isTagNameChar(bytes[nameEnd]) {
                    nameEnd += 1
                }
                let kind = classifyTag(bytes, start: nameStart, end: nameEnd)
                let tagStart = i
                let tagEnd = findTagEndSimple(in: bytes, from: nameEnd)
                i = tagEnd

                // Close any matching open interactive element
                if !openInteractives.isEmpty && (kind == .a || kind == .button || kind == .textarea || kind == .select) {
                    if let matchIdx = openInteractives.lastIndex(where: { $0.kind == kind }) {
                        let open = openInteractives[matchIdx]
                        openInteractives.removeSubrange(matchIdx..<openInteractives.count)
                        let underCap = open.inMain ? (mainNodes.count < nodeLimit) : (otherNodes.count < nodeLimit)
                        if underCap {
                            if let node = buildInteractiveNode(
                                kind: open.kind,
                                bytes: bytes,
                                attrStart: open.attrStart,
                                attrEnd: open.attrEnd,
                                innerStart: open.innerStart,
                                innerEnd: tagStart,
                                baseURL: baseURL,
                                refIndex: 0
                            ) {
                                if !hasHashRouteLink, let href = node.href, href.contains("#/") {
                                    hasHashRouteLink = true
                                }
                                if open.inMain {
                                    mainNodes.append(node)
                                } else {
                                    otherNodes.append(node)
                                }
                            }
                        }
                    }
                }

                switch kind {
                case .head:
                    inHead = false
                case .body:
                    pastBody = true
                case .main, .article:
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(2)
                        if inMainContent { mainMd.emitNewlines(2) }
                    }
                    if mainDepth > 0 { mainDepth -= 1 }
                case .nav, .header, .footer, .aside:
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(2)
                    }
                    if chromeDepth > 0 { chromeDepth -= 1 }
                case .h1, .h2, .h3, .h4, .h5, .h6:
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(2)
                        if inMainContent { mainMd.emitNewlines(2) }
                    }
                case .pre:
                    insidePre = false
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(1)
                        bodyMd.emitLiteralASCII("```")
                        bodyMd.emitNewlines(2)
                        if inMainContent {
                            mainMd.emitNewlines(1)
                            mainMd.emitLiteralASCII("```")
                            mainMd.emitNewlines(2)
                        }
                    }
                case .code:
                    if shouldEmitMarkdown {
                        bodyMd.appendLiteralByte(0x60) // '`'
                        if inMainContent { mainMd.appendLiteralByte(0x60) }
                    }
                case .li, .blockquote:
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(1)
                        if inMainContent { mainMd.emitNewlines(1) }
                    }
                case .p, .div, .section, .tr, .ul, .ol, .dl, .dt, .dd, .table, .form:
                    if shouldEmitMarkdown {
                        bodyMd.emitNewlines(2)
                        if inMainContent { mainMd.emitNewlines(2) }
                    }
                default:
                    break
                }
                continue
            }

            // Opening tag <name ...>
            if !isASCIIAlpha(next) {
                if shouldEmitMarkdown {
                    bodyMd.appendLiteralByte(0x3C)
                    if inMainContent { mainMd.appendLiteralByte(0x3C) }
                }
                i += 1
                continue
            }

            let nameStart = i + 1
            var nameEnd = nameStart + 1
            while nameEnd < n && isTagNameChar(bytes[nameEnd]) {
                nameEnd += 1
            }

            // Validate tag boundary (next char must be whitespace, '>', '/', or EOF)
            if nameEnd < n {
                let boundary = bytes[nameEnd]
                if boundary != 0x3E && boundary != 0x2F && !isASCIIWhitespace(boundary) {
                    if shouldEmitMarkdown {
                        bodyMd.appendLiteralByte(0x3C)
                        if inMainContent { mainMd.appendLiteralByte(0x3C) }
                    }
                    i += 1
                    continue
                }
            }

            let kind = classifyTag(bytes, start: nameStart, end: nameEnd)
            let (tagEnd, attrEnd, isSelfClosing) = findOpenTagEnd(in: bytes, from: nameEnd)
            let attrStart = nameEnd
            i = tagEnd

            switch kind {
            case .meta:
                if attrEnd > attrStart && metadata.count < maxMetadataEntries {
                    extractMetaTag(bytes: bytes, attrStart: attrStart, attrEnd: attrEnd, into: &metadata)
                }

            case .script:
                scriptCount += 1
                if !isSelfClosing {
                    if attrEnd > attrStart && metadata.count < maxMetadataEntries &&
                       containsWordIgnoreCase(bytes, start: attrStart, end: attrEnd, word: "ld+json")
                    {
                        let attrs = parseAttributes(bytes, start: attrStart, end: attrEnd)
                        if let scriptType = attrs["type"]?.lowercased(), scriptType.contains("ld+json") {
                            if let (cStart, cEnd) = findClosingTagStart(in: bytes, from: tagEnd, tag: "script") {
                                extractJSONLD(from: bytes, start: tagEnd, end: cStart, into: &metadata)
                                i = cEnd
                            } else {
                                i = n
                            }
                        } else {
                            i = skipRawContainer(in: bytes, from: tagEnd, tag: "script")
                        }
                    } else {
                        i = skipRawContainer(in: bytes, from: tagEnd, tag: "script")
                    }
                }

            case .style:
                if !isSelfClosing {
                    i = skipRawContainer(in: bytes, from: tagEnd, tag: "style")
                }

            case .noscript:
                if !isSelfClosing {
                    let closeStart = findClosingTagStart(in: bytes, from: tagEnd, tag: "noscript")
                    if let (cStart, cEnd) = closeStart {
                        let inner = stripTagsAndDecodeNormalized(bytes, start: tagEnd, end: cStart)
                        if !inner.isEmpty {
                            noscriptBlocks.append(inner)
                        }
                        i = cEnd
                    } else {
                        i = n
                    }
                }

            case .svg:
                if !isSelfClosing {
                    i = skipNestedContainer(in: bytes, from: tagEnd, tag: "svg")
                }

            case .template:
                if !isSelfClosing {
                    i = skipNestedContainer(in: bytes, from: tagEnd, tag: "template")
                }

            case .title:
                if !isSelfClosing {
                    if let (cStart, cEnd) = findClosingTagStart(in: bytes, from: tagEnd, tag: "title") {
                        if title.isEmpty {
                            title = stripTagsAndDecodeNormalized(bytes, start: tagEnd, end: cStart)
                        }
                        i = cEnd
                    } else {
                        i = n
                    }
                }

            case .head:
                if !isSelfClosing { inHead = true }

            case .body:
                inHead = false
                if !sawBody {
                    sawBody = true
                    bodyMd.reset()
                    mainMd.reset()
                    mainDepth = 0
                    chromeDepth = 0
                }

            case .main, .article:
                if !isSelfClosing { mainDepth += 1 }
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    if inMainContent { mainMd.emitNewlines(1) }
                }

            case .nav, .header, .footer, .aside:
                if !isSelfClosing { chromeDepth += 1 }
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                }

            case .input:
                let inMain = inMainContent
                let underCap = inMain ? (mainNodes.count < nodeLimit) : (otherNodes.count < nodeLimit)
                if underCap {
                    if let node = buildInteractiveNode(
                        kind: .input,
                        bytes: bytes,
                        attrStart: attrStart,
                        attrEnd: attrEnd,
                        innerStart: tagEnd,
                        innerEnd: tagEnd,
                        baseURL: baseURL,
                        refIndex: 0
                    ) {
                        if inMain {
                            mainNodes.append(node)
                        } else {
                            otherNodes.append(node)
                        }
                    }
                }

            case .a, .button, .textarea, .select:
                let inMain = inMainContent
                let underCap = inMain ? (mainNodes.count < nodeLimit) : (otherNodes.count < nodeLimit)
                if !isSelfClosing && underCap {
                    openInteractives.append(
                        OpenInteractive(kind: kind, attrStart: attrStart, attrEnd: attrEnd, innerStart: tagEnd, inMain: inMain)
                    )
                }

            case .div:
                if !hasEmptySPARoot && !isSelfClosing && attrEnd > attrStart {
                    if isSPARootDiv(bytes: bytes, attrStart: attrStart, attrEnd: attrEnd, afterTag: tagEnd) {
                        hasEmptySPARoot = true
                    }
                }
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    if inMainContent { mainMd.emitNewlines(1) }
                }

            case .h1, .h2, .h3, .h4, .h5, .h6:
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(2)
                    bodyMd.emitHashes(kind.headingLevel)
                    bodyMd.setPendingSpace()
                    if inMainContent {
                        mainMd.emitNewlines(2)
                        mainMd.emitHashes(kind.headingLevel)
                        mainMd.setPendingSpace()
                    }
                }

            case .pre:
                insidePre = !isSelfClosing
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(2)
                    bodyMd.emitLiteralASCII("```")
                    bodyMd.emitNewlines(1)
                    if inMainContent {
                        mainMd.emitNewlines(2)
                        mainMd.emitLiteralASCII("```")
                        mainMd.emitNewlines(1)
                    }
                }

            case .code:
                if shouldEmitMarkdown {
                    bodyMd.appendLiteralByte(0x60) // '`'
                    if inMainContent { mainMd.appendLiteralByte(0x60) }
                }

            case .li:
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    bodyMd.appendLiteralByte(0x2D) // '-'
                    bodyMd.setPendingSpace()
                    if inMainContent {
                        mainMd.emitNewlines(1)
                        mainMd.appendLiteralByte(0x2D) // '-'
                        mainMd.setPendingSpace()
                    }
                }

            case .blockquote:
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    bodyMd.appendLiteralByte(0x3E) // '>'
                    bodyMd.setPendingSpace()
                    if inMainContent {
                        mainMd.emitNewlines(1)
                        mainMd.appendLiteralByte(0x3E) // '>'
                        mainMd.setPendingSpace()
                    }
                }

            case .br:
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    if inMainContent { mainMd.emitNewlines(1) }
                }

            case .p, .section, .tr:
                if shouldEmitMarkdown {
                    bodyMd.emitNewlines(1)
                    if inMainContent { mainMd.emitNewlines(1) }
                }

            default:
                break
            }
        }

        // Prioritize mainNodes before otherNodes and assign sequential refs e1..eN up to nodeLimit
        let remaining = max(0, nodeLimit - mainNodes.count)
        let prioritized = mainNodes + otherNodes.prefix(remaining)
        var finalNodes: [SemanticNode] = []
        finalNodes.reserveCapacity(prioritized.count)
        for (idx, node) in prioritized.enumerated() {
            finalNodes.append(SemanticNode(
                ref: "e\(idx + 1)",
                role: node.role,
                name: node.name,
                tag: node.tag,
                value: node.value,
                href: node.href,
                placeholder: node.placeholder,
                inputType: node.inputType,
                checked: node.checked,
                disabled: node.disabled,
                selector: node.selector
            ))
        }

        let mainText = mainMd.finish()
        let finalMarkdown = mainText.count >= 120 ? mainText : bodyMd.finish()

        return ScanResult(
            rawLen: n,
            title: title,
            nodes: finalNodes,
            markdown: finalMarkdown,
            scriptCount: scriptCount,
            noscriptBlocks: noscriptBlocks,
            hasEmptySPARoot: hasEmptySPARoot,
            hasHashRouteLink: hasHashRouteLink,
            metadata: metadata
        )
    }

    // MARK: - Structured Metadata Extraction (<meta> & JSON-LD)

    private static let allowedMetaKeys: Set<String> = [
        "og:title", "og:description", "og:type", "og:site_name",
        "description", "author", "isbn", "doi",
    ]

    private static func insertMetadata(
        _ metadata: inout [String: String],
        key: String,
        value: String
    ) {
        guard metadata[key] == nil, metadata.count < maxMetadataEntries else { return }
        let cleaned = normalizeMetadataValue(value)
        guard !cleaned.isEmpty else { return }
        metadata[key] = cleaned.count > maxMetadataValueLen
            ? String(cleaned.prefix(maxMetadataValueLen))
            : cleaned
    }

    private static func normalizeMetadataValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        // Collapse internal newlines/tabs/multi-spaces into single spaces
        var out = ""
        out.reserveCapacity(min(trimmed.count, maxMetadataValueLen + 1))
        var pendingSpace = false
        for ch in trimmed {
            if ch.isWhitespace || ch.isNewline {
                if !out.isEmpty { pendingSpace = true }
            } else {
                if pendingSpace {
                    out.append(" ")
                    pendingSpace = false
                }
                out.append(ch)
                if out.count >= maxMetadataValueLen {
                    break
                }
            }
        }
        return out
    }

    private static func extractMetaTag(
        bytes: UnsafeBufferPointer<UInt8>,
        attrStart: Int,
        attrEnd: Int,
        into metadata: inout [String: String]
    ) {
        let attrs = parseAttributes(bytes, start: attrStart, end: attrEnd)
        guard let rawKey = attrs["property"] ?? attrs["name"],
              let rawContent = attrs["content"],
              !rawContent.isEmpty
        else { return }
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard allowedMetaKeys.contains(key) || key.hasPrefix("citation_") else { return }
        let decoded = decodeEntities(rawContent)
        insertMetadata(&metadata, key: key, value: decoded)
    }

    private static func extractJSONLD(
        from bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        into metadata: inout [String: String]
    ) {
        let len = end - start
        guard len > 0, len <= maxJSONLDBytes, let base = bytes.baseAddress else { return }
        let data = Data(bytes: base + start, count: len)
        guard let json = try? JSONSerialization.jsonObject(with: data, options: []) else { return }
        if let dict = json as? [String: Any] {
            extractJSONLDObject(dict, into: &metadata)
            if let graph = dict["@graph"] as? [[String: Any]] {
                for item in graph {
                    if metadata.count >= maxMetadataEntries { break }
                    extractJSONLDObject(item, into: &metadata)
                }
            }
        } else if let array = json as? [[String: Any]] {
            for item in array {
                if metadata.count >= maxMetadataEntries { break }
                extractJSONLDObject(item, into: &metadata)
            }
        }
    }

    private static func extractJSONLDObject(
        _ dict: [String: Any],
        into metadata: inout [String: String]
    ) {
        if let typeStr = extractJSONStringOrList(dict["@type"]) {
            insertMetadata(&metadata, key: "ld:type", value: typeStr)
        }
        if let name = dict["name"] as? String {
            insertMetadata(&metadata, key: "ld:name", value: name)
        }
        if let headline = dict["headline"] as? String {
            insertMetadata(&metadata, key: "ld:headline", value: headline)
        }
        if let author = extractJSONLDAuthor(dict["author"]) {
            insertMetadata(&metadata, key: "ld:author", value: author)
        }
        if let datePublished = dict["datePublished"] as? String {
            insertMetadata(&metadata, key: "datePublished", value: datePublished)
        }
        if let isbn = extractJSONStringOrList(dict["isbn"]) {
            insertMetadata(&metadata, key: "isbn", value: isbn)
        }
        if let doi = extractJSONStringOrList(dict["doi"]) {
            insertMetadata(&metadata, key: "doi", value: doi)
        }
        if let identifier = extractJSONLDIdentifier(dict["identifier"]) {
            insertMetadata(&metadata, key: "identifier", value: identifier)
        }
        if let description = dict["description"] as? String {
            insertMetadata(&metadata, key: "description", value: description)
        }
        if let price = extractJSONLDPrice(dict["offers"]) {
            insertMetadata(&metadata, key: "price", value: price)
        }
    }

    private static func extractJSONStringOrList(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let arr = value as? [String] {
            let nonEmpty = arr.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            return nonEmpty.isEmpty ? nil : nonEmpty.prefix(3).joined(separator: ", ")
        }
        return nil
    }

    private static func extractJSONLDAuthor(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let dict = value as? [String: Any], let name = dict["name"] as? String {
            return name
        }
        if let arr = value as? [Any] {
            var names: [String] = []
            for item in arr {
                if let s = item as? String, !s.isEmpty {
                    names.append(s)
                } else if let d = item as? [String: Any], let n = d["name"] as? String, !n.isEmpty {
                    names.append(n)
                }
                if names.count >= 3 { break }
            }
            return names.isEmpty ? nil : names.joined(separator: ", ")
        }
        return nil
    }

    private static func extractJSONLDIdentifier(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let dict = value as? [String: Any] {
            if let v = dict["value"] as? String { return v }
            if let v = dict["value"] as? NSNumber { return v.stringValue }
        }
        if let arr = value as? [Any] {
            for item in arr {
                if let found = extractJSONLDIdentifier(item), !found.isEmpty {
                    return found
                }
            }
        }
        return nil
    }

    private static func extractJSONLDPrice(_ offers: Any?) -> String? {
        func priceFromDict(_ dict: [String: Any]) -> String? {
            let rawPrice: String?
            if let p = dict["price"] as? String, !p.isEmpty {
                rawPrice = p
            } else if let n = dict["price"] as? NSNumber {
                rawPrice = n.stringValue
            } else if let p = dict["lowPrice"] as? String, !p.isEmpty {
                rawPrice = p
            } else if let n = dict["lowPrice"] as? NSNumber {
                rawPrice = n.stringValue
            } else {
                rawPrice = nil
            }
            guard let price = rawPrice else { return nil }
            if let currency = dict["priceCurrency"] as? String, !currency.isEmpty {
                return "\(currency) \(price)"
            }
            return price
        }

        if let dict = offers as? [String: Any] {
            return priceFromDict(dict)
        }
        if let arr = offers as? [[String: Any]] {
            for item in arr {
                if let p = priceFromDict(item) { return p }
            }
        }
        return nil
    }

    // MARK: - Streaming Markdown Builder (Zero Intermediate Strings)

    private struct MarkdownBuilder {
        private var out: [UInt8]
        private var pendingNewlines: Int = 0
        private var pendingSpace: Bool = false
        private var lineStart: Bool = true

        init(capacity: Int) {
            self.out = []
            self.out.reserveCapacity(capacity)
        }

        mutating func reset() {
            out.removeAll(keepingCapacity: true)
            pendingNewlines = 0
            pendingSpace = false
            lineStart = true
        }

        @inline(__always)
        mutating func emitNewlines(_ count: Int) {
            if count > pendingNewlines {
                pendingNewlines = min(count, 2)
            }
            pendingSpace = false
            lineStart = true
        }

        @inline(__always)
        mutating func setPendingSpace() {
            if !lineStart {
                pendingSpace = true
            }
        }

        @inline(__always)
        private mutating func flushPendingBeforeContent() {
            if pendingNewlines > 0 && !out.isEmpty {
                out.append(0x0A)
                if pendingNewlines >= 2 {
                    out.append(0x0A)
                }
                pendingNewlines = 0
                pendingSpace = false
                lineStart = true
            } else {
                pendingNewlines = 0
                if pendingSpace && !lineStart {
                    out.append(0x20)
                }
                pendingSpace = false
            }
        }

        @inline(__always)
        mutating func appendLiteralByte(_ b: UInt8) {
            flushPendingBeforeContent()
            out.append(b)
            lineStart = false
        }

        @inline(__always)
        mutating func emitHashes(_ count: Int) {
            flushPendingBeforeContent()
            for _ in 0..<count {
                out.append(0x23) // '#'
            }
            lineStart = false
        }

        @inline(__always)
        mutating func emitLiteralASCII(_ s: StaticString) {
            flushPendingBeforeContent()
            s.withUTF8Buffer { buf in
                out.append(contentsOf: buf)
            }
            lineStart = false
        }

        mutating func appendTextRun(
            from bytes: UnsafeBufferPointer<UInt8>,
            start: Int,
            preservePre: Bool
        ) -> Int {
            let n = bytes.count
            var i = start

            while i < n {
                let b = bytes[i]
                if b == 0x3C { // '<'
                    break
                }

                // Newlines
                if b == 0x0A { // '\n'
                    pendingNewlines = min(pendingNewlines + 1, 2)
                    pendingSpace = false
                    lineStart = true
                    i += 1
                    continue
                }
                if b == 0x0D { // '\r'
                    if i + 1 < n && bytes[i + 1] == 0x0A {
                        i += 2
                    } else {
                        i += 1
                    }
                    pendingNewlines = min(pendingNewlines + 1, 2)
                    pendingSpace = false
                    lineStart = true
                    continue
                }

                // Horizontal whitespace
                if b == 0x20 || b == 0x09 { // ' ' or '\t'
                    if !lineStart {
                        pendingSpace = true
                    }
                    i += 1
                    continue
                }

                // UTF-8 NBSP (0xC2 0xA0)
                if b == 0xC2 && i + 1 < n && bytes[i + 1] == 0xA0 {
                    if !lineStart {
                        pendingSpace = true
                    }
                    i += 2
                    continue
                }

                // HTML Entity '&'
                if b == 0x26 { // '&'
                    var decoded: [UInt8] = []
                    if let nextIdx = HTMLDistiller.decodeEntityAt(i, in: bytes, into: &decoded) {
                        if decoded.count == 1 && decoded[0] == 0x20 {
                            // &nbsp; -> collapsed space
                            if !lineStart {
                                pendingSpace = true
                            }
                        } else if !decoded.isEmpty {
                            flushPendingBeforeContent()
                            out.append(contentsOf: decoded)
                            lineStart = false
                        }
                        i = nextIdx
                        continue
                    }
                    // Not a valid entity; emit '&' literally
                    flushPendingBeforeContent()
                    out.append(0x26)
                    lineStart = false
                    i += 1
                    continue
                }

                // Bulk copy contiguous plain non-whitespace, non-special bytes (NEON SIMD16 fast-scan)
                let runStart = i
                i += 1
                if let base = bytes.baseAddress {
                    let rawBase = UnsafeRawPointer(base)
                    let spaceVec = SIMD16<UInt8>(repeating: 0x20)
                    let ltVec = SIMD16<UInt8>(repeating: 0x3C)
                    let ampVec = SIMD16<UInt8>(repeating: 0x26)
                    let crVec = SIMD16<UInt8>(repeating: 0x0D)
                    let lfVec = SIMD16<UInt8>(repeating: 0x0A)
                    let tabVec = SIMD16<UInt8>(repeating: 0x09)
                    let nbspLeadVec = SIMD16<UInt8>(repeating: 0xC2)
                    while i + 16 <= n {
                        let chunk = rawBase.loadUnaligned(fromByteOffset: i, as: SIMD16<UInt8>.self)
                        let stop = (chunk .<= spaceVec)
                            .| (chunk .== ltVec)
                            .| (chunk .== ampVec)
                            .| (chunk .== crVec)
                            .| (chunk .== lfVec)
                            .| (chunk .== tabVec)
                            .| (chunk .== nbspLeadVec)
                        if any(stop) {
                            break
                        }
                        i += 16
                    }
                }
                while i < n {
                    let c = bytes[i]
                    if c <= 0x20 || c == 0x3C || c == 0x26 || c == 0xC2 {
                        break
                    }
                    i += 1
                }
                flushPendingBeforeContent()
                out.append(contentsOf: bytes[runStart..<i])
                lineStart = false
            }

            _ = preservePre
            return i
        }

        mutating func finish() -> String {
            while let last = out.last, last == 0x0A || last == 0x20 {
                out.removeLast()
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: - Interactive Node Builder

    private static func buildInteractiveNode(
        kind: TagKind,
        bytes: UnsafeBufferPointer<UInt8>,
        attrStart: Int,
        attrEnd: Int,
        innerStart: Int,
        innerEnd: Int,
        baseURL: URL,
        refIndex: Int
    ) -> SemanticNode? {
        let attrs = parseAttributes(bytes, start: attrStart, end: attrEnd)
        let inputType = attrs["type"]?.lowercased()

        if kind == .input && inputType == "hidden" {
            return nil
        }
        if let style = attrs["style"]?.lowercased(),
           style.contains("display:none") || style.contains("display: none") || style.contains("visibility:hidden")
        {
            return nil
        }

        let innerText: String = (kind == .input || innerEnd <= innerStart)
            ? ""
            : stripTagsAndDecodeNormalized(bytes, start: innerStart, end: innerEnd)

        let ariaLabel = attrs["aria-label"].map { decodeEntities($0) }
        let titleAttr = attrs["title"].map { decodeEntities($0) }
        let placeholder = attrs["placeholder"].map { decodeEntities($0) }
        let nameAttr = attrs["name"]
        let idAttr = attrs["id"]
        let valueAttr = attrs["value"].map { decodeEntities($0) }
        let disabled = attrs["disabled"] != nil ? true : nil
        let checked = attrs["checked"] != nil ? true : nil

        let tag: String
        let role: String
        let name: String
        var href: String?
        var value: String?

        switch kind {
        case .a:
            tag = "a"
            role = "link"
            name = firstNonEmpty(innerText, ariaLabel, titleAttr, attrs["href"])
            if let rawHref = attrs["href"], !rawHref.isEmpty, !rawHref.lowercased().hasPrefix("javascript:") {
                let decodedHref = decodeEntities(rawHref)
                href = URL(string: decodedHref, relativeTo: baseURL)?.absoluteURL.absoluteString ?? rawHref
            }
            if name.isEmpty && href == nil { return nil }

        case .button:
            tag = "button"
            role = "button"
            name = firstNonEmpty(innerText, ariaLabel, titleAttr, valueAttr, nameAttr)

        case .input:
            tag = "input"
            let t = inputType ?? "text"
            switch t {
            case "submit", "button", "reset":
                role = "button"
                name = firstNonEmpty(valueAttr, ariaLabel, titleAttr, nameAttr, t)
            case "checkbox":
                role = "checkbox"
                name = firstNonEmpty(ariaLabel, titleAttr, nameAttr, idAttr)
                value = valueAttr
            case "radio":
                role = "radio"
                name = firstNonEmpty(ariaLabel, titleAttr, nameAttr, idAttr)
                value = valueAttr
            default:
                role = "textbox"
                name = firstNonEmpty(ariaLabel, placeholder, nameAttr, idAttr, titleAttr)
                value = valueAttr
            }

        case .textarea:
            tag = "textarea"
            role = "textbox"
            name = firstNonEmpty(ariaLabel, placeholder, nameAttr, idAttr, titleAttr)
            value = innerText.isEmpty ? nil : innerText

        case .select:
            tag = "select"
            role = "combobox"
            name = firstNonEmpty(ariaLabel, nameAttr, idAttr, titleAttr)
            value = extractSelectedOption(bytes: bytes, start: innerStart, end: innerEnd)

        default:
            return nil
        }

        let selector = buildSelector(tag: tag, id: idAttr, name: nameAttr, href: attrs["href"])
        return SemanticNode(
            ref: "e\(refIndex)",
            role: role,
            name: String(name.prefix(160)),
            tag: tag,
            value: value,
            href: href,
            placeholder: placeholder,
            inputType: kind == .input ? (inputType ?? "text") : nil,
            checked: checked,
            disabled: disabled,
            selector: selector
        )
    }

    private static func extractSelectedOption(
        bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> String? {
        var i = start
        var firstOption: String?
        while i < end {
            if bytes[i] != 0x3C {
                i += 1
                continue
            }
            if i + 7 < end && asciiEqualIgnoreCase(bytes, at: i + 1, literal: "option") {
                let boundary = bytes[i + 7]
                if boundary == 0x3E || boundary == 0x2F || isASCIIWhitespace(boundary) {
                    let (tagEnd, attrEnd, _) = findOpenTagEnd(in: bytes, from: i + 7, limit: end)
                    let attrStart = i + 7
                    // Find </option>
                    var closeIdx = tagEnd
                    while closeIdx < end {
                        if bytes[closeIdx] == 0x3C && closeIdx + 8 < end &&
                           bytes[closeIdx + 1] == 0x2F &&
                           asciiEqualIgnoreCase(bytes, at: closeIdx + 2, literal: "option")
                        {
                            break
                        }
                        closeIdx += 1
                    }
                    let label = stripTagsAndDecodeNormalized(bytes, start: tagEnd, end: min(closeIdx, end))
                    if firstOption == nil && !label.isEmpty {
                        firstOption = label
                    }
                    if containsWordIgnoreCase(bytes, start: attrStart, end: attrEnd, word: "selected") {
                        return label
                    }
                    i = min(closeIdx + 8, end)
                    continue
                }
            }
            i += 1
        }
        return firstOption
    }

    private static func buildSelector(tag: String, id: String?, name: String?, href: String?) -> String {
        if let id, !id.isEmpty {
            return "#\(id)"
        }
        if let name, !name.isEmpty {
            return "\(tag)[name=\"\(name)\"]"
        }
        if let href, !href.isEmpty, tag == "a" {
            let safe = href.prefix(80).replacingOccurrences(of: "\"", with: "\\\"")
            return "a[href=\"\(safe)\"]"
        }
        return tag
    }

    // MARK: - SPA / CSR Shell Detection

    private static func detectNeedsJS(
        hasEmptySPARoot: Bool,
        markdown: String,
        scriptCount: Int,
        noscriptBlocks: [String],
        nodeCount: Int,
        hasHashRouteLink: Bool
    ) -> Bool {
        let visibleLen = markdown.count

        // Explicit JS-required <noscript> notices when visible content is thin
        if visibleLen < 300 && !noscriptBlocks.isEmpty {
            let jsNotices = [
                "enable javascript",
                "requires javascript",
                "javascript is required",
                "javascript is disabled",
                "turn on javascript",
                "you need to enable javascript",
                "please enable javascript",
            ]
            for block in noscriptBlocks {
                let lower = block.lowercased()
                if jsNotices.contains(where: { lower.contains($0) }) {
                    return true
                }
            }
        }

        // Empty SPA mount container (id="root", id="app", id="__next", id="__nuxt", id="svelte")
        if hasEmptySPARoot && visibleLen < 250 {
            return true
        }

        // SPA shell with thin content + script(s) + hash-route links or very few interactive elements
        if visibleLen < 250 && scriptCount >= 1 && (hasHashRouteLink || nodeCount <= 8) {
            return true
        }

        // Very little visible text despite multiple scripts
        if visibleLen < 120 && scriptCount >= 2 {
            return true
        }

        return false
    }

    private static func isSPARootDiv(
        bytes: UnsafeBufferPointer<UInt8>,
        attrStart: Int,
        attrEnd: Int,
        afterTag: Int
    ) -> Bool {
        // Quick scan for "id" in attribute slice
        var j = attrStart
        var matchedRootId = false
        while j + 2 < attrEnd {
            let c0 = bytes[j] | 0x20
            let c1 = bytes[j + 1] | 0x20
            if c0 == 0x69 && c1 == 0x64 { // "id"
                let prevOK = (j == attrStart) || isASCIIWhitespace(bytes[j - 1])
                if prevOK {
                    var k = j + 2
                    while k < attrEnd && isASCIIWhitespace(bytes[k]) { k += 1 }
                    if k < attrEnd && bytes[k] == 0x3D { // '='
                        k += 1
                        while k < attrEnd && isASCIIWhitespace(bytes[k]) { k += 1 }
                        if k < attrEnd && (bytes[k] == 0x22 || bytes[k] == 0x27) {
                            let quote = bytes[k]
                            let valStart = k + 1
                            var valEnd = valStart
                            while valEnd < attrEnd && bytes[valEnd] != quote { valEnd += 1 }
                            let valLen = valEnd - valStart
                            if (valLen == 4 && asciiEqualIgnoreCase(bytes, at: valStart, literal: "root")) ||
                               (valLen == 3 && asciiEqualIgnoreCase(bytes, at: valStart, literal: "app")) ||
                               (valLen == 6 && (asciiEqualIgnoreCase(bytes, at: valStart, literal: "__next") ||
                                                asciiEqualIgnoreCase(bytes, at: valStart, literal: "__nuxt") ||
                                                asciiEqualIgnoreCase(bytes, at: valStart, literal: "svelte")))
                            {
                                matchedRootId = true
                                break
                            }
                        }
                    }
                }
            }
            j += 1
        }
        guard matchedRootId else { return false }

        // Check if next non-whitespace bytes are </div>
        let n = bytes.count
        var p = afterTag
        while p < n && isASCIIWhitespace(bytes[p]) { p += 1 }
        if p + 5 < n && bytes[p] == 0x3C && bytes[p + 1] == 0x2F &&
           asciiEqualIgnoreCase(bytes, at: p + 2, literal: "div") &&
           bytes[p + 5] == 0x3E
        {
            return true
        }
        return false
    }

    // MARK: - Fast Byte-Level Attribute Parser & Entity Decoder

    private static func parseAttributes(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> [String: String] {
        var result: [String: String] = [:]
        var i = start
        while i < end {
            // Skip whitespace and stray '/'
            while i < end && (isASCIIWhitespace(bytes[i]) || bytes[i] == 0x2F) {
                i += 1
            }
            if i >= end { break }

            // Attribute name
            let nameStart = i
            while i < end {
                let c = bytes[i]
                if isASCIIWhitespace(c) || c == 0x3D || c == 0x3E || c == 0x2F {
                    break
                }
                i += 1
            }
            let nameEnd = i
            if nameEnd <= nameStart {
                i += 1
                continue
            }

            // Lowercase attribute name into small stack/array
            var keyBytes: [UInt8] = []
            keyBytes.reserveCapacity(nameEnd - nameStart)
            for k in nameStart..<nameEnd {
                let c = bytes[k]
                keyBytes.append((c >= 0x41 && c <= 0x5A) ? (c | 0x20) : c)
            }
            let key = String(decoding: keyBytes, as: UTF8.self)

            // Skip whitespace
            while i < end && isASCIIWhitespace(bytes[i]) { i += 1 }

            if i < end && bytes[i] == 0x3D { // '='
                i += 1
                while i < end && isASCIIWhitespace(bytes[i]) { i += 1 }
                if i < end && (bytes[i] == 0x22 || bytes[i] == 0x27) {
                    let quote = bytes[i]
                    i += 1
                    let valStart = i
                    while i < end && bytes[i] != quote { i += 1 }
                    result[key] = String(decoding: bytes[valStart..<i], as: UTF8.self)
                    if i < end { i += 1 }
                } else {
                    let valStart = i
                    while i < end {
                        let c = bytes[i]
                        if isASCIIWhitespace(c) || c == 0x3E || c == 0x22 || c == 0x27 || c == 0x3D || c == 0x3C || c == 0x60 {
                            break
                        }
                        i += 1
                    }
                    result[key] = String(decoding: bytes[valStart..<i], as: UTF8.self)
                }
            } else {
                result[key] = ""
            }
        }
        return result
    }

    public static func decodeEntities(_ text: String) -> String {
        var copy = text
        return copy.withUTF8 { bytes in
            let n = bytes.count
            // Fast scan for '&' (0x26)
            var firstAmp = -1
            for idx in 0..<n where bytes[idx] == 0x26 {
                firstAmp = idx
                break
            }
            guard firstAmp >= 0 else { return text }

            var out: [UInt8] = []
            out.reserveCapacity(n)
            if firstAmp > 0 {
                out.append(contentsOf: bytes[0..<firstAmp])
            }

            var i = firstAmp
            var chunkStart = firstAmp
            while i < n {
                if bytes[i] == 0x26 {
                    if i > chunkStart {
                        out.append(contentsOf: bytes[chunkStart..<i])
                    }
                    if let nextIdx = decodeEntityAt(i, in: bytes, into: &out) {
                        i = nextIdx
                        chunkStart = i
                        continue
                    }
                    out.append(0x26)
                    i += 1
                    chunkStart = i
                } else {
                    i += 1
                }
            }
            if chunkStart < n {
                out.append(contentsOf: bytes[chunkStart..<n])
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// Attempts to decode an HTML entity starting at `bytes[start] == '&'`.
    /// Appends the decoded UTF-8 bytes into `out` and returns the index after `;`, or `nil` if unrecognized.
    @inline(__always)
    private static func decodeEntityAt(
        _ start: Int,
        in bytes: UnsafeBufferPointer<UInt8>,
        into out: inout [UInt8]
    ) -> Int? {
        let n = bytes.count
        let maxEnd = min(start + 12, n)
        var semi = -1
        var j = start + 1
        while j < maxEnd {
            let c = bytes[j]
            if c == 0x3B { // ';'
                semi = j
                break
            }
            if c == 0x26 || c == 0x3C || c <= 0x20 {
                return nil
            }
            j += 1
        }
        guard semi > start + 1 else { return nil }

        let bodyStart = start + 1
        let bodyLen = semi - bodyStart

        // Numeric entity &#123; or &#x1F600;
        if bytes[bodyStart] == 0x23 { // '#'
            guard bodyLen >= 2 else { return nil }
            var val: UInt32 = 0
            let second = bytes[bodyStart + 1]
            if second == 0x78 || second == 0x58 { // 'x' or 'X'
                guard bodyLen >= 3 else { return nil }
                for k in (bodyStart + 2)..<semi {
                    let c = bytes[k]
                    let digit: UInt32
                    if c >= 0x30 && c <= 0x39 {
                        digit = UInt32(c - 0x30)
                    } else if c >= 0x61 && c <= 0x66 {
                        digit = UInt32(c - 0x61 + 10)
                    } else if c >= 0x41 && c <= 0x46 {
                        digit = UInt32(c - 0x41 + 10)
                    } else {
                        return nil
                    }
                    val = (val << 4) | digit
                    if val > 0x10FFFF { return nil }
                }
            } else {
                for k in (bodyStart + 1)..<semi {
                    let c = bytes[k]
                    guard c >= 0x30 && c <= 0x39 else { return nil }
                    val = val &* 10 &+ UInt32(c - 0x30)
                    if val > 0x10FFFF { return nil }
                }
            }
            guard let scalar = UnicodeScalar(val) else { return nil }
            for u in scalar.utf8 {
                out.append(u)
            }
            return semi + 1
        }

        // Named entities (exact match, matching original set)
        switch bodyLen {
        case 2:
            if bytes[bodyStart] == 0x6C && bytes[bodyStart + 1] == 0x74 { // lt
                out.append(0x3C); return semi + 1
            }
            if bytes[bodyStart] == 0x67 && bytes[bodyStart + 1] == 0x74 { // gt
                out.append(0x3E); return semi + 1
            }
        case 3:
            if asciiEqualExact(bytes, at: bodyStart, literal: "amp") {
                out.append(0x26); return semi + 1
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "reg") {
                out.append(0xC2); out.append(0xAE); return semi + 1 // ®
            }
        case 4:
            if asciiEqualExact(bytes, at: bodyStart, literal: "nbsp") {
                out.append(0x20); return semi + 1
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "quot") {
                out.append(0x22); return semi + 1
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "apos") {
                out.append(0x27); return semi + 1
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "copy") {
                out.append(0xC2); out.append(0xA9); return semi + 1 // ©
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "bull") {
                out.append(0xE2); out.append(0x80); out.append(0xA2); return semi + 1 // •
            }
        case 5:
            if asciiEqualExact(bytes, at: bodyStart, literal: "mdash") {
                out.append(0xE2); out.append(0x80); out.append(0x94); return semi + 1 // —
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "ndash") {
                out.append(0xE2); out.append(0x80); out.append(0x93); return semi + 1 // –
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "trade") {
                out.append(0xE2); out.append(0x84); out.append(0xA2); return semi + 1 // ™
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "laquo") {
                out.append(0xC2); out.append(0xAB); return semi + 1 // «
            }
            if asciiEqualExact(bytes, at: bodyStart, literal: "raquo") {
                out.append(0xC2); out.append(0xBB); return semi + 1 // »
            }
        case 6:
            if asciiEqualExact(bytes, at: bodyStart, literal: "hellip") {
                out.append(0xE2); out.append(0x80); out.append(0xA6); return semi + 1 // …
            }
        default:
            break
        }
        return nil
    }

    // MARK: - Inline Text Extraction (Strip Tags + Decode Entities + Collapse Whitespace)

    private static func stripTagsAndDecodeNormalized(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int
    ) -> String {
        guard end > start else { return "" }
        var out: [UInt8] = []
        out.reserveCapacity(min(end - start, 256))
        var i = start
        var pendingSpace = false

        while i < end {
            let b = bytes[i]
            if b == 0x3C { // '<'
                // Skip tag
                i += 1
                while i < end && bytes[i] != 0x3E {
                    i += 1
                }
                if i < end { i += 1 }
                continue
            }
            if isASCIIWhitespace(b) {
                if !out.isEmpty { pendingSpace = true }
                i += 1
                continue
            }
            if b == 0xC2 && i + 1 < end && bytes[i + 1] == 0xA0 {
                if !out.isEmpty { pendingSpace = true }
                i += 2
                continue
            }
            if b == 0x26 { // '&'
                var decoded: [UInt8] = []
                if let nextIdx = decodeEntityAt(i, in: bytes, into: &decoded), nextIdx <= end {
                    if decoded.count == 1 && decoded[0] == 0x20 {
                        if !out.isEmpty { pendingSpace = true }
                    } else if !decoded.isEmpty {
                        if pendingSpace {
                            out.append(0x20)
                            pendingSpace = false
                        }
                        out.append(contentsOf: decoded)
                    }
                    i = nextIdx
                    continue
                }
            }
            if pendingSpace {
                out.append(0x20)
                pendingSpace = false
            }
            out.append(b)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: - Low-Level Byte Scanning Primitives

    @inline(__always)
    private static func isASCIIAlpha(_ b: UInt8) -> Bool {
        let low = b | 0x20
        return low >= 0x61 && low <= 0x7A
    }

    @inline(__always)
    private static func isTagNameChar(_ b: UInt8) -> Bool {
        let low = b | 0x20
        return (low >= 0x61 && low <= 0x7A) || (b >= 0x30 && b <= 0x39) || b == 0x2D || b == 0x3A
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ b: UInt8) -> Bool {
        b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D || b == 0x0C
    }

    @inline(__always)
    private static func classifyTag(_ bytes: UnsafeBufferPointer<UInt8>, start: Int, end: Int) -> TagKind {
        let len = end - start
        switch len {
        case 1:
            let c0 = bytes[start] | 0x20
            if c0 == 0x61 { return .a }
            if c0 == 0x70 { return .p }
        case 2:
            let c0 = bytes[start] | 0x20
            let c1 = bytes[start + 1] | 0x20
            if c0 == 0x68 {
                switch bytes[start + 1] {
                case 0x31: return .h1
                case 0x32: return .h2
                case 0x33: return .h3
                case 0x34: return .h4
                case 0x35: return .h5
                case 0x36: return .h6
                default: return .other
                }
            }
            if c0 == 0x62 && c1 == 0x72 { return .br }
            if c0 == 0x6C && c1 == 0x69 { return .li }
            if c0 == 0x74 && c1 == 0x72 { return .tr }
            if c0 == 0x75 && c1 == 0x6C { return .ul }
            if c0 == 0x6F && c1 == 0x6C { return .ol }
            if c0 == 0x64 {
                if c1 == 0x6C { return .dl }
                if c1 == 0x74 { return .dt }
                if c1 == 0x64 { return .dd }
            }
        case 3:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "div") { return .div }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "pre") { return .pre }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "svg") { return .svg }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "nav") { return .nav }
        case 4:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "body") { return .body }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "head") { return .head }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "meta") { return .meta }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "code") { return .code }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "main") { return .main }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "form") { return .form }
        case 5:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "input") { return .input }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "style") { return .style }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "title") { return .title }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "table") { return .table }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "aside") { return .aside }
        case 6:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "button") { return .button }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "select") { return .select }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "option") { return .option }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "script") { return .script }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "header") { return .header }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "footer") { return .footer }
        case 7:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "section") { return .section }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "article") { return .article }
        case 8:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "textarea") { return .textarea }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "noscript") { return .noscript }
            if asciiEqualIgnoreCase(bytes, at: start, literal: "template") { return .template }
        case 10:
            if asciiEqualIgnoreCase(bytes, at: start, literal: "blockquote") { return .blockquote }
        default:
            break
        }
        return .other
    }

    @inline(__always)
    private static func asciiEqualIgnoreCase(
        _ bytes: UnsafeBufferPointer<UInt8>,
        at start: Int,
        literal: StaticString
    ) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard start + len <= bytes.count else { return false }
        return literal.withUTF8Buffer { lit in
            for k in 0..<len {
                let a = bytes[start + k]
                let b = lit[k]
                let aLow = (a >= 0x41 && a <= 0x5A) ? (a | 0x20) : a
                if aLow != b { return false }
            }
            return true
        }
    }

    @inline(__always)
    private static func asciiEqualExact(
        _ bytes: UnsafeBufferPointer<UInt8>,
        at start: Int,
        literal: StaticString
    ) -> Bool {
        let len = literal.utf8CodeUnitCount
        guard start + len <= bytes.count else { return false }
        return literal.withUTF8Buffer { lit in
            for k in 0..<len {
                if bytes[start + k] != lit[k] { return false }
            }
            return true
        }
    }

    private static func containsWordIgnoreCase(
        _ bytes: UnsafeBufferPointer<UInt8>,
        start: Int,
        end: Int,
        word: StaticString
    ) -> Bool {
        let wLen = word.utf8CodeUnitCount
        guard end - start >= wLen else { return false }
        var i = start
        while i + wLen <= end {
            if asciiEqualIgnoreCase(bytes, at: i, literal: word) {
                return true
            }
            i += 1
        }
        return false
    }

    private static func findCommentEnd(in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        let n = bytes.count
        var i = start
        while i + 2 < n {
            if bytes[i] == 0x2D && bytes[i + 1] == 0x2D && bytes[i + 2] == 0x3E {
                return i + 3
            }
            i += 1
        }
        return n
    }

    @inline(__always)
    private static func findTagEndSimple(in bytes: UnsafeBufferPointer<UInt8>, from start: Int) -> Int {
        let n = bytes.count
        var i = start
        while i < n {
            if bytes[i] == 0x3E {
                return i + 1
            }
            i += 1
        }
        return n
    }

    /// Scans from `from` (just after tag name) to the closing `>`, respecting quoted attribute values.
    /// Returns `(tagEndAfterGT, attrEndBeforeGT, isSelfClosing)`.
    private static func findOpenTagEnd(
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        limit: Int? = nil
    ) -> (Int, Int, Bool) {
        let n = limit ?? bytes.count
        var i = start
        var quote: UInt8 = 0
        var firstUnquotedGT = -1

        while i < n {
            let c = bytes[i]
            if quote != 0 {
                if c == quote {
                    quote = 0
                }
            } else {
                if c == 0x3E { // '>'
                    var attrEnd = i
                    var selfClosing = false
                    var k = i - 1
                    while k >= start && isASCIIWhitespace(bytes[k]) { k -= 1 }
                    if k >= start && bytes[k] == 0x2F {
                        selfClosing = true
                        attrEnd = k
                    }
                    return (i + 1, attrEnd, selfClosing)
                } else if c == 0x22 || c == 0x27 {
                    // Only enter quote if preceded by '=' (possibly with spaces)
                    var k = i - 1
                    while k >= start && isASCIIWhitespace(bytes[k]) { k -= 1 }
                    if k >= start && bytes[k] == 0x3D {
                        quote = c
                    }
                }
            }
            if firstUnquotedGT < 0 && c == 0x3E {
                firstUnquotedGT = i
            }
            i += 1
        }

        // Fallback if an attribute quote was unclosed in malformed HTML
        if firstUnquotedGT >= 0 {
            return (firstUnquotedGT + 1, firstUnquotedGT, false)
        }
        return (n, n, false)
    }

    private static func findClosingTagStart(
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        tag: StaticString
    ) -> (Int, Int)? {
        let n = bytes.count
        let tLen = tag.utf8CodeUnitCount
        var i = start
        while i + 2 + tLen <= n {
            if bytes[i] == 0x3C && bytes[i + 1] == 0x2F && asciiEqualIgnoreCase(bytes, at: i + 2, literal: tag) {
                let after = i + 2 + tLen
                if after == n || bytes[after] == 0x3E || isASCIIWhitespace(bytes[after]) || bytes[after] == 0x2F {
                    let closeEnd = findTagEndSimple(in: bytes, from: after)
                    return (i, closeEnd)
                }
            }
            i += 1
        }
        return nil
    }

    private static func skipRawContainer(
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        tag: StaticString
    ) -> Int {
        if let (_, closeEnd) = findClosingTagStart(in: bytes, from: start, tag: tag) {
            return closeEnd
        }
        return bytes.count
    }

    private static func skipNestedContainer(
        in bytes: UnsafeBufferPointer<UInt8>,
        from start: Int,
        tag: StaticString
    ) -> Int {
        let n = bytes.count
        let tLen = tag.utf8CodeUnitCount
        var depth = 1
        var i = start
        while i + 1 + tLen < n {
            if bytes[i] != 0x3C {
                i += 1
                continue
            }
            if bytes[i + 1] == 0x2F {
                if i + 2 + tLen <= n && asciiEqualIgnoreCase(bytes, at: i + 2, literal: tag) {
                    let after = i + 2 + tLen
                    if after == n || bytes[after] == 0x3E || isASCIIWhitespace(bytes[after]) || bytes[after] == 0x2F {
                        let closeEnd = findTagEndSimple(in: bytes, from: after)
                        depth -= 1
                        i = closeEnd
                        if depth == 0 { return i }
                        continue
                    }
                }
            } else if asciiEqualIgnoreCase(bytes, at: i + 1, literal: tag) {
                let after = i + 1 + tLen
                if after < n && (bytes[after] == 0x3E || isASCIIWhitespace(bytes[after]) || bytes[after] == 0x2F) {
                    let (tagEnd, _, selfClosing) = findOpenTagEnd(in: bytes, from: after)
                    if !selfClosing {
                        depth += 1
                    }
                    i = tagEnd
                    continue
                }
            }
            i += 1
        }
        return n
    }

    private static func firstNonEmpty(_ candidates: String?...) -> String {
        for c in candidates {
            if let s = c?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                return s
            }
        }
        return ""
    }
}

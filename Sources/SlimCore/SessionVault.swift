import Compression
import Foundation
import SQLite3

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public actor SessionVault {
    nonisolated(unsafe) private var db: OpaquePointer?
    private let dbPath: String

    public static func defaultDBPath() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("slim-browser", isDirectory: true)
            .appendingPathComponent("vault.sqlite")
            .path
    }

    public init(dbPath: String = SessionVault.defaultDBPath()) throws {
        self.dbPath = dbPath
        let dirURL = URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(dbPath, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "sqlite3_open_v2 failed (\(rc))"
            if let handle { sqlite3_close(handle) }
            throw SlimError.protocolError("SessionVault open failed: \(msg)")
        }
        self.db = handle

        try Self.exec(db: handle, sql: """
            PRAGMA journal_mode = WAL;
            PRAGMA synchronous = NORMAL;
            PRAGMA busy_timeout = 5000;
            PRAGMA foreign_keys = ON;

            CREATE TABLE IF NOT EXISTS cookies (
                profile TEXT NOT NULL,
                domain TEXT NOT NULL,
                path TEXT NOT NULL,
                name TEXT NOT NULL,
                value TEXT NOT NULL,
                expires REAL,
                http_only INTEGER NOT NULL DEFAULT 0,
                secure INTEGER NOT NULL DEFAULT 0,
                same_site TEXT,
                updated_at REAL NOT NULL,
                PRIMARY KEY (profile, domain, path, name)
            );
            CREATE INDEX IF NOT EXISTS idx_cookies_profile_domain ON cookies(profile, domain);

            CREATE TABLE IF NOT EXISTS origin_storage (
                profile TEXT NOT NULL,
                origin TEXT NOT NULL,
                local_json BLOB NOT NULL,
                session_json BLOB NOT NULL,
                updated_at REAL NOT NULL,
                PRIMARY KEY (profile, origin)
            );

            CREATE TABLE IF NOT EXISTS hibernated_tabs (
                tab_id TEXT PRIMARY KEY,
                profile TEXT NOT NULL,
                url TEXT NOT NULL,
                title TEXT NOT NULL,
                tier INTEGER NOT NULL,
                interaction_state_lzfse BLOB,
                interaction_state_raw_len INTEGER NOT NULL DEFAULT 0,
                markdown_lzfse BLOB,
                markdown_raw_len INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_hibernated_profile ON hibernated_tabs(profile);

            CREATE VIRTUAL TABLE IF NOT EXISTS tab_fts USING fts5(tab_id UNINDEXED, url, title, content, tokenize='porter unicode61');

            CREATE TABLE IF NOT EXISTS site_recipes (
                id TEXT PRIMARY KEY,
                domain_pattern TEXT NOT NULL,
                name TEXT NOT NULL,
                description TEXT NOT NULL,
                steps_json TEXT NOT NULL,
                success_count INTEGER NOT NULL DEFAULT 0,
                updated_at REAL NOT NULL
            );
            """)
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    // MARK: - Cookies

    public func saveCookies(_ cookies: [CookieRecord], profile: String) {
        guard let db, !cookies.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        let sql = """
            INSERT INTO cookies (profile, domain, path, name, value, expires, http_only, secure, same_site, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
            ON CONFLICT(profile, domain, path, name) DO UPDATE SET
                value = excluded.value,
                expires = excluded.expires,
                http_only = excluded.http_only,
                secure = excluded.secure,
                same_site = excluded.same_site,
                updated_at = excluded.updated_at;
            """
        _ = try? Self.exec(db: db, sql: "BEGIN IMMEDIATE;")
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
            defer { sqlite3_finalize(stmt) }
            for c in cookies {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                Self.bindText(stmt, 1, profile)
                Self.bindText(stmt, 2, c.domain.lowercased())
                Self.bindText(stmt, 3, c.path)
                Self.bindText(stmt, 4, c.name)
                Self.bindText(stmt, 5, c.value)
                if let exp = c.expires {
                    sqlite3_bind_double(stmt, 6, exp)
                } else {
                    sqlite3_bind_null(stmt, 6)
                }
                sqlite3_bind_int(stmt, 7, c.httpOnly ? 1 : 0)
                sqlite3_bind_int(stmt, 8, c.secure ? 1 : 0)
                if let sameSite = c.sameSite {
                    Self.bindText(stmt, 9, sameSite)
                } else {
                    sqlite3_bind_null(stmt, 9)
                }
                sqlite3_bind_double(stmt, 10, now)
                sqlite3_step(stmt)
            }
        }
        _ = try? Self.exec(db: db, sql: "COMMIT;")
    }

    public func loadCookies(profile: String, domain: String? = nil) -> [CookieRecord] {
        guard let db else { return [] }
        let now = Date().timeIntervalSince1970
        let sql = """
            SELECT name, value, domain, path, expires, http_only, secure, same_site
            FROM cookies
            WHERE profile = ?1 AND (expires IS NULL OR expires <= 0 OR expires > ?2);
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, profile)
        sqlite3_bind_double(stmt, 2, now)

        let filterHost = domain?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        var results: [CookieRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = Self.colText(stmt, 0) ?? ""
            let value = Self.colText(stmt, 1) ?? ""
            let cookieDomain = Self.colText(stmt, 2) ?? ""
            let path = Self.colText(stmt, 3) ?? "/"
            let expires: Double? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4)
            let httpOnly = sqlite3_column_int(stmt, 5) != 0
            let secure = sqlite3_column_int(stmt, 6) != 0
            let sameSite = Self.colText(stmt, 7)

            if let filterHost, !filterHost.isEmpty {
                let normalized = cookieDomain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
                if filterHost != normalized && !filterHost.hasSuffix("." + normalized) {
                    continue
                }
            }
            results.append(CookieRecord(
                name: name,
                value: value,
                domain: cookieDomain,
                path: path,
                expires: expires,
                httpOnly: httpOnly,
                secure: secure,
                sameSite: sameSite
            ))
        }
        return results
    }

    // MARK: - Origin Storage

    public func saveOriginStorage(_ storage: OriginStorage, profile: String) {
        guard let db else { return }
        let encoder = JSONEncoder()
        let localData = (try? encoder.encode(storage.localStorage)) ?? Data("{}".utf8)
        let sessionData = (try? encoder.encode(storage.sessionStorage)) ?? Data("{}".utf8)
        let now = Date().timeIntervalSince1970

        let sql = """
            INSERT INTO origin_storage (profile, origin, local_json, session_json, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5)
            ON CONFLICT(profile, origin) DO UPDATE SET
                local_json = excluded.local_json,
                session_json = excluded.session_json,
                updated_at = excluded.updated_at;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, profile)
        Self.bindText(stmt, 2, storage.origin)
        Self.bindBlob(stmt, 3, localData)
        Self.bindBlob(stmt, 4, sessionData)
        sqlite3_bind_double(stmt, 5, now)
        sqlite3_step(stmt)
    }

    public func loadOriginStorage(profile: String, origin: String) -> OriginStorage? {
        guard let db else { return nil }
        let sql = """
            SELECT origin, local_json, session_json
            FROM origin_storage
            WHERE profile = ?1 AND origin = ?2
            LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, profile)
        Self.bindText(stmt, 2, origin)

        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.decodeOriginStorageRow(stmt)
    }

    public func loadAllOriginStorage(profile: String) -> [OriginStorage] {
        guard let db else { return [] }
        let sql = """
            SELECT origin, local_json, session_json
            FROM origin_storage
            WHERE profile = ?1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, profile)

        var list: [OriginStorage] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = Self.decodeOriginStorageRow(stmt) {
                list.append(item)
            }
        }
        return list
    }

    // MARK: - Hibernated Tabs

    public func saveHibernatedTab(_ data: HibernatedTabData) {
        guard let db else { return }
        let sql = """
            INSERT INTO hibernated_tabs (
                tab_id, profile, url, title, tier,
                interaction_state_lzfse, interaction_state_raw_len,
                markdown_lzfse, markdown_raw_len, updated_at
            )
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)
            ON CONFLICT(tab_id) DO UPDATE SET
                profile = excluded.profile,
                url = excluded.url,
                title = excluded.title,
                tier = excluded.tier,
                interaction_state_lzfse = excluded.interaction_state_lzfse,
                interaction_state_raw_len = excluded.interaction_state_raw_len,
                markdown_lzfse = excluded.markdown_lzfse,
                markdown_raw_len = excluded.markdown_raw_len,
                updated_at = excluded.updated_at;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, data.tabId)
        Self.bindText(stmt, 2, data.profile)
        Self.bindText(stmt, 3, data.url)
        Self.bindText(stmt, 4, data.title)
        sqlite3_bind_int(stmt, 5, Int32(data.tier.rawValue))

        if let state = data.interactionState, !state.isEmpty {
            let compressed = Self.compressLZFSE(state)
            Self.bindBlob(stmt, 6, compressed)
            sqlite3_bind_int64(stmt, 7, Int64(state.count))
        } else {
            sqlite3_bind_null(stmt, 6)
            sqlite3_bind_int64(stmt, 7, 0)
        }

        if let md = data.markdownSnapshot, !md.isEmpty {
            let raw = Data(md.utf8)
            let compressed = Self.compressLZFSE(raw)
            Self.bindBlob(stmt, 8, compressed)
            sqlite3_bind_int64(stmt, 9, Int64(raw.count))
        } else {
            sqlite3_bind_null(stmt, 8)
            sqlite3_bind_int64(stmt, 9, 0)
        }

        sqlite3_bind_double(stmt, 10, data.updatedAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    public func loadHibernatedTab(tabId: String) -> HibernatedTabData? {
        guard let db else { return nil }
        let sql = """
            SELECT tab_id, profile, url, title, tier,
                   interaction_state_lzfse, interaction_state_raw_len,
                   markdown_lzfse, markdown_raw_len, updated_at
            FROM hibernated_tabs
            WHERE tab_id = ?1
            LIMIT 1;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, tabId)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return Self.decodeHibernatedTabRow(stmt)
    }

    public func loadAllHibernatedTabs() -> [HibernatedTabData] {
        guard let db else { return [] }
        let sql = """
            SELECT tab_id, profile, url, title, tier,
                   interaction_state_lzfse, interaction_state_raw_len,
                   markdown_lzfse, markdown_raw_len, updated_at
            FROM hibernated_tabs
            ORDER BY updated_at DESC;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var list: [HibernatedTabData] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            list.append(Self.decodeHibernatedTabRow(stmt))
        }
        return list
    }

    public func deleteHibernatedTab(tabId: String) {
        guard let db else { return }
        let sql = "DELETE FROM hibernated_tabs WHERE tab_id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, tabId)
        sqlite3_step(stmt)
    }

    // MARK: - Profiles

    public func listProfiles() -> [String] {
        guard let db else { return ["default"] }
        let sql = """
            SELECT DISTINCT profile FROM (
                SELECT profile FROM cookies
                UNION
                SELECT profile FROM origin_storage
                UNION
                SELECT profile FROM hibernated_tabs
            )
            ORDER BY profile ASC;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return ["default"] }
        defer { sqlite3_finalize(stmt) }

        var profiles: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let p = Self.colText(stmt, 0), !p.isEmpty {
                profiles.append(p)
            }
        }
        if !profiles.contains("default") {
            profiles.insert("default", at: 0)
        }
        return profiles
    }

    // MARK: - Full-Text Search (FTS5)

    public func indexTabContent(tabId: String, url: String, title: String, content: String) {
        guard let db else { return }
        _ = try? Self.exec(db: db, sql: "BEGIN IMMEDIATE;")
        do {
            var delStmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM tab_fts WHERE tab_id = ?1;", -1, &delStmt, nil) == SQLITE_OK, let delStmt {
                defer { sqlite3_finalize(delStmt) }
                Self.bindText(delStmt, 1, tabId)
                sqlite3_step(delStmt)
            }

            var insStmt: OpaquePointer?
            let insSQL = "INSERT INTO tab_fts (tab_id, url, title, content) VALUES (?1, ?2, ?3, ?4);"
            if sqlite3_prepare_v2(db, insSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt {
                defer { sqlite3_finalize(insStmt) }
                Self.bindText(insStmt, 1, tabId)
                Self.bindText(insStmt, 2, url)
                Self.bindText(insStmt, 3, title)
                Self.bindText(insStmt, 4, content)
                sqlite3_step(insStmt)
            }
        }
        _ = try? Self.exec(db: db, sql: "COMMIT;")
    }

    public func removeIndexedTab(tabId: String) {
        guard let db else { return }
        let sql = "DELETE FROM tab_fts WHERE tab_id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }
        Self.bindText(stmt, 1, tabId)
        sqlite3_step(stmt)
    }

    public func searchContent(query: String, tabId: String? = nil, limit: Int = 10) -> [SearchHit] {
        guard let db else { return [] }
        let safeQuery = Self.buildFTS5Query(from: query)
        guard !safeQuery.isEmpty else { return [] }

        let safeLimit = max(1, min(limit, 100))
        let hasTabFilter = tabId.map { !$0.isEmpty } ?? false
        let sql: String
        if hasTabFilter {
            sql = """
                SELECT tab_id, url, title, bm25(tab_fts) as rank, snippet(tab_fts, 3, '[', ']', '…', 24)
                FROM tab_fts
                WHERE tab_fts MATCH ?1 AND tab_id = ?2
                ORDER BY rank
                LIMIT ?3;
                """
        } else {
            sql = """
                SELECT tab_id, url, title, bm25(tab_fts) as rank, snippet(tab_fts, 3, '[', ']', '…', 24)
                FROM tab_fts
                WHERE tab_fts MATCH ?1
                ORDER BY rank
                LIMIT ?2;
                """
        }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, safeQuery)
        if hasTabFilter, let tabId {
            Self.bindText(stmt, 2, tabId)
            sqlite3_bind_int(stmt, 3, Int32(safeLimit))
        } else {
            sqlite3_bind_int(stmt, 2, Int32(safeLimit))
        }

        var hits: [SearchHit] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hitTabId = Self.colText(stmt, 0) ?? ""
            let url = Self.colText(stmt, 1) ?? ""
            let title = Self.colText(stmt, 2) ?? ""
            let rank = sqlite3_column_double(stmt, 3)
            let snippet = Self.colText(stmt, 4) ?? ""
            hits.append(SearchHit(tabId: hitTabId, url: url, title: title, rank: rank, snippet: snippet))
        }
        return hits
    }

    private static func buildFTS5Query(from raw: String) -> String {
        var terms: [String] = []
        var current = ""
        for ch in raw {
            if ch.isLetter || ch.isNumber {
                current.append(ch)
            } else if !current.isEmpty {
                terms.append("\"\(current)\"")
                current.removeAll(keepingCapacity: true)
            }
        }
        if !current.isEmpty {
            terms.append("\"\(current)\"")
        }
        return terms.joined(separator: " ")
    }

    // MARK: - Site Recipes (Agent Workflow Memory)

    public func saveRecipe(_ recipe: SiteRecipe) {
        guard let db else { return }
        let encoder = JSONEncoder()
        let stepsData = (try? encoder.encode(recipe.steps)) ?? Data("[]".utf8)
        let stepsJSON = String(data: stepsData, encoding: .utf8) ?? "[]"

        let sql = """
            INSERT INTO site_recipes (id, domain_pattern, name, description, steps_json, success_count, updated_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
            ON CONFLICT(id) DO UPDATE SET
                domain_pattern = excluded.domain_pattern,
                name = excluded.name,
                description = excluded.description,
                steps_json = excluded.steps_json,
                success_count = excluded.success_count,
                updated_at = excluded.updated_at;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, recipe.id)
        Self.bindText(stmt, 2, recipe.domainPattern)
        Self.bindText(stmt, 3, recipe.name)
        Self.bindText(stmt, 4, recipe.description)
        Self.bindText(stmt, 5, stepsJSON)
        sqlite3_bind_int64(stmt, 6, Int64(recipe.successCount))
        sqlite3_bind_double(stmt, 7, recipe.updatedAt.timeIntervalSince1970)
        sqlite3_step(stmt)
    }

    public func listRecipes() -> [SiteRecipe] {
        guard let db else { return [] }
        let sql = """
            SELECT id, domain_pattern, name, description, steps_json, success_count, updated_at
            FROM site_recipes
            ORDER BY success_count DESC, updated_at DESC;
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }

        var recipes: [SiteRecipe] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let recipe = Self.decodeRecipeRow(stmt) {
                recipes.append(recipe)
            }
        }
        return recipes
    }

    public func matchRecipes(forURL urlString: String) -> [SiteRecipe] {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let normalized = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let parsed = URL(string: normalized), let host = parsed.host?.lowercased(), !host.isEmpty else {
            return []
        }
        let path = parsed.path
        let all = listRecipes()
        return all.filter { Self.matchesDomainPattern($0.domainPattern, host: host, path: path) }
    }

    public func bumpRecipeSuccess(id: String) {
        guard let db else { return }
        let sql = "UPDATE site_recipes SET success_count = success_count + 1, updated_at = ?1 WHERE id = ?2;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_double(stmt, 1, Date().timeIntervalSince1970)
        Self.bindText(stmt, 2, id)
        sqlite3_step(stmt)
    }

    public func deleteRecipe(id: String) {
        guard let db else { return }
        let sql = "DELETE FROM site_recipes WHERE id = ?1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
        defer { sqlite3_finalize(stmt) }

        Self.bindText(stmt, 1, id)
        sqlite3_step(stmt)
    }

    private static func decodeRecipeRow(_ stmt: OpaquePointer) -> SiteRecipe? {
        guard let id = colText(stmt, 0),
              let domainPattern = colText(stmt, 1),
              let name = colText(stmt, 2) else { return nil }
        let description = colText(stmt, 3) ?? ""
        let stepsJSON = colText(stmt, 4) ?? "[]"
        let steps = (try? JSONDecoder().decode([PipelineStep].self, from: Data(stepsJSON.utf8))) ?? []
        let successCount = Int(sqlite3_column_int64(stmt, 5))
        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 6))
        return SiteRecipe(
            id: id,
            domainPattern: domainPattern,
            name: name,
            description: description,
            steps: steps,
            successCount: successCount,
            updatedAt: updatedAt
        )
    }

    private static func matchesDomainPattern(_ rawPattern: String, host: String, path: String) -> Bool {
        var pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if pattern.hasPrefix("https://") {
            pattern = String(pattern.dropFirst("https://".count))
        } else if pattern.hasPrefix("http://") {
            pattern = String(pattern.dropFirst("http://".count))
        }
        guard !pattern.isEmpty else { return false }

        let lowerPath = path.lowercased()
        let hostPath = host + lowerPath
        let hostPathSlash = host + (lowerPath.isEmpty ? "/" : lowerPath)

        if pattern.contains("*") {
            return globMatch(pattern: pattern, text: hostPath)
                || globMatch(pattern: pattern, text: hostPathSlash)
        }

        if pattern.contains("/") {
            if hostPath == pattern || hostPathSlash == pattern {
                return true
            }
            if pattern.hasSuffix("/") {
                return hostPathSlash.hasPrefix(pattern)
            }
            return hostPath.hasPrefix(pattern + "/")
        } else {
            return host == pattern || host.hasSuffix("." + pattern)
        }
    }

    private static func globMatch(pattern: String, text: String) -> Bool {
        let p = Array(pattern)
        let t = Array(text)
        var pi = 0
        var ti = 0
        var starIdx = -1
        var matchIdx = 0

        while ti < t.count {
            if pi < p.count && p[pi] == t[ti] {
                pi += 1
                ti += 1
            } else if pi < p.count && p[pi] == "*" {
                starIdx = pi
                matchIdx = ti
                pi += 1
            } else if starIdx != -1 {
                pi = starIdx + 1
                matchIdx += 1
                ti = matchIdx
            } else {
                return false
            }
        }
        while pi < p.count && p[pi] == "*" {
            pi += 1
        }
        return pi == p.count
    }

    // MARK: - LZFSE Compression Helpers

    public static func compressLZFSE(_ data: Data) -> Data {
        guard !data.isEmpty else { return Data() }
        let dstCapacity = max(data.count + 64, 128)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let compressedSize = data.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(
                dstBuffer, dstCapacity,
                base, data.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        if compressedSize > 0 {
            return Data(bytes: dstBuffer, count: compressedSize)
        }
        return data
    }

    public static func decompressLZFSE(_ data: Data, expectedSize: Int) -> Data {
        guard !data.isEmpty else { return Data() }
        let dstCapacity = max(expectedSize + 64, data.count * 4, 256)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: dstCapacity)
        defer { dstBuffer.deallocate() }

        let decodedSize = data.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                dstBuffer, dstCapacity,
                base, data.count,
                nil,
                COMPRESSION_LZFSE
            )
        }
        if decodedSize > 0 {
            return Data(bytes: dstBuffer, count: decodedSize)
        }
        return data
    }

    // MARK: - SQLite Helpers

    private static func exec(db: OpaquePointer, sql: String) throws {
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "SQLite error \(rc)"
            if let errMsg { sqlite3_free(errMsg) }
            throw SlimError.protocolError("SQLite exec error: \(msg)")
        }
    }

    private static func bindText(_ stmt: OpaquePointer, _ idx: Int32, _ value: String) {
        sqlite3_bind_text(stmt, idx, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
    }

    private static func bindBlob(_ stmt: OpaquePointer, _ idx: Int32, _ data: Data) {
        _ = data.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, idx, raw.baseAddress, Int32(data.count), SQLITE_TRANSIENT_DESTRUCTOR)
        }
    }

    private static func colText(_ stmt: OpaquePointer, _ idx: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, idx) else { return nil }
        return String(cString: cStr)
    }

    private static func colBlob(_ stmt: OpaquePointer, _ idx: Int32) -> Data? {
        guard sqlite3_column_type(stmt, idx) != SQLITE_NULL,
              let ptr = sqlite3_column_blob(stmt, idx)
        else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, idx))
        return Data(bytes: ptr, count: count)
    }

    private static func decodeOriginStorageRow(_ stmt: OpaquePointer) -> OriginStorage? {
        guard let origin = colText(stmt, 0) else { return nil }
        let decoder = JSONDecoder()
        let localData = colBlob(stmt, 1) ?? Data("{}".utf8)
        let sessionData = colBlob(stmt, 2) ?? Data("{}".utf8)
        let local = (try? decoder.decode([String: String].self, from: localData)) ?? [:]
        let session = (try? decoder.decode([String: String].self, from: sessionData)) ?? [:]
        return OriginStorage(origin: origin, localStorage: local, sessionStorage: session)
    }

    private static func decodeHibernatedTabRow(_ stmt: OpaquePointer) -> HibernatedTabData {
        let tabId = colText(stmt, 0) ?? ""
        let profile = colText(stmt, 1) ?? "default"
        let url = colText(stmt, 2) ?? "about:blank"
        let title = colText(stmt, 3) ?? ""
        let tierRaw = Int(sqlite3_column_int(stmt, 4))
        let tier = EngineTier(rawValue: tierRaw) ?? .tier0

        let stateCompressed = colBlob(stmt, 5)
        let stateRawLen = Int(sqlite3_column_int64(stmt, 6))
        let interactionState: Data? = stateCompressed.map {
            decompressLZFSE($0, expectedSize: stateRawLen)
        }

        let mdCompressed = colBlob(stmt, 7)
        let mdRawLen = Int(sqlite3_column_int64(stmt, 8))
        let markdownSnapshot: String? = mdCompressed.flatMap {
            String(data: decompressLZFSE($0, expectedSize: mdRawLen), encoding: .utf8)
        }

        let updatedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 9))
        return HibernatedTabData(
            tabId: tabId,
            profile: profile,
            url: url,
            title: title,
            tier: tier,
            interactionState: interactionState,
            markdownSnapshot: markdownSnapshot,
            updatedAt: updatedAt
        )
    }
}

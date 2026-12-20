import Foundation
import Network
import Darwin

// MARK: - DNS & Route Prewarming Engine

public struct DNSCacheEntry: Codable, Sendable {
    public let host: String
    public let addresses: [String]
    public let resolveTimeMs: Double
    public let cachedAt: Date
    public let ttlSeconds: Double

    public var isExpired: Bool {
        Date().timeIntervalSince(cachedAt) > ttlSeconds
    }
}

public struct PrewarmRouteResult: Codable, Sendable {
    public let url: String
    public let host: String
    public let dnsMs: Double
    public let dnsCacheHit: Bool
    public let addresses: [String]
    public let preconnectMs: Double
    public let prefetched: Bool
    public let error: String?
}

public struct PrewarmStats: Codable, Sendable {
    public let cachedHosts: Int
    public let dnsHits: Int
    public let dnsMisses: Int
    public let prewarmedRoutes: [String]
    public let prefetchedURLs: Int
    public let entries: [DNSCacheEntry]
}

public struct PrewarmRequest: Codable, Sendable {
    public let urls: [String]
    public let prefetchTier0: Bool?
    public let persist: Bool?

    public init(urls: [String], prefetchTier0: Bool? = true, persist: Bool? = false) {
        self.urls = urls
        self.prefetchTier0 = prefetchTier0
        self.persist = persist
    }
}

public struct PrewarmResponse: Codable, Sendable {
    public let results: [PrewarmRouteResult]
    public let totalWallTimeMs: Double
}

public actor PrewarmEngine {
    private var dnsCache: [String: DNSCacheEntry] = [:]
    private var dnsHits: Int = 0
    private var dnsMisses: Int = 0
    private var refreshingHosts: Set<String> = []
    private var persistedRoutes: [String] = []
    private let routesFileURL: URL
    private let transitionsFileURL: URL
    private var transitions: [String: [String: Int]] = [:]
    private let maxTransitionSources = 200
    private let maxDestinationsPerSource = 5
    private let proactiveDNSRefreshWindowSeconds: Double = 45.0
    private let preconnectSession: URLSession

    public init(routesPath: String? = nil) {
        if let routesPath {
            self.routesFileURL = URL(fileURLWithPath: routesPath)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.routesFileURL = appSupport
                .appendingPathComponent("slim-browser", isDirectory: true)
                .appendingPathComponent("prewarm-routes.json")
        }
        self.transitionsFileURL = self.routesFileURL
            .deletingLastPathComponent()
            .appendingPathComponent("prewarm-transitions.json")

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 6
        config.httpMaximumConnectionsPerHost = 12
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.preconnectSession = URLSession(configuration: config)

        if let data = try? Data(contentsOf: self.routesFileURL),
           let saved = try? JSONDecoder().decode([String].self, from: data) {
            self.persistedRoutes = saved
        }
        if let data = try? Data(contentsOf: self.transitionsFileURL),
           let saved = try? JSONDecoder().decode([String: [String: Int]].self, from: data) {
            self.transitions = saved
        }
    }

    // MARK: - DNS Resolution with In-Memory TTL Cache

    public func resolveDNS(host: String, ttlSeconds: Double = 300) async -> (addresses: [String], ms: Double, hit: Bool) {
        let key = host.lowercased()
        if let existing = dnsCache[key], !existing.isExpired {
            dnsHits += 1
            let remainingTTL = existing.ttlSeconds - Date().timeIntervalSince(existing.cachedAt)
            if remainingTTL <= proactiveDNSRefreshWindowSeconds, refreshingHosts.insert(key).inserted {
                Task(priority: .background) { [weak self] in
                    let start = CFAbsoluteTimeGetCurrent()
                    let addresses = await Self.resolveHostNative(key)
                    let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                    await self?.finishProactiveDNSRefresh(
                        host: key,
                        addresses: addresses,
                        elapsedMs: elapsedMs,
                        ttlSeconds: ttlSeconds
                    )
                }
            }
            return (existing.addresses, 0.05, true)
        }

        dnsMisses += 1
        let start = CFAbsoluteTimeGetCurrent()
        let addresses = await Self.resolveHostNative(key)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0

        if !addresses.isEmpty {
            dnsCache[key] = DNSCacheEntry(
                host: key,
                addresses: addresses,
                resolveTimeMs: elapsedMs,
                cachedAt: Date(),
                ttlSeconds: ttlSeconds
            )
        }
        return (addresses, elapsedMs, false)
    }

    private func finishProactiveDNSRefresh(host: String, addresses: [String], elapsedMs: Double, ttlSeconds: Double) {
        refreshingHosts.remove(host)
        if !addresses.isEmpty {
            dnsCache[host] = DNSCacheEntry(
                host: host,
                addresses: addresses,
                resolveTimeMs: elapsedMs,
                cachedAt: Date(),
                ttlSeconds: ttlSeconds
            )
        }
    }

    /// Non-blocking native POSIX getaddrinfo executed on a utility/E-core queue.
    private static func resolveHostNative(_ host: String) async -> [String] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .utility).async {
                var hints = addrinfo()
                hints.ai_family = AF_UNSPEC
                hints.ai_socktype = SOCK_STREAM

                var result: UnsafeMutablePointer<addrinfo>?
                let status = getaddrinfo(host, nil, &hints, &result)
                guard status == 0, let head = result else {
                    cont.resume(returning: [])
                    return
                }
                defer { freeaddrinfo(head) }

                var seen = Set<String>()
                var ips: [String] = []
                var ptr: UnsafeMutablePointer<addrinfo>? = head
                while let cur = ptr {
                    var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let rc = getnameinfo(
                        cur.pointee.ai_addr,
                        cur.pointee.ai_addrlen,
                        &hostBuf,
                        socklen_t(hostBuf.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                    if rc == 0 {
                        let ip = hostBuf.withUnsafeBufferPointer { buf -> String in
                            let len = buf.firstIndex(of: 0) ?? buf.count
                            return String(decoding: buf.prefix(len).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        }
                        if seen.insert(ip).inserted {
                            ips.append(ip)
                        }
                    }
                    ptr = cur.pointee.ai_next
                }
                cont.resume(returning: ips)
            }
        }
    }

    // MARK: - TLS 1.3 / HTTP/3 Connection Preconnect

    public func preconnect(url: URL) async -> Double {
        let start = CFAbsoluteTimeGetCurrent()
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        req.timeoutInterval = 5
        req.assumesHTTP3Capable = true
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 15_0) AppleWebKit/605.1.15 (KHTML, like Gecko)", forHTTPHeaderField: "User-Agent")
        _ = try? await preconnectSession.data(for: req)
        return (CFAbsoluteTimeGetCurrent() - start) * 1000.0
    }

    // MARK: - 1-Step Markov Transition Predictor

    public func recordTransition(from: String, to: String) {
        let src = from.trimmingCharacters(in: .whitespacesAndNewlines)
        let dst = to.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty, !dst.isEmpty, src != dst else { return }

        incrementTransition(source: src, destination: dst)
        if let host = URL(string: src)?.host?.lowercased(), !host.isEmpty, host != src {
            incrementTransition(source: host, destination: dst)
        }

        if transitions.count > maxTransitionSources {
            let sortedSources = transitions.sorted { lhs, rhs in
                let lTotal = lhs.value.values.reduce(0, +)
                let rTotal = rhs.value.values.reduce(0, +)
                if lTotal != rTotal { return lTotal > rTotal }
                return lhs.key < rhs.key
            }
            transitions = Dictionary(uniqueKeysWithValues: sortedSources.prefix(maxTransitionSources).map { ($0.key, $0.value) })
        }

        saveTransitions()
    }

    public func predictNext(from: String, limit: Int = 3) -> [String] {
        guard limit > 0 else { return [] }
        let src = from.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !src.isEmpty else { return [] }

        var results: [String] = []
        var seen: Set<String> = [src]

        if let exact = transitions[src] {
            let ranked = exact.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                return lhs.key < rhs.key
            }
            for (dest, _) in ranked {
                if results.count >= limit { break }
                if seen.insert(dest).inserted {
                    results.append(dest)
                }
            }
        }

        if results.count < limit {
            let hostKey = URL(string: src)?.host?.lowercased() ?? src.lowercased()
            if hostKey != src, let hostDests = transitions[hostKey] {
                let ranked = hostDests.sorted { lhs, rhs in
                    if lhs.value != rhs.value { return lhs.value > rhs.value }
                    return lhs.key < rhs.key
                }
                for (dest, _) in ranked {
                    if results.count >= limit { break }
                    if seen.insert(dest).inserted {
                        results.append(dest)
                    }
                }
            }
        }

        return results
    }

    private func incrementTransition(source: String, destination: String) {
        var dests = transitions[source] ?? [:]
        dests[destination, default: 0] += 1
        if dests.count > maxDestinationsPerSource {
            let trimmed = dests.sorted { lhs, rhs in
                if lhs.value != rhs.value { return lhs.value > rhs.value }
                if lhs.key == destination { return true }
                if rhs.key == destination { return false }
                return lhs.key < rhs.key
            }.prefix(maxDestinationsPerSource)
            dests = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        transitions[source] = dests
    }

    private func saveTransitions() {
        let dir = transitionsFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(transitions) {
            try? data.write(to: transitionsFileURL, options: .atomic)
        }
    }

    // MARK: - Persisted Routes Management

    public func addPersistedRoutes(_ urls: [String]) {
        var set = Set(persistedRoutes)
        for u in urls {
            if set.insert(u).inserted {
                persistedRoutes.append(u)
            }
        }
        savePersistedRoutes()
    }

    public func getPersistedRoutes() -> [String] {
        persistedRoutes
    }

    private func savePersistedRoutes() {
        let dir = routesFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(persistedRoutes) {
            try? data.write(to: routesFileURL, options: .atomic)
        }
    }

    public func stats(prefetchedCount: Int) -> PrewarmStats {
        let liveEntries = dnsCache.values
            .filter { !$0.isExpired }
            .sorted { $0.host < $1.host }
        return PrewarmStats(
            cachedHosts: liveEntries.count,
            dnsHits: dnsHits,
            dnsMisses: dnsMisses,
            prewarmedRoutes: persistedRoutes,
            prefetchedURLs: prefetchedCount,
            entries: liveEntries
        )
    }
}

import Foundation

enum ProductionBackend: String, Decodable, Sendable {
    case hosted, maintenance, mini

    static let hostedHost = "mwkwgdnppmfnjnllgsah.supabase.co"
    static let hostedOrigin = "https://\(hostedHost)"
    static let miniOrigin = "https://api.esheepplus.com"
    // Preserve the deployed mini session. Never give the new project a retired project's tokens.
    static func sessionKey(for url: URL) -> String {
        if mini.matches(url) { return "eSheepNext.supabase.session.mini" }
        if hosted.matches(url) { return "eSheepNext.supabase.session." + hostedHost }
        return "eSheepNext.supabase.session"
    }

    static let selectionKey = "eSheepNext.productionBackend"
    static let changed = Notification.Name("eSheepNext.productionBackendChanged")
    static var selected: Self {
        UserDefaults.standard.string(forKey: selectionKey) == "mini" ? .mini : .hosted
    }

    func matches(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil else { return false }
        switch self {
        case .hosted: return url.host == Self.hostedHost
        case .mini: return url.host == "api.esheepplus.com"
        case .maintenance: return false
        }
    }
}

actor ProductionBackendStatus {
    static let shared = ProductionBackendStatus()
    private struct Payload: Decodable { let state: ProductionBackend }
    static let endpoint = URL(string: "https://app.esheepplus.com/api/backend-status")!

    static func decode(_ bytes: Data, _ response: URLResponse) -> ProductionBackend? {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == endpoint, http.mimeType == "application/json", bytes.count < 1024 else { return nil }
        return (try? JSONDecoder().decode(Payload.self, from: bytes))?.state
    }

    private let loadState: @Sendable () async -> ProductionBackend?
    init(loadState: @escaping @Sendable () async -> ProductionBackend? = { await ProductionBackendStatus.fetchState() }) {
        self.loadState = loadState
    }

    private var lastState: ProductionBackend?
    private var lastChecked = Date.distantPast
    private var inFlight: Task<ProductionBackend?, Never>?

    private static func fetchState() async -> ProductionBackend? {
        var request = URLRequest(url: Self.endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let state = await probe(request, load: { try await URLSession.shared.data(for: $0) }) else {
            return nil
        }
        let previous = ProductionBackend.selected
        if state != .maintenance && state != previous {
            UserDefaults.standard.set(state.rawValue, forKey: ProductionBackend.selectionKey)
            await MainActor.run {
                NotificationCenter.default.post(name: ProductionBackend.changed, object: previous.rawValue)
            }
        }
        return state
    }

    // A lost selector request can block the entire bootstrap. Retry the read once,
    // never a business operation, and never substitute a stale backend on failure.
    static func probe(_ request: URLRequest,
                      load: (URLRequest) async throws -> (Data, URLResponse)) async -> ProductionBackend? {
        let phase = ESheepCloudDiagnostics.Phase("backend-status")
        var attempts = 0
        defer { phase.end(items: attempts) }
        for attempt in 0...1 {
            guard !Task.isCancelled else { return nil }
            do {
                attempts += 1
                var probeRequest = request
                if attempt == 1 { probeRequest.timeoutInterval = 10 }
                let (bytes, response) = try await load(probeRequest)
                if let http = response as? HTTPURLResponse, http.url == endpoint,
                   [502, 503, 504, 522, 524].contains(http.statusCode), attempt == 0 {
                    continue
                }
                return decode(bytes, response)
            } catch let error as URLError where [.networkConnectionLost, .timedOut, .cannotFindHost,
                                                  .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
                continue
            } catch { return nil }
        }
        return nil
    }

    func refresh() async -> ProductionBackend? {
        if let inFlight { return await inFlight.value }
        let probe = Task { await loadState() }
        inFlight = probe
        let result = await probe.value
        inFlight = nil
        lastState = result
        lastChecked = Date()
        return result
    }

    // PostgREST uses POST even for these stable, member-authorized reads.
    // Mutations still require a fresh selector response for every request.
    static func mayReuseReadStatus(url: URL, method: String?) -> Bool {
        if ["GET", "HEAD"].contains(method ?? "GET") { return true }
        guard method == "POST" else { return false }
        return ["/rest/v1/rpc/esheep_cloud_fetch_status_v2",
                "/rest/v1/rpc/esheep_cloud_open_initial_sync_v2",
                "/rest/v1/rpc/esheep_cloud_checkpoint_manifest_v1",
                "/rest/v1/rpc/esheep_cloud_download_snapshot_chunk_v2",
                "/rest/v1/rpc/esheep_cloud_pull_events_v2"].contains(url.path)
    }

    func authorize(_ url: URL, method: String?) async throws {
        if inFlight == nil, Self.mayReuseReadStatus(url: url, method: method), lastState?.matches(url) == true,
           Date().timeIntervalSince(lastChecked) < 15 { return }
        guard let state = await refresh(), state.matches(url) else {
            throw URLError(.notConnectedToInternet, userInfo: [
                NSLocalizedDescriptionKey: "云端维护中或暂时无法确认服务状态。待传记录已保留。"
            ])
        }
    }
}

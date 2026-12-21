import Foundation
import OSLog

/// The existing first-party web gateway reaches the same production project.
enum AccountLoginRoute: CaseIterable, Sendable {
    case direct, webGateway

    static let projectHost = ProductionBackend.hostedHost
    private static let gatewayHost = "app.esheepplus.com"

    static func isProductionProject(_ url: URL) -> Bool {
        url.scheme == "https" && url.host == projectHost && url.port == nil
            && url.user == nil && url.password == nil
    }

    static func isAccountRequest(_ request: URLRequest) -> Bool {
        guard let url = request.url, isProductionProject(url) else { return false }
        switch (request.httpMethod, url.path) {
        case ("POST", "/auth/v1/token"), ("POST", "/auth/v1/signup"),
             ("GET", "/auth/v1/user"), ("GET", "/rest/v1/profiles"),
             ("POST", "/rest/v1/rpc/record_legal_consent"), ("POST", "/rest/v1/rpc/register_device"):
            return true
        default:
            return false
        }
    }

    func routed(_ request: URLRequest) throws -> URLRequest {
        guard let url = request.url, Self.isProductionProject(url) else { throw URLError(.badURL) }
        guard self == .webGateway else { return request }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw URLError(.badURL) }
        parts.host = Self.gatewayHost
        parts.percentEncodedPath = "/api/cloud" + parts.percentEncodedPath
        guard let destination = parts.url else { throw URLError(.badURL) }
        var result = request
        result.url = destination
        result.setValue(Self.projectHost, forHTTPHeaderField: "x-esheep-cloud-host")
        return result
    }

    static func available(publicKey: String) async throws -> Self {
        guard let url = URL(string: "https://\(projectHost)/auth/v1/health") else { throw URLError(.badURL) }
        var health = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        health.setValue(publicKey, forHTTPHeaderField: "apikey")
        let request = health
        return try await firstAvailable { route in
            let (data, response) = try await AccountLoginNetwork.session.data(for: route.routed(request))
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  route == .direct || http.value(forHTTPHeaderField: "x-esheep-cloud-transport") == "same-origin",
                  (try? JSONDecoder().decode(Health.self, from: data))?.name == "GoTrue"
            else { throw URLError(.badServerResponse) }
        }
    }

    private struct Health: Decodable { let name: String }

    /// Only public health checks race. A password, refresh token or account mutation is sent once.
    static func firstAvailable(check: @escaping @Sendable (Self) async throws -> Void) async throws -> Self {
        try await withThrowingTaskGroup(of: Self.self) { group in
            for route in allCases {
                group.addTask {
                    try await check(route)
                    return route
                }
            }
            defer { group.cancelAll() }
            var failure: Error = URLError(.cannotConnectToHost)
            while let result = await group.nextResult() {
                try Task.checkCancellation()
                switch result {
                case .success(let route): return route
                case .failure(let error): failure = error
                }
            }
            throw failure
        }
    }
}

private final class AccountLoginNetwork: NSObject, URLSessionTaskDelegate {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        return URLSession(configuration: config, delegate: AccountLoginNetwork(), delegateQueue: nil)
    }()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard let url = task.originalRequest?.url, url.path.hasSuffix("/auth/v1/token"),
              let transaction = metrics.transactionMetrics.last else { return }
        let isDirect = url.host == AccountLoginRoute.projectHost
        let status = (transaction.response as? HTTPURLResponse)?.statusCode ?? 0
        Logger(subsystem: "com.sheepfarm.ios", category: "LoginTransport")
            .info("Token request: direct=\(isDirect, privacy: .public) cellular=\(transaction.isCellular, privacy: .public) HTTP=\(status, privacy: .public)")
    }
}

/// Gate SDK HTTP requests on their pinned backend. Only hosted login requests use the
/// first-party gateway fallback. The SDK owns session refresh and Keychain storage.
final class AccountLoginURLProtocol: URLProtocol, @unchecked Sendable {
    private var operation: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool {
        guard let url = request.url else { return false }
        if AppEnvironment.current == .production {
            return ProductionBackend.hosted.matches(url) || ProductionBackend.mini.matches(url)
        }
        return AccountLoginRoute.isAccountRequest(request)
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    // The SDK retries only GET/HEAD. These RPCs use POST but have no side effects.
    // Event pagination already handles connection errors at its committed cursor.
    static func loadRPC(_ request: URLRequest, status: ProductionBackendStatus,
                        send: (URLRequest) async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        guard let url = request.url, request.httpMethod == "POST", request.httpBodyStream == nil,
              ProductionBackend.mini.matches(url) || ProductionBackend.hosted.matches(url),
              ProductionBackendStatus.mayReuseReadStatus(url: url, method: request.httpMethod) ||
                url.path == "/functions/v1/esheep-cloud-checkpoints"
        else { return try await send(request) }
        // Ticket issuance also needs a fresh selector check on retry. It is
        // deliberately excluded from the short-lived read reuse list.
        let phase = ESheepCloudDiagnostics.Phase(url.path.hasPrefix("/functions/") ? "checkpoint-ticket" : "farm-read")
        var attempts = 1
        defer { phase.end(items: attempts) }
        do {
            let result = try await send(request)
            guard let response = result.1 as? HTTPURLResponse, response.url == url,
                  [502, 503, 504, 520, 522, 524].contains(response.statusCode),
                  response.value(forHTTPHeaderField: "Retry-After") == nil else { return result }
        } catch let error as URLError where url.lastPathComponent != "esheep_cloud_pull_events_v2" &&
            [.networkConnectionLost, .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed].contains(error.code) {
            // Only the same request on the same authorized backend can be replayed.
        }
        try await Task.sleep(for: .milliseconds(400))
        try await status.authorize(url, method: request.httpMethod)
        try Task.checkCancellation()
        attempts += 1
        return try await send(request)
    }

    override func startLoading() {
        operation = Task {
            do {
                guard let url = request.url else { throw URLError(.badURL) }
                if AppEnvironment.current == .production {
                    try await ProductionBackendStatus.shared.authorize(url, method: request.httpMethod)
                }
                let outbound: URLRequest
                if AccountLoginRoute.isAccountRequest(request) {
                    guard let key = request.value(forHTTPHeaderField: "apikey") else { throw URLError(.badServerResponse) }
                    let route = try await AccountLoginRoute.available(publicKey: key)
                    outbound = try route.routed(request)
                } else {
                    outbound = request
                }
                try Task.checkCancellation()
                let (data, response) = try await Self.loadRPC(outbound, status: .shared) {
                    try await AccountLoginNetwork.session.data(for: $0)
                }
                guard let http = response as? HTTPURLResponse, !(300..<400).contains(http.statusCode)
                else { throw URLError(.badServerResponse) }
                try Task.checkCancellation()
                client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                if !Task.isCancelled { client?.urlProtocol(self, didFailWithError: error) }
            }
        }
    }

    override func stopLoading() { operation?.cancel() }
}

import XCTest
@testable import eSheepNext

final class AccountLoginTransportTests: XCTestCase {
    func testHostedSessionNeverReusesLegacyOrMiniTokens() throws {
        let mini = ProductionBackend.sessionKey(for: URL(string: ProductionBackend.miniOrigin)!)
        let hosted = ProductionBackend.sessionKey(for: URL(string: ProductionBackend.hostedOrigin)!)
        XCTAssertEqual(mini, "eSheepNext.supabase.session.mini")
        XCTAssertNotEqual(hosted, mini)
        XCTAssertNotEqual(hosted, "eSheepNext.supabase.session")
        XCTAssertNotEqual(SecureAccountStore.metadataKey(for: .hosted), SecureAccountStore.metadataKey(for: .mini))
        XCTAssertNotEqual(SecureAccountStore.metadataKey(for: .hosted), SecureAccountStore.metadataKey(for: nil))
    }

    func testCutoverRefusesStaleWritesAndResumesOnlyOnSelectedBackend() async throws {
        actor Sequence {
            var states: [ProductionBackend?] = [.mini, .maintenance, nil, .hosted, .hosted, .mini, .mini]
            func next() -> ProductionBackend? { states.removeFirst() }
        }
        let sequence = Sequence()
        let status = ProductionBackendStatus { await sequence.next() }
        let mini = URL(string: ProductionBackend.miniOrigin + "/functions/v1/esheep-cloud-v2-writes")!
        let hosted = URL(string: ProductionBackend.hostedOrigin + "/functions/v1/esheep-cloud-v2-writes")!
        try await status.authorize(mini, method: "POST")
        for url in [mini, mini, mini] {
            do { try await status.authorize(url, method: "POST"); XCTFail("Unexpected write") }
            catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        }
        try await status.authorize(hosted, method: "POST")
        do { try await status.authorize(hosted, method: "POST"); XCTFail("Write after rollback") }
        catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        try await status.authorize(mini, method: "POST")
    }

    func testProductionSelectorRequiresFreshJSONFromThePinnedEndpoint() throws {
        let endpoint = ProductionBackendStatus.endpoint
        func state(_ name: String, url: URL, mime: String = "application/json", status: Int = 200) throws -> ProductionBackend? {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                                         headerFields: ["Content-Type": mime]))
            return ProductionBackendStatus.decode(try JSONEncoder().encode(["state": name]), response)
        }
        XCTAssertEqual(try state("hosted", url: endpoint), .hosted)
        XCTAssertTrue(ProductionBackend.hosted.matches(URL(string: "https://mwkwgdnppmfnjnllgsah.supabase.co")!))
        XCTAssertTrue(ProductionBackend.mini.matches(URL(string: ProductionBackend.miniOrigin)!))
        let retired = URL(string: "https://rnqrvthbunrzqtprquqx.supabase.co/auth/v1/token")!
        XCTAssertFalse(ProductionBackend.hosted.matches(retired))
        XCTAssertFalse(AccountLoginRoute.isProductionProject(retired))
        XCTAssertThrowsError(try AccountLoginRoute.webGateway.routed(URLRequest(url: retired)))
        XCTAssertEqual(try state("maintenance", url: endpoint), .maintenance)
        XCTAssertEqual(try state("mini", url: endpoint), .mini)
        XCTAssertNil(try state("hosted", url: endpoint, mime: "text/html"))
        XCTAssertNil(try state("hosted", url: endpoint, status: 503))
        XCTAssertNil(try state("other", url: endpoint))
        XCTAssertNil(try state("hosted", url: URL(string: "https://other.invalid/api/backend-status")!))
        XCTAssertFalse(ProductionBackend.hosted.matches(URL(string: ProductionBackend.miniOrigin)!))
        XCTAssertFalse(ProductionBackend.maintenance.matches(URL(string: ProductionBackend.hostedOrigin)!))
    }

    func testSelectorRecoversOneTimeoutButNeverRetriesMaintenanceOrUsesStaleState() async throws {
        let url = ProductionBackendStatus.endpoint
        let request = URLRequest(url: url, timeoutInterval: 8)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]))
        var calls = 0
        let result = await ProductionBackendStatus.probe(request) { attempt in
            XCTAssertEqual(attempt.timeoutInterval, calls == 0 ? 8 : 10)
            calls += 1
            if calls == 1 { throw URLError(.timedOut) }
            return (Data(#"{"state":"mini"}"#.utf8), response)
        }
        XCTAssertEqual(result, .mini)
        XCTAssertEqual(calls, 2)
        calls = 0
        let stopped = await ProductionBackendStatus.probe(request) { _ in
            calls += 1
            return (Data(#"{"state":"maintenance"}"#.utf8), response)
        }
        XCTAssertEqual(stopped, .maintenance)
        XCTAssertEqual(calls, 1)
        calls = 0
        let failed = await ProductionBackendStatus.probe(request) { _ in
            calls += 1
            throw URLError(.networkConnectionLost)
        }
        XCTAssertNil(failed)
        XCTAssertEqual(calls, 2)
    }

    func testTransientReadReusesBodyAndCannotReplayWritesOrCrossCutover() async throws {
        let origin = URL(string: ProductionBackend.miniOrigin)!
        var request = URLRequest(url: origin.appending(path: "rest/v1/rpc/esheep_cloud_fetch_status_v2"))
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        var calls = 0
        let result = try await AccountLoginURLProtocol.loadRPC(request, status: ProductionBackendStatus { .mini }) {
            calls += 1
            XCTAssertEqual($0.httpBody, request.httpBody)
            XCTAssertEqual($0.url, request.url)
            if calls == 1 { throw URLError(.timedOut) }
            return (Data(), HTTPURLResponse(url: $0.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(calls, 2)
        for path in ["rest/v1/rpc/esheep_cloud_fetch_status_v2", "functions/v1/esheep-cloud-v2-writes",
                     "rest/v1/rpc/esheep_cloud_pull_events_v2"] {
            request.url = origin.appending(path: path)
            calls = 0
            do {
                _ = try await AccountLoginURLProtocol.loadRPC(request, status: ProductionBackendStatus { .hosted }) { _ in
                    calls += 1
                    throw URLError(.networkConnectionLost)
                }
                XCTFail("Unexpected replay")
            } catch let error as URLError {
                XCTAssertEqual(error.code, path.hasSuffix("fetch_status_v2") ? .notConnectedToInternet : .networkConnectionLost)
            }
            XCTAssertEqual(calls, 1)
        }
    }

    func testGatewayResponseRetriesOnlyEligibleReadsOnce() async throws {
        var request = URLRequest(url: URL(string: ProductionBackend.hostedOrigin + "/rest/v1/rpc/esheep_cloud_pull_events_v2")!)
        request.httpMethod = "POST"
        for (code, headers, expected) in [(522, [String: String](), 2), (403, [:], 1), (503, ["Retry-After": "30"], 1)] {
            var calls = 0
            let result = try await AccountLoginURLProtocol.loadRPC(request, status: ProductionBackendStatus { .hosted }) {
                calls += 1
                return (Data(), HTTPURLResponse(url: $0.url!, statusCode: code, httpVersion: nil, headerFields: headers)!)
            }
            XCTAssertEqual((result.1 as? HTTPURLResponse)?.statusCode, code)
            XCTAssertEqual(calls, expected)
        }
    }

    func testTicketRetryRequiresFreshBackendEvenAfterSuccessfulRead() async throws {
        actor Sequence {
            var states: [ProductionBackend] = [.mini, .maintenance]
            func next() -> ProductionBackend { states.removeFirst() }
        }
        let sequence = Sequence()
        let status = ProductionBackendStatus { await sequence.next() }
        let url = URL(string: ProductionBackend.miniOrigin + "/functions/v1/esheep-cloud-checkpoints")!
        try await status.authorize(url, method: "POST")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        var calls = 0
        do {
            _ = try await AccountLoginURLProtocol.loadRPC(request, status: status) { _ in
                calls += 1
                throw URLError(.timedOut)
            }
            XCTFail("No ticket during maintenance")
        } catch let error as URLError { XCTAssertEqual(error.code, .notConnectedToInternet) }
        XCTAssertEqual(calls, 1)
    }

    func testOnlyFarmReadRPCsReuseRecentlyConfirmedBackend() throws {
        let origin = try XCTUnwrap(URL(string: ProductionBackend.miniOrigin))
        for name in ["esheep_cloud_fetch_status_v2", "esheep_cloud_open_initial_sync_v2", "esheep_cloud_checkpoint_manifest_v1", "esheep_cloud_download_snapshot_chunk_v2", "esheep_cloud_pull_events_v2"] {
            XCTAssertTrue(ProductionBackendStatus.mayReuseReadStatus(url: origin.appending(path: "rest/v1/rpc/" + name), method: "POST"))
        }
        for path in ["functions/v1/esheep-cloud-checkpoints", "functions/v1/esheep-cloud-v2-writes", "rest/v1/rpc/register_device", "auth/v1/token", "storage/v1/object/upload"] {
            XCTAssertFalse(ProductionBackendStatus.mayReuseReadStatus(url: origin.appending(path: path), method: "POST"))
        }
    }

    func testReleaseConfigurationRejectsRetiredOrUnrelatedOriginsBeforeCreatingSDK() {
        let key = "sb_publishable_fixture"
        for origin in ["https://rnqrvthbunrzqtprquqx.supabase.co", ProductionBackend.miniOrigin,
                       ProductionBackend.hostedOrigin + "/other", "https://example.invalid"] {
            XCTAssertNil(SupabaseAccountConfiguration.validatedCredentials(
                rawURL: origin, rawKey: key, requireProductionHost: true))
        }
        XCTAssertNotNil(SupabaseAccountConfiguration.validatedCredentials(
            rawURL: ProductionBackend.hostedOrigin, rawKey: key, requireProductionHost: true))
    }

    func testHealthyGatewayCompletesAfterDirectTLSFailure() async throws {
        let route = try await AccountLoginRoute.firstAvailable { candidate in
            if candidate == .direct { throw URLError(.secureConnectionFailed) }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(route, .webGateway)
    }

    func testBadGatewayCannotPreventDirectLogin() async throws {
        let route = try await AccountLoginRoute.firstAvailable { candidate in
            if candidate == .webGateway { throw URLError(.badServerResponse) }
        }
        XCTAssertEqual(route, .direct)
    }

    func testTokenRequestKeepsBodyAndQueryAndOnlyUsesTheFixedProject() throws {
        let directURL = try XCTUnwrap(URL(string: "https://mwkwgdnppmfnjnllgsah.supabase.co/auth/v1/token?grant_type=password"))
        var original = URLRequest(url: directURL)
        original.httpMethod = "POST"
        original.httpBody = Data(#"{"email":"fixture@example.invalid","password":"fixture"}"#.utf8)
        original.setValue("fixture-key", forHTTPHeaderField: "apikey")
        let relayed = try AccountLoginRoute.webGateway.routed(original)
        XCTAssertTrue(AccountLoginRoute.isAccountRequest(original))
        XCTAssertEqual(relayed.url?.absoluteString, "https://app.esheepplus.com/api/cloud/auth/v1/token?grant_type=password")
        XCTAssertEqual(relayed.httpBody, original.httpBody)
        XCTAssertEqual(relayed.httpMethod, original.httpMethod)
        XCTAssertEqual(relayed.value(forHTTPHeaderField: "x-esheep-cloud-host"), directURL.host)
        XCTAssertEqual(relayed.value(forHTTPHeaderField: "apikey"), "fixture-key")
        for other in ["https://example.invalid/auth/v1/token", "https://mwkwgdnppmfnjnllgsah.supabase.co/rest/v1/rpc/farm_write"] {
            original.url = URL(string: other)
            XCTAssertFalse(AccountLoginRoute.isAccountRequest(original))
        }
    }
}

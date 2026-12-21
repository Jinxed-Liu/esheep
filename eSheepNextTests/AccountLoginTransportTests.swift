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

    func testOnlyFarmReadRPCsReuseRecentlyConfirmedBackend() throws {
        let origin = try XCTUnwrap(URL(string: ProductionBackend.miniOrigin))
        for name in ["esheep_cloud_open_initial_sync_v2", "esheep_cloud_checkpoint_manifest_v1", "esheep_cloud_pull_events_v2"] {
            XCTAssertTrue(ProductionBackendStatus.mayReuseReadStatus(url: origin.appending(path: "rest/v1/rpc/" + name), method: "POST"))
        }
        for path in ["functions/v1/esheep-cloud-v2-writes", "rest/v1/rpc/register_device", "auth/v1/token", "storage/v1/object/upload"] {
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

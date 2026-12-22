import Foundation
import XCTest
@testable import eSheepNext

final class CheckpointDownloadTests: XCTestCase {
    func testWindowRefillsBehindSlowFirstChunkWithoutUnboundedBuffering() {
        var window = CheckpointDownloadWindow(sizes: Array(repeating: 256_000, count: 20), startingAt: 2)
        for index in 2..<8 { XCTAssertEqual(window.reserve(), index) }
        XCTAssertNil(window.reserve())
        for index in 8..<14 {
            window.completed()
            XCTAssertEqual(window.reserve(), index)
        }
        window.completed()
        XCTAssertNil(window.reserve())
        window.imported()
        XCTAssertEqual(window.reserve(), 14)
    }

    func testWindowBoundsBytesAndCanResumeWithLargeLegacyChunk() {
        let mib = 1_024 * 1_024
        var window = CheckpointDownloadWindow(sizes: [1, 4*mib, mib, 8*mib, 1], startingAt: 1)
        XCTAssertEqual(window.reserve(), 1)
        XCTAssertEqual(window.reserve(), 2)
        window.completed()
        window.completed()
        XCTAssertNil(window.reserve())
        window.imported()
        XCTAssertNil(window.reserve())
        window.imported()
        XCTAssertEqual(window.reserve(), 3)
        XCTAssertNil(window.reserve())
        window.completed()
        window.imported()
        XCTAssertEqual(window.reserve(), 4)
        XCTAssertNil(window.reserve())
    }

    func testOnlyImmediateIdleSyncCanOmitTheDuplicatePull() {
        func snapshot(cursor: Int64 = 5, head: Int64 = 5, pending: Int = 0, photos: Int = 0) -> ESheepCloudLocalCycleSnapshot {
            .init(farmGeneration: 1, lastAppliedEventSequence: cursor, cloudHead: head, readyCommands: [],
                  commandsAwaitingStatus: [], readyAttentionResolutions: [], attentionResolutionsAwaitingStatus: [],
                  pendingCount: pending, attentionCount: 0, rejectedCount: 0, integrityState: .passed,
                  activityState: .active, lastSafeSaveAt: nil, pendingAssetCount: photos)
        }
        let idle = snapshot()
        func needsPull(_ current: ESheepCloudLocalCycleSnapshot, pulled: Int = 0, submitted: Int = 0,
                       queried: Int = 0, seconds: Int = 0, forced: Bool = false) -> Bool {
            current.needsFinalPull(since: idle, pulled: pulled, submitted: submitted, queried: queried,
                                   elapsed: .seconds(seconds), forced: forced)
        }
        XCTAssertFalse(needsPull(idle))
        XCTAssertTrue(needsPull(idle, forced: true))
        XCTAssertTrue(needsPull(idle, seconds: 2))
        XCTAssertTrue(needsPull(idle, submitted: 1))
        XCTAssertTrue(needsPull(idle, queried: 1))
        XCTAssertTrue(needsPull(idle, pulled: 1))
        XCTAssertTrue(needsPull(snapshot(head: 6)))
        XCTAssertTrue(needsPull(snapshot(cursor: 6, head: 6)))
        XCTAssertTrue(needsPull(snapshot(pending: 1)))
        XCTAssertTrue(needsPull(snapshot(photos: 1)))
    }

    func testBufferedDownloadRejectsTruncationAndOversize() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CheckpointDownloadProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let bytes = try await ESheepCloudBoundedDownload(expectedBytes: 6, session: session)
            .receive(URL(string: "https://checkpoint.invalid/ok")!)
        XCTAssertEqual(bytes, Data("abcdef".utf8))
        for path in ["short", "large", "denied"] {
            do {
                _ = try await ESheepCloudBoundedDownload(expectedBytes: 6, session: session)
                    .receive(URL(string: "https://checkpoint.invalid/\(path)")!)
                XCTFail("Invalid download must fail: \(path)")
            } catch { }
        }
        async let first = ESheepCloudBoundedDownload(expectedBytes: 6, session: session)
            .receive(URL(string: "https://checkpoint.invalid/ok")!)
        async let second = ESheepCloudBoundedDownload(expectedBytes: 6, session: session)
            .receive(URL(string: "https://checkpoint.invalid/also-ok")!)
        let results = try await [first, second]
        XCTAssertEqual(results, [bytes, bytes])
    }

    func testInterruptedDownloadResumesStrictlyOrAcceptsFullReplacement() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CheckpointDownloadProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        for path in ["resume", "replace", "bad-range"] {
            let url = URL(string: "https://checkpoint.invalid/" + path)!
            do {
                let data = try await ESheepCloudBoundedDownload(expectedBytes: 6, session: session).receive(url)
                XCTAssertNotEqual(path, "bad-range")
                XCTAssertEqual(data, Data("abcdef".utf8))
            } catch ESheepCloudCheckpointError.digestMismatch {
                XCTAssertEqual(path, "bad-range")
            }
        }
    }

    func testConcurrentExpiryRefreshesOneTicketAndReusesItForLaterChunks() async throws {
        typealias Download = ESheepCloudCheckpointTicket.Download
        let old = (0..<6).map { Download(index: $0, url: URL(string: "https://checkpoint.invalid/old/\($0)")!) }
        let fresh = (0..<6).map { Download(index: $0, url: URL(string: "https://checkpoint.invalid/new/\($0)")!) }
        actor Requests {
            var count = 0
            func record() { count += 1 }
        }
        let requests = Requests()
        let links = CheckpointDownloadLinks(old)
        var expired: [CheckpointDownloadLinks.Link] = []
        for i in old.indices { expired.append(await links.current(i)) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for link in expired {
                group.addTask {
                    let next = try await links.renew(link) {
                        await requests.record()
                        try await Task.sleep(for: .milliseconds(25))
                        return fresh
                    }
                    XCTAssertEqual(next.url, fresh[link.download.index].url)
                }
            }
            try await group.waitForAll()
        }
        let late = try await links.renew(expired[0]) { throw URLError(.badServerResponse) }
        XCTAssertEqual(late.url, fresh[0].url)
        let count = await requests.count
        XCTAssertEqual(count, 1)
        let current = await links.current(4)
        XCTAssertEqual(current.download.url, fresh[4].url)
        do {
            _ = try await links.renew(current) { Array(fresh.reversed()) }
            XCTFail("Mismatched indices")
        } catch ESheepCloudCheckpointError.incomplete { }
    }

    func testCancelledDownloadCannotReturnData() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CheckpointDownloadProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let task = Task {
            try await ESheepCloudBoundedDownload(expectedBytes: 6, session: session)
                .receive(URL(string: "https://checkpoint.invalid/wait")!)
        }
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled transfer completed") }
        catch { }
    }
}

private final class CheckpointDownloadProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.lastPathComponent
        if path == "wait" { return }
        if ["resume", "replace", "bad-range"].contains(path) {
            let range = request.value(forHTTPHeaderField: "Range")
            let partial = range != nil && path != "replace"
            let headers = partial ? ["Content-Range": path == "bad-range" ? "bytes 2-5/6" : "bytes 3-5/6"] : [:]
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: partial ? 206 : 200,
                httpVersion: "HTTP/1.1", headerFields: headers)!, cacheStoragePolicy: .notAllowed)
            if let range {
                XCTAssertEqual(range, "bytes=3-")
                client?.urlProtocol(self, didLoad: Data((partial ? "def" : "abcdef").utf8))
                client?.urlProtocolDidFinishLoading(self)
            } else {
                client?.urlProtocol(self, didLoad: Data("abc".utf8))
                // A truncated response commits its prefix to the delegate.
                client?.urlProtocolDidFinishLoading(self)
            }
            return
        }
        let status = path == "denied" ? 403 : 200
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
            httpVersion: "HTTP/1.1", headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("abc".utf8))
        if path != "short" { client?.urlProtocol(self, didLoad: Data((path == "large" ? "defg" : "def").utf8)) }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() { }
}

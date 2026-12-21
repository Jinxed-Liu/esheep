import Foundation

/// A separate serial delegate queue receives buffers, never one actor hop per
/// byte. The response cannot allocate beyond the manifest's compressed size.
final class ESheepCloudBoundedDownload: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let expectedBytes: Int
    private let session: URLSession
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    // These properties are only accessed on the serial delegate queue.
    private var data = Data()
    private var retryAfter: TimeInterval?
    private var failure: Error?
    private var continuation: CheckedContinuation<Data, Error>?

    init(expectedBytes: Int, session: URLSession) {
        self.expectedBytes = expectedBytes
        self.session = session
    }

    func receive(_ url: URL) async throws -> Data {
        var attempt = self
        for retry in 0...2 {
            try Task.checkCancellation()
            do {
                let bytes = try await attempt.receiveOnce(url)
                try Task.checkCancellation()
                return bytes
            } catch {
                try Task.checkCancellation()
                guard retry < 2, Self.transient(error), (attempt.retryAfter ?? 0) <= 10 else { throw error }
                let delay = max(attempt.retryAfter ?? 0, retry == 0 ? 0.4 : 1.2)
                try await Task.sleep(for: .seconds(delay))
                let next = ESheepCloudBoundedDownload(expectedBytes: expectedBytes, session: session)
                if attempt.data.count < expectedBytes { next.data = attempt.data }
                attempt = next
            }
        }
        throw ESheepCloudCheckpointError.incomplete
    }

    private static func transient(_ error: Error) -> Bool {
        if case ESheepCloudInfrastructureError.transferFailed(let status) = error {
            return [408, 429, 500, 502, 503, 504, 520, 522, 524].contains(status)
        }
        guard let error = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .cannotFindHost,
                .dnsLookupFailed, .notConnectedToInternet].contains(error.code)
    }

    private func receiveOnce(_ url: URL) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                data.reserveCapacity(expectedBytes)
                var request = URLRequest(url: url)
                request.timeoutInterval = 25
                request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                if !data.isEmpty {
                    request.setValue("bytes=\(data.count)-", forHTTPHeaderField: "Range")
                }
                let task = session.dataTask(with: request)
                task.delegate = self
                lock.lock()
                self.task = task
                let cancelled = self.cancelled
                lock.unlock()
                if cancelled { task.cancel() }
                task.resume()
            }
        } onCancel: {
            self.lock.lock()
            self.cancelled = true
            let task = self.task
            self.lock.unlock()
            task?.cancel()
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask,
                    didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            failure = URLError(.badServerResponse)
            completionHandler(.cancel)
            return
        }
        switch http.statusCode {
        case 200:
            // A server can ignore Range and send a complete replacement.
            data.removeAll(keepingCapacity: true)
        case 206 where !data.isEmpty:
            let range = "bytes \(data.count)-\(expectedBytes - 1)/\(expectedBytes)"
            guard http.value(forHTTPHeaderField: "Content-Range") == range else {
                failure = ESheepCloudCheckpointError.digestMismatch
                completionHandler(.cancel)
                return
            }
        default:
            if let value = http.value(forHTTPHeaderField: "Retry-After") {
                retryAfter = TimeInterval(value) ?? .infinity
            }
            failure = ESheepCloudInfrastructureError.transferFailed(http.statusCode)
            completionHandler(.cancel)
            return
        }
        guard response.expectedContentLength <= Int64(expectedBytes - data.count) else {
            failure = ESheepCloudCheckpointError.sizeLimit
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive buffer: Data) {
        guard buffer.count <= expectedBytes - data.count else {
            failure = ESheepCloudCheckpointError.sizeLimit
            dataTask.cancel()
            return
        }
        data.append(buffer)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        self.continuation = nil
        if let failure = failure ?? error { continuation.resume(throwing: failure) }
        else if data.count != expectedBytes { continuation.resume(throwing: URLError(.networkConnectionLost)) }
        else { continuation.resume(returning: data) }
    }
}

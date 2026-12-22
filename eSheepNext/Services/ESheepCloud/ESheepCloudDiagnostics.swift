import Foundation
import OSLog

/// Bounded numeric telemetry. Never emits command bodies, account identifiers,
/// sheep tags, credentials, or signed resource URLs.
enum ESheepCloudDiagnostics {
    private static let logger = Logger(subsystem: "com.sheepfarm.cloud", category: "sync-performance")
    enum SyncStep: String {
        case identity, status, initialPull, reconciliation, attention, preflight, signing
        case submit, receipt, finalPull, finish, history, lifecycle
    }

    static func recordSyncFailure(_ error: Error, step: SyncStep) {
        guard !(error is CancellationError) else { return }
        let failure = ESheepCloudSyncFailure.classify(error)
        let underlying = error as NSError
        let networkCode = underlying.domain == NSURLErrorDomain ? underlying.code : 0
        // Never interpolate the error description, response body or request URL.
        logger.error("sync_step=\(step.rawValue, privacy: .public) kind=\(failure.kind.rawValue, privacy: .public) http=\(failure.statusCode ?? 0) url_error=\(networkCode)")
    }

    struct Phase: Sendable {
        let name: String
        private let start = ContinuousClock.now
        init(_ name: String) { self.name = name }
        func end(items: Int = 0, fullTableReads: Int = -1) {
            let parts = start.duration(to: .now).components
            let milliseconds = Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
            logger.info("phase=\(name, privacy: .public) duration_ms=\(milliseconds) items=\(items) full_table_reads=\(fullTableReads)")
        }
    }
}

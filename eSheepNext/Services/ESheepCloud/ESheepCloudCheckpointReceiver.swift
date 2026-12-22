import Foundation
import SwiftData

/// Coordinators may be recreated by navigation. Serialize receipt by the
/// destination store, rather than only by a particular receiver instance.
private actor ESheepCloudCheckpointReceiveCycles {
    static let shared = ESheepCloudCheckpointReceiveCycles()
    private struct Cycle {
        let accountID: UUID
        let checkpointID: UUID
        let manifestDigest: String
        let task: Task<ESheepCloudInitialSyncReport, Error>
    }
    private var cycles: [String: Cycle] = [:]

    func run(key: String, accountID: UUID, checkpointID: UUID, manifestDigest: String,
             operation: @escaping @Sendable () async throws -> ESheepCloudInitialSyncReport) async throws -> ESheepCloudInitialSyncReport {
        if let existing = cycles[key] {
            guard existing.accountID == accountID else { throw ESheepCloudInitialSyncError.accountMismatch }
            guard existing.checkpointID == checkpointID else { throw ESheepCloudCheckpointError.incomplete }
            guard existing.manifestDigest == manifestDigest else { throw ESheepCloudCheckpointError.digestMismatch }
            return try await existing.task.value
        }
        let task = Task { try await operation() }
        cycles[key] = Cycle(accountID: accountID, checkpointID: checkpointID, manifestDigest: manifestDigest, task: task)
        defer { cycles[key] = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}

/// Bound both active requests and compressed bytes awaiting ordered import.
/// A slow early chunk need not leave every other network slot idle.
struct CheckpointDownloadWindow {
    private let sizes: [Int]
    private var next: Int
    private var first: Int
    private var outstanding = 0
    private var reserved = 0

    init(sizes: [Int], startingAt index: Int) {
        self.sizes = sizes
        first = index
        next = index
    }

    mutating func reserve() -> Int? {
        guard next < sizes.count, outstanding < 6, next - first < 12 else { return nil }
        let size = sizes[next]
        // Always allow one validated chunk, including an 8 MiB legacy block.
        guard next == first || reserved + size <= 5 * 1_024 * 1_024 else { return nil }
        reserved += size
        outstanding += 1
        defer { next += 1 }
        return next
    }

    mutating func completed() { outstanding -= 1 }

    mutating func imported() {
        reserved -= sizes[first]
        first += 1
    }
}

actor ESheepCloudCheckpointReceiver {
    private let container: ModelContainer
    private let installedProgress: @Sendable (ESheepCloudInstalledFarmProgress) async -> Void
    private let support: URL
    private let gateway: any ESheepCloudGateway
    private let transport: any ESheepCloudCheckpointGateway
    private let availableCapacity: @Sendable (URL) throws -> Int64?

    init(container: ModelContainer, support: URL, gateway: any ESheepCloudGateway,
         transport: any ESheepCloudCheckpointGateway,
         installedProgress: @escaping @Sendable (ESheepCloudInstalledFarmProgress) async -> Void = { _ in },
         availableCapacity: @escaping @Sendable (URL) throws -> Int64? = { url in
             let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
             return values.volumeAvailableCapacityForImportantUsage ?? values.volumeAvailableCapacity.map(Int64.init)
         }) {
        self.container = container
        self.installedProgress = installedProgress
        self.support = support
        self.gateway = gateway
        self.transport = transport
        self.availableCapacity = availableCapacity
    }

    func receive(ticket initialTicket: ESheepCloudCheckpointTicket,
                 seed: ESheepCloudFarmSeedV2) async throws -> ESheepCloudInitialSyncReport {
        guard let manifest = initialTicket.manifest else { throw ESheepCloudCheckpointError.incomplete }
        try manifest.validate()
        guard manifest.farmID == seed.id else { throw ESheepCloudCheckpointError.foreignFarm }
        let key = container.configurations.map { $0.url.standardizedFileURL.path }.sorted().joined(separator: "|")
            + "|" + seed.id.uuidString
        return try await ESheepCloudCheckpointReceiveCycles.shared.run(key: key,
            accountID: seed.memberAccountID, checkpointID: manifest.checkpointID,
            manifestDigest: ESheepCloudCheckpointArchive.digest(try ESheepCloudCanonicalCodec.encode(manifest))) {
                try await self.receiveExclusively(ticket: initialTicket, seed: seed)
            }
    }

    private func receiveChunk(_ descriptor: ESheepCloudCheckpointManifest.Chunk,
                              links: CheckpointDownloadLinks,
                              manifest: ESheepCloudCheckpointManifest,
                              directory: URL) async throws -> Data {
        try Task.checkCancellation()
        let file = directory.appending(path: String(format: "%05d.json.gz", descriptor.index))
        if let cached = try? Data(contentsOf: file),
           cached.count == descriptor.compressedBytes,
           ESheepCloudCheckpointArchive.digest(cached) == descriptor.compressedSHA256 { return cached }
        let link = await links.current(descriptor.index)
        let compressed: Data
        do {
            compressed = try await transport.downloadCheckpointChunk(link.download, descriptor: descriptor)
        } catch {
            guard case ESheepCloudInfrastructureError.transferFailed(let status) = error,
                  [400, 401, 403].contains(status) else { throw error }
            try Task.checkCancellation()
            let replacement = try await links.renew(link) { [transport] in
                let ticket = try await transport.openCheckpoint(farmID: manifest.farmID,
                    farmGeneration: manifest.farmGeneration, checkpointID: manifest.checkpointID)
                guard ticket.manifest == manifest else { throw ESheepCloudCheckpointError.incomplete }
                return ticket.downloads
            }
            try Task.checkCancellation()
            compressed = try await transport.downloadCheckpointChunk(replacement, descriptor: descriptor)
        }
        try Task.checkCancellation()
        try compressed.write(to: file, options: .atomic)
        return compressed
    }

    private func receiveExclusively(ticket initialTicket: ESheepCloudCheckpointTicket,
                                    seed: ESheepCloudFarmSeedV2) async throws -> ESheepCloudInitialSyncReport {
        guard let manifest = initialTicket.manifest else { throw ESheepCloudCheckpointError.incomplete }
        try manifest.validate()
        if let report = try await admitToVerifiedFarm(manifest: manifest, seed: seed) {
            return report
        }
        let requiredWorkingBytes = manifest.chunks.reduce(Int64(32 * 1024 * 1024)) {
            $0 + Int64($1.compressedBytes) + Int64($1.uncompressedBytes) * 3
        }
        if let available = try availableCapacity(support),
           available < requiredWorkingBytes { throw ESheepCloudCheckpointError.insufficientDiskSpace }
        guard initialTicket.downloads.map(\.index) == Array(manifest.chunks.indices) else {
            throw ESheepCloudCheckpointError.malformedRecord
        }
        guard seed.id == manifest.farmID else { throw ESheepCloudCheckpointError.foreignFarm }
        let relative = "ESheepCloud/Checkpoints/\(seed.memberAccountID.uuidString.lowercased())/" +
            "\(seed.id.uuidString.lowercased())/\(manifest.checkpointID.uuidString.lowercased())"
        let directory = support.appending(path: relative)
        let sessionID = try begin(manifest: manifest, seed: seed, relative: relative)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try ESheepCloudCanonicalCodec.encode(manifest).write(to: directory.appending(path: "manifest.json"), options: .atomic)
        do {
            let importer = try ESheepCloudCheckpointImporter(manifest: manifest,
                accountID: seed.memberAccountID, storeURL: directory.appending(path: "verification.store"))
            let imported = try await importer.importedChunkCount()
            guard (0...manifest.chunks.count).contains(imported) else { throw ESheepCloudCheckpointError.incomplete }
            var received = manifest.chunks.prefix(imported).reduce(0) { $0 + $1.compressedBytes }
            try progress(sessionID: sessionID, state: .receiving, received: Int64(received),
                         importedCount: imported, retryCount: 0)
            let links = CheckpointDownloadLinks(initialTicket.downloads)
            try await withThrowingTaskGroup(of: (Int, Data).self) { group in
                var window = CheckpointDownloadWindow(
                    sizes: manifest.chunks.map(\.compressedBytes), startingAt: imported)
                var nextImport = imported
                var ready: [Int: Data] = [:]
                func fillWindow() throws {
                    try Task.checkCancellation()
                    while let index = window.reserve() {
                        let descriptor = manifest.chunks[index]
                        group.addTask {
                            let data = try await self.receiveChunk(descriptor, links: links,
                                manifest: manifest, directory: directory)
                            return (descriptor.index, data)
                        }
                    }
                }
                try fillWindow()
                while let (index, data) = try await group.next() {
                    window.completed()
                    try fillWindow()
                    ready[index] = data
                    received += data.count
                    // Ordered arrivals save bytes and verified index together below.
                    // Keep byte progress visible while an earlier chunk is outstanding.
                    if index != nextImport {
                        try progress(sessionID: sessionID, state: .receiving, received: Int64(received))
                    }
                    while let compressed = ready.removeValue(forKey: nextImport) {
                        try Task.checkCancellation()
                        let phase = ESheepCloudDiagnostics.Phase("checkpoint-import")
                        try await importer.importChunk(compressed, index: nextImport)
                        phase.end(items: manifest.chunks[nextImport].recordCount)
                        try progress(sessionID: sessionID, state: .receiving,
                            received: Int64(received), importedCount: nextImport + 1)
                        nextImport += 1
                        window.imported()
                        try fillWindow()
                    }
                }
            }
            try progress(sessionID: sessionID, state: .verifying)
            try await importer.finish()
            let verifiedHead = try await importer.currentHead()
            try progress(sessionID: sessionID, state: .applyingRecentChanges, head: verifiedHead)
            while true {
                try Task.checkCancellation()
                let after = try await importer.currentHead()
                let page = try await gateway.pullInitialSyncEvents(farmID: seed.id, farmGeneration: manifest.farmGeneration,
                                                                  after: after, limit: 256) { attempt in
                    try self.progress(sessionID: sessionID, state: .applyingRecentChanges,
                                            head: after, retryCount: attempt)
                }
                try progress(sessionID: sessionID, state: .applyingRecentChanges, head: after,
                             target: page.cloudHead, retryCount: 0)
                try await importer.applyRecentPage(page)
                let head = try await importer.currentHead()
                try progress(sessionID: sessionID, state: .applyingRecentChanges, head: head, target: page.cloudHead)
                guard !page.hasMore || head > after else { throw ESheepCloudCheckpointError.incomplete }
                if !page.hasMore { break }
            }
            let expected = try await importer.verifiedSummary(seed: seed)
            // Recheck membership immediately before activation; admission role
            // comes from this account, never from the publisher's FarmRecord.
            let admission = try await gateway.openInitialSync(farmID: seed.id, farmGeneration: manifest.farmGeneration)
            try Task.checkCancellation()
            guard admission.memberAccountID == seed.memberAccountID, admission.membershipStatus == "active",
                  admission.farmProfile.farmID == seed.id,
                  admission.manifest.farmGeneration == manifest.farmGeneration,
                  admission.expiresAt > .now else {
                throw ESheepCloudInitialSyncError.accountMismatch
            }
            let currentSeed = ESheepCloudFarmSeedV2(profile: admission.farmProfile,
                memberAccountID: admission.memberAccountID, memberRole: admission.memberRole,
                membershipStatus: admission.membershipStatus)
            try progress(sessionID: sessionID, state: .activating, head: expected.eventHead)
            let context = ModelContext(container)
            context.autosaveEnabled = false
            try requireEmptyFarm(seed.id, context: context)
            do {
                for adapter in ESheepCloudCheckpointRegistry.adapters where adapter.disposition == .transfer {
                    try Task.checkCancellation()
                    for row in try await importer.records(model: adapter.name) {
                        try adapter.insertRow(row, seed.id, context)
                    }
                }
                try ESheepCloudProjectionTransaction.seedFarm(currentSeed, context: context)
                let state = ESheepCloudFarmState(farmID: seed.id, farmGeneration: manifest.farmGeneration, activityState: .active)
                state.lastAppliedEventSequence = expected.eventHead
                state.lastVerifiedEventSequence = expected.eventHead
                state.cloudEventHead = expected.eventHead
                state.projectionDigest = expected.projectionDigest
                state.integrityState = .passed
                state.lastIntegrityCheckAt = .now
                context.insert(state)
                let anchor = try ESheepCloudCheckpointState(manifest: manifest, accountID: seed.memberAccountID)
                anchor.importedChunkCount = manifest.chunks.count
                anchor.stateRawValue = "active"
                context.insert(anchor)
                // Post-boundary events were verified before copying their
                // resulting business projection. The activation proof covers
                // that final prefix too, so never replay it into this copy.
                anchor.boundaryEventSequence = expected.eventHead
                anchor.receiptChainDigest = expected.projectionDigest
                if expected.eventHead != manifest.boundaryEventSequence {
                    anchor.boundaryEventDigest = try await importer.eventDigest(at: expected.eventHead)
                }
                try FarmHistoryRebuilder().rebuild(farmID: seed.id, context: context)
                let actual = try ESheepCloudProjectionTransaction(context: context, seed: currentSeed,
                    farmGeneration: manifest.farmGeneration, seedEmptyStore: false).projectionSummary()
                guard actual.streams == expected.streams, actual.assetCount == expected.assetCount,
                      actual.eventHead == expected.eventHead, actual.projectionDigest == expected.projectionDigest else {
                    throw ESheepCloudCheckpointError.digestMismatch
                }
                let session = try session(sessionID, context: context)
                session.state = .active
                session.activatedAt = .now
                session.targetEventHead = expected.eventHead
                session.activationProjectionEventSequence = expected.eventHead
                if let profile = try context.fetch(FetchDescriptor<FarmStorageProfile>()).first(where: { $0.farmID == seed.id }) {
                    profile.authorityGeneration = manifest.farmGeneration
                }
                if let binding = try context.fetch(FetchDescriptor<FarmRemoteBinding>()).first(where: { $0.farmID == seed.id }) {
                    binding.stateRawValue = FarmRemoteBindingState.active.rawValue
                    binding.authorityGeneration = manifest.farmGeneration
                }
                try Task.checkCancellation()
                // Copying rows awaits the importer and can yield this actor.
                // Recheck persisted state after the last suspension so a new
                // local intent or competing activation cannot be overwritten.
                try requireEmptyFarm(seed.id, context: ModelContext(container))
                _ = try ESheepCloudCompletedCheckpointReceive.reconcile(
                    farmID: seed.id, generation: manifest.farmGeneration,
                    accountID: seed.memberAccountID, context: context)
                try context.save()
            } catch { context.rollback(); throw error }
            // Never unlink a verification store while its container is alive.
            // A later maintenance pass can remove this exact completed scope.
            let readback = ModelContext(container)
            let checkpointID = manifest.checkpointID
            let saved = (try? readback.fetch(FetchDescriptor<ESheepCloudCheckpointState>(predicate: #Predicate {
                $0.id == checkpointID && $0.stateRawValue == "active"
            }))) ?? []
            if let anchor = saved.first, saved.count == 1 {
                let proof = ESheepCloudCheckpointActivationProof(processToken: ESheepCloudCheckpointActivationProof.currentProcessToken,
                    checkpointID: anchor.id, accountID: anchor.accountID, farmID: anchor.farmID,
                    generation: anchor.farmGeneration, eventHead: anchor.boundaryEventSequence, manifestDigest: anchor.manifestDigest)
                try? JSONEncoder().encode(proof).write(to: directory.appending(path: "activation-complete"), options: .atomic)
            }
            return ESheepCloudInitialSyncReport(snapshotID: manifest.checkpointID,
                farmGeneration: manifest.farmGeneration, appliedEventHead: expected.eventHead,
                streamCount: expected.streams.count, assetCount: expected.assetCount,
                receivedByteCount: Int64(received))
        } catch {
            try? progress(sessionID: sessionID, state: error is CancellationError ? .paused : .failed)
            throw error
        }
    }

    /// The projection belongs to the farm. The membership and its role belong
    /// to the authenticated account. Never import over an existing projection.
    private func admitToVerifiedFarm(manifest: ESheepCloudCheckpointManifest,
                                     seed: ESheepCloudFarmSeedV2) async throws -> ESheepCloudInitialSyncReport? {
        let farmID = seed.id, generation = manifest.farmGeneration
        let initial = ModelContext(container)
        guard try initial.fetchCount(FetchDescriptor<FarmRecord>(predicate: #Predicate { $0.id == farmID })) > 0
        else { return nil }

        let prefix = try verifiedInstallation(farmID: farmID, generation: generation,
                                              ownerID: seed.ownerAccountID, context: initial)
        // Join the local and server receipt chains at the same sequence. Read
        // through the authenticated gateway even when both heads already match.
        var sequence = min(prefix.head, manifest.boundaryEventSequence)
        let end = max(prefix.head, manifest.boundaryEventSequence)
        let startAtCheckpoint = sequence == manifest.boundaryEventSequence
        var chain = startAtCheckpoint ? manifest.receiptChainDigest : prefix.digest
        let start = sequence
        repeat {
            try Task.checkCancellation()
            let verified = sequence - start, total = end - start
            await installedProgress(.comparing(verified: verified, total: total, retry: 0))
            let limit = Int(min(256, max(1, end - sequence)))
            let page = try await gateway.pullInitialSyncEvents(farmID: farmID, farmGeneration: generation,
                after: sequence, limit: limit, maximumRetries: 2) { attempt in
                    await self.installedProgress(.comparing(verified: verified, total: total, retry: attempt))
                }
            guard page.cloudHead >= end else { throw ESheepCloudCheckpointError.incomplete }
            if sequence == end { break }
            guard !page.events.isEmpty else { throw ESheepCloudCheckpointError.incomplete }
            for event in page.events {
                guard event.farmID == farmID, event.farmGeneration == generation,
                      event.eventSequence == sequence + 1, event.eventSequence <= page.cloudHead else {
                    throw ESheepCloudCheckpointError.foreignFarm
                }
                try event.validateDigest()
                sequence = event.eventSequence
                chain = ESheepCloudEventReducer.receiptChainDigest(previous: chain, eventDigest: event.eventDigest)
                if sequence == end { break }
            }
        } while sequence < end
        guard chain == (startAtCheckpoint ? prefix.digest : manifest.receiptChainDigest) else {
            throw ESheepCloudCheckpointError.digestMismatch
        }

        await installedProgress(.confirmingMember)
        let admission = try await gateway.openInitialSync(farmID: farmID, farmGeneration: generation)
        try Task.checkCancellation()
        guard admission.memberAccountID == seed.memberAccountID, admission.membershipStatus == "active",
              admission.farmProfile.farmID == farmID, admission.farmProfile.ownerAccountID == seed.ownerAccountID,
              admission.manifest.farmID == farmID, admission.manifest.farmGeneration == generation,
              admission.expiresAt > .now else { throw ESheepCloudInitialSyncError.accountMismatch }
        let context = ModelContext(container)
        context.autosaveEnabled = false
        let current = try verifiedInstallation(farmID: farmID, generation: generation,
                                              ownerID: seed.ownerAccountID, context: context)
        guard current == prefix else { throw ESheepCloudCheckpointError.incomplete }
        let memberID = admission.memberAccountID
        let sessions = try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation && $0.accountID == memberID
        }))
        guard sessions.allSatisfy({ $0.state == .active || ESheepCloudCompletedCheckpointReceive.isEmptyAdmission($0) }),
              try context.fetchCount(FetchDescriptor<FarmMembershipBinding>(predicate: #Predicate {
                  $0.farmID == farmID && $0.accountID == memberID
              })) <= 1,
              let farm = try context.fetch(FetchDescriptor<FarmRecord>(predicate: #Predicate { $0.id == farmID })).first
        else { throw ESheepCloudCheckpointError.incomplete }
        let farmBindings = try context.fetch(FetchDescriptor<FarmRemoteBinding>(predicate: #Predicate { $0.farmID == farmID }))
        guard let binding = farmBindings.first, farmBindings.count == 1 else { throw ESheepCloudCheckpointError.incomplete }
        if binding.state == .accessRevoked {
            binding.stateRawValue = FarmRemoteBindingState.active.rawValue
            binding.updatedAt = .now
        }
        let currentSeed = ESheepCloudFarmSeedV2(profile: admission.farmProfile, memberAccountID: memberID,
                                               memberRole: admission.memberRole, membershipStatus: admission.membershipStatus)
        try ESheepCloudProjectionTransaction.bindMember(currentSeed, context: context)
        farm.roleRawValue = admission.memberRole.rawValue
        farm.membershipStatusRawValue = FarmMembershipStatus.active.rawValue
        for row in sessions where ESheepCloudCompletedCheckpointReceive.isEmptyAdmission(row) { context.delete(row) }
        let streams = try context.fetchCount(FetchDescriptor<ESheepCloudStreamState>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation
        }))
        let assets = try context.fetchCount(FetchDescriptor<ESheepCloudAssetState>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation
        }))
        try context.save()
        await installedProgress(.opening)
        return .init(snapshotID: prefix.checkpointID, farmGeneration: generation, appliedEventHead: prefix.head,
                     streamCount: streams, assetCount: assets, receivedByteCount: 0)
    }

    private struct InstalledPrefix: Equatable {
        let checkpointID: UUID
        let head: Int64
        let digest: String
    }

    private func verifiedInstallation(farmID: UUID, generation: Int, ownerID: UUID,
                                      context: ModelContext) throws -> InstalledPrefix {
        let anchors = try context.fetch(FetchDescriptor<ESheepCloudCheckpointState>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation && $0.stateRawValue == "active"
        }))
        let states = try context.fetch(FetchDescriptor<ESheepCloudFarmState>(predicate: #Predicate { $0.farmID == farmID }))
        let bindings = try context.fetch(FetchDescriptor<FarmRemoteBinding>(predicate: #Predicate { $0.farmID == farmID }))
        let farms = try context.fetch(FetchDescriptor<FarmRecord>(predicate: #Predicate { $0.id == farmID }))
        let profiles = try context.fetch(FetchDescriptor<FarmStorageProfile>(predicate: #Predicate { $0.farmID == farmID }))
        guard profiles.count == 1, let profile = profiles.first, profile.mode == .eSheepCloud,
              profile.transitionState == .idle, profile.authorityGeneration == generation,
              anchors.count == 1, let anchor = anchors.first,
              states.count == 1, let state = states.first, state.farmGeneration == generation,
              state.activityState == .active, state.integrityState == .passed,
              state.lastAppliedEventSequence == state.lastVerifiedEventSequence,
              state.lastVerifiedEventSequence >= anchor.boundaryEventSequence,
              farms.count == 1, farms.first?.ownerAccountID == ownerID,
              bindings.count == 1, let binding = bindings.first, binding.ownerAccountID == ownerID,
              binding.provider == .eSheepCloud, [.active, .accessRevoked].contains(binding.state),
              binding.authorityGeneration == generation,
              binding.remoteFarmID.flatMap(UUID.init(uuidString:)) == farmID,
              try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>(predicate: #Predicate {
                  $0.farmID == farmID && $0.farmGeneration == generation
              })).contains(where: {
                  $0.accountID == anchor.accountID && $0.snapshotID == anchor.id && $0.state == .active &&
                  $0.manifestDigest == anchor.manifestDigest && $0.activatedAt != nil &&
                  $0.activationProjectionEventSequence == anchor.boundaryEventSequence
              }) else { throw ESheepCloudCheckpointError.incomplete }
        return InstalledPrefix(checkpointID: anchor.id, head: state.lastVerifiedEventSequence, digest: state.projectionDigest)
    }

    private func requireEmptyFarm(_ farmID: UUID, context: ModelContext) throws {
        guard try context.fetchCount(FetchDescriptor<FarmRecord>(predicate: #Predicate { $0.id == farmID })) == 0,
              try context.fetchCount(FetchDescriptor<ESheepCloudPendingIntent>(predicate: #Predicate { $0.farmID == farmID })) == 0,
              try context.fetchCount(FetchDescriptor<ESheepCloudFarmState>(predicate: #Predicate { $0.farmID == farmID })) == 0 else {
            throw ESheepCloudCheckpointError.incomplete
        }
        for adapter in ESheepCloudCheckpointRegistry.adapters where adapter.disposition == .transfer {
            guard try adapter.exportRows(farmID, context).isEmpty else {
                throw ESheepCloudCheckpointError.duplicateRecord
            }
        }
    }

    private func begin(manifest: ESheepCloudCheckpointManifest, seed: ESheepCloudFarmSeedV2, relative: String) throws -> UUID {
        let context = ModelContext(container)
        context.autosaveEnabled = false
        try requireEmptyFarm(seed.id, context: context)
        let id = manifest.checkpointID, accountID = seed.memberAccountID
        let existing = try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>(predicate: #Predicate {
            $0.snapshotID == id && $0.accountID == accountID
        }))
        guard existing.count <= 1 else { throw ESheepCloudCheckpointError.duplicateRecord }
        // Continue the admission row instead of leaving a second, permanently
        // connecting session behind when checkpoint transport is selected.
        let admission = try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>())
            .filter { $0.farmID == seed.id && $0.farmGeneration == manifest.farmGeneration &&
                $0.accountID == accountID && $0.snapshotID == nil &&
                $0.manifestData == nil && $0.receivedByteCount == 0 && $0.state != .active }
            .min { $0.startedAt < $1.startedAt }
        let session = existing.first ?? admission ?? ESheepCloudInitialSyncSession(farmID: seed.id,
            farmGeneration: manifest.farmGeneration, stagingGeneration: 1,
            stagingStoreRelativePath: relative + "/verification.store", accountID: accountID)
        if existing.isEmpty && admission == nil { context.insert(session) }
        session.stagingStoreRelativePath = relative + "/verification.store"
        session.snapshotID = id
        session.manifestData = try ESheepCloudCanonicalCodec.encode(manifest)
        session.manifestDigest = try ESheepCloudCanonicalCodec.digest(manifest)
        session.boundaryEventSequence = manifest.boundaryEventSequence
        session.targetEventHead = max(session.targetEventHead, manifest.boundaryEventSequence)
        session.expectedByteCount = Int64(manifest.chunks.reduce(0) { $0 + $1.compressedBytes })
        session.state = .receiving
        try context.save()
        return session.id
    }

    private func session(_ id: UUID, context: ModelContext) throws -> ESheepCloudInitialSyncSession {
        guard let row = try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>(predicate: #Predicate { $0.id == id })).first else {
            throw ESheepCloudCheckpointError.incomplete
        }
        return row
    }

    private func progress(sessionID: UUID, state: ESheepCloudInitialSyncState, received: Int64? = nil, head: Int64? = nil, target: Int64? = nil, importedCount: Int? = nil, retryCount: Int? = nil) throws {
        let context = ModelContext(container)
        let value = try session(sessionID, context: context)
        value.state = state
        if let received { value.receivedByteCount = received }
        if let head { value.verifiedProjectionEventSequence = head }
        if let target { value.targetEventHead = max(value.targetEventHead, target) }
        if let importedCount { value.verifiedChunkIndexesData = try ESheepCloudCanonicalCodec.encode(Array(0..<importedCount)) }
        if let retryCount { value.retryCount = retryCount }
        value.lastProgressAt = .now
        try context.save()
    }
}

/// Repairs only empty admission metadata after durable checkpoint activation.
/// Callers must validate current server membership before using this on startup
/// or retry. No business rows, queued operations, or staging files are removed.
enum ESheepCloudCompletedCheckpointReceive {
    static func isEmptyAdmission(_ session: ESheepCloudInitialSyncSession) -> Bool {
        session.state != .active && session.snapshotID == nil &&
            session.manifestData == nil && session.manifestDigest.isEmpty &&
            session.receivedByteCount == 0 && session.expectedByteCount == 0 &&
            session.verifiedProjectionEventSequence == 0 && session.activationProjectionEventSequence == 0
    }

    static func reconcile(farmID: UUID, generation: Int, accountID: UUID,
                          context: ModelContext) throws -> ESheepCloudInitialSyncReport? {
        let anchors = try context.fetch(FetchDescriptor<ESheepCloudCheckpointState>())
            .filter { $0.farmID == farmID && $0.farmGeneration == generation &&
                $0.accountID == accountID && $0.stateRawValue == "active" }
        guard anchors.count == 1, let anchor = anchors.first else { return nil }
        let states = try context.fetch(FetchDescriptor<ESheepCloudFarmState>())
            .filter { $0.farmID == farmID && $0.farmGeneration == generation }
        guard states.count == 1, let state = states.first,
              state.activityState == .active, state.integrityState == .passed,
              state.lastVerifiedEventSequence >= anchor.boundaryEventSequence,
              state.lastAppliedEventSequence >= state.lastVerifiedEventSequence,
              try context.fetchCount(FetchDescriptor<FarmRecord>(predicate: #Predicate { $0.id == farmID })) == 1,
              try context.fetch(FetchDescriptor<FarmRemoteBinding>()).contains(where: {
                  $0.farmID == farmID && $0.provider == .eSheepCloud &&
                      $0.state == .active && $0.authorityGeneration == generation
              }),
              try context.fetch(FetchDescriptor<FarmMembershipBinding>()).contains(where: {
                  $0.farmID == farmID && $0.accountID == accountID && $0.status == .active
              }) else { return nil }
        let sessions = try context.fetch(FetchDescriptor<ESheepCloudInitialSyncSession>())
            .filter { $0.farmID == farmID && $0.farmGeneration == generation && $0.accountID == accountID }
        guard let completed = sessions.first(where: {
            $0.state == .active && $0.snapshotID == anchor.id &&
                $0.manifestDigest == anchor.manifestDigest && $0.activatedAt != nil &&
                $0.activationProjectionEventSequence == anchor.boundaryEventSequence
        }) else { return nil }
        let streamCount = try context.fetchCount(FetchDescriptor<ESheepCloudStreamState>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation
        }))
        let assetCount = try context.fetchCount(FetchDescriptor<ESheepCloudAssetState>(predicate: #Predicate {
            $0.farmID == farmID && $0.farmGeneration == generation
        }))
        for session in sessions where isEmptyAdmission(session) {
            context.delete(session)
        }
        return ESheepCloudInitialSyncReport(snapshotID: anchor.id, farmGeneration: generation,
            appliedEventHead: state.lastAppliedEventSequence, streamCount: streamCount,
            assetCount: assetCount, receivedByteCount: completed.receivedByteCount)
    }
}

// One per verified receive cycle. A slow download can outlive multiple signed tickets.
// Each failed chunk gets one retry, even when its old ticket fails after a renewal.
actor CheckpointDownloadLinks {
    typealias Download = ESheepCloudCheckpointTicket.Download
    struct Link: Sendable {
        let download: Download
        let generation: Int
    }
    private var downloads: [Download]
    private var generation = 0
    private var renewal: Task<[Download], Error>?

    init(_ downloads: [Download]) { self.downloads = downloads }

    func current(_ index: Int) -> Link {
        Link(download: downloads[index], generation: generation)
    }

    func renew(_ failed: Link, load: @escaping @Sendable () async throws -> [Download]) async throws -> Download {
        let index = failed.download.index
        guard downloads.indices.contains(index) else { throw ESheepCloudCheckpointError.incomplete }
        guard failed.generation == generation else { return downloads[index] }
        if let renewal { return try await renewal.value[index] }
        let count = downloads.count
        let operation = Task {
            let next = try await load()
            guard next.count == count, next.enumerated().allSatisfy({ $0.offset == $0.element.index }) else {
                throw ESheepCloudCheckpointError.incomplete
            }
            return next
        }
        renewal = operation
        defer { renewal = nil }
        downloads = try await operation.value
        generation += 1
        return downloads[index]
    }
}

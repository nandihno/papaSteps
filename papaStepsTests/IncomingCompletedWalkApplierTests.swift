import Foundation
import SwiftData
import Testing

@testable import papaSteps

@MainActor
struct IncomingCompletedWalkApplierTests {
    private static let cutoff = Date(timeIntervalSince1970: 1_000_000)

    @MainActor private struct Device {
        let container: ModelContainer
        let ledger: CompletedWalkSyncLedger
        let repository: SwiftDataWalkRepository
        let receiver: IncomingCompletedWalkApplier

        init() throws {
            container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
            ledger = CompletedWalkSyncLedger(
                container: try CompletedWalkSyncLedgerContainer.make(isStoredInMemoryOnly: true)
            )
            let journal = WalkDeletionJournal(
                container: try WalkDeletionJournalContainer.make(isStoredInMemoryOnly: true),
                sourceContainer: container, ledger: ledger
            )
            let staging = CompletedWalkStagingStore(
                container: try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
            )
            repository = SwiftDataWalkRepository(
                modelContainer: container, stagingStore: staging, stagingRequired: true,
                deletionJournal: journal, deletionJournalRequired: true
            )
            receiver = IncomingCompletedWalkApplier(repository: repository, ledger: ledger)
        }

        func addWalk(id: UUID = UUID(), healthID: UUID? = nil) throws -> CompletedWalkSnapshot {
            let walk = NewWalkRecord.sample(
                id: id, startDate: Date(timeIntervalSince1970: 2_000_000))
            _ = try repository.complete(walk)
            let records = try container.mainContext.fetch(FetchDescriptor<WalkRecord>())
            let record = try #require(records.first { $0.id == id })
            record.healthKitWorkoutUUID = healthID
            record.healthStepSourceIdentifier = "test.health.source"
            record.healthEnrichmentError = "preserve this detail"
            try container.mainContext.save()
            return try #require(CompletedWalkSnapshot(record: record))
        }
    }

    @Test
    func incomingWalkPreservesDetailsAndReplayIsIdempotent() throws {
        let origin = try Device()
        let target = try Device()
        let source = try origin.addWalk(healthID: UUID())
        let incoming = CompletedWalkSyncState(candidates: [source])
        let applied = try target.receiver.apply(incoming, retentionCutoff: Self.cutoff)
        #expect(applied.insertedIDs == [source.id])
        #expect(!applied.requiresResolution)
        #expect(try target.repository.completedSnapshotsForSync() == [source])
        #expect(try target.repository.fetchDetail(id: source.id)?.trackPoints == source.trackPoints)
        let replay = try target.receiver.apply(incoming, retentionCutoff: Self.cutoff)
        #expect(replay.insertedIDs.isEmpty)
        #expect(try target.repository.fetchSummaries().count == 1)
        #expect(try target.ledger.state().candidates.isEmpty)
    }

    @Test
    func incomingDeletionRemovesCompletedWalkAndPreventsOfflineReplay() throws {
        let origin = try Device()
        let target = try Device()
        let source = try origin.addWalk(healthID: UUID())
        let incoming = CompletedWalkSyncState(candidates: [source])
        _ = try target.receiver.apply(incoming, retentionCutoff: Self.cutoff)
        let deletion = CompletedWalkSyncState(deletedIdentities: [.walk(source.id)])
        let result = try target.receiver.apply(deletion, retentionCutoff: Self.cutoff)
        #expect(result.deletedIDs == [source.id])
        #expect(try target.repository.fetchDetail(id: source.id) == nil)
        #expect(try target.ledger.state().deletedIdentities.contains(.walk(source.id)))
        let replay = try target.receiver.apply(incoming, retentionCutoff: Self.cutoff)
        #expect(replay.insertedIDs.isEmpty)
        #expect(try target.repository.fetchSummaries().isEmpty)
    }

    @Test
    func incomingHealthIdentityDeletesAnIndependentLocalImport() throws {
        let target = try Device()
        let healthID = UUID()
        let local = try target.addWalk(healthID: healthID)
        let deletion = CompletedWalkSyncState(deletedIdentities: [.healthWorkout(healthID)])
        let result = try target.receiver.apply(deletion, retentionCutoff: Self.cutoff)
        #expect(result.deletedIDs == [local.id])
        #expect(try target.repository.fetchDetail(id: local.id) == nil)
        #expect(try target.repository.deletedHealthWorkoutIDs(in: [healthID]) == [healthID])
    }

    @Test
    func incomingOldWalkIsNotAddedBeyondRetentionCutoff() throws {
        let origin = try Device()
        let target = try Device()
        let source = try origin.addWalk()
        let result = try target.receiver.apply(
            CompletedWalkSyncState(candidates: [source]),
            retentionCutoff: try #require(source.endDate).addingTimeInterval(1)
        )
        #expect(result.insertedIDs.isEmpty)
        #expect(try target.repository.fetchSummaries().isEmpty)
    }

    @Test
    func unfinishedWalksAreProtectedFromIncomingDeletionAndInsertion() throws {
        let origin = try Device()
        let target = try Device()
        let source = try origin.addWalk()
        let draft = WalkEngineCheckpoint.sample(id: source.id, startDate: source.startDate)
        try target.repository.saveDraft(draft)
        let incoming = CompletedWalkSyncState(candidates: [source])
        let insert = try target.receiver.apply(incoming, retentionCutoff: Self.cutoff)
        #expect(insert.deferredIDs == [source.id])
        #expect(try target.repository.fetchRecoverableDraft()?.id == source.id)
        let deletion = CompletedWalkSyncState(deletedIdentities: [.walk(source.id)])
        let remove = try target.receiver.apply(deletion, retentionCutoff: Self.cutoff)
        #expect(remove.deferredIDs == [source.id])
        #expect(try target.repository.fetchRecoverableDraft()?.id == source.id)
    }

    @Test
    func differingVersionsAreReportedWithoutOverwritingLocalWalk() throws {
        let origin = try Device()
        let target = try Device()
        let id = UUID()
        let local = try target.addWalk(id: id)
        let remote = try origin.addWalk(id: id)
        #expect(local != remote)
        let result = try target.receiver.apply(
            CompletedWalkSyncState(candidates: [remote]), retentionCutoff: Self.cutoff
        )
        #expect(result.conflicts.count == 1)
        #expect(result.requiresResolution)
        #expect(try target.repository.completedSnapshotsForSync() == [local])
        #expect(try target.ledger.state().candidates.isEmpty)
    }

    @Test
    func collidingRoutePointIDsDoNotOverwriteAnotherWalk() throws {
        let target = try Device()
        let local = try target.addWalk()
        let encoded = try JSONEncoder().encode(local)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let incomingID = UUID()
        object["id"] = incomingID.uuidString
        let duplicate = try JSONDecoder().decode(
            CompletedWalkSnapshot.self, from: JSONSerialization.data(withJSONObject: object)
        )
        let result = try target.receiver.apply(
            CompletedWalkSyncState(candidates: [duplicate]), retentionCutoff: Self.cutoff
        )
        #expect(result.deferredIDs == [incomingID])
        #expect(try target.repository.completedSnapshotsForSync() == [local])
    }

    @Test
    func recordedDeletionCanBeRetriedAfterLocalStoreFailure() throws {
        let source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let ledger = CompletedWalkSyncLedger(
            container: try CompletedWalkSyncLedgerContainer.make(isStoredInMemoryOnly: true)
        )
        let sample = NewWalkRecord.sample(startDate: Date(timeIntervalSince1970: 2_000_000))
        _ = try SwiftDataWalkRepository(modelContainer: source).complete(sample)
        let blocked = SwiftDataWalkRepository(modelContainer: source, stagingRequired: true)
        let first = IncomingCompletedWalkApplier(repository: blocked, ledger: ledger)
        let deletion = CompletedWalkSyncState(deletedIdentities: [.walk(sample.id)])
        #expect(throws: SwiftDataWalkRepository.StagingError.self) {
            try first.apply(deletion, retentionCutoff: Self.cutoff)
        }
        #expect(try ledger.state().deletedIdentities.contains(.walk(sample.id)))
        #expect(try blocked.fetchDetail(id: sample.id) != nil)
        let retry = IncomingCompletedWalkApplier(
            repository: SwiftDataWalkRepository(modelContainer: source), ledger: ledger
        )
        let result = try retry.apply(CompletedWalkSyncState(), retentionCutoff: Self.cutoff)
        #expect(result.deletedIDs == [sample.id])
        #expect(
            try retry.apply(CompletedWalkSyncState(), retentionCutoff: Self.cutoff).deletedIDs
                .isEmpty)
    }
}

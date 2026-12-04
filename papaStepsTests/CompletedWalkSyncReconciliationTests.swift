import Foundation
import SwiftData
import Testing

@testable import papaSteps

@MainActor
struct CompletedWalkSyncReconciliationTests {
    private let cutoff = Date(timeIntervalSince1970: 1_000_000)

    private func snapshot(
        id: UUID = UUID(),
        workoutID: UUID? = nil,
        start: Date = Date(timeIntervalSince1970: 2_000_000),
        error: String? = nil
    ) throws -> CompletedWalkSnapshot {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let sample = NewWalkRecord.sample(id: id, startDate: start)
        _ = try SwiftDataWalkRepository(modelContainer: container).complete(sample)
        let record = try #require(
            try container.mainContext.fetch(FetchDescriptor<WalkRecord>()).first)
        record.healthKitWorkoutUUID = workoutID
        record.healthEnrichmentError = error
        return try #require(CompletedWalkSnapshot(record: record))
    }

    @Test
    func distinctCopiesAreRetainedAndDuplicateDeliveryIsIdempotent() throws {
        let first = try snapshot()
        let second = try snapshot()
        let a = CompletedWalkSyncState(candidates: [first])
        let b = CompletedWalkSyncState(candidates: [second, first])
        let merged = try CompletedWalkSyncReconciler.merge([a, b], retentionCutoff: cutoff)
        let reversed = try CompletedWalkSyncReconciler.merge([b, a], retentionCutoff: cutoff)
        let repeated = try CompletedWalkSyncReconciler.merge(
            [merged.state, a, b], retentionCutoff: cutoff)
        #expect(merged == reversed)
        #expect(merged == repeated)
        #expect(merged.ready.count == 2)
        #expect(merged.conflicts.isEmpty)
        #expect(
            try JSONDecoder().decode(
                CompletedWalkSyncState.self, from: JSONEncoder().encode(merged.state)
            ) == merged.state)
    }

    @Test
    func competingVersionsAndIndependentHealthImportsStayAvailableAsConflicts() throws {
        let workoutID = UUID()
        let first = try snapshot(workoutID: workoutID)
        let second = try snapshot(workoutID: workoutID, error: "different enrichment")
        let state = CompletedWalkSyncState(candidates: [first, second])
        let result = try CompletedWalkSyncReconciler.merge([state], retentionCutoff: cutoff)
        #expect(result.ready.isEmpty)
        let conflict = try #require(result.conflicts.first)
        #expect(result.conflicts.count == 1)
        #expect(conflict.candidates.count == 2)
        #expect(conflict.identities.contains(.healthWorkout(workoutID)))
        #expect(Set(conflict.candidates.map(\.id)) == [first.id, second.id])

        let alternative = try snapshot(id: first.id, workoutID: workoutID, error: "newer")
        let updated = try CompletedWalkSyncReconciler.merge(
            [result.state, CompletedWalkSyncState(candidates: [alternative])],
            retentionCutoff: cutoff
        )
        #expect(updated.conflicts.first?.candidates.count == 3)
    }

    @Test
    func deletionSuppressesOfflineCopiesAndPropagatesKnownAliases() throws {
        let workoutID = UUID()
        let first = try snapshot(workoutID: workoutID)
        let second = try snapshot(workoutID: workoutID)
        let staleDevice = CompletedWalkSyncState(candidates: [first, second])
        let deletion = CompletedWalkSyncDeletion(walkID: first.id)
        let deleted = try CompletedWalkSyncReconciler.merge(
            [staleDevice], deletions: [deletion], retentionCutoff: cutoff
        )
        #expect(deleted.ready.isEmpty)
        #expect(deleted.state.candidates.isEmpty)
        #expect(deleted.state.deletedIdentities.contains(.walk(first.id)))
        #expect(deleted.state.deletedIdentities.contains(.walk(second.id)))
        #expect(deleted.state.deletedIdentities.contains(.healthWorkout(workoutID)))
        let replay = try CompletedWalkSyncReconciler.merge(
            [deleted.state, staleDevice], retentionCutoff: cutoff
        )
        #expect(replay == deleted)
    }

    @Test
    func deletionAliasesConvergeWhenDevicesArriveInDifferentOrders() throws {
        let workoutID = UUID()
        let first = try snapshot(workoutID: workoutID)
        let other = try snapshot(workoutID: workoutID)
        let deletion = CompletedWalkSyncDeletion(walkID: first.id)
        let partial = try CompletedWalkSyncReconciler.merge(
            [CompletedWalkSyncState(candidates: [other])],
            deletions: [deletion], retentionCutoff: cutoff
        )
        let delayed = try CompletedWalkSyncReconciler.merge(
            [partial.state, CompletedWalkSyncState(candidates: [first])], retentionCutoff: cutoff
        )
        let together = try CompletedWalkSyncReconciler.merge(
            [CompletedWalkSyncState(candidates: [first, other])],
            deletions: [deletion], retentionCutoff: cutoff
        )
        #expect(delayed == together)
        #expect(delayed.state.candidates.isEmpty)
        #expect(delayed.state.deletedIdentities.contains(.walk(other.id)))
    }

    @Test
    func retentionExcludesOldWalksWithoutDeletingRecentOnes() throws {
        let old = try snapshot(start: Date(timeIntervalSince1970: 100))
        let recent = try snapshot()
        let result = try CompletedWalkSyncReconciler.merge(
            [CompletedWalkSyncState(candidates: [old, recent])], retentionCutoff: cutoff
        )
        #expect(result.ready.map(\.id) == [recent.id])
        #expect(result.state.deletedIdentities.isEmpty)
    }

    @Test
    func deletionMarkersSurviveReopeningAndPreventOfflineReplay() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-ledger-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "ledger.store")
        let walk = try snapshot(workoutID: UUID())
        let offline = CompletedWalkSyncState(candidates: [walk])
        do {
            let container = try CompletedWalkSyncLedgerContainer.make(url: url)
            let ledger = CompletedWalkSyncLedger(container: container)
            _ = try ledger.merge([offline], retentionCutoff: cutoff)
            _ = try ledger.merge(
                [], deletions: [CompletedWalkSyncDeletion(walkID: walk.id)], retentionCutoff: cutoff
            )
        }
        let container = try CompletedWalkSyncLedgerContainer.make(url: url)
        let ledger = CompletedWalkSyncLedger(container: container)
        #expect(try ledger.state().deletedIdentities.contains(.walk(walk.id)))
        let replay = try ledger.merge([offline], retentionCutoff: cutoff)
        #expect(replay.ready.isEmpty)
        #expect(replay.state.candidates.isEmpty)
        #expect(
            replay.state.deletedIdentities.contains(
                .healthWorkout(try #require(walk.healthKitWorkoutUUID))))
    }

    @Test
    func unsupportedIncomingStateCannotOverwriteLedger() throws {
        let container = try CompletedWalkSyncLedgerContainer.make(isStoredInMemoryOnly: true)
        let ledger = CompletedWalkSyncLedger(container: container)
        let walk = try snapshot()
        _ = try ledger.merge([CompletedWalkSyncState(candidates: [walk])], retentionCutoff: cutoff)
        var future = CompletedWalkSyncState()
        future.formatVersion = 999
        #expect(throws: CompletedWalkSyncReconciler.ReconciliationError.self) {
            try ledger.merge([future], retentionCutoff: cutoff)
        }
        #expect(try ledger.state().candidates == [walk])
    }
}

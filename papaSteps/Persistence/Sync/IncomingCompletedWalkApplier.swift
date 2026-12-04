import Foundation

struct IncomingCompletedWalkResult {
    let insertedIDs: Set<UUID>
    let deletedIDs: Set<UUID>
    /// Protected drafts or collisions remain unapplied and must be retried or resolved.
    let deferredIDs: Set<UUID>
    let conflicts: [CompletedWalkSyncConflict]

    var requiresResolution: Bool { !deferredIDs.isEmpty || !conflicts.isEmpty }
}

/// Applies a received batch locally. The eventual transport must retain and
/// replay a batch until it has been applied and its conflicts resolved.
@MainActor
final class IncomingCompletedWalkApplier {
    enum ApplyError: Error { case ledgerContainsCandidates }

    private let repository: SwiftDataWalkRepository
    private let ledger: CompletedWalkSyncLedger

    init(repository: SwiftDataWalkRepository, ledger: CompletedWalkSyncLedger) {
        self.repository = repository
        self.ledger = ledger
    }

    func apply(
        _ incoming: CompletedWalkSyncState,
        retentionCutoff: Date
    ) throws -> IncomingCompletedWalkResult {
        // This receiver persists markers only. Keeping incoming payloads in the
        // ledger would require Delete All and retention to purge another copy.
        let persisted = try ledger.state()
        guard persisted.candidates.isEmpty else { throw ApplyError.ledgerContainsCandidates }
        let local = try repository.completedSnapshotsForSync()
        let result = try CompletedWalkSyncReconciler.merge(
            [persisted, CompletedWalkSyncState(candidates: local), incoming],
            retentionCutoff: retentionCutoff
        )

        // Marker persistence precedes source deletion. A retry, including an
        // empty batch after a restart, resumes any deletion interrupted here.
        let markers = CompletedWalkSyncState(deletedIdentities: result.state.deletedIdentities)
        try ledger.merge([markers], retentionCutoff: .distantPast)
        let matches = try repository.syncDeletionMatches(result.state.deletedIdentities)
        var deletedIDs = Set<UUID>()
        for id in matches.completed {
            try repository.deleteWalk(id: id)
            deletedIDs.insert(id)
        }

        let incomingIDs = Set(incoming.candidates.map(\.id))
        let localByID = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
        var insertedIDs = Set<UUID>()
        var deferredIDs = Set(matches.unfinished)
        for snapshot in result.ready where incomingIDs.contains(snapshot.id) {
            if let existing = localByID[snapshot.id] {
                if existing != snapshot { deferredIDs.insert(snapshot.id) }
                continue
            }
            do {
                try repository.insertIncomingSnapshot(snapshot)
                insertedIDs.insert(snapshot.id)
            } catch SwiftDataWalkRepository.IncomingSyncError.existingWalk(let id) {
                deferredIDs.insert(id)
            } catch SwiftDataWalkRepository.IncomingSyncError.existingHealthWorkout {
                deferredIDs.insert(snapshot.id)
            } catch SwiftDataWalkRepository.IncomingSyncError.duplicateRoutePoint {
                deferredIDs.insert(snapshot.id)
            }
        }
        return IncomingCompletedWalkResult(
            insertedIDs: insertedIDs, deletedIDs: deletedIDs,
            deferredIDs: deferredIDs, conflicts: result.conflicts
        )
    }
}

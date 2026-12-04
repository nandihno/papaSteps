import Foundation
import SwiftData
import Testing

@testable import papaSteps

@MainActor
struct WalkDeletionJournalTests {
    @MainActor private struct Harness {
        let source: ModelContainer
        let journalContainer: ModelContainer
        let ledger: CompletedWalkSyncLedger
        let journal: WalkDeletionJournal

        init() throws {
            source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
            journalContainer = try WalkDeletionJournalContainer.make(isStoredInMemoryOnly: true)
            ledger = CompletedWalkSyncLedger(
                container: try CompletedWalkSyncLedgerContainer.make(isStoredInMemoryOnly: true)
            )
            journal = WalkDeletionJournal(
                container: journalContainer, sourceContainer: source, ledger: ledger
            )
        }
    }

    @Test
    func singleDeletionAndDeleteAllConfirmOnlyCompletedWalks() throws {
        let h = try Harness()
        let staging = CompletedWalkStagingStore(
            container: try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
        )
        let repository = SwiftDataWalkRepository(
            modelContainer: h.source, stagingStore: staging, stagingRequired: true,
            deletionJournal: h.journal, deletionJournalRequired: true
        )
        let first = NewWalkRecord.sample()
        let second = NewWalkRecord.sample()
        let draft = WalkEngineCheckpoint.sample(id: UUID(), startDate: first.startDate)
        _ = try repository.complete(first)
        _ = try repository.complete(second)
        try repository.saveDraft(draft)
        let firstRecord = try #require(
            try h.source.mainContext.fetch(
                FetchDescriptor<WalkRecord>(predicate: #Predicate { $0.id == first.id })
            ).first)
        let healthID = UUID()
        firstRecord.healthKitWorkoutUUID = healthID
        try h.source.mainContext.save()
        try repository.deleteWalk(id: first.id)
        var markers = try h.ledger.state().deletedIdentities
        #expect(markers.contains(.walk(first.id)))
        #expect(markers.contains(.healthWorkout(healthID)))
        #expect(!markers.contains(.walk(second.id)))
        try repository.deleteAllWalks()
        markers = try h.ledger.state().deletedIdentities
        #expect(markers.contains(.walk(second.id)))
        #expect(!markers.contains(.walk(draft.id)))
        #expect(
            try h.journalContainer.mainContext.fetchCount(FetchDescriptor<PendingWalkDeletion>())
                == 0)
    }

    @Test
    func interruptedOperationConfirmsOnlySourceRecordsActuallyDeleted() throws {
        let h = try Harness()
        let repository = SwiftDataWalkRepository(modelContainer: h.source)
        let removed = NewWalkRecord.sample()
        let retained = NewWalkRecord.sample()
        _ = try repository.complete(removed)
        _ = try repository.complete(retained)
        let operation = try h.journal.prepare([
            WalkDeletionIntent(walkID: removed.id, healthWorkoutID: nil),
            WalkDeletionIntent(walkID: retained.id, healthWorkoutID: nil),
        ])
        #expect(operation != nil)
        #expect(try h.ledger.state().deletedIdentities.isEmpty)
        try repository.deleteWalk(id: removed.id)

        // Simulate a relaunch after the source commit but before journal cleanup.
        let reopened = WalkDeletionJournal(
            container: h.journalContainer, sourceContainer: h.source, ledger: h.ledger
        )
        try reopened.recoverPending()
        let markers = try h.ledger.state().deletedIdentities
        #expect(markers.contains(.walk(removed.id)))
        #expect(!markers.contains(.walk(retained.id)))
        try reopened.recoverPending()
        #expect(try h.ledger.state().deletedIdentities == markers)
    }

    @Test
    func interruptedOperationBeforeSourceDeletionDoesNotPublishMarker() throws {
        let h = try Harness()
        let repository = SwiftDataWalkRepository(modelContainer: h.source)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        _ = try h.journal.prepare([WalkDeletionIntent(walkID: sample.id, healthWorkoutID: nil)])
        try h.journal.recoverPending()
        #expect(try h.ledger.state().deletedIdentities.isEmpty)
        #expect(try repository.fetchDetail(id: sample.id) != nil)
    }

    @Test
    func pendingIntentSurvivesDiskReopenAfterSourceDeletion() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-journal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journalURL = directory.appending(path: "journal.store")
        let ledgerURL = directory.appending(path: "ledger.store")
        let source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: source)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        do {
            let ledger = CompletedWalkSyncLedger(
                container: try CompletedWalkSyncLedgerContainer.make(url: ledgerURL))
            let journal = WalkDeletionJournal(
                container: try WalkDeletionJournalContainer.make(url: journalURL),
                sourceContainer: source, ledger: ledger
            )
            _ = try journal.prepare([WalkDeletionIntent(walkID: sample.id, healthWorkoutID: nil)])
            try repository.deleteWalk(id: sample.id)
        }
        let ledger = CompletedWalkSyncLedger(
            container: try CompletedWalkSyncLedgerContainer.make(url: ledgerURL))
        let journal = WalkDeletionJournal(
            container: try WalkDeletionJournalContainer.make(url: journalURL),
            sourceContainer: source, ledger: ledger
        )
        try journal.recoverPending()
        #expect(try ledger.state().deletedIdentities.contains(.walk(sample.id)))
    }

    @Test
    func retentionDeletesOnlyJournaledWalksAndConfirmsTheirMarkers() async throws {
        let h = try Harness()
        let repository = SwiftDataWalkRepository(modelContainer: h.source)
        let older = NewWalkRecord.sample(startDate: Date(timeIntervalSince1970: 1_000_000))
        let other = NewWalkRecord.sample(startDate: Date(timeIntervalSince1970: 1_000_000))
        _ = try repository.complete(older)
        _ = try repository.complete(other)
        let operation = try h.journal.prepare([
            WalkDeletionIntent(walkID: older.id, healthWorkoutID: nil)
        ])
        let source = h.source
        let removed = try await Task.detached {
            let worker = WalkRetentionWorker(modelContainer: source)
            return try await worker.deleteCompletedWalks(
                endingBefore: Date(timeIntervalSince1970: 2_000_000), eligibleIDs: [older.id]
            )
        }.value
        try h.journal.resolve(operation)
        #expect(removed == [older.id])
        let markers = try h.ledger.state().deletedIdentities
        #expect(markers.contains(.walk(older.id)))
        #expect(!markers.contains(.walk(other.id)))
        #expect(try repository.fetchDetail(id: other.id) != nil)
    }

    @Test
    func journalUnavailableLeavesOriginalWalkUntouched() throws {
        let source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(
            modelContainer: source, deletionJournalRequired: true)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        #expect(throws: SwiftDataWalkRepository.StagingError.self) {
            try repository.deleteWalk(id: sample.id)
        }
        #expect(try repository.fetchDetail(id: sample.id) != nil)
    }

    @Test
    func stagingFailureCancelsIntentWithoutPublishingDeletion() throws {
        let h = try Harness()
        let repository = SwiftDataWalkRepository(
            modelContainer: h.source, stagingRequired: true,
            deletionJournal: h.journal, deletionJournalRequired: true
        )
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        #expect(throws: SwiftDataWalkRepository.StagingError.self) {
            try repository.deleteWalk(id: sample.id)
        }
        #expect(try repository.fetchDetail(id: sample.id) != nil)
        #expect(try h.ledger.state().deletedIdentities.isEmpty)
        #expect(
            try h.journalContainer.mainContext.fetchCount(FetchDescriptor<PendingWalkDeletion>())
                == 0)
    }

    @Test
    func recoveryAfterLedgerCommitIsIdempotent() throws {
        let h = try Harness()
        let repository = SwiftDataWalkRepository(modelContainer: h.source)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        _ = try h.journal.prepare([WalkDeletionIntent(walkID: sample.id, healthWorkoutID: nil)])
        try repository.deleteWalk(id: sample.id)
        let deletion = CompletedWalkSyncDeletion(walkID: sample.id)
        _ = try h.ledger.merge([], deletions: [deletion], retentionCutoff: .distantPast)
        try h.journal.recoverPending()
        #expect(try h.ledger.state().deletedIdentities == [.walk(sample.id)])
        #expect(
            try h.journalContainer.mainContext.fetchCount(FetchDescriptor<PendingWalkDeletion>())
                == 0)
    }
}

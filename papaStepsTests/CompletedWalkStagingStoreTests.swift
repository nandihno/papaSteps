import Foundation
import SwiftData
import Testing

@testable import papaSteps

@MainActor
struct CompletedWalkStagingStoreTests {
    @Test
    func repositoryStagesUpdatesAndRemovesDeletedWalks() async throws {
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let staged = try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
        let store = CompletedWalkStagingStore(container: staged)
        let repository = SwiftDataWalkRepository(modelContainer: local, stagingStore: store)
        let sample = NewWalkRecord.sample()
        let draft = WalkEngineCheckpoint.sample(id: UUID(), startDate: sample.startDate)
        try repository.saveDraft(draft)
        _ = try repository.complete(sample)
        #expect(try store.snapshot(id: draft.id) == nil)
        #expect(try store.snapshot(id: sample.id)?.trackPoints == sample.trackPoints)

        try repository.updateHealthEnrichmentStatus(
            id: sample.id, status: .failed, errorMessage: "test")
        #expect(try store.snapshot(id: sample.id)?.healthEnrichmentError == "test")
        try repository.deleteWalk(id: sample.id)
        #expect(try store.snapshot(id: sample.id) == nil)
        #expect(try repository.fetchRecoverableDraft()?.id == draft.id)
        try await repository.reconcileStaging()
        #expect(try store.snapshot(id: sample.id) == nil)

        let another = NewWalkRecord.sample()
        _ = try repository.complete(another)
        try repository.deleteAllWalks()
        #expect(try store.snapshot(id: another.id) == nil)
        #expect(try repository.fetchRecoverableDraft() == nil)
    }

    @Test
    func reconciliationBackfillsExistingCompletedWalksAndRemovesOrphans() async throws {
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let staged = try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
        let store = CompletedWalkStagingStore(container: staged)
        let repository = SwiftDataWalkRepository(modelContainer: local, stagingStore: store)
        let sample = NewWalkRecord.sample()
        let oldRepository = SwiftDataWalkRepository(modelContainer: local)
        _ = try oldRepository.complete(sample)
        #expect(try store.snapshot(id: sample.id) == nil)
        try await repository.reconcileStaging()
        #expect(try store.snapshot(id: sample.id) != nil)
        try oldRepository.deleteWalk(id: sample.id)
        try await repository.reconcileStaging()
        #expect(try store.snapshot(id: sample.id) == nil)
    }

    @Test
    func unavailableRequiredStoreDoesNotBlockRecordingOrPretendToDelete() throws {
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: local, stagingRequired: true)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        #expect(throws: SwiftDataWalkRepository.StagingError.self) {
            try repository.deleteAllWalks()
        }
        #expect(try repository.fetchDetail(id: sample.id) != nil)
    }

    @Test
    func expirationRemovesOnlyOldStagedWalks() throws {
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let staged = try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
        let store = CompletedWalkStagingStore(container: staged)
        let repository = SwiftDataWalkRepository(modelContainer: local, stagingStore: store)
        let older = NewWalkRecord.sample(startDate: Date(timeIntervalSince1970: 1_000_000))
        let newer = NewWalkRecord.sample(startDate: Date(timeIntervalSince1970: 2_000_000))
        _ = try repository.complete(older)
        _ = try repository.complete(newer)
        try store.removeExpired(before: Date(timeIntervalSince1970: 1_500_000))
        #expect(try store.snapshot(id: older.id) == nil)
        #expect(try store.snapshot(id: newer.id) != nil)
    }

    @Test
    func stagesCompletedWalkAndRoutesButNeverDrafts() throws {
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: local)
        let sample = NewWalkRecord.sample()
        _ = try repository.complete(sample)
        let draft = WalkEngineCheckpoint.sample(id: UUID(), startDate: sample.startDate)
        try repository.saveDraft(draft)

        let records = try local.mainContext.fetch(FetchDescriptor<WalkRecord>())
        let completed = try #require(records.first { $0.id == sample.id })
        let unfinished = try #require(records.first { $0.id == draft.id })
        let container = try CompletedWalkStagingContainer.make(isStoredInMemoryOnly: true)
        let store = CompletedWalkStagingStore(container: container)

        #expect(try store.stage(unfinished) == false)
        #expect(try store.snapshot(id: draft.id) == nil)
        #expect(try store.stage(completed))
        let snapshot = try #require(try store.snapshot(id: sample.id))
        #expect(snapshot.id == sample.id)
        #expect(snapshot.endDate == sample.endDate)
        #expect(snapshot.trackPoints == sample.trackPoints)
        #expect(snapshot.formatVersion == 1)

        unfinished.finalizationStatus = .interrupted
        #expect(try store.stage(unfinished) == false)
        unfinished.finalizationStatus = .finalizing
        #expect(try store.stage(unfinished) == false)
        unfinished.finalizationStatus = .completed
        #expect(try store.stage(unfinished) == false)  // Missing end date.
        #expect(try store.snapshot(id: draft.id) == nil)
    }

    @Test
    func stagedWalkSurvivesReopeningAndCanBeUpdated() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-staging-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "completed.store")
        let local = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let sample = NewWalkRecord.sample()
        _ = try SwiftDataWalkRepository(modelContainer: local).complete(sample)
        let record = try #require(try local.mainContext.fetch(FetchDescriptor<WalkRecord>()).first)
        record.healthStepSourceIdentifier = "example.source"
        record.healthKitWorkoutUUID = UUID()

        do {
            let container = try CompletedWalkStagingContainer.make(url: url)
            let store = CompletedWalkStagingStore(container: container)
            #expect(try store.stage(record))
            record.healthStepSourceIdentifier = "updated.source"
            #expect(try store.stage(record))
        }

        let reopened = try CompletedWalkStagingContainer.make(url: url)
        let store = CompletedWalkStagingStore(container: reopened)
        let snapshot = try #require(try store.snapshot(id: sample.id))
        #expect(snapshot.healthStepSourceIdentifier == "updated.source")
        #expect(snapshot.healthKitWorkoutUUID == record.healthKitWorkoutUUID)
        #expect(snapshot.trackPoints == sample.trackPoints)
        #expect(try reopened.mainContext.fetchCount(FetchDescriptor<StagedCompletedWalk>()) == 1)
    }
}

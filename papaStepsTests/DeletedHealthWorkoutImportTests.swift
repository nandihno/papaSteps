import Foundation
import Testing

@testable import papaSteps

@MainActor
struct DeletedHealthWorkoutImportTests {
    nonisolated private static let now = Date(timeIntervalSince1970: 1_800_100_000)

    @MainActor private struct Harness {
        let repository: SwiftDataWalkRepository
        let journal: WalkDeletionJournal
        let client: FakeHealthCapabilityClient
        let healthStore: WalkHealthStore
        let preferences: FakeHealthPreferences

        init() throws {
            let source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
            let ledger = CompletedWalkSyncLedger(
                container: try CompletedWalkSyncLedgerContainer.make(isStoredInMemoryOnly: true)
            )
            journal = WalkDeletionJournal(
                container: try WalkDeletionJournalContainer.make(isStoredInMemoryOnly: true),
                sourceContainer: source, ledger: ledger
            )
            repository = SwiftDataWalkRepository(
                modelContainer: source, deletionJournal: journal, deletionJournalRequired: true
            )
            client = FakeHealthCapabilityClient()
            preferences = FakeHealthPreferences(
                insightsRequested: true,
                workoutAutoImportEnabled: true,
                workoutAutoImportSince: DeletedHealthWorkoutImportTests.now.addingTimeInterval(
                    -86_400)
            )
            healthStore = WalkHealthStore(
                client: client, preferences: preferences, repository: repository)
        }
    }

    private func workout() -> HealthWalkingWorkout {
        let start = Self.now.addingTimeInterval(-3_600)
        return HealthWalkingWorkout(
            id: UUID(), startDate: start, endDate: start.addingTimeInterval(600),
            movingDuration: 540, distanceMeters: 800, sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health", timeZoneIdentifier: "UTC"
        )
    }

    @Test
    func deletedWorkoutIsNotAutomaticallyImportedButNewWorkoutsStillAre() async throws {
        let h = try Harness()
        let deleted = workout()
        let newWorkout = workout()
        let payload = HealthWalkingWorkoutImport(workout: deleted, routePoints: [])
        let imported = try h.repository.importHealthWorkout(
            payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC"
        )
        try h.repository.deleteWalk(id: imported.id)
        h.client.walkingWorkoutCandidates = [deleted, newWorkout]
        h.client.walkingWorkoutImports[deleted.id] = payload
        h.client.walkingWorkoutImports[newWorkout.id] = HealthWalkingWorkoutImport(
            workout: newWorkout, routePoints: []
        )
        let importer = HealthWorkoutAutoImporter(
            client: h.client, repository: h.repository, healthStore: h.healthStore,
            preferences: h.preferences, now: { Self.now }, fallbackTimeZoneIdentifier: { "UTC" }
        )
        await importer.runCatchUpPass()
        #expect(try h.repository.fetchSummaries().count == 1)
        #expect(
            try h.repository.importedHealthWorkoutIDs(in: [deleted.id, newWorkout.id]) == [
                newWorkout.id
            ])
        #expect(h.client.walkingWorkoutImportRequestCount == 1)
        #expect(throws: SwiftDataWalkRepository.ImportError.self) {
            try h.repository.importHealthWorkout(
                payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC")
        }
    }

    @Test
    func manualImportShowsDeletedWorkoutAndPreventsSelection() async throws {
        let h = try Harness()
        let deleted = workout()
        let payload = HealthWalkingWorkoutImport(workout: deleted, routePoints: [])
        let imported = try h.repository.importHealthWorkout(
            payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC"
        )
        try h.repository.deleteWalk(id: imported.id)
        h.client.walkingWorkoutCandidates = [deleted]
        h.client.walkingWorkoutImports[deleted.id] = payload
        let store = HealthWorkoutImportStore(
            client: h.client, repository: h.repository, healthStore: h.healthStore,
            now: { Self.now }, fallbackTimeZoneIdentifier: { "UTC" }
        )
        await store.load()
        let item = try #require(store.items.first)
        #expect(item.isDeleted)
        #expect(!item.isImported)
        #expect(!item.isSelectable)
        store.toggleSelection(id: deleted.id)
        store.selectAllAvailable()
        #expect(store.selectedIDs.isEmpty)
        #expect(await store.importSelected() == 0)
    }

    @Test
    func pendingDeletionTemporarilySuppressesImportUntilCancelled() throws {
        let h = try Harness()
        let walkingWorkout = workout()
        let payload = HealthWalkingWorkoutImport(workout: walkingWorkout, routePoints: [])
        let imported = try h.repository.importHealthWorkout(
            payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC"
        )
        let operation = try h.journal.prepare([
            WalkDeletionIntent(walkID: imported.id, healthWorkoutID: walkingWorkout.id)
        ])
        #expect(
            try h.repository.deletedHealthWorkoutIDs(in: [walkingWorkout.id]) == [walkingWorkout.id]
        )
        #expect(throws: SwiftDataWalkRepository.ImportError.self) {
            try h.repository.importHealthWorkout(
                payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC")
        }
        try h.journal.resolve(operation)
        #expect(try h.repository.deletedHealthWorkoutIDs(in: [walkingWorkout.id]).isEmpty)
        let repaired = try h.repository.importHealthWorkout(
            payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC"
        )
        #expect(repaired.id == imported.id)
    }

    @Test
    func missingRequiredJournalDoesNotImportWithoutCheckingMarkers() throws {
        let source = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(
            modelContainer: source, deletionJournalRequired: true)
        let walkingWorkout = workout()
        let payload = HealthWalkingWorkoutImport(workout: walkingWorkout, routePoints: [])
        #expect(throws: SwiftDataWalkRepository.StagingError.self) {
            try repository.importHealthWorkout(
                payload, importedAt: Self.now, fallbackTimeZoneIdentifier: "UTC"
            )
        }
        #expect(try repository.fetchSummaries().isEmpty)
    }
}

import Foundation
import SwiftData
import Testing
@testable import papaSteps

@MainActor
struct WalkRepositoryTests {
    @Test
    func repeatedRoutePointIDsAreStoredOnce() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let points = NewWalkRecord.sample(startDate: start).trackPoints
        let summary = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: watchWorkout(start: start),
                routePoints: points + points
            ),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )

        let detail = try #require(try repository.fetchDetail(id: summary.id))
        #expect(detail.trackPoints.count == points.count)
        #expect(Set(detail.trackPoints.map(\.id)) == Set(points.map(\.id)))
    }

    @Test
    func inMemoryRepositoryCreatesFetchesAndCascadeDeletesWalk() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let sample = NewWalkRecord.sample()

        let inserted = try repository.insert(sample)
        let fetched = try repository.fetchSummaries()

        #expect(inserted.id == sample.id)
        #expect(fetched == [inserted])
        #expect(
            try container.mainContext.fetchCount(
                FetchDescriptor<WalkTrackPoint>()
            ) == sample.trackPoints.count
        )

        try repository.deleteWalk(id: sample.id)

        #expect(try repository.fetchSummaries().isEmpty)
        #expect(
            try container.mainContext.fetchCount(
                FetchDescriptor<WalkTrackPoint>()
            ) == 0
        )
    }

    @Test
    func deletingAllLocalWalkDataCascadesToEverySavedTrackPoint() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        _ = try repository.insert(NewWalkRecord.sample())
        _ = try repository.insert(NewWalkRecord.sample())
        let draft = WalkEngineCheckpoint.sample(
            id: UUID(),
            startDate: Date(timeIntervalSince1970: 1_800_000_000)
        )
        try repository.saveDraft(draft)

        try repository.deleteAllWalks()

        #expect(try repository.fetchSummaries().isEmpty)
        #expect(try repository.fetchRecoverableDraft() == nil)
        #expect(
            try container.mainContext.fetchCount(
                FetchDescriptor<WalkTrackPoint>()
            ) == 0
        )
    }

    @Test
    func schemaStartsAtVersionOne() {
        #expect(PapaStepsSchemaV1.versionIdentifier == Schema.Version(1, 0, 0))
        #expect(PapaStepsSchemaV2.versionIdentifier == Schema.Version(2, 0, 0))
        #expect(PapaStepsSchemaV3.versionIdentifier == Schema.Version(3, 0, 0))
        #expect(PapaStepsSchemaV4.versionIdentifier == Schema.Version(4, 0, 0))
        #expect(PapaStepsSchemaV5.versionIdentifier == Schema.Version(5, 0, 0))
        #expect(PapaStepsMigrationPlan.schemas.count == 5)
        #expect(PapaStepsMigrationPlan.stages.count == 4)
    }

    @Test
    func versionOneStoreMigratesThroughVersionFiveWithoutLosingTheWalk() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-migration-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: storeURL) }

        try createVersionOneStore(at: storeURL)

        let schema = Schema(versionedSchema: PapaStepsSchemaV5.self)
        let configuration = ModelConfiguration(
            "migration-test",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let migratedContainer = try ModelContainer(
            for: schema,
            migrationPlan: PapaStepsMigrationPlan.self,
            configurations: configuration
        )
        let records = try migratedContainer.mainContext.fetch(
            FetchDescriptor<PapaStepsSchemaV5.WalkRecord>()
        )
        let migrated = try #require(records.first)

        #expect(records.count == 1)
        #expect(migrated.timeZoneIdentifier == "Australia/Melbourne")
        #expect(migrated.routeQualityReason == nil)
        #expect(migrated.recoveryState == nil)
        #expect(migrated.healthWorkoutExportStatusRawValue == nil)
        #expect(migrated.healthStepSourceIdentifier == nil)
        #expect(migrated.originRawValue == nil)
    }

    @Test
    func versionTwoStoreMigratesToVersionFiveWithoutLosingPhaseTwoMetadata() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-v2-migration-\(UUID().uuidString).store")
        defer { try? FileManager.default.removeItem(at: storeURL) }

        try createVersionTwoStore(at: storeURL)

        let schema = Schema(versionedSchema: PapaStepsSchemaV5.self)
        let configuration = ModelConfiguration(
            "migration-test",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: schema,
            migrationPlan: PapaStepsMigrationPlan.self,
            configurations: configuration
        )
        let migrated = try #require(
            container.mainContext.fetch(
                FetchDescriptor<PapaStepsSchemaV5.WalkRecord>()
            ).first
        )

        #expect(migrated.routeQualityReason == .reducedAccuracy)
        #expect(migrated.recoveryState == .active)
        #expect(migrated.healthWorkoutExportStatusRawValue == nil)
        #expect(migrated.heartRateSourceIdentifier == nil)
        #expect(migrated.originRawValue == nil)
    }

    @Test
    func importedWorkoutKeepsItsHeartRateZoneBreakdown() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let zones = WalkHeartRateZones(
            source: .user,
            zones: [
                // Open at the bottom, as the lowest zone always is.
                WalkHeartRateZone(
                    index: 1,
                    minimumBeatsPerMinute: nil,
                    maximumBeatsPerMinute: 110,
                    duration: 120
                ),
                WalkHeartRateZone(
                    index: 2,
                    minimumBeatsPerMinute: 110,
                    maximumBeatsPerMinute: 130,
                    duration: 480
                ),
                // Open at the top, and never reached on this walk.
                WalkHeartRateZone(
                    index: 3,
                    minimumBeatsPerMinute: 130,
                    maximumBeatsPerMinute: nil,
                    duration: 0
                )
            ]
        )
        let summary = try repository.importHealthWorkout(
            zoneWorkoutPayload(start: start, zones: zones),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let detail = try #require(try repository.fetchDetail(id: summary.id))
        let stored = try #require(detail.heartRateZones)

        #expect(stored == zones)
        #expect(stored.source == .user)
        // Only the time actually measured, not the walk's whole duration.
        #expect(stored.coveredDuration == 600)
    }

    @Test
    func zonesRecordingNoTimeAreNotStoredAsAMeasurement() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let emptyZones = WalkHeartRateZones(
            source: .system,
            zones: [
                WalkHeartRateZone(
                    index: 1,
                    minimumBeatsPerMinute: nil,
                    maximumBeatsPerMinute: 110,
                    duration: 0
                ),
                WalkHeartRateZone(
                    index: 2,
                    minimumBeatsPerMinute: 110,
                    maximumBeatsPerMinute: nil,
                    duration: 0
                )
            ]
        )
        let summary = try repository.importHealthWorkout(
            zoneWorkoutPayload(start: start, zones: emptyZones),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let detail = try #require(try repository.fetchDetail(id: summary.id))

        #expect(detail.heartRateZones == nil)
    }

    @Test
    func workoutWithoutZonesStoresNone() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let summary = try repository.importHealthWorkout(
            zoneWorkoutPayload(start: start, zones: nil),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let detail = try #require(try repository.fetchDetail(id: summary.id))

        #expect(detail.heartRateZones == nil)
    }

    private func zoneWorkoutPayload(
        start: Date,
        zones: WalkHeartRateZones?
    ) -> HealthWalkingWorkoutImport {
        HealthWalkingWorkoutImport(
            workout: HealthWalkingWorkout(
                id: UUID(),
                startDate: start,
                endDate: start.addingTimeInterval(720),
                movingDuration: 660,
                distanceMeters: 910,
                sourceName: "Apple Watch",
                sourceBundleIdentifier: "com.apple.health",
                timeZoneIdentifier: "Australia/Melbourne",
                heartRateZones: zones
            ),
            routePoints: []
        )
    }

    @Test
    func insertingTheSameCompletedWalkTwiceIsIdempotent() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let sample = NewWalkRecord.sample()

        let first = try repository.insert(sample)
        let second = try repository.insert(sample)

        #expect(first == second)
        #expect(try repository.fetchSummaries().count == 1)
    }

    @Test
    func importingHealthWorkoutIsIdempotentAndPreservesProvenance() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workoutID = UUID()
        let workout = HealthWalkingWorkout(
            id: workoutID,
            startDate: start,
            endDate: start.addingTimeInterval(720),
            movingDuration: 660,
            distanceMeters: 910,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        let payload = HealthWalkingWorkoutImport(
            workout: workout,
            routePoints: NewWalkRecord.sample(startDate: start).trackPoints
        )

        let first = try repository.importHealthWorkout(
            payload,
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let second = try repository.importHealthWorkout(
            payload,
            importedAt: start.addingTimeInterval(2_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let fetchedDetail = try repository.fetchDetail(id: first.id)
        let detail = try #require(fetchedDetail)

        #expect(first == second)
        #expect(try repository.fetchSummaries().count == 1)
        #expect(first.origin == .appleHealth)
        #expect(first.healthSourceName == "Apple Watch")
        #expect(first.distanceSource == .health)
        #expect(first.displayDistance == 910)
        #expect(detail.healthKitWorkoutUUID == workoutID)
        #expect(detail.healthSourceBundleIdentifier == "com.apple.health")
        #expect(detail.summary.timeZoneIdentifier == "Australia/Melbourne")
        #expect(
            try repository.importedHealthWorkoutIDs(in: [workoutID, UUID()])
                == [workoutID]
        )
    }

    @Test
    func awaitingRouteOnlyReturnsRequestedImportedWalksWithoutPoints() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-route-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: PapaStepsSchemaV5.self)
        let configuration = ModelConfiguration(
            "route-check", schema: schema,
            url: directory.appending(path: "walks.store"), cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: configuration)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let empty = zoneWorkoutPayload(start: start, zones: nil)
        let routedWorkout = zoneWorkoutPayload(start: start, zones: nil).workout
        let unrequested = zoneWorkoutPayload(start: start, zones: nil)
        for payload in [
            empty,
            HealthWalkingWorkoutImport(
                workout: routedWorkout,
                routePoints: NewWalkRecord.sample(startDate: start).trackPoints
            ),
            unrequested
        ] {
            try repository.importHealthWorkout(
                payload, importedAt: start, fallbackTimeZoneIdentifier: "UTC"
            )
        }

        #expect(try repository.healthWorkoutIDsAwaitingRoute(in: []) == [])
        #expect(
            try repository.healthWorkoutIDsAwaitingRoute(
                in: [empty.workout.id, routedWorkout.id, UUID()]
            ) == [empty.workout.id]
        )

        // Older records may have a route even if their saved counts are zero.
        let routedID = routedWorkout.id
        let routedRecord = try #require(container.mainContext.fetch(
            FetchDescriptor<WalkRecord>(
                predicate: #Predicate { $0.healthKitWorkoutUUID == routedID }
            )
        ).first)
        routedRecord.acceptedPointCount = 0
        try container.mainContext.save()
        #expect(try repository.healthWorkoutIDsAwaitingRoute(in: [routedID]).isEmpty)

        // A Health-linked papaSteps recording must not be treated as an import.
        let local = WalkRecord(
            id: UUID(), createdAt: start, startDate: start, timeZoneIdentifier: "UTC"
        )
        let localWorkoutID = UUID()
        local.healthKitWorkoutUUID = localWorkoutID
        container.mainContext.insert(local)
        try container.mainContext.save()
        #expect(try repository.healthWorkoutIDsAwaitingRoute(in: [localWorkoutID]).isEmpty)
    }

    @Test
    func watchWorkoutElevationGainIsImportedAsRecordedNotAsAnEstimate() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let payload = HealthWalkingWorkoutImport(
            workout: watchWorkout(start: start, elevationAscendedMeters: 86.4),
            routePoints: NewWalkRecord.sample(startDate: start).trackPoints
        )

        let summary = try repository.importHealthWorkout(
            payload,
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let detail = try #require(try repository.fetchDetail(id: summary.id))

        #expect(detail.elevationGain == 86.4)
        // The watch measured it barometrically, so History must not label it
        // "Estimated from GPS" the way a route-derived figure would be.
        #expect(detail.altitudeSource == .barometer)
        #expect(detail.altitudeQuality == .good)
    }

    @Test
    func reimportRepairsAWalkStoredBeforeElevationWasRead() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workoutID = UUID()
        let routePoints = NewWalkRecord.sample(startDate: start).trackPoints

        let withoutElevation = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: watchWorkout(id: workoutID, start: start),
                routePoints: routePoints
            ),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        #expect(try repository.fetchDetail(id: withoutElevation.id)?.elevationGain == nil)

        let repaired = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: watchWorkout(
                    id: workoutID,
                    start: start,
                    elevationAscendedMeters: 52
                ),
                routePoints: routePoints
            ),
            importedAt: start.addingTimeInterval(2_000),
            fallbackTimeZoneIdentifier: "UTC"
        )

        #expect(repaired.id == withoutElevation.id)
        #expect(try repository.fetchSummaries().count == 1)
        #expect(try repository.fetchDetail(id: repaired.id)?.elevationGain == 52)
    }

    @Test
    func workoutWithoutElevationMetadataNeverFabricatesAGain() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)

        let summary = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: watchWorkout(start: start),
                routePoints: NewWalkRecord.sample(startDate: start).trackPoints
            ),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        let detail = try #require(try repository.fetchDetail(id: summary.id))

        #expect(detail.elevationGain == nil)
        #expect(detail.altitudeQuality == .unavailable)
    }

    private func watchWorkout(
        id: UUID = UUID(),
        start: Date,
        elevationAscendedMeters: Double? = nil
    ) -> HealthWalkingWorkout {
        HealthWalkingWorkout(
            id: id,
            startDate: start,
            endDate: start.addingTimeInterval(720),
            movingDuration: 660,
            distanceMeters: 910,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne",
            elevationAscendedMeters: elevationAscendedMeters
        )
    }

    @Test
    func healthEnrichmentUpdatesProvenanceWithoutReplacingGoodLocalTotals() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let sample = NewWalkRecord.sample()
        _ = try repository.insert(sample)
        let date = sample.endDate.addingTimeInterval(60)
        let enrichment = WalkHealthEnrichment(
            heartRate: HealthMetricResult(
                value: 86,
                sampleCount: 4,
                coveredDuration: 300,
                quality: .degraded,
                sourceIdentifier: "watch",
                sourceName: "Apple Watch"
            ),
            walkingAsymmetry: .unavailable,
            steps: HealthMetricResult(
                value: 1_080,
                sampleCount: 8,
                coveredDuration: 540,
                quality: .good,
                sourceIdentifier: "iphone",
                sourceName: "iPhone"
            ),
            distance: HealthMetricResult(
                value: 790,
                sampleCount: 8,
                coveredDuration: 540,
                quality: .good,
                sourceIdentifier: "iphone",
                sourceName: "iPhone"
            ),
            enrichedAt: date
        )

        let detail = try repository.applyHealthEnrichment(
            id: sample.id,
            enrichment: enrichment
        )

        #expect(detail?.averageHeartRate == 86)
        #expect(detail?.heartRateSourceName == "Apple Watch")
        #expect(detail?.healthSteps == 1_080)
        #expect(detail?.healthStepSourceIdentifier == "iphone")
        #expect(detail?.summary.displaySteps == sample.motionSteps)
        #expect(detail?.summary.stepSource == .motion)
        #expect(detail?.summary.displayDistance == sample.routeDistance)
        #expect(detail?.summary.distanceSource == .route)
        #expect(detail?.healthEnrichmentStatus == .completed)
        #expect(try repository.fetchSummaries().count == 1)
    }

    @Test
    func healthEnrichmentPreservesImportedWorkoutDistanceWhenSamplesAreNonAuthoritativeOrMissing() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = HealthWalkingWorkout(
            id: UUID(),
            startDate: start,
            endDate: start.addingTimeInterval(5_417),
            movingDuration: 5_415,
            distanceMeters: 7_370,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        let imported = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(workout: workout, routePoints: []),
            importedAt: start.addingTimeInterval(6_000),
            fallbackTimeZoneIdentifier: "UTC"
        )

        let looseSampleEnrichment = WalkHealthEnrichment(
            heartRate: .unavailable,
            walkingAsymmetry: .unavailable,
            steps: HealthMetricResult(
                value: 10_571,
                sampleCount: 10,
                coveredDuration: 5_400,
                quality: .good,
                sourceIdentifier: "iphone",
                sourceName: "iPhone"
            ),
            distance: HealthMetricResult(
                value: 5_600,
                sampleCount: 10,
                coveredDuration: 5_400,
                quality: .good,
                sourceIdentifier: "iphone",
                sourceName: "iPhone",
                isAuthoritative: false
            ),
            enrichedAt: start.addingTimeInterval(6_100)
        )
        let afterLoose = try #require(
            try repository.applyHealthEnrichment(id: imported.id, enrichment: looseSampleEnrichment)
        )
        #expect(afterLoose.summary.displayDistance == 7_370)
        #expect(afterLoose.healthDistance == 7_370)
        #expect(afterLoose.healthDistanceSourceName == "Apple Watch")
        #expect(afterLoose.summary.displaySteps == 10_571)

        let emptyEnrichment = WalkHealthEnrichment(
            heartRate: .unavailable,
            walkingAsymmetry: .unavailable,
            steps: .unavailable,
            distance: .unavailable,
            enrichedAt: start.addingTimeInterval(6_200)
        )
        let afterEmpty = try #require(
            try repository.applyHealthEnrichment(id: imported.id, enrichment: emptyEnrichment)
        )
        #expect(afterEmpty.summary.displayDistance == 7_370)
        #expect(afterEmpty.healthDistance == 7_370)
    }

    @Test
    func authoritativeHealthEnrichmentUpdatesStaleImportedDistanceAndAverageSpeed() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = HealthWalkingWorkout(
            id: UUID(),
            startDate: start,
            endDate: start.addingTimeInterval(5_417),
            movingDuration: 5_415,
            distanceMeters: 5_600,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        let imported = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(workout: workout, routePoints: []),
            importedAt: start.addingTimeInterval(6_000),
            fallbackTimeZoneIdentifier: "UTC"
        )

        let authoritativeEnrichment = WalkHealthEnrichment(
            heartRate: .unavailable,
            walkingAsymmetry: .unavailable,
            steps: .unavailable,
            distance: HealthMetricResult(
                value: 7_370,
                sampleCount: 1,
                coveredDuration: 5_415,
                quality: .good,
                sourceIdentifier: "com.apple.health",
                sourceName: "Apple Watch",
                isAuthoritative: true
            ),
            enrichedAt: start.addingTimeInterval(6_100)
        )
        let updated = try #require(
            try repository.applyHealthEnrichment(id: imported.id, enrichment: authoritativeEnrichment)
        )
        #expect(updated.summary.displayDistance == 7_370)
        #expect(updated.healthDistance == 7_370)
        #expect(updated.summary.averageSpeed == 7_370.0 / 5_415.0)
    }

    @Test
    func importedWorkoutWithoutDistanceFallsBackToNonAuthoritativeEnrichmentDistance() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workout = HealthWalkingWorkout(
            id: UUID(),
            startDate: start,
            endDate: start.addingTimeInterval(720),
            movingDuration: 660,
            distanceMeters: nil,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        let imported = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(workout: workout, routePoints: []),
            importedAt: start.addingTimeInterval(1_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        #expect(imported.displayDistance == nil)

        let enrichment = WalkHealthEnrichment(
            heartRate: .unavailable,
            walkingAsymmetry: .unavailable,
            steps: .unavailable,
            distance: HealthMetricResult(
                value: 850,
                sampleCount: 5,
                coveredDuration: 600,
                quality: .good,
                sourceIdentifier: "iphone",
                sourceName: "iPhone",
                isAuthoritative: false
            ),
            enrichedAt: start.addingTimeInterval(1_100)
        )
        let updated = try #require(
            try repository.applyHealthEnrichment(id: imported.id, enrichment: enrichment)
        )
        #expect(updated.summary.displayDistance == 850)
        #expect(updated.summary.distanceSource == .health)
        #expect(updated.healthDistance == 850)
    }

    @Test
    func reimportRepairsMismatchedStoredDistanceAndRecomputesAverageSpeed() throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let workoutID = UUID()
        let routePoints = NewWalkRecord.sample(startDate: start).trackPoints

        let corrupted = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: HealthWalkingWorkout(
                    id: workoutID,
                    startDate: start,
                    endDate: start.addingTimeInterval(5_417),
                    movingDuration: 5_415,
                    distanceMeters: 5_600,
                    sourceName: "Apple Watch",
                    sourceBundleIdentifier: "com.apple.health",
                    timeZoneIdentifier: "Australia/Melbourne"
                ),
                routePoints: routePoints
            ),
            importedAt: start.addingTimeInterval(6_000),
            fallbackTimeZoneIdentifier: "UTC"
        )
        #expect(corrupted.displayDistance == 5_600)

        let repaired = try repository.importHealthWorkout(
            HealthWalkingWorkoutImport(
                workout: HealthWalkingWorkout(
                    id: workoutID,
                    startDate: start,
                    endDate: start.addingTimeInterval(5_417),
                    movingDuration: 5_415,
                    distanceMeters: 7_370,
                    sourceName: "Apple Watch",
                    sourceBundleIdentifier: "com.apple.health",
                    timeZoneIdentifier: "Australia/Melbourne"
                ),
                routePoints: routePoints
            ),
            importedAt: start.addingTimeInterval(7_000),
            fallbackTimeZoneIdentifier: "UTC"
        )

        #expect(repaired.id == corrupted.id)
        #expect(repaired.displayDistance == 7_370)
        #expect(repaired.averageSpeed == 7_370.0 / 5_415.0)
        #expect(try repository.fetchSummaries().count == 1)
    }

    @Test
    func interruptedDraftStaysOutOfHistoryAndCompletesInPlace() async throws {
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let id = UUID()
        let engine = WalkMetricsEngine()
        _ = await engine.start(
            id: id,
            at: start,
            timeZoneIdentifier: "Australia/Melbourne"
        )
        for (offset, latitude) in [(-37.8136), (-37.8130)].enumerated() {
            let date = start.addingTimeInterval(Double(offset + 1) * 60)
            _ = await engine.ingestLocation(
                WalkLocationSample(
                    coordinate: WalkCoordinate(latitude: latitude, longitude: 144.9631),
                    timestamp: date,
                    altitude: 30,
                    horizontalAccuracy: 6,
                    verticalAccuracy: 5,
                    speed: 1.2,
                    speedAccuracy: 0.3,
                    course: 0,
                    courseAccuracy: 5,
                    accuracyAuthorization: .full
                ),
                receivedAt: date
            )
        }

        let checkpointDate = start.addingTimeInterval(130)
        let checkpoint = try await engine.checkpoint(at: checkpointDate)
        try repository.saveDraft(checkpoint)

        #expect(try repository.fetchSummaries().isEmpty)
        #expect(try repository.fetchRecoverableDraft()?.id == id)
        #expect(
            try container.mainContext.fetchCount(FetchDescriptor<WalkTrackPoint>()) == 2
        )

        let interrupted = try repository.markDraftInterrupted(
            id: id,
            cause: .appRelaunched
        )
        #expect(interrupted?.recoveryCause == .appRelaunched)

        let completed = try await engine.finalize(at: checkpointDate)
        let summary = try repository.complete(completed)
        let loadedDetail = try repository.fetchDetail(id: id)
        let detail = try #require(loadedDetail)

        #expect(summary.id == id)
        #expect(try repository.fetchRecoverableDraft() == nil)
        #expect(try repository.fetchSummaries() == [summary])
        #expect(detail.trackPoints.count == 2)
        #expect(detail.routeCoordinates.count == 2)
    }

    private func createVersionOneStore(at storeURL: URL) throws {
        let schema = Schema(versionedSchema: PapaStepsSchemaV1.self)
        let configuration = ModelConfiguration(
            "migration-test",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: schema,
            configurations: configuration
        )
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let record = PapaStepsSchemaV1.WalkRecord(
            id: UUID(),
            createdAt: start,
            startDate: start,
            timeZoneIdentifier: "Australia/Melbourne"
        )
        record.endDate = start.addingTimeInterval(600)
        record.finalizationStatus = .completed
        container.mainContext.insert(record)
        try container.mainContext.save()
    }

    private func createVersionTwoStore(at storeURL: URL) throws {
        let schema = Schema(versionedSchema: PapaStepsSchemaV2.self)
        let configuration = ModelConfiguration(
            "migration-test",
            schema: schema,
            url: storeURL,
            cloudKitDatabase: .none
        )
        let container = try ModelContainer(
            for: schema,
            configurations: configuration
        )
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let record = PapaStepsSchemaV2.WalkRecord(
            id: UUID(),
            createdAt: start,
            startDate: start,
            timeZoneIdentifier: "Australia/Melbourne"
        )
        record.endDate = start.addingTimeInterval(600)
        record.finalizationStatus = .completed
        record.routeQualityReason = .reducedAccuracy
        record.recoveryState = .active
        container.mainContext.insert(record)
        try container.mainContext.save()
    }
}

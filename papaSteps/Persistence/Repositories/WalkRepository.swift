import Foundation
import OSLog
import SwiftData

@MainActor
protocol WalkRepository: AnyObject {
    @discardableResult
    func insert(_ newWalk: NewWalkRecord) throws -> WalkSummary
    @discardableResult
    func complete(_ newWalk: NewWalkRecord) throws -> WalkSummary
    func saveDraft(_ checkpoint: WalkEngineCheckpoint) throws
    func fetchRecoverableDraft() throws -> WalkEngineCheckpoint?
    func markDraftInterrupted(
        id: UUID,
        cause: WalkRecoveryCause
    ) throws -> WalkEngineCheckpoint?
    func fetchSummaries() throws -> [WalkSummary]
    func fetchDetail(id: UUID) throws -> WalkDetail?
    /// A route reduced to at most `maximumPoints`, for list thumbnails.
    func fetchRoutePreview(id: UUID, maximumPoints: Int) throws -> [WalkCoordinate]
    func importedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID>
    func deletedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID>
    /// Imported workouts that still hold no route.
    ///
    /// Apple Health can hand over a workout before its location series has
    /// finished syncing, so these are worth re-importing: the second pass is
    /// what fills the route in.
    func healthWorkoutIDsAwaitingRoute(in ids: Set<UUID>) throws -> Set<UUID>
    /// Imported walks that hold no elevation gain.
    ///
    /// Walks imported before workout elevation was read show a dash forever
    /// otherwise. Unlike a route, this metadata never arrives late, so the
    /// caller re-imports only those whose workout actually reports ascent;
    /// each drops out of this set as soon as it is repaired.
    func healthWorkoutIDsMissingElevation(in ids: Set<UUID>) throws -> Set<UUID>
    func healthWorkoutIDsNeedingDistanceRepair(
        matching authoritativeDistances: [UUID: Double]
    ) throws -> Set<UUID>
    @discardableResult
    func importHealthWorkout(
        _ importedWorkout: HealthWalkingWorkoutImport,
        importedAt: Date,
        fallbackTimeZoneIdentifier: String
    ) throws -> WalkSummary
    func updateHealthEnrichmentStatus(
        id: UUID,
        status: HealthEnrichmentStatus,
        errorMessage: String?
    ) throws
    @discardableResult
    func applyHealthEnrichment(
        id: UUID,
        enrichment: WalkHealthEnrichment
    ) throws -> WalkDetail?
    @discardableResult
    func updateWorkoutExport(
        id: UUID,
        status: HealthWorkoutExportStatus,
        workoutUUID: UUID?,
        errorMessage: String?
    ) throws -> WalkDetail?
    func deleteWalk(id: UUID) throws
    func deleteAllWalks() throws
}

extension WalkRepository {
    func deletedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID> { [] }
    func healthWorkoutIDsNeedingDistanceRepair(
        matching authoritativeDistances: [UUID: Double]
    ) throws -> Set<UUID> { [] }
}

@MainActor
enum PersistenceContainer {
    static func make(isStoredInMemoryOnly: Bool = false) throws -> ModelContainer {
        let schema = Schema(versionedSchema: PapaStepsSchemaV5.self)
        let configuration = ModelConfiguration(
            "papaSteps",
            schema: schema,
            isStoredInMemoryOnly: isStoredInMemoryOnly,
            cloudKitDatabase: .none
        )

        return try ModelContainer(
            for: schema,
            migrationPlan: PapaStepsMigrationPlan.self,
            configurations: configuration
        )
    }
}

@MainActor
final class SwiftDataWalkRepository: WalkRepository {
    enum StagingError: Error { case unavailable }
    enum ImportError: Error { case previouslyDeleted }
    private static let logger = Logger(subsystem: "org.nando.papaSteps", category: "WalkStaging")
    private let modelContainer: ModelContainer
    private let context: ModelContext
    private let stagingStore: CompletedWalkStagingStore?
    private let stagingRequired: Bool
    private let deletionJournal: WalkDeletionJournal?
    private let deletionJournalRequired: Bool
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(
        modelContainer: ModelContainer,
        stagingStore: CompletedWalkStagingStore? = nil,
        stagingRequired: Bool = false,
        deletionJournal: WalkDeletionJournal? = nil,
        deletionJournalRequired: Bool = false
    ) {
        self.modelContainer = modelContainer
        self.stagingStore = stagingStore
        self.stagingRequired = stagingRequired
        self.deletionJournal = deletionJournal
        self.deletionJournalRequired = deletionJournalRequired
        context = modelContainer.mainContext
        context.autosaveEnabled = false
    }

    @discardableResult
    func insert(_ newWalk: NewWalkRecord) throws -> WalkSummary {
        try complete(newWalk)
    }

    @discardableResult
    func complete(_ newWalk: NewWalkRecord) throws -> WalkSummary {
        let record = try fetchRecord(id: newWalk.id) ?? makeRecord(
            id: newWalk.id,
            createdAt: newWalk.createdAt,
            startDate: newWalk.startDate,
            timeZoneIdentifier: newWalk.timeZoneIdentifier
        )

        apply(newWalk, to: record)
        record.finalizationStatus = .completed
        record.recoveryNote = nil
        record.recoveryState = nil
        record.recoveryCause = nil
        record.checkpointData = nil
        syncTrackPoints(newWalk.trackPoints, with: record, removeMissing: true)
        try context.save()
        stageCompleted(record)
        return summary(from: record)
    }

    func saveDraft(_ checkpoint: WalkEngineCheckpoint) throws {
        let record = try fetchRecord(id: checkpoint.id) ?? makeRecord(
            id: checkpoint.id,
            createdAt: checkpoint.startDate,
            startDate: checkpoint.startDate,
            timeZoneIdentifier: checkpoint.timeZoneIdentifier
        )

        record.schemaVersion = 4
        record.updatedAt = checkpoint.lastCheckpointDate
        record.endDate = nil
        record.elapsedDuration = checkpoint.elapsedDuration
        record.movingDuration = checkpoint.movingDuration
        record.pausedDuration = checkpoint.pausedDuration
        record.finalizationStatus = checkpoint.recoveryCause == nil ? .draft : .interrupted
        record.recoveryNote = checkpoint.recoveryCause?.explanation
        record.recoveryState = checkpoint.recoveryState
        record.recoveryCause = checkpoint.recoveryCause
        record.checkpointData = try encoder.encode(checkpoint)
        record.displayDistance = checkpoint.displayDistance
        record.distanceSource = checkpoint.distanceSource
        record.routeDistance = checkpoint.routeDistance > 0 ? checkpoint.routeDistance : nil
        record.pedometerDistance = checkpoint.rawPedometerDistance
        record.displaySteps = checkpoint.displaySteps
        record.stepSource = checkpoint.displaySteps == nil ? .unavailable : .motion
        record.motionSteps = checkpoint.displaySteps
        record.averageSpeed = checkpoint.averageSpeed
        record.maximumSustainedSpeed = checkpoint.maximumSustainedSpeed
        record.startAltitude = checkpoint.startAbsoluteAltitude
        record.endAltitude = checkpoint.currentAbsoluteAltitude
        record.elevationGain = checkpoint.hasRelativeAltitudeSample || checkpoint.hasLocationElevationSample == true
            ? checkpoint.accumulatedAscent : nil
        record.altitudeSource = checkpoint.hasLocationElevationSample == true ? .location : checkpoint.altitudeSource
        record.altitudeQuality = checkpoint.hasLocationElevationSample == true ? .degraded : checkpoint.altitudeQuality
        record.routeQuality = checkpoint.routeQuality
        record.routeQualityReason = checkpoint.routeQualityReason
        record.acceptedPointCount = checkpoint.acceptedLocationCount
        record.rejectedPointCount = checkpoint.rejectedLocationCount
        syncTrackPoints(checkpoint.trackPoints, with: record, removeMissing: false)
        try context.save()
    }

    func fetchRecoverableDraft() throws -> WalkEngineCheckpoint? {
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.endDate == nil },
            sortBy: [SortDescriptor(\.updatedAt, order: .reverse)]
        )
        for record in try context.fetch(descriptor) {
            guard record.finalizationStatus != .completed,
                  let data = record.checkpointData,
                  var checkpoint = try? decoder.decode(
                    WalkEngineCheckpoint.self,
                    from: data
                  ) else {
                continue
            }
            checkpoint.recoveryCause = record.recoveryCause
            return checkpoint
        }
        return nil
    }

    func markDraftInterrupted(
        id: UUID,
        cause: WalkRecoveryCause
    ) throws -> WalkEngineCheckpoint? {
        guard let record = try fetchRecord(id: id),
              let data = record.checkpointData,
              var checkpoint = try? decoder.decode(
                WalkEngineCheckpoint.self,
                from: data
              ) else {
            return nil
        }
        checkpoint.recoveryCause = cause
        record.finalizationStatus = .interrupted
        record.recoveryCause = cause
        record.recoveryNote = cause.explanation
        record.checkpointData = try encoder.encode(checkpoint)
        try context.save()
        return checkpoint
    }

    func fetchSummaries() throws -> [WalkSummary] {
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.endDate != nil },
            sortBy: [SortDescriptor(\.startDate, order: .reverse)]
        )
        return try context.fetch(descriptor).map(summary(from:))
    }

    func fetchRoutePreview(id: UUID, maximumPoints: Int) throws -> [WalkCoordinate] {
        guard maximumPoints > 1, let record = try fetchRecord(id: id) else { return [] }

        let points = record.trackPoints
            .sorted { $0.timestamp < $1.timestamp }
        guard points.count > 1 else {
            return points.map { WalkCoordinate(latitude: $0.latitude, longitude: $0.longitude) }
        }

        let stride = max(1, points.count / maximumPoints)
        var preview = points
            .enumerated()
            .filter { $0.offset.isMultiple(of: stride) }
            .map { WalkCoordinate(latitude: $0.element.latitude, longitude: $0.element.longitude) }
        // Keep the true end point: a thumbnail that stops short looks like a
        // truncated walk.
        if let last = points.last {
            let endpoint = WalkCoordinate(latitude: last.latitude, longitude: last.longitude)
            if preview.last != endpoint {
                preview.append(endpoint)
            }
        }
        return preview
    }

    func fetchDetail(id: UUID) throws -> WalkDetail? {
        guard let record = try fetchRecord(id: id),
              record.finalizationStatus == .completed else {
            return nil
        }
        let points = record.trackPoints
            .sorted { $0.timestamp < $1.timestamp }
            .map(newTrackPoint(from:))
        return WalkDetail(
            id: record.id,
            summary: summary(from: record),
            pausedDuration: record.pausedDuration,
            routeDistance: record.routeDistance,
            pedometerDistance: record.pedometerDistance,
            healthDistance: record.healthDistance,
            healthDistanceSourceIdentifier: record.healthDistanceSourceIdentifier,
            healthDistanceSourceName: record.healthDistanceSourceName,
            motionSteps: record.motionSteps,
            healthSteps: record.healthSteps,
            healthStepSourceIdentifier: record.healthStepSourceIdentifier,
            healthStepSourceName: record.healthStepSourceName,
            maximumSustainedSpeed: record.maximumSustainedSpeed,
            startAltitude: record.startAltitude,
            endAltitude: record.endAltitude,
            elevationGain: record.elevationGain,
            altitudeSource: record.altitudeSource,
            altitudeQuality: record.altitudeQuality,
            averageHeartRate: record.averageHeartRate,
            heartRateSampleCount: record.heartRateSampleCount,
            heartRateCoveredDuration: record.heartRateCoveredDuration,
            heartRateQuality: record.heartRateQuality,
            heartRateSourceName: record.heartRateSourceName,
            heartRateZones: record.heartRateZonesData.flatMap {
                try? JSONDecoder().decode(WalkHeartRateZones.self, from: $0)
            },
            walkingAsymmetryAverage: record.walkingAsymmetryAverage,
            walkingAsymmetrySampleCount: record.walkingAsymmetrySampleCount,
            walkingAsymmetryCoveredDuration: record.walkingAsymmetryCoveredDuration,
            walkingAsymmetryQuality: record.walkingAsymmetryQuality,
            walkingAsymmetrySourceName: record.walkingAsymmetrySourceName,
            healthKitWorkoutUUID: record.healthKitWorkoutUUID,
            healthWorkoutExportStatus: record.healthWorkoutExportStatusRawValue
                .flatMap(HealthWorkoutExportStatus.init(rawValue:)) ?? .disabled,
            healthWorkoutExportError: record.healthWorkoutExportError,
            healthEnrichmentStatus: record.healthEnrichmentStatus,
            healthEnrichmentError: record.healthEnrichmentError,
            healthEnrichedAt: record.healthEnrichedAt,
            acceptedLocationCount: record.acceptedPointCount,
            rejectedLocationCount: record.rejectedPointCount,
            trackPoints: points,
            origin: origin(from: record),
            healthSourceName: record.healthSourceName,
            healthSourceBundleIdentifier: record.healthSourceBundleIdentifier,
            healthImportedAt: record.healthImportedAt
        )
    }

    func importedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.healthKitWorkoutUUID != nil }
        )
        return Set(
            try context.fetch(descriptor)
                .compactMap(\.healthKitWorkoutUUID)
                .filter(ids.contains)
        )
    }

    func deletedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        guard let journal = try requireDeletionJournal() else { return [] }
        return try journal.suppressedHealthWorkoutIDs(in: ids)
    }

    func healthWorkoutIDsAwaitingRoute(in ids: Set<UUID>) throws -> Set<UUID> {
        var awaitingRoute: Set<UUID> = []
        for workoutID in ids {
            guard let record = try fetchRecord(healthKitWorkoutUUID: workoutID),
                  origin(from: record) == .appleHealth else { continue }

            // Imported routes persist their point count alongside the walk.
            // A positive count avoids querying the potentially large point table.
            if record.acceptedPointCount > 0 || record.rejectedPointCount > 0 {
                continue
            }

            // Check for one related point in the store instead of loading the
            // entire route. This fallback also protects older records whose
            // stored counts may not reflect their actual route.
            let walkID = record.id
            var descriptor = FetchDescriptor<WalkTrackPoint>(
                predicate: #Predicate { $0.walk?.id == walkID }
            )
            descriptor.fetchLimit = 1
            if try context.fetch(descriptor).isEmpty {
                awaitingRoute.insert(workoutID)
            }
        }
        return awaitingRoute
    }

    func healthWorkoutIDsMissingElevation(in ids: Set<UUID>) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.healthKitWorkoutUUID != nil }
        )
        return Set(
            try context.fetch(descriptor)
                .filter {
                    origin(from: $0) == .appleHealth && $0.elevationGain == nil
                }
                .compactMap(\.healthKitWorkoutUUID)
                .filter(ids.contains)
        )
    }

    private static let distanceRepairToleranceMeters: Double = 0.5

    private static func needsDistanceRepair(
        storedDistance: Double?,
        authoritativeDistance: Double
    ) -> Bool {
        guard authoritativeDistance.isFinite, authoritativeDistance > 0 else {
            return false
        }
        guard let storedDistance else { return true }
        return abs(storedDistance - authoritativeDistance) > distanceRepairToleranceMeters
    }

    func healthWorkoutIDsNeedingDistanceRepair(
        matching authoritativeDistances: [UUID: Double]
    ) throws -> Set<UUID> {
        guard !authoritativeDistances.isEmpty else { return [] }
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.healthKitWorkoutUUID != nil }
        )
        return Set(
            try context.fetch(descriptor).compactMap { record in
                guard origin(from: record) == .appleHealth,
                      let workoutID = record.healthKitWorkoutUUID,
                      let authoritativeDistance = authoritativeDistances[workoutID],
                      Self.needsDistanceRepair(
                          storedDistance: record.displayDistance,
                          authoritativeDistance: authoritativeDistance
                      ) else {
                    return nil
                }
                return workoutID
            }
        )
    }

    @discardableResult
    func importHealthWorkout(
        _ importedWorkout: HealthWalkingWorkoutImport,
        importedAt: Date,
        fallbackTimeZoneIdentifier: String
    ) throws -> WalkSummary {
        let workout = importedWorkout.workout
        guard try !deletedHealthWorkoutIDs(in: [workout.id]).contains(workout.id) else {
            throw ImportError.previouslyDeleted
        }
        if let existing = try fetchRecord(healthKitWorkoutUUID: workout.id) {
            // Re-importing is how a walk that arrived before its route gets
            // one. Only an empty route is replaced, so a walk the user already
            // has geometry for is never disturbed.
            var changed = false
            if existing.trackPoints.isEmpty, !importedWorkout.routePoints.isEmpty {
                applyRoutePoints(importedWorkout.routePoints, to: existing)
                changed = true
            }
            // Walks imported before elevation was read carry no gain. Filling
            // it in on re-import repairs them in place rather than requiring
            // the user to delete and import each one again.
            if existing.elevationGain == nil,
               applyHealthElevation(workout, to: existing) {
                changed = true
            }
            if let distance = workout.distanceMeters,
               Self.needsDistanceRepair(
                   storedDistance: existing.displayDistance,
                   authoritativeDistance: distance
               ) {
                applyHealthDistance(workout, to: existing)
                changed = true
            }
            if changed {
                existing.updatedAt = importedAt
                try context.save()
                stageCompleted(existing)
            }
            return summary(from: existing)
        }

        let record = makeRecord(
            id: UUID(),
            createdAt: importedAt,
            startDate: workout.startDate,
            timeZoneIdentifier: workout.timeZoneIdentifier
                ?? fallbackTimeZoneIdentifier
        )
        record.schemaVersion = 4
        record.updatedAt = importedAt
        record.endDate = workout.endDate
        record.elapsedDuration = workout.elapsedDuration
        record.movingDuration = workout.movingDuration
        record.pausedDuration = workout.pausedDuration
        record.finalizationStatus = .completed
        applyHealthDistance(workout, to: record)
        record.altitudeQuality = .unavailable
        record.originRawValue = WalkOrigin.appleHealth.rawValue
        record.healthSourceName = workout.sourceName
        record.healthSourceBundleIdentifier = workout.sourceBundleIdentifier
        record.healthImportedAt = importedAt
        record.healthKitWorkoutUUID = workout.id
        record.healthWorkoutExportStatusRawValue = HealthWorkoutExportStatus.disabled.rawValue
        record.healthEnrichmentStatus = .notRequested
        applyRoutePoints(importedWorkout.routePoints, to: record)
        // After the route, which owns start/end altitude and the altitude
        // source it implies.
        _ = applyHealthElevation(workout, to: record)
        _ = applyHealthHeartRateZones(workout, to: record)
        try context.save()
        stageCompleted(record)
        return summary(from: record)
    }

    private func applyHealthDistance(
        _ workout: HealthWalkingWorkout,
        to record: WalkRecord
    ) {
        let validDistance = workout.distanceMeters.flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        }
        record.displayDistance = validDistance
        record.distanceSource = validDistance == nil ? .unavailable : .health
        record.healthDistance = validDistance
        record.healthDistanceSourceIdentifier = workout.sourceBundleIdentifier
        record.healthDistanceSourceName = workout.sourceName
        record.averageSpeed = validDistance.flatMap { distance in
            record.movingDuration > 0 ? distance / record.movingDuration : nil
        }
    }

    /// Stores the workout's time-in-zone breakdown, reporting whether it
    /// changed anything.
    ///
    /// The zones are an extra on top of a walk that is otherwise complete, so
    /// failing to store them must never cost the walk itself.
    @discardableResult
    private func applyHealthHeartRateZones(
        _ workout: HealthWalkingWorkout,
        to record: WalkRecord
    ) -> Bool {
        guard let zones = workout.heartRateZones,
              let encoded = try? JSONEncoder().encode(zones) else {
            return false
        }
        record.heartRateZonesData = encoded
        return true
    }

    /// Adopts the recording device's own total ascent, reporting whether it
    /// changed anything.
    ///
    /// An imported walk has no sensor stream of its own, so `HKWorkout`
    /// metadata is the only authoritative ascent for it — and it is the very
    /// figure Apple Fitness displays, which is the point of showing it. It is
    /// barometric and device-measured, so it is recorded as good quality
    /// rather than as an estimate.
    @discardableResult
    private func applyHealthElevation(
        _ workout: HealthWalkingWorkout,
        to record: WalkRecord
    ) -> Bool {
        guard let ascent = workout.elevationAscendedMeters else { return false }
        record.elevationGain = ascent
        record.altitudeSource = .barometer
        record.altitudeQuality = .good
        return true
    }

    /// Writes an Apple Health route and every field derived from it.
    ///
    /// Shared by the first import and by the later route backfill so the two
    /// cannot disagree about what an imported route implies.
    private func applyRoutePoints(
        _ routePoints: [NewTrackPoint],
        to record: WalkRecord
    ) {
        var seenIDs = Set<UUID>()
        let uniquePoints = routePoints.filter { seenIDs.insert($0.id).inserted }
        record.startAltitude = uniquePoints.first?.altitude
        record.endAltitude = uniquePoints.last?.altitude
        record.altitudeSource = uniquePoints.isEmpty ? .unavailable : .location
        record.routeQuality = uniquePoints.count >= 2 ? .good : .unavailable
        record.routeQualityReason = uniquePoints.count >= 2
            ? nil : .insufficientPoints
        record.acceptedPointCount = uniquePoints.count
        record.rejectedPointCount = 0
        syncTrackPoints(uniquePoints, with: record, removeMissing: true)
    }

    func updateHealthEnrichmentStatus(
        id: UUID,
        status: HealthEnrichmentStatus,
        errorMessage: String?
    ) throws {
        guard let record = try fetchRecord(id: id) else { return }
        record.healthEnrichmentStatus = status
        record.healthEnrichmentError = errorMessage
        try context.save()
        stageCompleted(record)
    }

    @discardableResult
    func applyHealthEnrichment(
        id: UUID,
        enrichment: WalkHealthEnrichment
    ) throws -> WalkDetail? {
        guard let record = try fetchRecord(id: id), record.endDate != nil else {
            return nil
        }

        record.averageHeartRate = enrichment.heartRate.value
        record.heartRateSampleCount = enrichment.heartRate.sampleCount
        record.heartRateCoveredDuration = enrichment.heartRate.coveredDuration
        record.heartRateQuality = enrichment.heartRate.quality
        record.heartRateSourceIdentifier = enrichment.heartRate.sourceIdentifier
        record.heartRateSourceName = enrichment.heartRate.sourceName

        record.walkingAsymmetryAverage = enrichment.walkingAsymmetry.value
        record.walkingAsymmetrySampleCount = enrichment.walkingAsymmetry.sampleCount
        record.walkingAsymmetryCoveredDuration = enrichment.walkingAsymmetry.coveredDuration
        record.walkingAsymmetryQuality = enrichment.walkingAsymmetry.quality
        record.walkingAsymmetrySourceIdentifier = enrichment.walkingAsymmetry.sourceIdentifier
        record.walkingAsymmetrySourceName = enrichment.walkingAsymmetry.sourceName

        record.healthSteps = enrichment.steps.value.map { Int($0.rounded()) }
        record.healthStepSourceIdentifier = enrichment.steps.sourceIdentifier
        record.healthStepSourceName = enrichment.steps.sourceName
        if origin(from: record) == .appleHealth {
            if let enrichedDistance = enrichment.distance.value,
               enrichment.distance.isAuthoritative || record.healthDistance == nil {
                record.healthDistance = enrichedDistance
                record.healthDistanceSourceIdentifier = enrichment.distance.sourceIdentifier
                record.healthDistanceSourceName = enrichment.distance.sourceName
            }
        } else {
            record.healthDistance = enrichment.distance.value
            record.healthDistanceSourceIdentifier = enrichment.distance.sourceIdentifier
            record.healthDistanceSourceName = enrichment.distance.sourceName
        }

        reconcileCanonicalMetrics(record)
        record.healthEnrichmentStatus = .completed
        record.healthEnrichmentError = nil
        record.healthEnrichedAt = enrichment.enrichedAt
        record.updatedAt = enrichment.enrichedAt
        try context.save()
        stageCompleted(record)
        return try fetchDetail(id: id)
    }

    @discardableResult
    func updateWorkoutExport(
        id: UUID,
        status: HealthWorkoutExportStatus,
        workoutUUID: UUID?,
        errorMessage: String?
    ) throws -> WalkDetail? {
        guard let record = try fetchRecord(id: id) else { return nil }
        record.healthWorkoutExportStatusRawValue = status.rawValue
        record.healthWorkoutExportError = errorMessage
        if let workoutUUID {
            record.healthKitWorkoutUUID = workoutUUID
        }
        try context.save()
        stageCompleted(record)
        return try fetchDetail(id: id)
    }

    func deleteWalk(id: UUID) throws {
        guard let record = try fetchRecord(id: id) else { return }
        let journal = try requireDeletionJournal()
        let operation = try journal?.prepare(deletionIntents(for: [record]))
        do {
            try requireStagingStore()?.remove(id: id)
            context.delete(record)
            try context.save()
        } catch {
            context.rollback()
            resolveDeletion(journal, operation: operation)
            throw error
        }
        resolveDeletion(journal, operation: operation)
    }

    func deleteAllWalks() throws {
        let records = try context.fetch(FetchDescriptor<WalkRecord>())
        let journal = try requireDeletionJournal()
        let operation = try journal?.prepare(deletionIntents(for: records))
        do {
            try requireStagingStore()?.removeAll()
            for record in records { context.delete(record) }
            try context.save()
        } catch {
            context.rollback()
            resolveDeletion(journal, operation: operation)
            throw error
        }
        resolveDeletion(journal, operation: operation)
    }

    private func deletionIntents(for records: [WalkRecord]) -> [WalkDeletionIntent] {
        records.filter { $0.finalizationStatus == .completed }.map {
            WalkDeletionIntent(walkID: $0.id, healthWorkoutID: $0.healthKitWorkoutUUID)
        }
    }

    private func requireDeletionJournal() throws -> WalkDeletionJournal? {
        if deletionJournalRequired && deletionJournal == nil { throw StagingError.unavailable }
        return deletionJournal
    }

    private func resolveDeletion(_ journal: WalkDeletionJournal?, operation: UUID?) {
        do {
            try journal?.resolve(operation)
        } catch {
            // Source deletion is already committed, or was rolled back. Keep
            // the pending journal entry for startup/foreground recovery.
            Self.logger.error("Walk deletion recovery failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func requireStagingStore() throws -> CompletedWalkStagingStore? {
        if stagingRequired && stagingStore == nil { throw StagingError.unavailable }
        return stagingStore
    }

    private func stageCompleted(_ record: WalkRecord) {
        guard let stagingStore else { return }
        do {
            try stagingStore.stage(record)
        } catch {
            // Recording succeeded locally; the next reconciliation retries staging.
            Self.logger.error("Completed walk staging failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Rebuild the local mirror after launch or a failed staging write. Work is
    /// yielded between walks so a large history does not monopolize the UI.
    func reconcileStaging() async throws {
        guard let stagingStore = try requireStagingStore() else { return }
        let records = try context.fetch(FetchDescriptor<WalkRecord>())
        let ids = Set(records.filter {
            $0.finalizationStatus == .completed && $0.endDate != nil
        }.map(\.id))
        try stagingStore.removeMissing(keeping: ids)
        for id in ids {
            try Task.checkCancellation()
            if let record = try fetchRecord(id: id) {
                try stagingStore.stage(record)
            }
            await Task.yield()
        }
    }

    enum IncomingSyncError: Error {
        case existingWalk(UUID)
        case existingHealthWorkout(UUID)
        case duplicateRoutePoint(UUID)
        case unsupportedSchema(Int)
        case invalidSnapshot(UUID)
    }

    func completedSnapshotsForSync() throws -> [CompletedWalkSnapshot] {
        try context.fetch(FetchDescriptor<WalkRecord>())
            .compactMap(CompletedWalkSnapshot.init(record:))
    }

    /// Returns local completed walks and protected unfinished walks matching a
    /// remote deletion. Unfinished walks are never deleted by the receiver.
    func syncDeletionMatches(
        _ identities: Set<CompletedWalkSyncIdentity>
    ) throws -> (completed: [UUID], unfinished: [UUID]) {
        let records = try context.fetch(FetchDescriptor<WalkRecord>())
        let matches = records.filter { record in
            identities.contains(.walk(record.id)) || record.healthKitWorkoutUUID.map {
                identities.contains(.healthWorkout($0))
            } == true
        }
        return (
            matches.filter { $0.finalizationStatus == .completed }.map(\.id),
            matches.filter { $0.finalizationStatus != .completed }.map(\.id)
        )
    }

    /// Imports only a new completed record. Existing walks, including drafts,
    /// and route-point ID collisions are never overwritten.
    func insertIncomingSnapshot(_ snapshot: CompletedWalkSnapshot) throws {
        guard snapshot.formatVersion == CompletedWalkSnapshot.currentFormatVersion,
              snapshot.endDate != nil else {
            throw IncomingSyncError.invalidSnapshot(snapshot.id)
        }
        guard snapshot.schemaVersion <= 5 else {
            throw IncomingSyncError.unsupportedSchema(snapshot.schemaVersion)
        }
        guard try fetchRecord(id: snapshot.id) == nil else {
            throw IncomingSyncError.existingWalk(snapshot.id)
        }
        if let healthID = snapshot.healthKitWorkoutUUID,
           try fetchRecord(healthKitWorkoutUUID: healthID) != nil {
            throw IncomingSyncError.existingHealthWorkout(healthID)
        }
        var pointIDs = Set<UUID>()
        for point in snapshot.trackPoints {
            guard pointIDs.insert(point.id).inserted else {
                throw IncomingSyncError.duplicateRoutePoint(point.id)
            }
        }
        // Check in bounded batches; point IDs are unique across the local store.
        let ids = Array(pointIDs)
        for start in stride(from: 0, to: ids.count, by: 200) {
            let batch = Array(ids[start..<min(start + 200, ids.count)])
            var descriptor = FetchDescriptor<WalkTrackPoint>(
                predicate: #Predicate { batch.contains($0.id) }
            )
            descriptor.fetchLimit = 1
            if let collision = try context.fetch(descriptor).first {
                throw IncomingSyncError.duplicateRoutePoint(collision.id)
            }
        }
        let record = makeRecord(
            id: snapshot.id, createdAt: snapshot.createdAt,
            startDate: snapshot.startDate, timeZoneIdentifier: snapshot.timeZoneIdentifier
        )
        record.schemaVersion = snapshot.schemaVersion
        record.updatedAt = snapshot.updatedAt
        record.endDate = snapshot.endDate
        record.elapsedDuration = snapshot.elapsedDuration
        record.movingDuration = snapshot.movingDuration
        record.pausedDuration = snapshot.pausedDuration
        record.displayDistance = snapshot.displayDistance
        record.distanceSource = snapshot.distanceSource
        record.routeDistance = snapshot.routeDistance
        record.pedometerDistance = snapshot.pedometerDistance
        record.healthDistance = snapshot.healthDistance
        record.healthDistanceSourceIdentifier = snapshot.healthDistanceSourceIdentifier
        record.healthDistanceSourceName = snapshot.healthDistanceSourceName
        record.displaySteps = snapshot.displaySteps
        record.stepSource = snapshot.stepSource
        record.motionSteps = snapshot.motionSteps
        record.healthSteps = snapshot.healthSteps
        record.healthStepSourceIdentifier = snapshot.healthStepSourceIdentifier
        record.healthStepSourceName = snapshot.healthStepSourceName
        record.averageSpeed = snapshot.averageSpeed
        record.maximumSustainedSpeed = snapshot.maximumSustainedSpeed
        record.startAltitude = snapshot.startAltitude
        record.endAltitude = snapshot.endAltitude
        record.elevationGain = snapshot.elevationGain
        record.elevationLoss = snapshot.elevationLoss
        record.altitudeSource = snapshot.altitudeSource
        record.altitudeQuality = snapshot.altitudeQuality
        record.averageHeartRate = snapshot.averageHeartRate
        record.heartRateSampleCount = snapshot.heartRateSampleCount
        record.heartRateCoveredDuration = snapshot.heartRateCoveredDuration
        record.heartRateQuality = snapshot.heartRateQuality
        record.heartRateSourceIdentifier = snapshot.heartRateSourceIdentifier
        record.heartRateSourceName = snapshot.heartRateSourceName
        record.heartRateZonesData = snapshot.heartRateZonesData
        record.walkingAsymmetryAverage = snapshot.walkingAsymmetryAverage
        record.walkingAsymmetrySampleCount = snapshot.walkingAsymmetrySampleCount
        record.walkingAsymmetryCoveredDuration = snapshot.walkingAsymmetryCoveredDuration
        record.walkingAsymmetryQuality = snapshot.walkingAsymmetryQuality
        record.walkingAsymmetrySourceIdentifier = snapshot.walkingAsymmetrySourceIdentifier
        record.walkingAsymmetrySourceName = snapshot.walkingAsymmetrySourceName
        record.routeQuality = snapshot.routeQuality
        record.routeQualityReason = snapshot.routeQualityReason
        record.acceptedPointCount = snapshot.acceptedPointCount
        record.rejectedPointCount = snapshot.rejectedPointCount
        record.originRawValue = snapshot.originRawValue
        record.healthSourceName = snapshot.healthSourceName
        record.healthSourceBundleIdentifier = snapshot.healthSourceBundleIdentifier
        record.healthImportedAt = snapshot.healthImportedAt
        record.healthKitWorkoutUUID = snapshot.healthKitWorkoutUUID
        record.healthWorkoutExportStatusRawValue = snapshot.healthWorkoutExportStatusRawValue
        record.healthWorkoutExportError = snapshot.healthWorkoutExportError
        record.healthEnrichmentStatus = snapshot.healthEnrichmentStatus
        record.healthEnrichmentError = snapshot.healthEnrichmentError
        record.healthEnrichedAt = snapshot.healthEnrichedAt
        record.eligibilityRulesVersion = snapshot.eligibilityRulesVersion
        record.finalizationStatus = .completed
        record.recoveryNote = nil
        record.recoveryState = nil
        record.recoveryCause = nil
        record.checkpointData = nil
        syncTrackPoints(snapshot.trackPoints, with: record, removeMissing: true)
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        stageCompleted(record)
    }

    private func makeRecord(
        id: UUID,
        createdAt: Date,
        startDate: Date,
        timeZoneIdentifier: String
    ) -> WalkRecord {
        let record = WalkRecord(
            id: id,
            createdAt: createdAt,
            startDate: startDate,
            timeZoneIdentifier: timeZoneIdentifier
        )
        context.insert(record)
        return record
    }

    private func apply(_ newWalk: NewWalkRecord, to record: WalkRecord) {
        record.schemaVersion = 4
        record.originRawValue = WalkOrigin.papaSteps.rawValue
        record.updatedAt = newWalk.endDate
        record.endDate = newWalk.endDate
        record.timeZoneIdentifier = newWalk.timeZoneIdentifier
        record.elapsedDuration = newWalk.elapsedDuration
        record.movingDuration = newWalk.movingDuration
        record.pausedDuration = newWalk.pausedDuration
        record.displayDistance = newWalk.displayDistance
        record.distanceSource = newWalk.distanceSource
        record.routeDistance = newWalk.routeDistance
        record.pedometerDistance = newWalk.pedometerDistance
        record.displaySteps = newWalk.displaySteps
        record.stepSource = newWalk.stepSource
        record.motionSteps = newWalk.motionSteps
        record.averageSpeed = newWalk.averageSpeed
        record.maximumSustainedSpeed = newWalk.maximumSustainedSpeed
        record.startAltitude = newWalk.startAltitude
        record.endAltitude = newWalk.endAltitude
        record.elevationGain = newWalk.elevationGain
        record.altitudeSource = newWalk.altitudeSource
        record.altitudeQuality = newWalk.altitudeQuality
        record.routeQuality = newWalk.routeQuality
        record.routeQualityReason = newWalk.routeQualityReason
        record.acceptedPointCount = newWalk.acceptedLocationCount
        record.rejectedPointCount = newWalk.rejectedLocationCount
    }

    private func syncTrackPoints(
        _ newPoints: [NewTrackPoint],
        with record: WalkRecord,
        removeMissing: Bool
    ) {
        let desiredIDs = Set(newPoints.map(\.id))
        var existingIDs = Set(record.trackPoints.map(\.id))

        if removeMissing {
            for point in record.trackPoints where !desiredIDs.contains(point.id) {
                context.delete(point)
            }
        }

        for newPoint in newPoints where existingIDs.insert(newPoint.id).inserted {
            let point = WalkTrackPoint(
                id: newPoint.id,
                timestamp: newPoint.timestamp,
                latitude: newPoint.latitude,
                longitude: newPoint.longitude,
                altitude: newPoint.altitude,
                horizontalAccuracy: newPoint.horizontalAccuracy,
                verticalAccuracy: newPoint.verticalAccuracy,
                speed: newPoint.speed,
                speedAccuracy: newPoint.speedAccuracy,
                course: newPoint.course,
                courseAccuracy: newPoint.courseAccuracy,
                isAccepted: newPoint.isAccepted,
                rejectionReason: newPoint.rejectionReason,
                startsNewSegment: newPoint.startsNewSegment
            )
            point.walk = record
            context.insert(point)
        }
    }

    private func reconcileCanonicalMetrics(_ record: WalkRecord) {
        if let motionSteps = record.motionSteps {
            record.displaySteps = motionSteps
            record.stepSource = .motion
        } else if let healthSteps = record.healthSteps {
            record.displaySteps = healthSteps
            record.stepSource = .health
        } else {
            record.displaySteps = nil
            record.stepSource = .unavailable
        }

        if record.routeQuality == .good,
           let routeDistance = record.routeDistance,
           routeDistance > 0 {
            record.displayDistance = routeDistance
            record.distanceSource = .route
        } else if let pedometerDistance = record.pedometerDistance,
                  pedometerDistance > 0 {
            record.displayDistance = pedometerDistance
            record.distanceSource = .pedometer
        } else if let healthDistance = record.healthDistance,
                  healthDistance > 0 {
            record.displayDistance = healthDistance
            record.distanceSource = .health
        } else if let routeDistance = record.routeDistance,
                  routeDistance > 0 {
            record.displayDistance = routeDistance
            record.distanceSource = .route
        } else {
            record.displayDistance = nil
            record.distanceSource = .unavailable
        }

        if let distance = record.displayDistance, record.movingDuration > 0 {
            record.averageSpeed = distance / record.movingDuration
        } else {
            record.averageSpeed = nil
        }
    }

    private func fetchRecord(id: UUID) throws -> WalkRecord? {
        let targetID = id
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.id == targetID }
        )
        return try context.fetch(descriptor).first
    }

    private func fetchRecord(healthKitWorkoutUUID: UUID) throws -> WalkRecord? {
        let targetID = healthKitWorkoutUUID
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { $0.healthKitWorkoutUUID == targetID }
        )
        return try context.fetch(descriptor).first
    }

    private func origin(from record: WalkRecord) -> WalkOrigin {
        record.originRawValue.flatMap(WalkOrigin.init(rawValue:)) ?? .papaSteps
    }

    private func summary(from record: WalkRecord) -> WalkSummary {
        WalkSummary(
            id: record.id,
            startDate: record.startDate,
            endDate: record.endDate,
            timeZoneIdentifier: record.timeZoneIdentifier,
            elapsedDuration: record.elapsedDuration,
            movingDuration: record.movingDuration,
            displayDistance: record.displayDistance,
            distanceSource: record.distanceSource,
            displaySteps: record.displaySteps,
            stepSource: record.stepSource,
            averageSpeed: record.averageSpeed,
            elevationGain: record.elevationGain,
            routeQuality: record.routeQuality,
            routeQualityReason: record.routeQualityReason,
            healthEnrichmentStatus: record.healthEnrichmentStatus,
            origin: origin(from: record),
            healthSourceName: record.healthSourceName,
            eligibilityRulesVersion: record.eligibilityRulesVersion
        )
    }

    private func newTrackPoint(from point: WalkTrackPoint) -> NewTrackPoint {
        NewTrackPoint(
            id: point.id,
            timestamp: point.timestamp,
            latitude: point.latitude,
            longitude: point.longitude,
            altitude: point.altitude,
            horizontalAccuracy: point.horizontalAccuracy,
            verticalAccuracy: point.verticalAccuracy,
            speed: point.speed,
            speedAccuracy: point.speedAccuracy,
            course: point.course,
            courseAccuracy: point.courseAccuracy,
            isAccepted: point.isAccepted,
            rejectionReason: point.rejectionReason,
            startsNewSegment: point.startsNewSegment
        )
    }
}

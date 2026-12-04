import Foundation
import SwiftData

/// A complete, versioned copy of a finished local walk. Recovery state and
/// checkpoints deliberately have no representation in this value.
struct CompletedWalkSnapshot: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1
    let formatVersion: Int
    let id: UUID
    let schemaVersion: Int
    let createdAt: Date
    let updatedAt: Date
    let startDate: Date
    let endDate: Date?
    let timeZoneIdentifier: String
    let elapsedDuration: TimeInterval
    let movingDuration: TimeInterval
    let pausedDuration: TimeInterval
    let displayDistance: Double?
    let distanceSource: DistanceSource
    let routeDistance: Double?
    let pedometerDistance: Double?
    let healthDistance: Double?
    let healthDistanceSourceIdentifier: String?
    let healthDistanceSourceName: String?
    let displaySteps: Int?
    let stepSource: StepSource
    let motionSteps: Int?
    let healthSteps: Int?
    let healthStepSourceIdentifier: String?
    let healthStepSourceName: String?
    let averageSpeed: Double?
    let maximumSustainedSpeed: Double?
    let startAltitude: Double?
    let endAltitude: Double?
    let elevationGain: Double?
    let elevationLoss: Double?
    let altitudeSource: AltitudeSource
    let altitudeQuality: MetricQuality
    let averageHeartRate: Double?
    let heartRateSampleCount: Int
    let heartRateCoveredDuration: TimeInterval?
    let heartRateQuality: MetricQuality
    let heartRateSourceIdentifier: String?
    let heartRateSourceName: String?
    let heartRateZonesData: Data?
    let walkingAsymmetryAverage: Double?
    let walkingAsymmetrySampleCount: Int
    let walkingAsymmetryCoveredDuration: TimeInterval?
    let walkingAsymmetryQuality: MetricQuality
    let walkingAsymmetrySourceIdentifier: String?
    let walkingAsymmetrySourceName: String?
    let routeQuality: RouteQuality
    let routeQualityReason: RouteQualityReason?
    let acceptedPointCount: Int
    let rejectedPointCount: Int
    let originRawValue: String?
    let healthSourceName: String?
    let healthSourceBundleIdentifier: String?
    let healthImportedAt: Date?
    let healthKitWorkoutUUID: UUID?
    let healthWorkoutExportStatusRawValue: String?
    let healthWorkoutExportError: String?
    let healthEnrichmentStatus: HealthEnrichmentStatus
    let healthEnrichmentError: String?
    let healthEnrichedAt: Date?
    let eligibilityRulesVersion: Int
    let trackPoints: [NewTrackPoint]

    @MainActor
    init?(record: WalkRecord) {
        guard record.finalizationStatus == .completed, record.endDate != nil else { return nil }
        formatVersion = Self.currentFormatVersion
        id = record.id
        schemaVersion = record.schemaVersion
        createdAt = record.createdAt
        updatedAt = record.updatedAt
        startDate = record.startDate
        endDate = record.endDate
        timeZoneIdentifier = record.timeZoneIdentifier
        elapsedDuration = record.elapsedDuration
        movingDuration = record.movingDuration
        pausedDuration = record.pausedDuration
        displayDistance = record.displayDistance
        distanceSource = record.distanceSource
        routeDistance = record.routeDistance
        pedometerDistance = record.pedometerDistance
        healthDistance = record.healthDistance
        healthDistanceSourceIdentifier = record.healthDistanceSourceIdentifier
        healthDistanceSourceName = record.healthDistanceSourceName
        displaySteps = record.displaySteps
        stepSource = record.stepSource
        motionSteps = record.motionSteps
        healthSteps = record.healthSteps
        healthStepSourceIdentifier = record.healthStepSourceIdentifier
        healthStepSourceName = record.healthStepSourceName
        averageSpeed = record.averageSpeed
        maximumSustainedSpeed = record.maximumSustainedSpeed
        startAltitude = record.startAltitude
        endAltitude = record.endAltitude
        elevationGain = record.elevationGain
        elevationLoss = record.elevationLoss
        altitudeSource = record.altitudeSource
        altitudeQuality = record.altitudeQuality
        averageHeartRate = record.averageHeartRate
        heartRateSampleCount = record.heartRateSampleCount
        heartRateCoveredDuration = record.heartRateCoveredDuration
        heartRateQuality = record.heartRateQuality
        heartRateSourceIdentifier = record.heartRateSourceIdentifier
        heartRateSourceName = record.heartRateSourceName
        heartRateZonesData = record.heartRateZonesData
        walkingAsymmetryAverage = record.walkingAsymmetryAverage
        walkingAsymmetrySampleCount = record.walkingAsymmetrySampleCount
        walkingAsymmetryCoveredDuration = record.walkingAsymmetryCoveredDuration
        walkingAsymmetryQuality = record.walkingAsymmetryQuality
        walkingAsymmetrySourceIdentifier = record.walkingAsymmetrySourceIdentifier
        walkingAsymmetrySourceName = record.walkingAsymmetrySourceName
        routeQuality = record.routeQuality
        routeQualityReason = record.routeQualityReason
        acceptedPointCount = record.acceptedPointCount
        rejectedPointCount = record.rejectedPointCount
        originRawValue = record.originRawValue
        healthSourceName = record.healthSourceName
        healthSourceBundleIdentifier = record.healthSourceBundleIdentifier
        healthImportedAt = record.healthImportedAt
        healthKitWorkoutUUID = record.healthKitWorkoutUUID
        healthWorkoutExportStatusRawValue = record.healthWorkoutExportStatusRawValue
        healthWorkoutExportError = record.healthWorkoutExportError
        healthEnrichmentStatus = record.healthEnrichmentStatus
        healthEnrichmentError = record.healthEnrichmentError
        healthEnrichedAt = record.healthEnrichedAt
        eligibilityRulesVersion = record.eligibilityRulesVersion
        trackPoints = record.trackPoints.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }.map { point in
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
}

/// A separate staging store. Its model has no relationship to the recording
/// store, and it does not enable CloudKit or start sync on its own.
@Model
final class StagedCompletedWalk {
    var walkID: UUID = UUID()
    var payload: Data = Data()
    var endedAt: Date?

    init(walkID: UUID, payload: Data, endedAt: Date?) {
        self.walkID = walkID
        self.payload = payload
        self.endedAt = endedAt
    }
}

@MainActor
enum CompletedWalkStagingContainer {
    static func make(isStoredInMemoryOnly: Bool = false, url: URL? = nil) throws -> ModelContainer {
        let schema = Schema([StagedCompletedWalk.self])
        let configuration: ModelConfiguration
        if let url {
            configuration = ModelConfiguration(
                "CompletedWalkStaging", schema: schema, url: url, cloudKitDatabase: .none
            )
        } else {
            configuration = ModelConfiguration(
                "CompletedWalkStaging", schema: schema,
                isStoredInMemoryOnly: isStoredInMemoryOnly, cloudKitDatabase: .none
            )
        }
        return try ModelContainer(for: schema, configurations: configuration)
    }
}

@MainActor
final class CompletedWalkStagingStore {
    enum StoreError: Error {
        case duplicateWalkID(UUID)
        case unsupportedFormat(Int)
        case mismatchedWalkID
    }

    private let context: ModelContext

    init(container: ModelContainer) {
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    /// Returns false for drafts and interrupted walks without writing anything.
    @discardableResult
    func stage(_ record: WalkRecord) throws -> Bool {
        guard let snapshot = CompletedWalkSnapshot(record: record) else { return false }
        let data = try JSONEncoder().encode(snapshot)
        let id = snapshot.id
        let matches = try context.fetch(
            FetchDescriptor<StagedCompletedWalk>(predicate: #Predicate { $0.walkID == id })
        )
        guard matches.count <= 1 else { throw StoreError.duplicateWalkID(id) }
        if let existing = matches.first {
            guard existing.payload != data || existing.endedAt != snapshot.endDate else {
                return true
            }
            existing.payload = data
            existing.endedAt = snapshot.endDate
        } else {
            context.insert(
                StagedCompletedWalk(walkID: id, payload: data, endedAt: snapshot.endDate))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return true
    }

    func snapshot(id: UUID) throws -> CompletedWalkSnapshot? {
        let matches = try context.fetch(
            FetchDescriptor<StagedCompletedWalk>(predicate: #Predicate { $0.walkID == id })
        )
        guard matches.count <= 1 else { throw StoreError.duplicateWalkID(id) }
        guard let staged = matches.first else { return nil }
        let snapshot = try JSONDecoder().decode(CompletedWalkSnapshot.self, from: staged.payload)
        guard snapshot.formatVersion == CompletedWalkSnapshot.currentFormatVersion else {
            throw StoreError.unsupportedFormat(snapshot.formatVersion)
        }
        guard snapshot.id == id else { throw StoreError.mismatchedWalkID }
        return snapshot
    }

    func remove(id: UUID) throws {
        try removeWhere { $0.walkID == id }
    }

    func removeAll() throws {
        try removeWhere { _ in true }
    }

    func removeMissing(keeping ids: Set<UUID>) throws {
        try removeWhere { !ids.contains($0.walkID) }
    }

    func removeExpired(before cutoff: Date) throws {
        try removeWhere { staged in
            if let endedAt = staged.endedAt { return endedAt < cutoff }
            let snapshot = try JSONDecoder().decode(
                CompletedWalkSnapshot.self, from: staged.payload)
            guard snapshot.formatVersion == CompletedWalkSnapshot.currentFormatVersion else {
                throw StoreError.unsupportedFormat(snapshot.formatVersion)
            }
            guard snapshot.id == staged.walkID else { throw StoreError.mismatchedWalkID }
            return snapshot.endDate.map { $0 < cutoff } ?? false
        }
    }

    private func removeWhere(_ shouldRemove: (StagedCompletedWalk) throws -> Bool) throws {
        let rows = try context.fetch(FetchDescriptor<StagedCompletedWalk>())
        // Determine the full deletion set before making changes, so a malformed
        // row cannot leave the context partially modified.
        let removals = try rows.filter(shouldRemove)
        guard !removals.isEmpty else { return }
        for row in removals { context.delete(row) }
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}

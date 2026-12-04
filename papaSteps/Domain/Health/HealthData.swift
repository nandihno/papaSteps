import Foundation

enum HealthAccessState: String, CaseIterable, Codable, Equatable, Sendable {
    case unavailable
    case notRequested
    case requested
}

enum HealthWorkoutExportStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case disabled
    case pending
    case completed
    case failed
}

/// Where a walk's heart-rate zone boundaries came from.
///
/// Provenance matters here for the same reason it does for distance and steps
/// (§4.6): zones computed by Health from age and resting rate mean something
/// different from zones the user typed in themselves, and the interface should
/// not present the two as equally authoritative.
enum WalkHeartRateZoneSource: String, CaseIterable, Codable, Equatable, Sendable {
    case system
    case user
    case app
}

/// One heart-rate zone, and how long a walk spent inside it.
///
/// Both boundaries are optional because the range is open at each end: the
/// lowest zone has no minimum and the highest no maximum.
struct WalkHeartRateZone: Identifiable, Codable, Equatable, Sendable {
    let index: Int
    let minimumBeatsPerMinute: Double?
    let maximumBeatsPerMinute: Double?
    let duration: TimeInterval

    var id: Int { index }
}

/// A walk's time-in-zone breakdown for heart rate.
struct WalkHeartRateZones: Codable, Equatable, Sendable {
    let source: WalkHeartRateZoneSource
    let zones: [WalkHeartRateZone]

    /// Total time the zones account for.
    ///
    /// This is deliberately not assumed to equal the walk's duration: zones
    /// only cover the stretches where the recording device actually had a
    /// heart-rate reading, so a gap in coverage leaves this short.
    var coveredDuration: TimeInterval {
        zones.reduce(0) { $0 + $1.duration }
    }

    var hasMeasuredTime: Bool {
        zones.contains { $0.duration > 0 }
    }
}

struct HealthWalkingWorkout: Identifiable, Equatable, Sendable {
    let id: UUID
    let startDate: Date
    let endDate: Date
    let movingDuration: TimeInterval
    let distanceMeters: Double?
    let sourceName: String
    let sourceBundleIdentifier: String
    let timeZoneIdentifier: String?
    /// Total ascent in metres, as the recording device measured it.
    ///
    /// This is `HKMetadataKeyElevationAscended`: the same figure Apple Fitness
    /// shows as Elevation Gain, computed by a Watch or iPhone from its own
    /// barometer. A workout imported from Health has no live sensor stream to
    /// derive ascent from, so this metadata is the only authoritative source
    /// for it. Absent for sources that do not record it.
    let elevationAscendedMeters: Double?
    /// Time-in-zone for heart rate, as the recording device measured it.
    ///
    /// Like ``elevationAscendedMeters`` this comes from the workout itself
    /// rather than from any live stream of our own, so it is the only
    /// authoritative breakdown available for an imported walk. Absent when the
    /// source recorded no heart rate, or when the person has no zones set up.
    let heartRateZones: WalkHeartRateZones?

    init(
        id: UUID,
        startDate: Date,
        endDate: Date,
        movingDuration: TimeInterval,
        distanceMeters: Double?,
        sourceName: String,
        sourceBundleIdentifier: String,
        timeZoneIdentifier: String?,
        elevationAscendedMeters: Double? = nil,
        heartRateZones: WalkHeartRateZones? = nil
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.movingDuration = movingDuration
        self.distanceMeters = distanceMeters
        self.sourceName = sourceName
        self.sourceBundleIdentifier = sourceBundleIdentifier
        self.timeZoneIdentifier = timeZoneIdentifier
        self.elevationAscendedMeters = elevationAscendedMeters.flatMap {
            $0.isFinite && $0 >= 0 ? $0 : nil
        }
        // Zones that record no time at all describe a configuration rather
        // than a measurement, and displaying them would imply the walk was
        // tracked when it was not.
        self.heartRateZones = heartRateZones.flatMap {
            $0.hasMeasuredTime ? $0 : nil
        }
    }

    var elapsedDuration: TimeInterval {
        max(0, endDate.timeIntervalSince(startDate))
    }

    var pausedDuration: TimeInterval {
        max(0, elapsedDuration - movingDuration)
    }

    /// How long after a workout ends papaSteps keeps looking for its route.
    ///
    /// A watch transfers the location series separately from the workout, so a
    /// walk can arrive without one; ending a mirrored session on the phone
    /// makes that gap near certain. The transfer itself takes minutes, but the
    /// window matches the auto-import catch-up window so a walk stays
    /// repairable for exactly as long as it is still in scope. Past it, a
    /// missing route is taken to mean there is none — an indoor walk, say —
    /// rather than one still on its way.
    static let routeSyncGracePeriod: TimeInterval = 7 * 24 * 60 * 60

    func mayStillBeAwaitingRoute(at reference: Date) -> Bool {
        reference.timeIntervalSince(endDate) < Self.routeSyncGracePeriod
    }
}

struct HealthWalkingWorkoutImport: Equatable, Sendable {
    let workout: HealthWalkingWorkout
    let routePoints: [NewTrackPoint]
}

struct HealthQuantityObservation: Equatable, Sendable {
    let sourceIdentifier: String
    let sourceName: String
    let startDate: Date
    let endDate: Date
    let value: Double
}

struct HealthMetricResult: Equatable, Sendable {
    let value: Double?
    let sampleCount: Int
    let coveredDuration: TimeInterval?
    let quality: MetricQuality
    let sourceIdentifier: String?
    let sourceName: String?
    let isAuthoritative: Bool

    init(
        value: Double?,
        sampleCount: Int,
        coveredDuration: TimeInterval?,
        quality: MetricQuality,
        sourceIdentifier: String?,
        sourceName: String?,
        isAuthoritative: Bool = false
    ) {
        self.value = value
        self.sampleCount = sampleCount
        self.coveredDuration = coveredDuration
        self.quality = quality
        self.sourceIdentifier = sourceIdentifier
        self.sourceName = sourceName
        self.isAuthoritative = isAuthoritative
    }

    static let unavailable = HealthMetricResult(
        value: nil,
        sampleCount: 0,
        coveredDuration: nil,
        quality: .unavailable,
        sourceIdentifier: nil,
        sourceName: nil,
        isAuthoritative: false
    )
}

struct WalkHealthEnrichment: Equatable, Sendable {
    let heartRate: HealthMetricResult
    let walkingAsymmetry: HealthMetricResult
    let steps: HealthMetricResult
    let distance: HealthMetricResult
    let enrichedAt: Date

    static func unavailable(at date: Date) -> WalkHealthEnrichment {
        WalkHealthEnrichment(
            heartRate: .unavailable,
            walkingAsymmetry: .unavailable,
            steps: .unavailable,
            distance: .unavailable,
            enrichedAt: date
        )
    }
}

struct HealthWalkInput: Equatable, Sendable {
    let id: UUID
    let startDate: Date
    let endDate: Date
    let movingDuration: TimeInterval
    let displayDistance: Double?
    let routeDistance: Double?
    let pedometerDistance: Double?
    let motionSteps: Int?
    let routeQuality: RouteQuality
    let trackPoints: [NewTrackPoint]
    let origin: WalkOrigin
    let healthKitWorkoutUUID: UUID?

    init(
        id: UUID,
        startDate: Date,
        endDate: Date,
        movingDuration: TimeInterval,
        displayDistance: Double?,
        routeDistance: Double?,
        pedometerDistance: Double?,
        motionSteps: Int?,
        routeQuality: RouteQuality,
        trackPoints: [NewTrackPoint],
        origin: WalkOrigin = .papaSteps,
        healthKitWorkoutUUID: UUID? = nil
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.movingDuration = movingDuration
        self.displayDistance = displayDistance
        self.routeDistance = routeDistance
        self.pedometerDistance = pedometerDistance
        self.motionSteps = motionSteps
        self.routeQuality = routeQuality
        self.trackPoints = trackPoints
        self.origin = origin
        self.healthKitWorkoutUUID = healthKitWorkoutUUID
    }
}

enum HealthMetricsProcessor {
    static func enrichment(
        heartRate: [HealthQuantityObservation],
        walkingAsymmetry: [HealthQuantityObservation],
        steps: [HealthQuantityObservation],
        distance: [HealthQuantityObservation],
        input: HealthWalkInput,
        enrichedAt: Date
    ) -> WalkHealthEnrichment {
        WalkHealthEnrichment(
            heartRate: discreteMetric(
                observations: heartRate,
                interval: input.startDate...input.endDate,
                validRange: 20...300,
                goodCoverageRatio: 0.5
            ),
            walkingAsymmetry: discreteMetric(
                observations: walkingAsymmetry,
                interval: input.startDate...input.endDate,
                validRange: 0...1,
                goodCoverageRatio: nil
            ),
            steps: cumulativeMetric(
                observations: steps,
                interval: input.startDate...input.endDate,
                referenceValue: input.motionSteps.map(Double.init)
            ),
            distance: cumulativeMetric(
                observations: distance,
                interval: input.startDate...input.endDate,
                referenceValue: input.pedometerDistance ?? input.routeDistance
            ),
            enrichedAt: enrichedAt
        )
    }

    private static func cumulativeMetric(
        observations: [HealthQuantityObservation],
        interval: ClosedRange<Date>,
        referenceValue: Double?
    ) -> HealthMetricResult {
        let grouped = validObservations(
            observations,
            interval: interval,
            validRange: 0...Double.greatestFiniteMagnitude,
            acceptsZero: false
        ).groupedBySource

        let candidates = grouped.map { source, samples in
            SourceCandidate(
                sourceIdentifier: source,
                sourceName: samples.first?.sourceName ?? source,
                value: samples.reduce(0) { $0 + $1.value },
                sampleCount: samples.count,
                coveredDuration: coveredDuration(samples, within: interval)
            )
        }
        guard let selected = selectCandidate(candidates, referenceValue: referenceValue) else {
            return .unavailable
        }
        return HealthMetricResult(
            value: selected.value,
            sampleCount: selected.sampleCount,
            coveredDuration: selected.coveredDuration,
            quality: .good,
            sourceIdentifier: selected.sourceIdentifier,
            sourceName: selected.sourceName
        )
    }

    private static func discreteMetric(
        observations: [HealthQuantityObservation],
        interval: ClosedRange<Date>,
        validRange: ClosedRange<Double>,
        goodCoverageRatio: Double?
    ) -> HealthMetricResult {
        let grouped = validObservations(
            observations,
            interval: interval,
            validRange: validRange,
            acceptsZero: true
        ).groupedBySource

        let candidates = grouped.map { source, samples in
            SourceCandidate(
                sourceIdentifier: source,
                sourceName: samples.first?.sourceName ?? source,
                value: samples.reduce(0) { $0 + $1.value } / Double(samples.count),
                sampleCount: samples.count,
                coveredDuration: coveredDuration(samples, within: interval)
            )
        }
        guard let selected = selectCandidate(candidates, referenceValue: nil) else {
            return .unavailable
        }

        let quality: MetricQuality
        if let goodCoverageRatio {
            let intervalDuration = max(1, interval.upperBound.timeIntervalSince(interval.lowerBound))
            quality = selected.coveredDuration / intervalDuration >= goodCoverageRatio
                ? .good : .degraded
        } else {
            quality = selected.sampleCount >= 3 ? .good : .degraded
        }
        return HealthMetricResult(
            value: selected.value,
            sampleCount: selected.sampleCount,
            coveredDuration: selected.coveredDuration,
            quality: quality,
            sourceIdentifier: selected.sourceIdentifier,
            sourceName: selected.sourceName
        )
    }

    private static func validObservations(
        _ observations: [HealthQuantityObservation],
        interval: ClosedRange<Date>,
        validRange: ClosedRange<Double>,
        acceptsZero: Bool
    ) -> [HealthQuantityObservation] {
        observations.filter { observation in
            observation.value.isFinite
                && validRange.contains(observation.value)
                && (acceptsZero || observation.value > 0)
                && observation.endDate >= interval.lowerBound
                && observation.startDate <= interval.upperBound
                && observation.endDate >= observation.startDate
                && !observation.sourceIdentifier.isEmpty
        }
    }

    private static func selectCandidate(
        _ candidates: [SourceCandidate],
        referenceValue: Double?
    ) -> SourceCandidate? {
        candidates.sorted { lhs, rhs in
            if let referenceValue, referenceValue > 0 {
                let lhsDifference = abs(lhs.value - referenceValue) / referenceValue
                let rhsDifference = abs(rhs.value - referenceValue) / referenceValue
                if lhsDifference != rhsDifference {
                    return lhsDifference < rhsDifference
                }
            }
            if lhs.coveredDuration != rhs.coveredDuration {
                return lhs.coveredDuration > rhs.coveredDuration
            }
            if lhs.sampleCount != rhs.sampleCount {
                return lhs.sampleCount > rhs.sampleCount
            }
            return lhs.sourceIdentifier < rhs.sourceIdentifier
        }.first
    }

    private static func coveredDuration(
        _ observations: [HealthQuantityObservation],
        within interval: ClosedRange<Date>
    ) -> TimeInterval {
        let clipped = observations
            .map { observation -> ClosedRange<Date> in
                let lowerBound = max(observation.startDate, interval.lowerBound)
                let upperBound = min(observation.endDate, interval.upperBound)
                return lowerBound...upperBound
            }
            .sorted(by: { $0.lowerBound < $1.lowerBound })
        guard var current = clipped.first else { return 0 }
        var duration: TimeInterval = 0

        for next in clipped.dropFirst() {
            if next.lowerBound <= current.upperBound {
                current = current.lowerBound...max(current.upperBound, next.upperBound)
            } else {
                duration += current.upperBound.timeIntervalSince(current.lowerBound)
                current = next
            }
        }
        return duration + current.upperBound.timeIntervalSince(current.lowerBound)
    }

    private struct SourceCandidate {
        let sourceIdentifier: String
        let sourceName: String
        let value: Double
        let sampleCount: Int
        let coveredDuration: TimeInterval
    }
}

private extension Array where Element == HealthQuantityObservation {
    var groupedBySource: [String: [HealthQuantityObservation]] {
        Dictionary(grouping: self, by: \.sourceIdentifier)
    }
}

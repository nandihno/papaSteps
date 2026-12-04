import Foundation

actor WalkMetricsEngine {
    private let configuration: TrackingConfiguration

    private var walkID: UUID?
    private var startDate: Date?
    private var timeZoneIdentifier = TimeZone.current.identifier
    private var lastTickDate: Date?
    private var isActive = false
    private var isPaused = false

    private var elapsedDuration: TimeInterval = 0
    private var movingDuration: TimeInterval = 0
    /// Wall-clock windows the walk spent paused, so a rebuilt moving time can
    /// exclude them. The scalar `pausedDuration` cannot answer "when".
    private var pauseWindows: [DateInterval] = []
    private var currentPauseStart: Date?
    /// Set at finalization from pedometer history; nil when no step data was
    /// available, in which case the live figure stands.
    private var reconstructedMovingDuration: TimeInterval?
    private var pausedDuration: TimeInterval = 0

    private var rawSteps: Int?
    private var rawPedometerDistance: Double?
    private var latestPedometerEndDate: Date?
    private var pausedStepsOffset = 0
    private var pausedDistanceOffset: Double = 0
    private var pauseStepsBaseline: Int?
    private var pauseDistanceBaseline: Double?
    private var lastStepChangeDate: Date?
    private var pedometerSpeed: Double?
    private var pedometerSpeedDate: Date?
    private var pedometerUnavailableReason: String?

    private var routeDistance: Double = 0
    private var acceptedLocationCount = 0
    private var rejectedLocationCount = 0
    private var lastProcessedLocationDate: Date?
    private var lastAcceptedLocation: WalkLocationSample?
    private var currentCoordinate: WalkCoordinate?
    private var locationAccuracy: LocationAccuracyState = .unknown
    private var routeLimitation: RouteLimitation?
    private var locationUnavailableReason: String?
    private var routeSegmentStartPending = true
    private var trackPoints: [NewTrackPoint] = []
    private var requiresLocationReacquisition = false
    private var locationReacquisitionCandidate: WalkLocationSample?
    private var recoveryCause: WalkRecoveryCause?

    private var smoothedSpeed: Double?
    private var maximumSustainedSpeed: Double?
    private var lastSpeedDate: Date?
    private var smoothedDirection: Double?
    private var lastDirectionDate: Date?

    private var relativeAltitudeStreamID: UUID?
    private var latestElevationActivity: WalkMotionActivitySample?
    private var lastRelativeAltitudeDate: Date?
    private var filteredRelativeAltitude: Double?
    private var relativeAltitudeReference: Double?
    private var accumulatedAscent: Double = 0
    private var hasRelativeAltitudeSample = false
    private var hasLocationElevationSample = false
    private var reconstructedFloorsAscended: Int?
    private var filteredLocationElevation: Double?
    private var locationElevationReference: Double?
    private var locationElevationReferenceAccuracy: Double?
    private var lastLocationElevationSample: WalkLocationSample?
    private var relativeAltitudeUnavailableReason: String?

    private var startAbsoluteAltitude: Double?
    private var currentAbsoluteAltitude: Double?
    private var absoluteAltitudeDate: Date?
    private var altitudeSource: AltitudeSource = .unavailable
    private var altitudeQuality: MetricQuality = .unavailable
    private var absoluteAltitudeUnavailableReason: String?

    init(configuration: TrackingConfiguration = .live) {
        self.configuration = configuration
    }

    func start(
        id: UUID,
        at date: Date,
        timeZoneIdentifier: String
    ) -> WalkMetricsSnapshot {
        reset()
        walkID = id
        startDate = date
        self.timeZoneIdentifier = timeZoneIdentifier
        lastTickDate = date
        isActive = true
        return snapshot(at: date)
    }

    func ingestPedometer(
        _ sample: PedometerSample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        if let latestPedometerEndDate,
           sample.endDate < latestPedometerEndDate {
            return snapshot(at: date)
        }

        let previousSteps = rawSteps
        pedometerUnavailableReason = nil
        latestPedometerEndDate = sample.endDate
        rawSteps = max(0, sample.cumulativeSteps)
        rawPedometerDistance = sample.cumulativeDistance.map { max(0, $0) }
        // Pedometer data is cumulative from the walk's start, live or queried,
        // so floors self-heal on the next callback after a pocketed stretch
        // rather than waiting for finalization.
        recordFloorsAscended(sample.cumulativeFloorsAscended)

        if (previousSteps == nil && sample.cumulativeSteps > 0)
            || (previousSteps.map { sample.cumulativeSteps > $0 } ?? false) {
            lastStepChangeDate = date
        }

        if isPaused {
            if pauseStepsBaseline == nil {
                pauseStepsBaseline = rawSteps
            }
            if pauseDistanceBaseline == nil {
                pauseDistanceBaseline = rawPedometerDistance
            }
        }

        if let pace = sample.currentPace, pace > 0, pace.isFinite {
            let speed = 1 / pace
            if speed <= configuration.maximumWalkingSpeed {
                pedometerSpeed = speed
                pedometerSpeedDate = date
            }
        }

        return snapshot(at: date)
    }

    func ingestLocation(
        _ sample: WalkLocationSample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        locationAccuracy = sample.accuracyAuthorization

        if sample.accuracyAuthorization == .full {
            locationUnavailableReason = nil
        }

        guard isActive, !isPaused else {
            lastAcceptedLocation = nil
            return snapshot(at: date)
        }

        guard let startDate,
              sample.timestamp >= startDate,
              sample.timestamp.timeIntervalSince(date)
                <= configuration.maximumLocationFutureSkew,
              !pauseWindows.contains(where: { $0.contains(sample.timestamp) }) else {
            rejectLocation(
                sample,
                reason: .outsideWalkInterval,
                limitation: .poorSignal,
                advancesProcessedTimestamp: false
            )
            return snapshot(at: date)
        }

        if let lastProcessedLocationDate,
           sample.timestamp <= lastProcessedLocationDate {
            rejectLocation(
                sample,
                reason: .nonMonotonicTimestamp,
                limitation: .poorSignal,
                advancesProcessedTimestamp: false
            )
            return snapshot(at: date)
        }

        guard sample.accuracyAuthorization == .full else {
            rejectLocation(
                sample,
                reason: .reducedAccuracy,
                limitation: .reducedAccuracy,
                breaksRouteSegment: true
            )
            return snapshot(at: date)
        }

        guard sample.horizontalAccuracy >= 0 else {
            rejectLocation(
                sample,
                reason: .invalidAccuracy,
                limitation: .poorSignal
            )
            return snapshot(at: date)
        }

        guard sample.horizontalAccuracy <= configuration.maximumHorizontalAccuracy else {
            rejectLocation(
                sample,
                reason: .accuracyExceedsLimit,
                limitation: .poorSignal
            )
            return snapshot(at: date)
        }

        if requiresLocationReacquisition {
            return ingestLocationDuringReacquisition(sample, receivedAt: date)
        }

        var startsNewSegment = routeSegmentStartPending
        var acceptedSegmentDistance: Double?
        if let previous = lastAcceptedLocation {
            let interval = sample.timestamp.timeIntervalSince(previous.timestamp)
            guard interval > 0 else {
                rejectLocation(
                    sample,
                    reason: .nonMonotonicTimestamp,
                    limitation: .poorSignal
                )
                return snapshot(at: date)
            }

            let segmentDistance = distance(
                from: previous.coordinate,
                to: sample.coordinate
            )
            guard segmentDistance / interval <= configuration.maximumWalkingSpeed else {
                rejectLocation(
                    sample,
                    reason: .impossibleJump,
                    limitation: .poorSignal
                )
                beginLocationReacquisition()
                return snapshot(at: date)
            }
            if interval > configuration.maximumRouteGap {
                startsNewSegment = true
            } else {
                acceptedSegmentDistance = segmentDistance
            }
        }

        acceptLocation(
            sample,
            startsNewSegment: startsNewSegment,
            segmentDistance: acceptedSegmentDistance
        )
        return snapshot(at: date)
    }

    func ingestRelativeAltitude(
        _ sample: RelativeAltitudeSample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        guard isActive,
              sample.relativeAltitude.isFinite,
              let startDate,
              sample.timestamp >= startDate,
              sample.timestamp <= date.addingTimeInterval(configuration.maximumLocationFutureSkew),
              !pauseWindows.contains(where: { $0.contains(sample.timestamp) }),
              lastRelativeAltitudeDate.map({ sample.timestamp > $0 }) ?? true else {
            return snapshot(at: date)
        }
        if let lastRelativeAltitudeDate,
           sample.timestamp.timeIntervalSince(lastRelativeAltitudeDate) > configuration.elevationBarometerStaleInterval {
            relativeAltitudeStreamID = nil
        }
        lastRelativeAltitudeDate = sample.timestamp
        hasRelativeAltitudeSample = true
        relativeAltitudeUnavailableReason = nil
        altitudeSource = .barometer
        if altitudeQuality == .unavailable {
            altitudeQuality = .good
        }

        // The barometer is authoritative again from here. Drop the GPS
        // baseline and its "estimated" marking; the ascent already credited to
        // GPS stays in the shared total, so nothing is counted twice. Without
        // this, one GPS sample taken while the barometer warmed up marked the
        // whole walk as estimated and degraded.
        hasLocationElevationSample = false
        filteredLocationElevation = nil
        locationElevationReference = nil
        locationElevationReferenceAccuracy = nil
        lastLocationElevationSample = nil

        if relativeAltitudeStreamID != sample.streamID {
            relativeAltitudeStreamID = sample.streamID
            filteredRelativeAltitude = sample.relativeAltitude
            relativeAltitudeReference = sample.relativeAltitude
            return snapshot(at: date)
        }

        guard !isPaused, !isKnownStationary(at: sample.timestamp) else {
            // Rebase on the raw reading so stationary/paused pressure changes
            // cannot leak into the next climb through the smoothing filter.
            filteredRelativeAltitude = sample.relativeAltitude
            relativeAltitudeReference = sample.relativeAltitude
            return snapshot(at: date)
        }

        let previousFiltered = filteredRelativeAltitude ?? sample.relativeAltitude
        let filtered = previousFiltered
            + configuration.elevationSmoothingFactor
            * (sample.relativeAltitude - previousFiltered)
        filteredRelativeAltitude = filtered

        guard let reference = relativeAltitudeReference else {
            relativeAltitudeReference = filtered
            return snapshot(at: date)
        }

        let change = filtered - reference
        if change >= configuration.elevationHysteresis {
            accumulatedAscent += change
            relativeAltitudeReference = filtered
        } else if change <= -configuration.elevationHysteresis {
            relativeAltitudeReference = filtered
        }

        return snapshot(at: date)
    }

    /// Record barometric flights climbed over the whole walk, queried from
    /// pedometer history rather than watched live.
    ///
    /// This is the only ascent evidence that survives suspension: iOS keeps
    /// counting flights with the phone pocketed, while `CMAltimeter` relative
    /// altitude has no historical query and simply stops arriving. It is used
    /// only when it out-measures what the live sources saw (§6.4).
    func applyFloorsReconstruction(
        _ floorsAscended: Int?,
        at date: Date
    ) -> WalkMetricsSnapshot {
        recordFloorsAscended(floorsAscended)
        return snapshot(at: date)
    }

    private func recordFloorsAscended(_ floorsAscended: Int?) {
        guard let floorsAscended, floorsAscended > 0 else { return }
        reconstructedFloorsAscended = max(reconstructedFloorsAscended ?? 0, floorsAscended)
    }

    func ingestMotionActivity(
        _ sample: WalkMotionActivitySample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        guard isActive, !isPaused,
              sample.timestamp <= date,
              latestElevationActivity.map({ sample.timestamp >= $0.timestamp }) ?? true else {
            return snapshot(at: date)
        }
        latestElevationActivity = sample
        return snapshot(at: date)
    }

    func ingestAbsoluteAltitude(
        _ sample: AbsoluteAltitudeSample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        guard sample.altitude.isFinite,
              sample.accuracy >= 0,
              sample.accuracy <= configuration.maximumVerticalAccuracy else {
            return snapshot(at: date)
        }

        recordAbsoluteAltitude(
            sample.altitude,
            at: sample.timestamp,
            source: .barometer,
            quality: sample.accuracy <= 10 ? .good : .degraded
        )
        absoluteAltitudeUnavailableReason = nil
        return snapshot(at: date)
    }

    func updateLocationAuthorization(
        _ authorization: LocationAuthorizationState,
        accuracy: LocationAccuracyState,
        at date: Date
    ) -> WalkMetricsSnapshot {
        let previouslyUsable = locationAccuracy == .full
        locationAccuracy = accuracy
        if !authorization.permitsLocation {
            discardUnconfirmedLocationCandidate()
            routeLimitation = authorization == .denied
                ? .permissionDenied
                : .unavailable
            lastAcceptedLocation = nil
            routeSegmentStartPending = true
            clearLocationReacquisition()
            locationUnavailableReason = "Location access is unavailable."
            if isActive, previouslyUsable {
                recoveryCause = .locationAccessChanged
            }
        } else if accuracy == .reduced {
            discardUnconfirmedLocationCandidate()
            routeLimitation = .reducedAccuracy
            lastAcceptedLocation = nil
            routeSegmentStartPending = true
            clearLocationReacquisition()
            locationUnavailableReason = "Precise Location is off."
            if isActive, previouslyUsable {
                recoveryCause = .locationAccessChanged
            }
        } else {
            if routeLimitation == .permissionDenied
                || routeLimitation == .reducedAccuracy
                || routeLimitation == .unavailable {
                routeLimitation = nil
            }
            locationUnavailableReason = nil
        }
        return snapshot(at: date)
    }

    func markMotionUnavailable(
        _ metric: WalkMotionMetric,
        reason: String,
        at date: Date
    ) -> WalkMetricsSnapshot {
        switch metric {
        case .pedometer:
            pedometerUnavailableReason = reason
            if rawSteps == nil {
                pedometerSpeed = nil
            }
        case .relativeAltitude:
            relativeAltitudeUnavailableReason = reason
            relativeAltitudeStreamID = nil
        case .absoluteAltitude:
            absoluteAltitudeUnavailableReason = reason
        }
        return snapshot(at: date)
    }

    func markLocationUnavailable(_ reason: String, at date: Date) -> WalkMetricsSnapshot {
        discardUnconfirmedLocationCandidate()
        routeLimitation = .unavailable
        lastAcceptedLocation = nil
        routeSegmentStartPending = true
        clearLocationReacquisition()
        locationUnavailableReason = reason
        return snapshot(at: date)
    }

    func tick(at date: Date) -> WalkMetricsSnapshot {
        guard let previous = lastTickDate else {
            lastTickDate = date
            return snapshot(at: date)
        }

        let interval = max(0, date.timeIntervalSince(previous))
        lastTickDate = date
        elapsedDuration += interval

        if isPaused {
            pausedDuration += interval
        } else if isActive, isMoving(at: date) {
            movingDuration += interval
        }

        return snapshot(at: date)
    }

    func pause(at date: Date) -> WalkMetricsSnapshot {
        _ = tick(at: date)
        guard isActive, !isPaused else { return snapshot(at: date) }
        discardUnconfirmedLocationCandidate()
        isPaused = true
        currentPauseStart = date
        latestElevationActivity = nil
        pauseStepsBaseline = rawSteps
        pauseDistanceBaseline = rawPedometerDistance
        lastAcceptedLocation = nil
        routeSegmentStartPending = true
        clearLocationReacquisition()
        relativeAltitudeReference = nil
        return snapshot(at: date)
    }

    func resume(at date: Date) -> WalkMetricsSnapshot {
        _ = tick(at: date)
        guard isActive, isPaused else { return snapshot(at: date) }
        commitPausedOffsets()
        closePauseWindow(at: date)
        isPaused = false
        latestElevationActivity = nil
        lastAcceptedLocation = nil
        routeSegmentStartPending = true
        clearLocationReacquisition()
        relativeAltitudeReference = nil
        lastStepChangeDate = nil
        if smoothedSpeed != nil {
            lastSpeedDate = date.addingTimeInterval(
                -(configuration.metricStaleInterval + 1)
            )
        }
        if smoothedDirection != nil {
            lastDirectionDate = date.addingTimeInterval(
                -(configuration.metricStaleInterval + 1)
            )
        }
        return snapshot(at: date)
    }

    /// Rebuilds moving time from pedometer history for the whole walk.
    ///
    /// Called before `finalize` with one entry per query bucket. The result is
    /// only used if it exceeds the live figure, and never exceeds elapsed time
    /// minus paused time.
    func applyMovingTimeReconstruction(
        _ intervals: [PedometerInterval],
        at date: Date
    ) {
        guard !intervals.isEmpty else { return }
        reconstructedMovingDuration = MovingTimeReconstruction.movingDuration(
            from: intervals,
            pauseWindows: allPauseWindows(closingAt: date),
            cadence: configuration.assumedWalkingCadence
        )
    }

    private func closePauseWindow(at date: Date) {
        guard let start = currentPauseStart, date > start else {
            currentPauseStart = nil
            return
        }
        pauseWindows.append(DateInterval(start: start, end: date))
        currentPauseStart = nil
    }

    /// Completed pause windows, plus the one still open if the walk is paused
    /// right now.
    private func allPauseWindows(closingAt date: Date) -> [DateInterval] {
        guard let start = currentPauseStart, date > start else { return pauseWindows }
        return pauseWindows + [DateInterval(start: start, end: date)]
    }

    func finalize(at date: Date) throws -> NewWalkRecord {
        _ = tick(at: date)
        guard let walkID, let startDate else {
            throw WalkSessionError.noActiveWalk
        }

        if isPaused {
            commitPausedOffsets()
            closePauseWindow(at: date)
        }
        discardUnconfirmedLocationCandidate()
        isActive = false
        isPaused = false

        let finalSnapshot = snapshot(at: date)
        let resolvedElevation = resolvedElevationGain()
        let selectedDistance = selectedDistance()
        let effectiveSteps = effectiveStepCount()
        let resolvedMovingDuration = MovingTimeReconstruction.resolve(
            live: movingDuration,
            reconstructed: reconstructedMovingDuration,
            elapsedDuration: elapsedDuration,
            pausedDuration: pausedDuration
        )
        let averageSpeed = selectedDistance.value.flatMap { distance in
            resolvedMovingDuration > 0 ? distance / resolvedMovingDuration : nil
        }

        return NewWalkRecord(
            id: walkID,
            createdAt: startDate,
            startDate: startDate,
            endDate: date,
            timeZoneIdentifier: timeZoneIdentifier,
            elapsedDuration: elapsedDuration,
            movingDuration: resolvedMovingDuration,
            pausedDuration: pausedDuration,
            displayDistance: selectedDistance.value,
            distanceSource: selectedDistance.source,
            routeDistance: routeDistance > 0 ? routeDistance : nil,
            pedometerDistance: effectivePedometerDistance(),
            displaySteps: effectiveSteps,
            stepSource: effectiveSteps == nil ? .unavailable : .motion,
            motionSteps: effectiveSteps,
            averageSpeed: averageSpeed,
            maximumSustainedSpeed: maximumSustainedSpeed,
            startAltitude: startAbsoluteAltitude,
            endAltitude: currentAbsoluteAltitude,
            elevationGain: resolvedElevation?.metres,
            altitudeSource: resolvedElevation?.source ?? altitudeSource,
            altitudeQuality: resolvedElevation?.isEstimated == true ? .degraded : altitudeQuality,
            routeQuality: finalSnapshot.routeQuality,
            routeQualityReason: currentRouteQualityReason(),
            acceptedLocationCount: acceptedLocationCount,
            rejectedLocationCount: rejectedLocationCount,
            trackPoints: trackPoints
        )
    }

    func checkpoint(at date: Date) throws -> WalkEngineCheckpoint {
        guard let walkID, let startDate else {
            throw WalkSessionError.noActiveWalk
        }

        let selectedDistance = selectedDistance()
        let steps = effectiveStepCount()
        return WalkEngineCheckpoint(
            id: walkID,
            startDate: startDate,
            timeZoneIdentifier: timeZoneIdentifier,
            lastCheckpointDate: date,
            recoveryState: isPaused ? .paused : .active,
            recoveryCause: recoveryCause,
            lastTickDate: lastTickDate,
            elapsedDuration: elapsedDuration,
            movingDuration: movingDuration,
            pausedDuration: pausedDuration,
            pauseWindows: allPauseWindows(closingAt: date),
            rawSteps: rawSteps,
            rawPedometerDistance: rawPedometerDistance,
            latestPedometerEndDate: latestPedometerEndDate,
            pausedStepsOffset: pausedStepsOffset,
            pausedDistanceOffset: pausedDistanceOffset,
            pauseStepsBaseline: pauseStepsBaseline,
            pauseDistanceBaseline: pauseDistanceBaseline,
            lastStepChangeDate: lastStepChangeDate,
            pedometerSpeed: pedometerSpeed,
            pedometerSpeedDate: pedometerSpeedDate,
            pedometerUnavailableReason: pedometerUnavailableReason,
            routeDistance: routeDistance,
            acceptedLocationCount: acceptedLocationCount,
            rejectedLocationCount: rejectedLocationCount,
            lastAcceptedLocation: lastAcceptedLocation,
            currentCoordinate: currentCoordinate,
            locationAccuracy: locationAccuracy,
            routeLimitation: routeLimitation,
            locationUnavailableReason: locationUnavailableReason,
            routeSegmentStartPending: routeSegmentStartPending,
            trackPoints: trackPoints,
            requiresLocationReacquisition: requiresLocationReacquisition,
            locationReacquisitionCandidate: locationReacquisitionCandidate,
            smoothedSpeed: smoothedSpeed,
            maximumSustainedSpeed: maximumSustainedSpeed,
            lastSpeedDate: lastSpeedDate,
            smoothedDirection: smoothedDirection,
            lastDirectionDate: lastDirectionDate,
            relativeAltitudeStreamID: relativeAltitudeStreamID,
            filteredRelativeAltitude: filteredRelativeAltitude,
            relativeAltitudeReference: relativeAltitudeReference,
            accumulatedAscent: accumulatedAscent,
            hasRelativeAltitudeSample: hasRelativeAltitudeSample,
            hasLocationElevationSample: hasLocationElevationSample,
            relativeAltitudeUnavailableReason: relativeAltitudeUnavailableReason,
            startAbsoluteAltitude: startAbsoluteAltitude,
            currentAbsoluteAltitude: currentAbsoluteAltitude,
            absoluteAltitudeDate: absoluteAltitudeDate,
            altitudeSource: altitudeSource,
            altitudeQuality: altitudeQuality,
            absoluteAltitudeUnavailableReason: absoluteAltitudeUnavailableReason,
            displayDistance: selectedDistance.value,
            distanceSource: selectedDistance.source,
            displaySteps: steps,
            averageSpeed: selectedDistance.value.flatMap {
                movingDuration > 0 ? $0 / movingDuration : nil
            },
            routeQuality: currentRouteQuality(),
            routeQualityReason: currentRouteQualityReason()
        )
    }

    func restore(from checkpoint: WalkEngineCheckpoint, at date: Date) -> WalkMetricsSnapshot {
        reset()
        walkID = checkpoint.id
        startDate = checkpoint.startDate
        timeZoneIdentifier = checkpoint.timeZoneIdentifier
        lastTickDate = checkpoint.lastTickDate
        isActive = true
        isPaused = checkpoint.recoveryState == .paused
        elapsedDuration = checkpoint.elapsedDuration
        movingDuration = checkpoint.movingDuration
        pausedDuration = checkpoint.pausedDuration
        pauseWindows = checkpoint.pauseWindows ?? []
        currentPauseStart = checkpoint.recoveryState == .paused
            ? checkpoint.lastCheckpointDate
            : nil
        rawSteps = checkpoint.rawSteps
        rawPedometerDistance = checkpoint.rawPedometerDistance
        latestPedometerEndDate = checkpoint.latestPedometerEndDate
        pausedStepsOffset = checkpoint.pausedStepsOffset
        pausedDistanceOffset = checkpoint.pausedDistanceOffset
        pauseStepsBaseline = checkpoint.pauseStepsBaseline
        pauseDistanceBaseline = checkpoint.pauseDistanceBaseline
        lastStepChangeDate = checkpoint.lastStepChangeDate
        pedometerSpeed = checkpoint.pedometerSpeed
        pedometerSpeedDate = checkpoint.pedometerSpeedDate
        pedometerUnavailableReason = checkpoint.pedometerUnavailableReason
        routeDistance = checkpoint.routeDistance
        acceptedLocationCount = checkpoint.acceptedLocationCount
        rejectedLocationCount = checkpoint.rejectedLocationCount
        lastProcessedLocationDate = checkpoint.trackPoints
            .filter {
                $0.rejectionReason != LocationRejectionReason.outsideWalkInterval.rawValue
                    && $0.rejectionReason
                        != LocationRejectionReason.nonMonotonicTimestamp.rawValue
            }
            .map(\.timestamp)
            .max()
        lastAcceptedLocation = nil
        currentCoordinate = checkpoint.currentCoordinate
        locationAccuracy = checkpoint.locationAccuracy
        routeLimitation = checkpoint.routeLimitation
        locationUnavailableReason = checkpoint.locationUnavailableReason
        routeSegmentStartPending = true
        trackPoints = checkpoint.trackPoints
        requiresLocationReacquisition = checkpoint.requiresLocationReacquisition ?? false
        locationReacquisitionCandidate = checkpoint.locationReacquisitionCandidate
        if let candidate = locationReacquisitionCandidate {
            lastProcessedLocationDate = max(
                lastProcessedLocationDate ?? candidate.timestamp,
                candidate.timestamp
            )
        }
        recoveryCause = checkpoint.recoveryCause
        smoothedSpeed = checkpoint.smoothedSpeed
        maximumSustainedSpeed = checkpoint.maximumSustainedSpeed
        lastSpeedDate = checkpoint.lastSpeedDate
        smoothedDirection = checkpoint.smoothedDirection
        lastDirectionDate = checkpoint.lastDirectionDate
        relativeAltitudeStreamID = nil
        filteredRelativeAltitude = checkpoint.filteredRelativeAltitude
        relativeAltitudeReference = nil
        accumulatedAscent = checkpoint.accumulatedAscent
        hasRelativeAltitudeSample = checkpoint.hasRelativeAltitudeSample
        hasLocationElevationSample = checkpoint.hasLocationElevationSample ?? false
        relativeAltitudeUnavailableReason = checkpoint.relativeAltitudeUnavailableReason
        startAbsoluteAltitude = checkpoint.startAbsoluteAltitude
        currentAbsoluteAltitude = checkpoint.currentAbsoluteAltitude
        absoluteAltitudeDate = checkpoint.absoluteAltitudeDate
        altitudeSource = checkpoint.altitudeSource
        altitudeQuality = checkpoint.altitudeQuality
        absoluteAltitudeUnavailableReason = checkpoint.absoluteAltitudeUnavailableReason

        // The gap is elapsed time, never invented moving time or route distance.
        if let lastTickDate, date > lastTickDate {
            elapsedDuration += date.timeIntervalSince(lastTickDate)
        }
        lastTickDate = date
        isPaused = false
        return snapshot(at: date)
    }

    func discard() {
        reset()
    }

    func currentSnapshot(at date: Date) -> WalkMetricsSnapshot {
        snapshot(at: date)
    }

    private func ingestSpeedAndDirection(_ sample: WalkLocationSample) {
        let speedIsValid = sample.speed >= 0
            && sample.speed.isFinite
            && sample.speed <= configuration.maximumWalkingSpeed
            && (sample.speedAccuracy < 0
                || sample.speedAccuracy <= configuration.maximumSpeedAccuracy)

        if speedIsValid {
            if let smoothedSpeed {
                self.smoothedSpeed = smoothedSpeed
                    + configuration.speedSmoothingFactor
                    * (sample.speed - smoothedSpeed)
            } else {
                smoothedSpeed = sample.speed
            }
            lastSpeedDate = sample.timestamp
            if let smoothedSpeed {
                maximumSustainedSpeed = max(maximumSustainedSpeed ?? 0, smoothedSpeed)
            }
        }

        guard speedIsValid,
              sample.speed >= configuration.movingSpeedThreshold,
              sample.course >= 0,
              sample.course.isFinite,
              (sample.courseAccuracy < 0
                || sample.courseAccuracy <= configuration.maximumCourseAccuracy) else {
            return
        }

        smoothedDirection = circularBlend(
            previous: smoothedDirection,
            next: sample.course,
            factor: configuration.directionSmoothingFactor
        )
        lastDirectionDate = sample.timestamp
    }

    private func ingestLocationDuringReacquisition(
        _ sample: WalkLocationSample,
        receivedAt date: Date
    ) -> WalkMetricsSnapshot {
        guard let candidate = locationReacquisitionCandidate else {
            locationReacquisitionCandidate = sample
            lastProcessedLocationDate = sample.timestamp
            return snapshot(at: date)
        }

        let interval = sample.timestamp.timeIntervalSince(candidate.timestamp)
        let candidateDistance = distance(
            from: candidate.coordinate,
            to: sample.coordinate
        )
        let confirmsCandidate = interval > 0
            && interval <= configuration.maximumRouteGap
            && candidateDistance / interval <= configuration.maximumWalkingSpeed

        guard confirmsCandidate else {
            rejectLocation(
                candidate,
                reason: .reacquisitionUnconfirmed,
                limitation: .poorSignal,
                advancesProcessedTimestamp: false
            )
            locationReacquisitionCandidate = sample
            lastProcessedLocationDate = sample.timestamp
            return snapshot(at: date)
        }

        requiresLocationReacquisition = false
        locationReacquisitionCandidate = nil
        acceptLocation(
            candidate,
            startsNewSegment: true,
            segmentDistance: nil
        )
        acceptLocation(
            sample,
            startsNewSegment: false,
            segmentDistance: candidateDistance
        )
        return snapshot(at: date)
    }

    private func acceptLocation(
        _ sample: WalkLocationSample,
        startsNewSegment: Bool,
        segmentDistance: Double?
    ) {
        if let segmentDistance {
            routeDistance += segmentDistance
        }
        acceptedLocationCount += 1
        lastProcessedLocationDate = sample.timestamp
        lastAcceptedLocation = sample
        currentCoordinate = sample.coordinate
        insertTrackPoint(
            trackPoint(
                from: sample,
                isAccepted: true,
                rejectionReason: nil,
                startsNewSegment: startsNewSegment
            )
        )
        routeSegmentStartPending = false
        if routeLimitation == .poorSignal || routeLimitation == .unavailable {
            routeLimitation = nil
        }

        if sample.altitude.isFinite,
           sample.verticalAccuracy > 0,
           sample.verticalAccuracy <= configuration.maximumVerticalAccuracy,
           currentAbsoluteAltitude == nil || altitudeSource != .barometer {
            recordAbsoluteAltitude(
                sample.altitude,
                at: sample.timestamp,
                source: .location,
                quality: sample.verticalAccuracy <= 15 ? .good : .degraded
            )
        }

        ingestSpeedAndDirection(sample)
        ingestLocationElevation(sample, startsNewSegment: startsNewSegment)
    }

    private func ingestLocationElevation(
        _ sample: WalkLocationSample,
        startsNewSegment: Bool
    ) {
        let hasFreshBarometer = relativeAltitudeUnavailableReason == nil
            && lastRelativeAltitudeDate.map {
                sample.timestamp.timeIntervalSince($0) <= configuration.elevationBarometerStaleInterval
            } == true
        guard !hasFreshBarometer else {
            filteredLocationElevation = nil
            locationElevationReference = nil
            locationElevationReferenceAccuracy = nil
            lastLocationElevationSample = nil
            return
        }
        guard sample.altitude.isFinite,
              sample.verticalAccuracy > 0,
              sample.verticalAccuracy <= configuration.maximumElevationLocationAccuracy else {
            filteredLocationElevation = nil
            locationElevationReference = nil
            locationElevationReferenceAccuracy = nil
            lastLocationElevationSample = nil
            return
        }

        if !startsNewSegment, let previous = lastLocationElevationSample {
            let interval = sample.timestamp.timeIntervalSince(previous.timestamp)
            let maximumChange = configuration.maximumWalkingSpeed * interval
                + previous.verticalAccuracy + sample.verticalAccuracy
            guard abs(sample.altitude - previous.altitude) <= maximumChange else {
                // Reject an isolated vertical GPS jump as well as horizontal
                // route jumps. The next valid reading must establish a baseline.
                filteredLocationElevation = nil
                locationElevationReference = nil
                locationElevationReferenceAccuracy = nil
                lastLocationElevationSample = nil
                return
            }
        }
        lastLocationElevationSample = sample

        // A returning barometer starts a new baseline, avoiding overlap with
        // the GPS ascent already included in the shared total.
        relativeAltitudeStreamID = nil
        hasLocationElevationSample = true
        guard !startsNewSegment,
              !isKnownStationary(at: sample.timestamp),
              let previousFiltered = filteredLocationElevation,
              let reference = locationElevationReference else {
            filteredLocationElevation = sample.altitude
            locationElevationReference = sample.altitude
            locationElevationReferenceAccuracy = sample.verticalAccuracy
            return
        }

        let filtered = previousFiltered + configuration.elevationSmoothingFactor
            * (sample.altitude - previousFiltered)
        filteredLocationElevation = filtered
        let threshold = max(
            configuration.locationElevationHysteresis,
            max(locationElevationReferenceAccuracy ?? sample.verticalAccuracy, sample.verticalAccuracy) * 2
        )
        let change = filtered - reference
        if abs(change) >= threshold {
            accumulatedAscent += max(0, change)
            locationElevationReference = filtered
            locationElevationReferenceAccuracy = sample.verticalAccuracy
        }
    }

    private func beginLocationReacquisition() {
        requiresLocationReacquisition = true
        locationReacquisitionCandidate = nil
        lastAcceptedLocation = nil
        routeSegmentStartPending = true
    }

    private func discardUnconfirmedLocationCandidate() {
        if let candidate = locationReacquisitionCandidate, isActive, !isPaused {
            rejectLocation(
                candidate,
                reason: .reacquisitionUnconfirmed,
                limitation: .poorSignal,
                advancesProcessedTimestamp: false
            )
        }
        clearLocationReacquisition()
    }

    private func clearLocationReacquisition() {
        requiresLocationReacquisition = false
        locationReacquisitionCandidate = nil
    }

    private func rejectLocation(
        _ sample: WalkLocationSample,
        reason: LocationRejectionReason,
        limitation: RouteLimitation,
        breaksRouteSegment: Bool = false,
        advancesProcessedTimestamp: Bool = true
    ) {
        guard isActive, !isPaused else { return }
        rejectedLocationCount += 1
        routeLimitation = limitation
        insertTrackPoint(
            trackPoint(
                from: sample,
                isAccepted: false,
                rejectionReason: reason.rawValue,
                startsNewSegment: false
            )
        )
        if advancesProcessedTimestamp {
            lastProcessedLocationDate = max(
                lastProcessedLocationDate ?? sample.timestamp,
                sample.timestamp
            )
        }
        if breaksRouteSegment {
            lastAcceptedLocation = nil
            routeSegmentStartPending = true
            clearLocationReacquisition()
        }
    }

    private func insertTrackPoint(_ point: NewTrackPoint) {
        if trackPoints.last.map({ $0.timestamp <= point.timestamp }) ?? true {
            trackPoints.append(point)
            return
        }
        let insertionIndex = trackPoints.firstIndex {
            $0.timestamp > point.timestamp
        } ?? trackPoints.endIndex
        trackPoints.insert(point, at: insertionIndex)
    }

    private func trackPoint(
        from sample: WalkLocationSample,
        isAccepted: Bool,
        rejectionReason: String?,
        startsNewSegment: Bool
    ) -> NewTrackPoint {
        NewTrackPoint(
            id: UUID(),
            timestamp: sample.timestamp,
            latitude: sample.coordinate.latitude,
            longitude: sample.coordinate.longitude,
            altitude: sample.altitude,
            horizontalAccuracy: sample.horizontalAccuracy,
            verticalAccuracy: sample.verticalAccuracy,
            speed: sample.speed >= 0 ? sample.speed : nil,
            speedAccuracy: sample.speedAccuracy >= 0 ? sample.speedAccuracy : nil,
            course: sample.course >= 0 ? sample.course : nil,
            courseAccuracy: sample.courseAccuracy >= 0 ? sample.courseAccuracy : nil,
            isAccepted: isAccepted,
            rejectionReason: rejectionReason,
            startsNewSegment: startsNewSegment
        )
    }

    private func recordAbsoluteAltitude(
        _ altitude: Double,
        at date: Date,
        source: AltitudeSource,
        quality: MetricQuality
    ) {
        if startAbsoluteAltitude == nil {
            startAbsoluteAltitude = altitude
        }
        currentAbsoluteAltitude = altitude
        absoluteAltitudeDate = date
        altitudeSource = source
        altitudeQuality = quality
    }

    private func effectiveStepCount() -> Int? {
        guard let rawSteps else { return nil }
        var offset = pausedStepsOffset
        if isPaused, let pauseStepsBaseline {
            offset += max(0, rawSteps - pauseStepsBaseline)
        }
        return max(0, rawSteps - offset)
    }

    private func effectivePedometerDistance() -> Double? {
        guard let rawPedometerDistance else { return nil }
        var offset = pausedDistanceOffset
        if isPaused, let pauseDistanceBaseline {
            offset += max(0, rawPedometerDistance - pauseDistanceBaseline)
        }
        return max(0, rawPedometerDistance - offset)
    }

    private func commitPausedOffsets() {
        if let rawSteps, let pauseStepsBaseline {
            pausedStepsOffset += max(0, rawSteps - pauseStepsBaseline)
        }
        if let rawPedometerDistance, let pauseDistanceBaseline {
            pausedDistanceOffset += max(0, rawPedometerDistance - pauseDistanceBaseline)
        }
        pauseStepsBaseline = nil
        pauseDistanceBaseline = nil
    }

    private func selectedDistance() -> (value: Double?, source: DistanceSource) {
        let quality = currentRouteQuality()
        if routeDistance > 0, quality == .good {
            return (routeDistance, .route)
        }
        if let pedometerDistance = effectivePedometerDistance() {
            return (pedometerDistance, .pedometer)
        }
        if routeDistance > 0, quality != .unavailable {
            return (routeDistance, .route)
        }
        return (nil, .unavailable)
    }

    private func currentRouteQuality() -> RouteQuality {
        if routeLimitation == .reducedAccuracy
            || routeLimitation == .permissionDenied
            || routeLimitation == .unavailable {
            return .unavailable
        }
        guard acceptedLocationCount >= 2 else { return .unavailable }
        let total = acceptedLocationCount + rejectedLocationCount
        guard total > 0 else { return .unavailable }
        let rejectedRatio = Double(rejectedLocationCount) / Double(total)
        let acceptedAccuracies = trackPoints
            .filter(\.isAccepted)
            .map(\.horizontalAccuracy)
            .sorted()
        let medianAccuracy = acceptedAccuracies[acceptedAccuracies.count / 2]
        let segmentCount = trackPoints.filter {
            $0.isAccepted && $0.startsNewSegment
        }.count
        return rejectedRatio <= 0.3
            && medianAccuracy <= configuration.preferredHorizontalAccuracy
            && segmentCount == 1
            ? .good
            : .degraded
    }

    private func currentRouteQualityReason() -> RouteQualityReason? {
        if recoveryCause == .locationAccessChanged || routeLimitation == .permissionDenied {
            return .permissionChanged
        }
        switch routeLimitation {
        case .reducedAccuracy:
            return .reducedAccuracy
        case .poorSignal:
            return .poorSignal
        case .unavailable:
            return .locationUnavailable
        case .permissionDenied:
            return .permissionChanged
        case nil:
            if acceptedLocationCount < 2 { return .insufficientPoints }
            return currentRouteQuality() == .degraded ? .poorSignal : nil
        }
    }

    private func currentRouteSegments() -> [[WalkCoordinate]] {
        trackPoints
            .filter(\.isAccepted)
            .reduce(into: [[WalkCoordinate]]()) { segments, point in
                if point.startsNewSegment || segments.isEmpty {
                    segments.append([])
                }
                segments[segments.index(before: segments.endIndex)].append(point.coordinate)
            }
    }

    private func isMoving(at date: Date) -> Bool {
        let speedIsFresh = lastSpeedDate.map {
            date.timeIntervalSince($0) <= configuration.movementEvidenceInterval
        } ?? false
        let hasWalkingSpeed = speedIsFresh
            && (smoothedSpeed ?? 0) >= configuration.movingSpeedThreshold

        let stepsAreFresh = lastStepChangeDate.map {
            date.timeIntervalSince($0) <= configuration.movementEvidenceInterval
        } ?? false

        return hasWalkingSpeed || stepsAreFresh
    }

    private struct ResolvedElevationGain {
        let metres: Double
        let isEstimated: Bool
        let source: AltitudeSource
    }

    /// The ascent to report, with the source and confidence behind it.
    ///
    /// Live sources win whenever they observed at least as much as the
    /// barometric floor count. Floors take over when they did not, which is
    /// the pocketed-walk case: relative-altitude samples never reach a
    /// suspended process, so the live total can be zero for a walk that
    /// plainly climbed. Floors are barometric but coarse (whole flights), so a
    /// walk that leans on them is reported as an estimate from the barometer.
    private func resolvedElevationGain() -> ResolvedElevationGain? {
        let observed: Double? = hasRelativeAltitudeSample || hasLocationElevationSample
            ? accumulatedAscent
            : nil
        let floorMetres: Double? = reconstructedFloorsAscended.flatMap { floors in
            let metres = Double(floors) * configuration.metresPerFloorAscended
            return metres > 0 ? metres : nil
        }

        func fromLiveSources(_ metres: Double) -> ResolvedElevationGain {
            ResolvedElevationGain(
                metres: metres,
                isEstimated: hasLocationElevationSample,
                source: hasLocationElevationSample ? .location : .barometer
            )
        }

        guard let floorMetres else {
            return observed.map(fromLiveSources)
        }
        guard let observed, observed >= floorMetres else {
            return ResolvedElevationGain(
                metres: floorMetres,
                isEstimated: true,
                source: .barometer
            )
        }
        return fromLiveSources(observed)
    }

    /// Whether the walker is *known* to have stopped, as opposed to merely
    /// unobserved.
    ///
    /// Ascent used to be gated on positive movement evidence within a rolling
    /// window, but that evidence is carried by live pedometer callbacks, which
    /// stop arriving once the phone is pocketed and the process is suspended
    /// (the same limitation `reconstructMovingTime` exists to work around).
    /// Rebasing the altitude reference whenever that window lapsed discarded
    /// every climb made with the screen off, which is most of a real walk.
    /// Quiet sensors are not a stop, so only an explicit non-walking
    /// classification rebases now; drift is left to the ascent hysteresis.
    private func isKnownStationary(at date: Date) -> Bool {
        guard let activity = latestElevationActivity,
              activity.confidence >= .medium,
              activity.timestamp <= date else {
            return false
        }

        switch activity.activity {
        case .walking, .running, .unknown:
            return false
        case .stationary, .cycling, .automotive:
            // Activity updates arrive only on change, so a stop stands until a
            // newer step or walking-speed fix supersedes it. It is not aged out
            // on a timer, which would silently re-admit drift while parked.
            let movingSpeedDate = (smoothedSpeed ?? 0) >= configuration.movingSpeedThreshold
                ? lastSpeedDate
                : nil
            return ![lastStepChangeDate, movingSpeedDate]
                .compactMap { $0 }
                .contains { $0 > activity.timestamp }
        }
    }

    private func snapshot(at date: Date) -> WalkMetricsSnapshot {
        let selectedDistance = selectedDistance()
        let moving = isActive && !isPaused && isMoving(at: date)

        let stepMetric: LiveMetric<Int>
        if let steps = effectiveStepCount() {
            stepMetric = LiveMetric(value: steps, availability: .available)
        } else if let pedometerUnavailableReason {
            stepMetric = .unavailable(pedometerUnavailableReason)
        } else {
            stepMetric = .acquiring
        }

        let distanceMetric: LiveMetric<Double>
        if let distance = selectedDistance.value {
            distanceMetric = LiveMetric(value: distance, availability: .available)
        } else if let locationUnavailableReason, rawPedometerDistance == nil {
            distanceMetric = .unavailable(locationUnavailableReason)
        } else {
            distanceMetric = .acquiring
        }

        var speedMetric = timedMetric(
            primaryValue: smoothedSpeed,
            primaryDate: lastSpeedDate,
            fallbackValue: pedometerSpeed,
            fallbackDate: pedometerSpeedDate,
            at: date
        )
        var directionMetric = timedMetric(
            primaryValue: smoothedDirection,
            primaryDate: lastDirectionDate,
            fallbackValue: nil,
            fallbackDate: nil,
            at: date
        )
        var altitudeMetric = timedMetric(
            primaryValue: currentAbsoluteAltitude,
            primaryDate: absoluteAltitudeDate,
            fallbackValue: nil,
            fallbackDate: nil,
            at: date
        )

        if speedMetric.availability == .acquiring,
           let locationUnavailableReason,
           pedometerSpeed == nil {
            speedMetric = .unavailable(locationUnavailableReason)
        }
        if directionMetric.availability == .acquiring,
           let locationUnavailableReason {
            directionMetric = .unavailable(locationUnavailableReason)
        }
        if altitudeMetric.availability == .acquiring,
           let absoluteAltitudeUnavailableReason,
           locationUnavailableReason != nil {
            altitudeMetric = .unavailable(absoluteAltitudeUnavailableReason)
        }

        let resolvedElevation = resolvedElevationGain()
        let elevationMetric: LiveMetric<Double>
        if let resolvedElevation {
            elevationMetric = LiveMetric(value: resolvedElevation.metres, availability: .available)
        } else if let relativeAltitudeUnavailableReason {
            elevationMetric = .unavailable(relativeAltitudeUnavailableReason)
        } else {
            elevationMetric = .acquiring
        }

        return WalkMetricsSnapshot(
            elapsedDuration: elapsedDuration,
            movingDuration: movingDuration,
            pausedDuration: pausedDuration,
            steps: stepMetric,
            distance: distanceMetric,
            distanceSource: selectedDistance.source,
            speed: speedMetric,
            direction: directionMetric,
            absoluteAltitude: altitudeMetric,
            elevationGain: elevationMetric,
            elevationGainIsEstimated: resolvedElevation?.isEstimated ?? false,
            elevationGainSource: resolvedElevation?.source ?? .unavailable,
            currentCoordinate: currentCoordinate,
            routeCoordinates: trackPoints.filter(\.isAccepted).map(\.coordinate),
            routeSegments: currentRouteSegments(),
            routeQuality: currentRouteQuality(),
            routeLimitation: routeLimitation,
            locationAccuracy: locationAccuracy,
            acceptedLocationCount: acceptedLocationCount,
            rejectedLocationCount: rejectedLocationCount,
            isMoving: moving
        )
    }

    private func timedMetric(
        primaryValue: Double?,
        primaryDate: Date?,
        fallbackValue: Double?,
        fallbackDate: Date?,
        at date: Date
    ) -> LiveMetric<Double> {
        if let primaryValue, let primaryDate {
            let availability: MetricAvailability = date.timeIntervalSince(primaryDate)
                <= configuration.metricStaleInterval ? .available : .stale
            return LiveMetric(value: primaryValue, availability: availability)
        }
        if let fallbackValue, let fallbackDate {
            let availability: MetricAvailability = date.timeIntervalSince(fallbackDate)
                <= configuration.metricStaleInterval ? .available : .stale
            return LiveMetric(value: fallbackValue, availability: availability)
        }
        return .acquiring
    }

    private func circularBlend(
        previous: Double?,
        next: Double,
        factor: Double
    ) -> Double {
        guard let previous else { return normalizedDegrees(next) }
        let previousRadians = previous * .pi / 180
        let nextRadians = next * .pi / 180
        let x = (1 - factor) * cos(previousRadians) + factor * cos(nextRadians)
        let y = (1 - factor) * sin(previousRadians) + factor * sin(nextRadians)
        return normalizedDegrees(atan2(y, x) * 180 / .pi)
    }

    private func normalizedDegrees(_ value: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: 360)
        return remainder >= 0 ? remainder : remainder + 360
    }

    private func distance(from start: WalkCoordinate, to end: WalkCoordinate) -> Double {
        let earthRadius = 6_371_000.0
        let startLatitude = start.latitude * .pi / 180
        let endLatitude = end.latitude * .pi / 180
        let latitudeDelta = (end.latitude - start.latitude) * .pi / 180
        let longitudeDelta = (end.longitude - start.longitude) * .pi / 180
        let a = sin(latitudeDelta / 2) * sin(latitudeDelta / 2)
            + cos(startLatitude) * cos(endLatitude)
            * sin(longitudeDelta / 2) * sin(longitudeDelta / 2)
        let clampedA = min(1, max(0, a))
        return earthRadius * 2 * atan2(sqrt(clampedA), sqrt(1 - clampedA))
    }

    private func reset() {
        walkID = nil
        startDate = nil
        timeZoneIdentifier = TimeZone.current.identifier
        lastTickDate = nil
        isActive = false
        isPaused = false
        elapsedDuration = 0
        movingDuration = 0
        pauseWindows = []
        currentPauseStart = nil
        reconstructedMovingDuration = nil
        pausedDuration = 0
        rawSteps = nil
        rawPedometerDistance = nil
        latestPedometerEndDate = nil
        pausedStepsOffset = 0
        pausedDistanceOffset = 0
        pauseStepsBaseline = nil
        pauseDistanceBaseline = nil
        lastStepChangeDate = nil
        pedometerSpeed = nil
        pedometerSpeedDate = nil
        pedometerUnavailableReason = nil
        routeDistance = 0
        acceptedLocationCount = 0
        rejectedLocationCount = 0
        lastProcessedLocationDate = nil
        lastAcceptedLocation = nil
        currentCoordinate = nil
        locationAccuracy = .unknown
        routeLimitation = nil
        locationUnavailableReason = nil
        routeSegmentStartPending = true
        trackPoints = []
        requiresLocationReacquisition = false
        locationReacquisitionCandidate = nil
        recoveryCause = nil
        smoothedSpeed = nil
        maximumSustainedSpeed = nil
        lastSpeedDate = nil
        smoothedDirection = nil
        lastDirectionDate = nil
        relativeAltitudeStreamID = nil
        filteredRelativeAltitude = nil
        latestElevationActivity = nil
        lastRelativeAltitudeDate = nil
        relativeAltitudeReference = nil
        accumulatedAscent = 0
        hasRelativeAltitudeSample = false
        hasLocationElevationSample = false
        reconstructedFloorsAscended = nil
        filteredLocationElevation = nil
        locationElevationReference = nil
        locationElevationReferenceAccuracy = nil
        lastLocationElevationSample = nil
        relativeAltitudeUnavailableReason = nil
        startAbsoluteAltitude = nil
        currentAbsoluteAltitude = nil
        absoluteAltitudeDate = nil
        altitudeSource = .unavailable
        altitudeQuality = .unavailable
        absoluteAltitudeUnavailableReason = nil
    }
}

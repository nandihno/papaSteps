import Foundation
import SwiftData
import Testing
@testable import papaSteps

struct ElevationGainTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test
    func slowClimbBetweenStepCallbacksAccumulatesWithLiveFiltering() async throws {
        let engine = await startedEngine()
        let stream = UUID()
        for second in 0...60 {
            if second.isMultiple(of: 15) {
                _ = await engine.ingestPedometer(steps(second + 1, at: second), receivedAt: date(second))
            }
            _ = await engine.ingestRelativeAltitude(relative(Double(second) * 0.2, at: second, stream: stream), receivedAt: date(second))
        }
        let record = try await engine.finalize(at: date(61))
        #expect((record.elevationGain ?? 0) > 10)
        #expect((record.elevationGain ?? 100) <= 12)
        #expect(record.altitudeSource == .barometer)
    }

    @Test
    func walkingActivitySupportsStairsWithoutGPSSpeedOrSteps() async {
        let engine = await startedEngine()
        let stream = UUID()
        _ = await engine.ingestMotionActivity(activity(.walking, at: 0), receivedAt: date(0))
        for second in 0...20 {
            _ = await engine.ingestRelativeAltitude(relative(Double(second) * 0.3, at: second, stream: stream), receivedAt: date(second))
        }
        let snapshot = await engine.currentSnapshot(at: date(20))
        #expect((snapshot.elevationGain.value ?? 0) > 4)
    }

    @Test
    func stationaryPressureDriftAndSmallNoiseDoNotBecomeAscent() async {
        let engine = await startedEngine()
        let stream = UUID()
        _ = await engine.ingestPedometer(steps(1, at: 0), receivedAt: date(0))
        for second in 0...10 {
            _ = await engine.ingestRelativeAltitude(relative(second.isMultiple(of: 2) ? 0.2 : -0.2, at: second, stream: stream), receivedAt: date(second))
        }
        _ = await engine.ingestMotionActivity(activity(.stationary, at: 11), receivedAt: date(11))
        for second in 11...80 {
            _ = await engine.ingestRelativeAltitude(relative(Double(second), at: second, stream: stream), receivedAt: date(second))
        }
        let snapshot = await engine.currentSnapshot(at: date(80))
        #expect(snapshot.elevationGain.value == 0)
    }

    @Test
    func missingBarometerUsesGPSAndDownhillDoesNotSubtractGain() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        _ = await engine.markMotionUnavailable(.relativeAltitude, reason: "Unavailable", at: start)
        for (second, altitude) in [100.0, 105, 110, 100, 105, 110].enumerated() {
            _ = await engine.ingestLocation(location(altitude, at: second), receivedAt: date(second))
        }
        let snapshot = await engine.currentSnapshot(at: date(6))
        #expect(snapshot.elevationGain.value == 20)
        #expect(snapshot.elevationGainIsEstimated)
        let record = try await engine.finalize(at: date(6))
        #expect(record.elevationGain == 20)
        #expect(record.altitudeSource == .location)
        #expect(record.altitudeQuality == .degraded)
    }

    @Test
    func silentBarometerAlsoFallsBackWithDefaultFiltering() async throws {
        let engine = await startedEngine()
        for second in 0...60 {
            _ = await engine.ingestLocation(location(100 + Double(second) * 0.5, at: second), receivedAt: date(second))
        }
        let record = try await engine.finalize(at: date(61))
        #expect((record.elevationGain ?? 0) >= 24)
        #expect((record.elevationGain ?? 100) <= 30)
    }

    @Test(arguments: [-1.0, 0, 11, Double.infinity, Double.nan])
    func inaccurateGPSDoesNotInventAnElevationValue(accuracy: Double) async {
        let engine = await startedEngine()
        for second in 0...5 {
            _ = await engine.ingestLocation(location(Double(second) * 10, at: second, accuracy: accuracy), receivedAt: date(second))
        }
        let snapshot = await engine.currentSnapshot(at: date(6))
        #expect(snapshot.elevationGain.value == nil)
    }

    @Test
    func rejectedRoutePointsAndGPSNoiseDoNotAddGain() async {
        let engine = await startedEngine()
        for second in 0...20 {
            _ = await engine.ingestLocation(location(second.isMultiple(of: 2) ? 100 : 101, at: second), receivedAt: date(second))
        }
        _ = await engine.ingestLocation(location(500, at: 21, horizontalAccuracy: 100), receivedAt: date(21))
        _ = await engine.ingestLocation(location(500, at: 22), receivedAt: date(22))
        let snapshot = await engine.currentSnapshot(at: date(23))
        #expect(snapshot.elevationGain.value == 0)
    }

    @Test
    func GPSPauseAndSignalGapStartNewBaselines() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        _ = await engine.ingestLocation(location(100, at: 0), receivedAt: date(0))
        _ = await engine.ingestLocation(location(110, at: 1), receivedAt: date(1))
        _ = await engine.pause(at: date(2))
        _ = await engine.ingestLocation(location(150, at: 3), receivedAt: date(3))
        _ = await engine.resume(at: date(4))
        _ = await engine.ingestLocation(location(200, at: 5), receivedAt: date(5))
        _ = await engine.ingestLocation(location(210, at: 6), receivedAt: date(6))
        _ = await engine.ingestLocation(location(300, at: 50), receivedAt: date(50))
        let record = try await engine.finalize(at: date(51))
        #expect(record.elevationGain == 20)
    }

    @Test
    func sourceSwitchesPreserveGainWithoutCountingTheSameClimbTwice() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        let stream = UUID()
        _ = await engine.ingestLocation(location(100, at: 0), receivedAt: date(0))
        _ = await engine.ingestLocation(location(110, at: 1), receivedAt: date(1))
        _ = await engine.ingestRelativeAltitude(relative(50, at: 2, stream: stream), receivedAt: date(2))
        _ = await engine.ingestRelativeAltitude(relative(53, at: 3, stream: stream), receivedAt: date(3))
        _ = await engine.ingestLocation(location(120, at: 4), receivedAt: date(4))
        _ = await engine.markMotionUnavailable(.relativeAltitude, reason: "Lost sensor", at: date(5))
        _ = await engine.ingestLocation(location(120, at: 6), receivedAt: date(6))
        _ = await engine.ingestLocation(location(130, at: 7), receivedAt: date(7))
        _ = await engine.ingestRelativeAltitude(relative(70, at: 8, stream: stream), receivedAt: date(8))
        _ = await engine.ingestRelativeAltitude(relative(73, at: 9, stream: stream), receivedAt: date(9))
        let record = try await engine.finalize(at: date(10))
        #expect(record.elevationGain == 26)
    }

    @Test
    func invalidAndOutOfOrderBarometerSamplesDoNotPoisonGain() async {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        let stream = UUID()
        _ = await engine.ingestPedometer(steps(1, at: 0), receivedAt: date(0))
        _ = await engine.ingestRelativeAltitude(relative(0, at: 0, stream: stream), receivedAt: date(0))
        _ = await engine.ingestRelativeAltitude(relative(.nan, at: 1, stream: stream), receivedAt: date(1))
        _ = await engine.ingestRelativeAltitude(relative(3, at: 2, stream: stream), receivedAt: date(2))
        _ = await engine.ingestRelativeAltitude(relative(100, at: 1, stream: stream), receivedAt: date(3))
        let snapshot = await engine.currentSnapshot(at: date(3))
        #expect(snapshot.elevationGain.value == 3)
    }

    @Test
    func silentBarometerAfterAnInitialReadingFallsBackWithoutBridgingTheGap() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        _ = await engine.ingestRelativeAltitude(relative(0, at: 0, stream: UUID()), receivedAt: date(0))
        _ = await engine.ingestLocation(location(100, at: 1), receivedAt: date(1))
        _ = await engine.ingestLocation(location(120, at: 20), receivedAt: date(20))
        _ = await engine.ingestLocation(location(140, at: 31), receivedAt: date(31))
        _ = await engine.ingestLocation(location(150, at: 32), receivedAt: date(32))
        let record = try await engine.finalize(at: date(33))
        #expect(record.elevationGain == 10)
        #expect(record.altitudeSource == .location)
    }

    @Test
    func invalidAltitudeAndReducedAccuracyRemainUnavailable() async {
        let engine = await startedEngine()
        _ = await engine.ingestRelativeAltitude(relative(.infinity, at: 0, stream: UUID()), receivedAt: date(0))
        _ = await engine.ingestLocation(location(.nan, at: 1), receivedAt: date(1))
        let reduced = WalkLocationSample(
            coordinate: WalkCoordinate(latitude: -37.8, longitude: 144.9),
            timestamp: date(2), altitude: 100, horizontalAccuracy: 5,
            verticalAccuracy: 3, speed: 1, speedAccuracy: 1,
            course: 0, courseAccuracy: 5, accuracyAuthorization: .reduced
        )
        _ = await engine.ingestLocation(reduced, receivedAt: date(2))
        let snapshot = await engine.currentSnapshot(at: date(3))
        #expect(snapshot.elevationGain.value == nil)
        #expect(snapshot.absoluteAltitude.value == nil)
    }

    @Test @MainActor
    func GPSGainSurvivesDraftRecoveryAndFinalSaveInMetres() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        _ = await engine.ingestLocation(location(100, at: 0), receivedAt: date(0))
        _ = await engine.ingestLocation(location(110, at: 1), receivedAt: date(1))
        let checkpoint = try await engine.checkpoint(at: date(2))
        let container = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        try repository.saveDraft(checkpoint)
        let draftRecord = try #require(container.mainContext.fetch(FetchDescriptor<WalkRecord>()).first)
        #expect(draftRecord.elevationGain == 10)
        #expect(draftRecord.altitudeSource == .location)
        let decoded = try JSONDecoder().decode(WalkEngineCheckpoint.self, from: JSONEncoder().encode(checkpoint))
        let restored = WalkMetricsEngine(configuration: configuration)
        _ = await restored.restore(from: decoded, at: date(3))
        _ = await restored.ingestLocation(location(300, at: 4), receivedAt: date(4))
        _ = await restored.ingestLocation(location(310, at: 5), receivedAt: date(5))
        let record = try await restored.finalize(at: date(6))
        _ = try repository.insert(record)
        let saved = try repository.fetchDetail(id: record.id)
        #expect(saved?.elevationGain == 20)
        #expect(saved?.altitudeQuality == .degraded)

        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(checkpoint)) as? [String: Any])
        legacy.removeValue(forKey: "hasLocationElevationSample")
        let legacyCheckpoint = try JSONDecoder().decode(WalkEngineCheckpoint.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(legacyCheckpoint.hasLocationElevationSample == nil)
    }

    @Test
    func pocketedClimbKeepsAccumulatingAfterLiveStepCallbacksStop() async throws {
        let engine = await startedEngine()
        let stream = UUID()
        // One callback at the start, then silence: the process is suspended
        // with the phone pocketed while the barometer keeps reporting. Quiet
        // sensors are not a stop, so the climb must still be credited.
        _ = await engine.ingestPedometer(steps(1, at: 0), receivedAt: date(0))
        for second in 0...120 {
            _ = await engine.ingestRelativeAltitude(relative(Double(second) * 0.5, at: second, stream: stream), receivedAt: date(second))
        }
        let record = try await engine.finalize(at: date(121))
        #expect((record.elevationGain ?? 0) > 55)
        #expect((record.elevationGain ?? 100) <= 60)
        #expect(record.altitudeSource == .barometer)
        #expect(record.altitudeQuality == .good)
    }

    @Test
    func floorsRecoverAscentWhenNoAltitudeSampleEverArrives() async throws {
        let engine = await startedEngine()
        _ = await engine.ingestPedometer(steps(2_000, at: 600), receivedAt: date(600))
        let beforeFloors = await engine.currentSnapshot(at: date(600))
        #expect(beforeFloors.elevationGain.value == nil)

        _ = await engine.applyFloorsReconstruction(24, at: date(601))
        let afterFloors = await engine.currentSnapshot(at: date(601))
        #expect(afterFloors.elevationGain.value == 72)
        #expect(afterFloors.elevationGainIsEstimated)

        let record = try await engine.finalize(at: date(601))
        #expect(record.elevationGain == 72)
        #expect(record.altitudeSource == .barometer)
        #expect(record.altitudeQuality == .degraded)
    }

    @Test
    func liveFloorsHealTheTileWithoutWaitingForFinalization() async throws {
        let engine = await startedEngine()
        let pocketed = PedometerSample(
            startDate: start,
            endDate: date(900),
            cumulativeSteps: 1_400,
            cumulativeDistance: 1_100,
            currentPace: nil,
            currentCadence: nil,
            cumulativeFloorsAscended: 12
        )
        let snapshot = await engine.ingestPedometer(pocketed, receivedAt: date(900))
        #expect(snapshot.elevationGain.value == 36)
        #expect(snapshot.elevationGainIsEstimated)
        #expect(snapshot.elevationGainSource == .barometer)
    }

    @Test
    func floorsDoNotOverrideALargerObservedTotal() async throws {
        let engine = await startedEngine()
        let stream = UUID()
        _ = await engine.ingestPedometer(steps(1, at: 0), receivedAt: date(0))
        for second in 0...120 {
            _ = await engine.ingestRelativeAltitude(relative(Double(second) * 0.5, at: second, stream: stream), receivedAt: date(second))
        }
        _ = await engine.applyFloorsReconstruction(2, at: date(121))
        let record = try await engine.finalize(at: date(121))
        #expect((record.elevationGain ?? 0) > 55)
        #expect(record.altitudeQuality == .good)
    }

    @Test
    func zeroFloorsNeverFabricateAGainForAFlatWalk() async throws {
        let engine = await startedEngine()
        _ = await engine.ingestPedometer(steps(2_000, at: 600), receivedAt: date(600))
        _ = await engine.applyFloorsReconstruction(0, at: date(601))
        let record = try await engine.finalize(at: date(601))
        #expect(record.elevationGain == nil)
    }

    @Test
    func returningBarometerStopsMarkingTheWalkAsEstimatedFromGPS() async throws {
        var configuration = TrackingConfiguration.live
        configuration.elevationSmoothingFactor = 1
        let engine = await startedEngine(configuration)
        let stream = UUID()
        _ = await engine.ingestLocation(location(100, at: 0), receivedAt: date(0))
        _ = await engine.ingestLocation(location(110, at: 1), receivedAt: date(1))
        let estimated = await engine.currentSnapshot(at: date(1))
        #expect(estimated.elevationGainIsEstimated)

        _ = await engine.ingestRelativeAltitude(relative(0, at: 2, stream: stream), receivedAt: date(2))
        _ = await engine.ingestRelativeAltitude(relative(5, at: 3, stream: stream), receivedAt: date(3))
        let snapshot = await engine.currentSnapshot(at: date(3))
        #expect(!snapshot.elevationGainIsEstimated)
        #expect(snapshot.elevationGain.value == 15)

        let record = try await engine.finalize(at: date(4))
        #expect(record.altitudeSource == .barometer)
        #expect(record.altitudeQuality == .good)
    }

    private func startedEngine(_ configuration: TrackingConfiguration = .live) async -> WalkMetricsEngine {
        let engine = WalkMetricsEngine(configuration: configuration)
        _ = await engine.start(id: UUID(), at: start, timeZoneIdentifier: "Australia/Melbourne")
        return engine
    }

    private func date(_ second: Int) -> Date { start.addingTimeInterval(Double(second)) }

    private func steps(_ count: Int, at second: Int) -> PedometerSample {
        PedometerSample(startDate: start, endDate: date(second), cumulativeSteps: count, cumulativeDistance: nil, currentPace: nil, currentCadence: nil)
    }

    private func activity(_ activity: WalkMotionActivity, at second: Int) -> WalkMotionActivitySample {
        WalkMotionActivitySample(timestamp: date(second), activity: activity, confidence: .high)
    }

    private func relative(_ altitude: Double, at second: Int, stream: UUID) -> RelativeAltitudeSample {
        RelativeAltitudeSample(streamID: stream, timestamp: date(second), relativeAltitude: altitude)
    }

    private func location(_ altitude: Double, at second: Int, accuracy: Double = 3, horizontalAccuracy: Double = 5) -> WalkLocationSample {
        WalkLocationSample(coordinate: WalkCoordinate(latitude: -37.8 + Double(second) * 0.00001, longitude: 144.9), timestamp: date(second), altitude: altitude, horizontalAccuracy: horizontalAccuracy, verticalAccuracy: accuracy, speed: 1.2, speedAccuracy: 0.5, course: 0, courseAccuracy: 5, accuracyAuthorization: .full)
    }
}

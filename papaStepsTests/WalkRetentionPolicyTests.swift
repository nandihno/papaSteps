import Foundation
import SwiftData
import Testing
@testable import papaSteps

struct WalkRetentionPolicyTests {
    @Test
    func cutoffUsesCalendarMonthsAndHandlesShorterMonths() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Melbourne"))
        let policy = WalkRetentionPolicy(calendar: calendar)
        let date = try #require(calendar.date(from: DateComponents(
            year: 2026, month: 7, day: 31, hour: 12
        )))
        let cutoff = try #require(policy.cutoff(at: date))
        let parts = calendar.dateComponents([.year, .month, .day, .hour], from: cutoff)
        #expect(parts.year == 2026)
        #expect(parts.month == 2)
        #expect(parts.day == 28)
        #expect(parts.hour == 12)
    }

    @Test @MainActor
    func cleanupDeletesOnlyExpiredCompletedWalksAndTheirPoints() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "papaSteps-retention-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let schema = Schema(versionedSchema: PapaStepsSchemaV5.self)
        let configuration = ModelConfiguration(
            "retention-test", schema: schema,
            url: directory.appending(path: "walks.store"), cloudKitDatabase: .none
        )
        let container = try ModelContainer(for: schema, configurations: configuration)
        let cutoff = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredID = UUID()
        let healthID = UUID()
        let boundaryID = UUID()
        let draftID = UUID()
        let interruptedID = UUID()

        func insert(_ id: UUID, end: Date?, status: WalkFinalizationStatus, health: Bool = false) {
            let record = WalkRecord(
                id: id, createdAt: cutoff, startDate: cutoff.addingTimeInterval(-1_000),
                timeZoneIdentifier: "UTC"
            )
            record.endDate = end
            record.finalizationStatus = status
            if health { record.originRawValue = WalkOrigin.appleHealth.rawValue }
            let point = WalkTrackPoint(
                id: UUID(), timestamp: cutoff, latitude: 1, longitude: 2, altitude: 0,
                horizontalAccuracy: 1, verticalAccuracy: 1, speed: nil, speedAccuracy: nil,
                course: nil, courseAccuracy: nil, isAccepted: true,
                rejectionReason: nil, startsNewSegment: true
            )
            point.walk = record
            container.mainContext.insert(record)
            container.mainContext.insert(point)
        }
        insert(expiredID, end: cutoff.addingTimeInterval(-1), status: .completed)
        insert(healthID, end: cutoff.addingTimeInterval(-1), status: .completed, health: true)
        insert(boundaryID, end: cutoff, status: .completed)
        insert(draftID, end: nil, status: .draft)
        // Even an inconsistent unfinished record with an old end date is protected.
        insert(interruptedID, end: cutoff.addingTimeInterval(-1), status: .interrupted)
        try container.mainContext.save()

        let removed = try await Task.detached {
            let worker = WalkRetentionWorker(modelContainer: container)
            return try await worker.deleteCompletedWalks(endingBefore: cutoff)
        }.value
        #expect(removed == [expiredID, healthID])

        let verification = ModelContext(container)
        let remaining = try verification.fetch(FetchDescriptor<WalkRecord>())
        #expect(Set(remaining.map(\.id)) == [boundaryID, draftID, interruptedID])
        #expect(try verification.fetchCount(FetchDescriptor<WalkTrackPoint>()) == 3)
        let repository = SwiftDataWalkRepository(modelContainer: container)
        let visibleIDs = Set(try repository.fetchSummaries().map(\.id))
        #expect(!visibleIDs.contains(expiredID))
        #expect(!visibleIDs.contains(healthID))
        #expect(visibleIDs.contains(boundaryID))

        let repeated = try await Task.detached {
            let worker = WalkRetentionWorker(modelContainer: container)
            return try await worker.deleteCompletedWalks(endingBefore: cutoff)
        }.value
        #expect(repeated.isEmpty)
    }
}

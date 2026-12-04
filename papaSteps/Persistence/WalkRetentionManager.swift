import Foundation
import OSLog
import SwiftData

/// Owns a separate context so deleting old routes never blocks the UI context.
@ModelActor
actor WalkRetentionWorker {
    func deleteCompletedWalks(
        endingBefore cutoff: Date, eligibleIDs: Set<UUID>? = nil
    ) throws -> Set<UUID> {
        let descriptor = FetchDescriptor<WalkRecord>(
            predicate: #Predicate { record in
                if let endDate = record.endDate {
                    endDate < cutoff
                } else {
                    false
                }
            }
        )
        let expired = try modelContext.fetch(descriptor).filter {
            $0.finalizationStatus == .completed && (eligibleIDs?.contains($0.id) ?? true)
        }
        let ids = Set(expired.map(\.id))
        for record in expired {
            modelContext.delete(record)
        }
        if !expired.isEmpty {
            try modelContext.save()
        }
        return ids
    }
}

@MainActor
final class WalkRetentionManager {
    private static let logger = Logger(
        subsystem: "org.nando.papaSteps", category: "WalkRetention"
    )
    private let container: ModelContainer
    private let policy: WalkRetentionPolicy
    private var activeTask: Task<Set<UUID>, Error>?

    init(container: ModelContainer, policy: WalkRetentionPolicy = WalkRetentionPolicy()) {
        self.container = container
        self.policy = policy
    }

    /// Concurrent launch/foreground requests share one pass. No draft is deleted.
    func prune(at date: Date = Date(), eligibleIDs: Set<UUID>? = nil) async -> Set<UUID> {
        if let activeTask {
            return (try? await activeTask.value) ?? []
        }
        guard let cutoff = policy.cutoff(at: date) else { return [] }
        let container = container
        let task = Task.detached(priority: .utility) {
            let worker = WalkRetentionWorker(modelContainer: container)
            return try await worker.deleteCompletedWalks(endingBefore: cutoff, eligibleIDs: eligibleIDs)
        }
        activeTask = task
        defer { activeTask = nil }
        do {
            return try await task.value
        } catch {
            Self.logger.error("Walk retention failed: \(error.localizedDescription, privacy: .public)")
            return []
        }
    }
}

import Foundation
import SwiftData

struct WalkDeletionIntent: Codable, Equatable, Sendable {
    let walkID: UUID
    let healthWorkoutID: UUID?
}

/// A pending operation is local-only and must never be treated as a confirmed
/// deletion until the source store has been checked.
@Model
final class PendingWalkDeletion {
    var operationID: UUID = UUID()
    var payload: Data = Data()

    init(operationID: UUID, payload: Data) {
        self.operationID = operationID
        self.payload = payload
    }
}

@MainActor
enum WalkDeletionJournalContainer {
    static func make(isStoredInMemoryOnly: Bool = false, url: URL? = nil) throws -> ModelContainer {
        let schema = Schema([PendingWalkDeletion.self])
        let configuration: ModelConfiguration
        if let url {
            configuration = ModelConfiguration(
                "WalkDeletionJournal", schema: schema, url: url, cloudKitDatabase: .none
            )
        } else {
            configuration = ModelConfiguration(
                "WalkDeletionJournal", schema: schema,
                isStoredInMemoryOnly: isStoredInMemoryOnly, cloudKitDatabase: .none
            )
        }
        return try ModelContainer(for: schema, configurations: configuration)
    }
}

@MainActor
final class WalkDeletionJournal {
    enum JournalError: Error { case duplicateOperation(UUID) }

    private let context: ModelContext
    private let sourceContainer: ModelContainer
    private let ledger: CompletedWalkSyncLedger

    init(
        container: ModelContainer, sourceContainer: ModelContainer, ledger: CompletedWalkSyncLedger
    ) {
        context = ModelContext(container)
        context.autosaveEnabled = false
        self.sourceContainer = sourceContainer
        self.ledger = ledger
    }

    /// Persist before deleting any source records. Returns nil for an operation
    /// containing no completed walks, such as discarding a draft.
    func prepare(_ intents: [WalkDeletionIntent]) throws -> UUID? {
        guard !intents.isEmpty else { return nil }
        let id = UUID()
        let payload = try JSONEncoder().encode(intents)
        context.insert(PendingWalkDeletion(operationID: id, payload: payload))
        try save()
        return id
    }

    /// Confirm only identities whose original records are absent. A crash after
    /// ledger commit but before journal cleanup is safe: merging is idempotent.
    func resolve(_ operationID: UUID?) throws {
        guard let operationID else { return }
        let descriptor = FetchDescriptor<PendingWalkDeletion>(
            predicate: #Predicate { $0.operationID == operationID }
        )
        let rows = try context.fetch(descriptor)
        guard rows.count <= 1 else { throw JournalError.duplicateOperation(operationID) }
        guard let row = rows.first else { return }
        let intents = try JSONDecoder().decode([WalkDeletionIntent].self, from: row.payload)
        // A fresh context sees commits from both the UI and retention contexts.
        let source = ModelContext(sourceContainer)
        let present = Set(try source.fetch(FetchDescriptor<WalkRecord>()).map(\.id))
        let confirmed = intents.filter { !present.contains($0.walkID) }.map {
            CompletedWalkSyncDeletion(walkID: $0.walkID, healthWorkoutID: $0.healthWorkoutID)
        }
        if !confirmed.isEmpty {
            try ledger.merge([], deletions: confirmed, retentionCutoff: .distantPast)
        }
        context.delete(row)
        try save()
    }

    /// Call only when no deletion operation is in flight, such as app startup.
    func recoverPending() throws {
        let ids = try context.fetch(FetchDescriptor<PendingWalkDeletion>()).map(\.operationID)
        for id in ids { try resolve(id) }
    }

    /// Include pending intents to close the window between source deletion and
    /// ledger confirmation. If the source deletion fails, resolving the intent
    /// removes this temporary suppression.
    func suppressedHealthWorkoutIDs(in ids: Set<UUID>) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let state = try ledger.state()
        guard state.formatVersion == CompletedWalkSyncState.currentFormatVersion else {
            throw CompletedWalkSyncReconciler.ReconciliationError.unsupportedStateFormat(
                state.formatVersion)
        }
        var suppressed = Set(ids.filter { state.deletedIdentities.contains(.healthWorkout($0)) })
        for row in try context.fetch(FetchDescriptor<PendingWalkDeletion>()) {
            let intents = try JSONDecoder().decode([WalkDeletionIntent].self, from: row.payload)
            suppressed.formUnion(intents.compactMap(\.healthWorkoutID).filter(ids.contains))
        }
        return suppressed
    }

    private func save() throws {
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }
}

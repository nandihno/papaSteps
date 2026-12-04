import Foundation
import SwiftData

/// Local, transport-independent reconciliation state. It is deliberately
/// separate from both the recording store and the staging mirror.
@Model
final class CompletedWalkSyncLedgerRecord {
    var payload: Data = Data()

    init(payload: Data) {
        self.payload = payload
    }
}

@MainActor
enum CompletedWalkSyncLedgerContainer {
    static func make(isStoredInMemoryOnly: Bool = false, url: URL? = nil) throws -> ModelContainer {
        let schema = Schema([CompletedWalkSyncLedgerRecord.self])
        let configuration: ModelConfiguration
        if let url {
            configuration = ModelConfiguration(
                "CompletedWalkSyncLedger", schema: schema, url: url, cloudKitDatabase: .none
            )
        } else {
            configuration = ModelConfiguration(
                "CompletedWalkSyncLedger", schema: schema,
                isStoredInMemoryOnly: isStoredInMemoryOnly, cloudKitDatabase: .none
            )
        }
        return try ModelContainer(for: schema, configurations: configuration)
    }
}

@MainActor
final class CompletedWalkSyncLedger {
    enum LedgerError: Error { case multipleRecords }

    private let context: ModelContext

    init(container: ModelContainer) {
        context = ModelContext(container)
        context.autosaveEnabled = false
    }

    func state() throws -> CompletedWalkSyncState {
        guard let record = try record() else { return CompletedWalkSyncState() }
        return try JSONDecoder().decode(CompletedWalkSyncState.self, from: record.payload)
    }

    @discardableResult
    func merge(
        _ incoming: [CompletedWalkSyncState],
        deletions: [CompletedWalkSyncDeletion] = [],
        retentionCutoff: Date
    ) throws -> CompletedWalkSyncResult {
        let existing = try record()
        let previous =
            try existing.map {
                try JSONDecoder().decode(CompletedWalkSyncState.self, from: $0.payload)
            } ?? CompletedWalkSyncState()
        let result = try CompletedWalkSyncReconciler.merge(
            [previous] + incoming, deletions: deletions, retentionCutoff: retentionCutoff
        )
        let data = try JSONEncoder().encode(result.state)
        if let existing {
            existing.payload = data
        } else {
            context.insert(CompletedWalkSyncLedgerRecord(payload: data))
        }
        do {
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
        return result
    }

    private func record() throws -> CompletedWalkSyncLedgerRecord? {
        let rows = try context.fetch(FetchDescriptor<CompletedWalkSyncLedgerRecord>())
        guard rows.count <= 1 else { throw LedgerError.multipleRecords }
        return rows.first
    }
}

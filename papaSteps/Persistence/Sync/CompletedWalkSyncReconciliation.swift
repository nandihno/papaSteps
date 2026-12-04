import CryptoKit
import Foundation

/// Identifiers describe papaSteps records only; deleting one never deletes an
/// Apple Health workout. A workout ID also links independent Health imports.
enum CompletedWalkSyncIdentity: Hashable, Codable, Sendable {
    case walk(UUID)
    case healthWorkout(UUID)

    fileprivate var sortKey: String {
        switch self {
        case .walk(let id): "walk:" + id.uuidString
        case .healthWorkout(let id): "health:" + id.uuidString
        }
    }
}

/// A deletion is permanent for these identities, even if an offline device
/// later supplies an older or newer copy. It contains no route or Health data.
struct CompletedWalkSyncDeletion: Codable, Equatable, Sendable {
    let identities: Set<CompletedWalkSyncIdentity>

    init(walkID: UUID, healthWorkoutID: UUID? = nil) {
        var identities: Set<CompletedWalkSyncIdentity> = [.walk(walkID)]
        if let healthWorkoutID { identities.insert(.healthWorkout(healthWorkoutID)) }
        self.identities = identities
    }
}

/// A transport-independent state. Conflicting candidates are deliberately
/// retained until a later reconciliation policy can safely combine them.
struct CompletedWalkSyncState: Codable, Equatable, Sendable {
    static let currentFormatVersion = 1
    var formatVersion = currentFormatVersion
    var candidates: [CompletedWalkSnapshot] = []
    var deletedIdentities: Set<CompletedWalkSyncIdentity> = []
}

struct CompletedWalkSyncConflict: Equatable, Sendable {
    let identities: Set<CompletedWalkSyncIdentity>
    let candidates: [CompletedWalkSnapshot]
}

struct CompletedWalkSyncResult: Equatable, Sendable {
    let state: CompletedWalkSyncState
    /// Only walks with one unambiguous version are eligible for application.
    let ready: [CompletedWalkSnapshot]
    let conflicts: [CompletedWalkSyncConflict]
}

enum CompletedWalkSyncReconciler {
    enum ReconciliationError: Error {
        case unsupportedFormat(Int)
        case unsupportedStateFormat(Int)
        case missingEndDate(UUID)
        case conflictingPayloadDigest
    }

    /// Merge is order-independent and idempotent for a shared retention cutoff.
    /// It does not write either device's data or choose a winner for conflicts.
    static func merge(
        _ states: [CompletedWalkSyncState],
        deletions: [CompletedWalkSyncDeletion] = [],
        retentionCutoff: Date
    ) throws -> CompletedWalkSyncResult {
        for state in states where state.formatVersion != CompletedWalkSyncState.currentFormatVersion
        {
            throw ReconciliationError.unsupportedStateFormat(state.formatVersion)
        }
        var deleted = states.reduce(into: Set<CompletedWalkSyncIdentity>()) {
            $0.formUnion($1.deletedIdentities)
        }
        for deletion in deletions { deleted.formUnion(deletion.identities) }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var distinct: [String: CompletedWalkSnapshot] = [:]
        for snapshot in states.flatMap(\.candidates) {
            guard snapshot.formatVersion == CompletedWalkSnapshot.currentFormatVersion else {
                throw ReconciliationError.unsupportedFormat(snapshot.formatVersion)
            }
            guard snapshot.endDate != nil else {
                throw ReconciliationError.missingEndDate(snapshot.id)
            }
            let digest = SHA256.hash(data: try encoder.encode(snapshot))
                .map { String(format: "%02x", $0) }.joined()
            if let existing = distinct[digest], existing != snapshot {
                throw ReconciliationError.conflictingPayloadDigest
            }
            distinct[digest] = snapshot
        }

        let ordered = distinct.sorted { $0.key < $1.key }.map(\.value)
        // Propagate a deletion across all known aliases before dropping copies.
        // Preserve the expanded markers so later offline merges cannot revive a
        // duplicate under another walk ID for the same Health workout.
        var previousCount = -1
        while previousCount != deleted.count {
            previousCount = deleted.count
            for snapshot in ordered {
                let identities = identities(for: snapshot)
                if !identities.isDisjoint(with: deleted) { deleted.formUnion(identities) }
            }
        }

        let retained = ordered.filter {
            $0.endDate! >= retentionCutoff && identities(for: $0).isDisjoint(with: deleted)
        }
        var groups: [(Set<CompletedWalkSyncIdentity>, [CompletedWalkSnapshot])] = []
        for snapshot in retained {
            var keys = identities(for: snapshot)
            var members = [snapshot]
            var index = 0
            while index < groups.count {
                if !groups[index].0.isDisjoint(with: keys) {
                    keys.formUnion(groups[index].0)
                    members.append(contentsOf: groups.remove(at: index).1)
                    index = 0
                } else {
                    index += 1
                }
            }
            groups.append((keys, members))
        }
        groups.sort {
            ($0.0.map(\.sortKey).min() ?? "") < ($1.0.map(\.sortKey).min() ?? "")
        }
        let ready = groups.filter { $0.1.count == 1 }.map { $0.1[0] }
        let conflicts = groups.filter { $0.1.count > 1 }.map {
            CompletedWalkSyncConflict(identities: $0.0, candidates: $0.1)
        }
        return CompletedWalkSyncResult(
            state: CompletedWalkSyncState(candidates: retained, deletedIdentities: deleted),
            ready: ready,
            conflicts: conflicts
        )
    }

    private static func identities(for snapshot: CompletedWalkSnapshot) -> Set<
        CompletedWalkSyncIdentity
    > {
        var result: Set<CompletedWalkSyncIdentity> = [.walk(snapshot.id)]
        if let id = snapshot.healthKitWorkoutUUID { result.insert(.healthWorkout(id)) }
        return result
    }
}

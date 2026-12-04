import AppIntents
import Foundation
import OSLog
import SwiftData

@MainActor
private final class WalkSessionStoreReference {
    weak var store: WalkSessionStore?
}

@MainActor
final class AppDependencies {
    private static let logger = Logger(subsystem: "org.nando.papaSteps", category: "WalkStaging")
    let modelContainer: ModelContainer
    let walkRepository: any WalkRepository
    let walkSessionStore: WalkSessionStore
    let walkHistoryStore: WalkHistoryStore
    let tabRouter: AppTabRouter
    let progressStore: ProgressStore
    let walkHealthStore: WalkHealthStore
    let healthWorkoutImportStore: HealthWorkoutImportStore
    let healthWorkoutAutoImporter: HealthWorkoutAutoImporter
    let walkDisplayPreferences: WalkDisplayPreferences
    let walkRetentionManager: WalkRetentionManager
    let activityActionHandler: WalkActivityActionHandler?
    let startWalkActionHandler: WalkStartActionHandler?
    private let stagingStore: CompletedWalkStagingStore?
    private let stagingRepository: SwiftDataWalkRepository?
    private let stagingRequired: Bool
    private let deletionJournal: WalkDeletionJournal?
    private var stagingTask: Task<Void, Never>?
    private var isPruning = false
#if DEBUG
    let sensorDiagnosticsStore: SensorDiagnosticsStore
#endif

    private init(
        modelContainer: ModelContainer,
        walkRepository: any WalkRepository,
        walkSessionStore: WalkSessionStore,
        walkHealthStore: WalkHealthStore,
        healthWorkoutImportStore: HealthWorkoutImportStore,
        healthWorkoutAutoImporter: HealthWorkoutAutoImporter,
        tabRouter: AppTabRouter = AppTabRouter(),
        walkDisplayPreferences: WalkDisplayPreferences = WalkDisplayPreferences(),
        activityActionHandler: WalkActivityActionHandler? = nil,
        startWalkActionHandler: WalkStartActionHandler? = nil,
        sensorDiagnosticsStore: SensorDiagnosticsStore? = nil,
        stagingStore: CompletedWalkStagingStore? = nil,
        stagingRequired: Bool = false,
        deletionJournal: WalkDeletionJournal? = nil
    ) {
        self.modelContainer = modelContainer
        self.stagingStore = stagingStore
        self.stagingRepository = walkRepository as? SwiftDataWalkRepository
        self.stagingRequired = stagingRequired
        self.deletionJournal = deletionJournal
        walkRetentionManager = WalkRetentionManager(container: modelContainer)
        self.walkRepository = walkRepository
        self.walkSessionStore = walkSessionStore
        self.walkHealthStore = walkHealthStore
        self.healthWorkoutImportStore = healthWorkoutImportStore
        self.healthWorkoutAutoImporter = healthWorkoutAutoImporter
        self.tabRouter = tabRouter
        self.walkDisplayPreferences = walkDisplayPreferences
        self.activityActionHandler = activityActionHandler
        self.startWalkActionHandler = startWalkActionHandler
        let historyStore = WalkHistoryStore(repository: walkRepository)
        let progressStore = ProgressStore(repository: walkRepository)
        walkHistoryStore = historyStore
        self.progressStore = progressStore
        // A background auto-import can land while History is already on screen,
        // so refresh the derived stores rather than waiting for a scene change.
        healthWorkoutAutoImporter.onWalksImported = { [weak historyStore, weak progressStore] in
            historyStore?.load()
            progressStore?.refresh()
        }
#if DEBUG
        guard let sensorDiagnosticsStore else {
            preconditionFailure("Debug builds require sensor diagnostics dependencies.")
        }
        self.sensorDiagnosticsStore = sensorDiagnosticsStore
#endif
    }

    func pruneExpiredWalks() async {
        guard !isPruning else { return }
        isPruning = true
        defer { isPruning = false }
        stagingTask?.cancel()
        await stagingTask?.value
        stagingTask = nil
        let now = Date()
        var retentionOperation: UUID?
        var eligibleIDs: Set<UUID>?
        if stagingRequired {
            do {
                guard let stagingStore, let deletionJournal else {
                    throw SwiftDataWalkRepository.StagingError.unavailable
                }
                try deletionJournal.recoverPending()
                if let cutoff = WalkRetentionPolicy().cutoff(at: now) {
                    let source = ModelContext(modelContainer)
                    let expired = try source.fetch(FetchDescriptor<WalkRecord>()).filter {
                        $0.finalizationStatus == .completed && ($0.endDate.map { $0 < cutoff } ?? false)
                    }
                    eligibleIDs = Set(expired.map(\.id))
                    retentionOperation = try deletionJournal.prepare(expired.map {
                        WalkDeletionIntent(walkID: $0.id, healthWorkoutID: $0.healthKitWorkoutUUID)
                    })
                    try stagingStore.removeExpired(before: cutoff)
                }
            } catch {
                // The source store was not changed, so any prepared intent is
                // cancelled by resolving it against the still-present walks.
                try? deletionJournal?.resolve(retentionOperation)
                Self.logger.error("Staged walk retention failed: \(error.localizedDescription, privacy: .public)")
                return
            }
        }
        let expired = await walkRetentionManager.prune(at: now, eligibleIDs: eligibleIDs)
        do {
            try deletionJournal?.resolve(retentionOperation)
        } catch {
            // The intent remains durable and is checked again on foreground.
            Self.logger.error("Retention deletion recovery failed: \(error.localizedDescription, privacy: .public)")
        }
        if !expired.isEmpty {
            do {
                for id in expired { try stagingStore?.remove(id: id) }
            } catch {
                Self.logger.error("Staged walk cleanup failed: \(error.localizedDescription, privacy: .public)")
            }
            walkHistoryStore.removeExpiredWalks(expired)
            progressStore.refresh()
        }
        if stagingRequired, let stagingRepository {
            stagingTask = Task {
                do {
                    try await stagingRepository.reconcileStaging()
                } catch is CancellationError {
                    // Foreground retention starts a fresh pass.
                } catch {
                    Self.logger.error("Completed walk reconciliation failed: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    static func live() throws -> AppDependencies {
        let modelContainer = try PersistenceContainer.make()
        let stagingStore: CompletedWalkStagingStore?
        do {
            stagingStore = CompletedWalkStagingStore(container: try CompletedWalkStagingContainer.make())
        } catch {
            Self.logger.error("Completed walk store could not open: \(error.localizedDescription, privacy: .public)")
            stagingStore = nil
        }
        let deletionJournal: WalkDeletionJournal?
        do {
            let ledger = CompletedWalkSyncLedger(container: try CompletedWalkSyncLedgerContainer.make())
            let journal = WalkDeletionJournal(
                container: try WalkDeletionJournalContainer.make(),
                sourceContainer: modelContainer,
                ledger: ledger
            )
            try journal.recoverPending()
            deletionJournal = journal
        } catch {
            Self.logger.error("Walk deletion journal could not open: \(error.localizedDescription, privacy: .public)")
            deletionJournal = nil
        }
        let repository = SwiftDataWalkRepository(
            modelContainer: modelContainer, stagingStore: stagingStore, stagingRequired: true,
            deletionJournal: deletionJournal, deletionJournalRequired: true
        )
        let healthClient = LiveHealthCapabilityClient()
        let healthPreferences = LiveHealthPreferences()
        let walkHealthStore = WalkHealthStore(
            client: healthClient,
            preferences: healthPreferences,
            repository: repository
        )
        let autoImporter = HealthWorkoutAutoImporter(
            client: healthClient,
            repository: repository,
            healthStore: walkHealthStore,
            preferences: healthPreferences
        )
        let motionClient = LiveMotionCapabilityClient()
        let locationClient = LiveLocationCapabilityClient()
        let walkCoordinator = LiveWalkSessionCoordinator(
            motionClient: motionClient,
            locationClient: locationClient
        )
        let storeReference = WalkSessionStoreReference()
        let actionHandler = WalkActivityActionHandler { request in
            await storeReference.store?.performExternalAction(request)
        }
        let notificationClient = LiveWalkNotificationClient(
            actionHandler: actionHandler
        )
        let walkSessionStore = WalkSessionStore(
            coordinator: walkCoordinator,
            repository: repository,
            healthStore: walkHealthStore,
            liveActivityClient: LiveWalkActivityClient(),
            notificationClient: notificationClient,
            reminderPreferences: LiveWalkReminderPreferences()
        )
        storeReference.store = walkSessionStore
        AppDependencyManager.shared.add(dependency: actionHandler)

        let tabRouter = AppTabRouter()
        let startHandler = WalkStartActionHandler {
            guard walkSessionStore.state == .idle else { return .alreadyInProgress }
            guard !walkSessionStore.needsPermissionExplanation else { return .needsPermissionSetup }
            tabRouter.select(.walk)
            await walkSessionStore.start(requestPermissions: false)
            return .started
        }
        AppDependencyManager.shared.add(dependency: startHandler)
#if DEBUG
        let sensorDiagnosticsStore = SensorDiagnosticsStore(
            motionClient: motionClient,
            locationClient: locationClient,
            healthClient: healthClient
        )
#else
        let sensorDiagnosticsStore: SensorDiagnosticsStore? = nil
#endif

        let dependencies = AppDependencies(
            modelContainer: modelContainer,
            walkRepository: repository,
            walkSessionStore: walkSessionStore,
            walkHealthStore: walkHealthStore,
            healthWorkoutImportStore: HealthWorkoutImportStore(
                client: healthClient,
                repository: repository,
                healthStore: walkHealthStore
            ),
            healthWorkoutAutoImporter: autoImporter,
            tabRouter: tabRouter,
            activityActionHandler: actionHandler,
            startWalkActionHandler: startHandler,
            sensorDiagnosticsStore: sensorDiagnosticsStore,
            stagingStore: stagingStore,
            stagingRequired: true,
            deletionJournal: deletionJournal
        )
        // Registered here rather than from a view: a HealthKit background launch
        // wakes the app without necessarily rendering a scene.
        autoImporter.activate()
        return dependencies
    }

    static func preview() throws -> AppDependencies {
        let modelContainer = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: modelContainer)
        let healthClient = FakeHealthCapabilityClient()
        let healthWorkoutStart = Date().addingTimeInterval(-24 * 60 * 60)
        let healthWorkout = HealthWalkingWorkout(
            id: UUID(uuidString: "6670A2A3-54DF-4A61-A64B-8584540EF1B5")!,
            startDate: healthWorkoutStart,
            endDate: healthWorkoutStart.addingTimeInterval(1_200),
            movingDuration: 1_080,
            distanceMeters: 1_450,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        healthClient.walkingWorkoutCandidates = [healthWorkout]
        healthClient.walkingWorkoutImports[healthWorkout.id] =
            HealthWalkingWorkoutImport(workout: healthWorkout, routePoints: [])
        let healthPreferences = FakeHealthPreferences()
        let walkHealthStore = WalkHealthStore(
            client: healthClient,
            preferences: healthPreferences,
            repository: repository
        )
        let motionClient = FakeMotionCapabilityClient()
        let locationClient = FakeLocationCapabilityClient()
        let walkCoordinator = LiveWalkSessionCoordinator(
            motionClient: motionClient,
            locationClient: locationClient
        )
#if DEBUG
        let sensorDiagnosticsStore = SensorDiagnosticsStore(
            motionClient: motionClient,
            locationClient: locationClient,
            healthClient: healthClient
        )
#else
        let sensorDiagnosticsStore: SensorDiagnosticsStore? = nil
#endif

        return AppDependencies(
            modelContainer: modelContainer,
            walkRepository: repository,
            walkSessionStore: WalkSessionStore(
                coordinator: walkCoordinator,
                repository: repository,
                healthStore: walkHealthStore
            ),
            walkHealthStore: walkHealthStore,
            healthWorkoutImportStore: HealthWorkoutImportStore(
                client: healthClient,
                repository: repository,
                healthStore: walkHealthStore
            ),
            healthWorkoutAutoImporter: HealthWorkoutAutoImporter(
                client: healthClient,
                repository: repository,
                healthStore: walkHealthStore,
                preferences: healthPreferences
            ),
            sensorDiagnosticsStore: sensorDiagnosticsStore
        )
    }

#if DEBUG
    static func uiTesting(
        permissionNotDetermined: Bool,
        recoverableDraft: Bool = false
    ) throws -> AppDependencies {
        let modelContainer = try PersistenceContainer.make(isStoredInMemoryOnly: true)
        let repository = SwiftDataWalkRepository(modelContainer: modelContainer)
        let healthClient = FakeHealthCapabilityClient()
        let healthWorkoutStart = Date().addingTimeInterval(-24 * 60 * 60)
        let healthWorkout = HealthWalkingWorkout(
            id: UUID(uuidString: "6670A2A3-54DF-4A61-A64B-8584540EF1B5")!,
            startDate: healthWorkoutStart,
            endDate: healthWorkoutStart.addingTimeInterval(1_200),
            movingDuration: 1_080,
            distanceMeters: 1_450,
            sourceName: "Apple Watch",
            sourceBundleIdentifier: "com.apple.health",
            timeZoneIdentifier: "Australia/Melbourne"
        )
        healthClient.walkingWorkoutCandidates = [healthWorkout]
        healthClient.walkingWorkoutImports[healthWorkout.id] =
            HealthWalkingWorkoutImport(workout: healthWorkout, routePoints: [])
        let healthPreferences = FakeHealthPreferences()
        let walkHealthStore = WalkHealthStore(
            client: healthClient,
            preferences: healthPreferences,
            repository: repository
        )
        if recoverableDraft {
            try repository.saveDraft(
                .sample(
                    id: UUID(),
                    startDate: Date(timeIntervalSince1970: 1_800_000_000)
                )
            )
        }
        let permissionSnapshot = WalkPermissionSnapshot(
            motionAuthorization: permissionNotDetermined ? .notDetermined : .authorized,
            locationAuthorization: permissionNotDetermined ? .notDetermined : .whenInUse,
            locationAccuracy: permissionNotDetermined ? .unknown : .full,
            stepCountingAvailable: true,
            pedometerDistanceAvailable: true,
            relativeAltitudeAvailable: true,
            absoluteAltitudeAvailable: true
        )
#if DEBUG
        let sensorDiagnosticsStore = SensorDiagnosticsStore(
            motionClient: FakeMotionCapabilityClient(),
            locationClient: FakeLocationCapabilityClient(),
            healthClient: healthClient
        )
#else
        let sensorDiagnosticsStore: SensorDiagnosticsStore? = nil
#endif

        return AppDependencies(
            modelContainer: modelContainer,
            walkRepository: repository,
            walkSessionStore: WalkSessionStore(
                coordinator: FakeWalkSessionCoordinator(
                    permissionSnapshot: permissionSnapshot
                ),
                repository: repository,
                healthStore: walkHealthStore
            ),
            walkHealthStore: walkHealthStore,
            healthWorkoutImportStore: HealthWorkoutImportStore(
                client: healthClient,
                repository: repository,
                healthStore: walkHealthStore
            ),
            healthWorkoutAutoImporter: HealthWorkoutAutoImporter(
                client: healthClient,
                repository: repository,
                healthStore: walkHealthStore,
                preferences: healthPreferences
            ),
            sensorDiagnosticsStore: sensorDiagnosticsStore
        )
    }
#endif
}

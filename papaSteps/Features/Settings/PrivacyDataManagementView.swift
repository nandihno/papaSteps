import SwiftUI

struct PrivacyDataManagementView: View {
    @Environment(WalkHistoryStore.self) private var historyStore
    @State private var isConfirmingDeletion = false

    var body: some View {
        Form {
            Section("Privacy") {
                Text("Walk summaries, accepted route points, and optional Health insight results are stored in papaSteps on this iPhone. papaSteps does not upload them to a server or analytics service.")
                Text("If you choose Save new walks to Apple Health, Apple Health stores a separate workout and route under Apple’s privacy controls.")
            }

            Section("Export") {
                Text("This beta does not export a file of your walk data. Export formats will be considered only after privacy, route-redaction, and support requirements are defined.")
                    .foregroundStyle(Color.textSecondary)
            }

            Section("Walk retention") {
                Text("papaSteps keeps completed walks for five calendar months after they end. Older local walks and their route points are permanently deleted when the app is opened. This includes walks recorded in papaSteps that may not have a copy in Apple Health. Unfinished walks are kept for recovery.")
                Text("Workouts in Apple Health are not deleted. History, progress, personal bests, and achievements use the walks still saved on this iPhone.")
                    .foregroundStyle(Color.textSecondary)
            }

            Section("Delete local data") {
                Button("Delete All Local Walk Data", role: .destructive) {
                    isConfirmingDeletion = true
                }
                .foregroundStyle(Color.signalAlert)
                .accessibilityIdentifier("privacy.deleteAll")

                Text("This permanently deletes all papaSteps walk summaries, drafts, and saved route points from this iPhone. It does not delete workouts already saved to Apple Health.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
                Text("papaSteps keeps identifiers for deleted completed walks to help prevent them from returning. These markers contain no route or Health measurements. Deleted Apple Health workouts cannot currently be imported again into papaSteps.")
                    .font(.footnote)
                    .foregroundStyle(Color.textSecondary)
            }
        }
        .navigationTitle("Privacy & Data")
        .confirmationDialog(
            "Delete all local walk data permanently?",
            isPresented: $isConfirmingDeletion,
            titleVisibility: .visible
        ) {
            Button("Delete All Local Data", role: .destructive) {
                historyStore.deleteAll()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This cannot be undone. Apple Health workouts will remain in Apple Health.")
        }
    }
}

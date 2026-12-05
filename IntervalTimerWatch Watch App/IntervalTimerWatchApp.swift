import SwiftUI
import SwiftData
import IntervalTimerCore

@main
struct IntervalTimer_Watch_App: App {
    let modelContainer: ModelContainer
    /// Receives group workouts started from the iPhone
    @WKApplicationDelegateAdaptor private var appDelegate: WatchAppDelegate

    init() {
        let schema = Schema(versionedSchema: SchemaV6.self)
        
        #if targetEnvironment(simulator)
        // Simulator: local-only store (CloudKit entitlements unavailable)
        let config = ModelConfiguration(
            schema: schema,
            cloudKitDatabase: .none
        )
        #else
        // Device: CloudKit-backed store for cross-device sync
        let config = ModelConfiguration(
            schema: schema,
            cloudKitDatabase: .automatic
        )
        #endif
        
        do {
            modelContainer = try ModelContainer(
                for: schema,
                migrationPlan: IntervalTimerMigrationPlan.self,
                configurations: [config]
            )
        } catch {
            fatalError("Failed to create ModelContainer: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .watchGroupWorkouts()
                .unitsFromProfile()
        }
        .modelContainer(modelContainer)
    }
}

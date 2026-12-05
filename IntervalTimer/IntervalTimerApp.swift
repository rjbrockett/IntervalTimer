import SwiftUI
import SwiftData
import IntervalTimerCore

@main
struct IntervalTimerApp: App {
    let modelContainer: ModelContainer
    @State private var pendingImportRecordName: String?
    /// A profile link that was opened (intervaltimer://user/<handle>)
    @State private var linkedProfile: LinkedHandle?
    #if os(iOS)
    @State private var groupWorkouts = GroupWorkoutCoordinator()
    /// Inbox notifications (banners, tap → Inbox tab)
    @UIApplicationDelegateAdaptor private var appDelegate: InboxAppDelegate
    #endif

    init() {
        let schema = Schema(versionedSchema: SchemaV6.self)
        
        // Try CloudKit first, fall back to local-only if it fails
        // (e.g., simulator without iCloud sign-in, schema mismatch)
        if let container = Self.createContainer(schema: schema, cloudKit: true) {
            modelContainer = container
        } else if let container = Self.createContainer(schema: schema, cloudKit: false) {
            print("⚠️ CloudKit unavailable — using local storage. Sign into iCloud for sync.")
            modelContainer = container
        } else {
            fatalError("Failed to create ModelContainer with both CloudKit and local storage")
        }
    }
    
    private static func createContainer(schema: Schema, cloudKit: Bool) -> ModelContainer? {
        let configuration = ModelConfiguration(
            schema: schema,
            cloudKitDatabase: cloudKit ? .automatic : .none
        )
        
        do {
            return try ModelContainer(
                for: schema,
                migrationPlan: IntervalTimerMigrationPlan.self,
                configurations: [configuration]
            )
        } catch {
            return nil
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView(pendingImportRecordName: $pendingImportRecordName)
                #if os(iOS)
                .groupWorkouts(groupWorkouts)
                #endif
                .unitsFromProfile()
                .sheet(item: $linkedProfile) { linked in
                    ProfileLinkSheet(handle: linked.handle)
                }
                .onOpenURL { url in
                    if let recordName = CloudKitSharingService.parseShareURL(url) {
                        pendingImportRecordName = recordName
                    } else if let handle = ProfileLink.handle(from: url) {
                        linkedProfile = LinkedHandle(handle: handle)
                    }
                }
        }
        .modelContainer(modelContainer)
        
        #if os(macOS)
        Settings {
            Text("IntervalTimer Settings")
                .frame(width: 400, height: 300)
        }
        #endif
    }
}

import SwiftUI
import WatchKit
import HealthKit
import IntervalTimerCore

/// The watch's side of a group workout. The iPhone is in the group; it opens
/// this app, and the watch mirrors its workout session back so the two can
/// talk. The watch's timer follows the group's timing; its buttons are sent
/// to the phone, which acts on them for the group.
@Observable
final class WatchGroupSession: Identifiable {
    let id = UUID()
    let healthKit = HealthKitManager()
    /// The routine to run (a temporary copy of the group's)
    private(set) var template: WorkoutTemplate?
    /// The published record it came from, if any
    private(set) var recordName: String?
    private(set) var player: WorkoutPlayer?
    private(set) var status: WatchGroupStatus?
    /// Couldn't start (no Health permission, or the phone didn't connect)
    private(set) var failure: String?

    @ObservationIgnored private var pendingTiming: SessionTiming?

    /// Start the HealthKit session, mirror it to the phone, and say hello
    func start() async {
        do {
            if !healthKit.isAuthorized {
                try await healthKit.requestAuthorization()
            }
            try healthKit.startWorkout()
            healthKit.onRemoteData = { [weak self] data in
                Task { @MainActor in
                    data.compactMap { try? WatchLinkMessage(data: $0) }.forEach { self?.handle($0) }
                }
            }
            try await healthKit.startMirroring()
            await send(.watchReady)
        } catch {
            failure = "Couldn't connect to your iPhone."
            healthKit.discardWorkout()
        }
    }

    func send(_ command: WatchGroupCommand) {
        Task { await send(.command(command)) }
    }

    /// A late watch hands its data to the phone, which saves the record
    func sendPartialRecord(_ record: WorkoutRecord) async {
        await send(.partialRecord(WorkoutRecordSnapshot(record)))
    }

    private func send(_ message: WatchLinkMessage) async {
        guard let data = try? message.encoded() else { return }
        await healthKit.sendToPhone(data)
    }

    private func handle(_ message: WatchLinkMessage) {
        switch message {
        case .routine(let payload, let recordName):
            guard template == nil else { return }
            let template = RoutineSerializer.makeTransientTemplate(from: payload)
            self.template = template
            self.recordName = recordName
            let player = WorkoutPlayer(template: template, startPaused: true)
            if let pendingTiming { player.apply(pendingTiming) }
            self.player = player
        case .timing(let timing):
            if let player {
                player.apply(timing)
            } else {
                pendingTiming = timing
            }
        case .status(let status):
            self.status = status
        case .watchReady, .command, .partialRecord:
            break
        }
    }
}

/// Opens group workouts when the iPhone launches the app for one
@Observable
final class WatchGroupLauncher {
    static let shared = WatchGroupLauncher()
    var session: WatchGroupSession?

    func launch() {
        guard session == nil else { return }
        let session = WatchGroupSession()
        self.session = session
        Task { await session.start() }
    }
}

final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    /// The iPhone opened the app for a group workout
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        WatchGroupLauncher.shared.launch()
    }
}

/// Waits for the phone to send the routine, then shows the workout
struct WatchGroupWorkoutView: View {
    let session: WatchGroupSession
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let template = session.template, let player = session.player {
            WorkoutSessionView(template: template, group: session, player: player)
        } else if let failure = session.failure {
            VStack(spacing: 8) {
                Image(systemName: "iphone.slash")
                    .font(.title2)
                Text(failure)
                    .multilineTextAlignment(.center)
                Button("OK") { dismiss() }
            }
        } else {
            VStack(spacing: 8) {
                ProgressView()
                Text("Connecting to iPhone…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

extension View {
    /// Show a group workout when the iPhone opens one
    func watchGroupWorkouts() -> some View {
        modifier(WatchGroupWorkoutPresenter())
    }
}

private struct WatchGroupWorkoutPresenter: ViewModifier {
    @Bindable private var launcher = WatchGroupLauncher.shared

    func body(content: Content) -> some View {
        content
            .fullScreenCover(item: $launcher.session) { session in
                WatchGroupWorkoutView(session: session)
            }
    }
}

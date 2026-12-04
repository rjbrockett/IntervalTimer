#if os(iOS)
import Foundation
import SwiftUI
import SwiftData
import UIKit
import GroupActivities
// Only for `.values`, the async bridge to GroupSession's published state
import Combine
import IntervalTimerCore

// Live group workouts over SharePlay (plan doc §4): one leader controls the
// timer for everyone; each person records their own stats.

// MARK: - Activity

/// The SharePlay activity. Starting it (from FaceTime or Messages) puts
/// everyone in a group session; the routine itself is sent over the session.
struct WorkoutTogetherActivity: GroupActivity, Transferable {
    let sessionID: UUID
    /// User who started the session (the first leader)
    let leaderID: String
    let routineName: String

    var metadata: GroupActivityMetadata {
        var metadata = GroupActivityMetadata()
        metadata.type = .workoutTogether
        metadata.title = routineName
        metadata.subtitle = "Work out together"
        return metadata
    }
}

/// The routine everyone runs, sent by the leader to each person who joins
struct GroupRoutineMessage: Codable {
    let payload: SharedRoutinePayload
    /// The published record this version came from (nil if never published).
    /// Followers who save it link to this record, so nothing is published twice.
    let recordName: String?
}

/// A follower asking the leader for the routine (sent right after joining)
struct GroupRoutineRequest: Codable {
    let userID: String
}

// MARK: - Transport

/// Carries `SessionEnvelope`s over a SharePlay session
final class SharePlaySessionTransport: SessionTransport {
    let incoming: AsyncStream<SessionEnvelope>
    private let continuation: AsyncStream<SessionEnvelope>.Continuation
    private let messenger: GroupSessionMessenger
    private var receiveTask: Task<Void, Never>?

    init(messenger: GroupSessionMessenger) {
        self.messenger = messenger
        (incoming, continuation) = AsyncStream.makeStream()
        receiveTask = Task { [continuation] in
            for await (envelope, _) in messenger.messages(of: SessionEnvelope.self) {
                continuation.yield(envelope)
            }
            continuation.finish()
        }
    }

    deinit {
        receiveTask?.cancel()
    }

    func send(_ envelope: SessionEnvelope) async throws {
        try await messenger.send(envelope)
    }
}

// MARK: - Coordinator

/// App-wide owner of the current group workout: starts the SharePlay
/// activity, receives sessions (as leader or follower), gets the routine to
/// everyone, and hands the workout screen a ready `GroupSessionController`.
@Observable
final class GroupWorkoutCoordinator {
    /// A group workout ready to show
    struct ActiveWorkout: Identifiable {
        let id: UUID
        let controller: GroupSessionController
        /// What everyone runs: a temporary (unsaved) copy of the session's routine
        let template: WorkoutTemplate
        let routine: GroupRoutineMessage
        /// This person's own saved routine matching it, if any
        let localTemplate: WorkoutTemplate?
    }

    enum StartError: LocalizedError {
        case couldNotStart
        var errorDescription: String? { "Couldn't start SharePlay. Try again from a FaceTime call or Messages conversation." }
    }

    private(set) var active: ActiveWorkout?
    /// Shown when joining fails (e.g. the group is full)
    var notice: String?
    /// Set to present the system "start SharePlay" sheet (no FaceTime/Messages conversation yet)
    var sharingActivity: WorkoutTogetherActivity?

    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var session: GroupSession<WorkoutTogetherActivity>?
    @ObservationIgnored private var messenger: GroupSessionMessenger?
    @ObservationIgnored private var sessionTasks: [Task<Void, Never>] = []
    /// The routine this device is leading with, until its session arrives
    @ObservationIgnored private var pendingLead: (activity: WorkoutTogetherActivity, template: WorkoutTemplate, routine: GroupRoutineMessage)?
    @ObservationIgnored private let stateObserver = GroupStateObserver()

    // MARK: Identity

    /// CloudKit user ID (falls back to a per-install ID without iCloud),
    /// handle, and name, as other participants see them
    func me() async -> GroupParticipant {
        let userID: String
        if let cloudID = try? await ProfileCloudService().currentUserRecordName() {
            userID = cloudID
        } else {
            let key = "groupWorkoutDeviceID"
            let stored = UserDefaults.standard.string(forKey: key) ?? UUID().uuidString
            UserDefaults.standard.set(stored, forKey: key)
            userID = stored
        }
        let profile = modelContext.flatMap { UserProfile.existing(in: $0) }
        let name = profile.map(\.profileName).flatMap { $0.isEmpty ? nil : $0 } ?? UIDevice.current.name
        return GroupParticipant(userID: userID, handle: profile?.handle, profileName: name)
    }

    // MARK: Leading

    /// Start a group workout with `routine` (already resolved to the right
    /// version). Starts SharePlay right away inside a FaceTime call or
    /// Messages conversation; otherwise shows the system sheet to start one.
    func startLeading(template: WorkoutTemplate, routine: GroupRoutineMessage) async throws {
        let me = await me()
        let activity = WorkoutTogetherActivity(sessionID: UUID(), leaderID: me.userID, routineName: routine.payload.name)
        pendingLead = (activity, template, routine)
        if stateObserver.isEligibleForGroupSession {
            guard try await activity.activate() else { throw StartError.couldNotStart }
        } else {
            sharingActivity = activity
        }
    }

    // MARK: Receiving sessions

    /// Run for the life of the app: handles every SharePlay session, whether
    /// this device started it or joined from FaceTime/Messages
    func observeSessions(context: ModelContext) async {
        modelContext = context
        for await session in WorkoutTogetherActivity.sessions() {
            await configure(session)
        }
    }

    private func configure(_ newSession: GroupSession<WorkoutTogetherActivity>) async {
        leave()
        let me = await me()
        let messenger = GroupSessionMessenger(session: newSession)
        session = newSession
        self.messenger = messenger
        newSession.join()

        // Clean up when the session ends (call ended, everyone left)
        sessionTasks.append(Task { [weak self] in
            for await state in newSession.$state.values {
                if case .invalidated = state {
                    self?.sessionEnded(newSession)
                    return
                }
            }
        })

        let activity = newSession.activity
        if activity.leaderID == me.userID, let lead = pendingLead, lead.activity.sessionID == activity.sessionID {
            // Leading: run the resolved version (it may be the published one
            // rather than local edits) and answer every routine request
            pendingLead = nil
            let template = RoutineSerializer.makeTransientTemplate(from: lead.routine.payload)
            present(routine: lead.routine, template: template, localTemplate: lead.template,
                    me: me, activity: activity, messenger: messenger)
            sessionTasks.append(Task { [weak self] in
                for await _ in messenger.messages(of: GroupRoutineRequest.self) {
                    guard let self, self.session === newSession else { return }
                    try? await messenger.send(lead.routine)
                }
            })
        } else {
            // Following: ask for the routine, then show the workout
            if newSession.activeParticipants.count > GroupSessionController.maxParticipants {
                notice = "This group workout is full (\(GroupSessionController.maxParticipants) people max)."
                newSession.leave()
                return
            }
            sessionTasks.append(Task { [weak self] in
                for await (routine, _) in messenger.messages(of: GroupRoutineMessage.self) {
                    guard let self, self.session === newSession else { return }
                    if self.active == nil {
                        self.presentFollower(routine: routine, me: me, activity: activity, messenger: messenger)
                    }
                }
            })
            try? await messenger.send(GroupRoutineRequest(userID: me.userID))
        }
    }

    private func presentFollower(routine: GroupRoutineMessage, me: GroupParticipant,
                                 activity: WorkoutTogetherActivity, messenger: GroupSessionMessenger) {
        let local = localCopy(of: routine)
        // Always run the session's copy so every device has identical steps
        let template = RoutineSerializer.makeTransientTemplate(from: routine.payload)
        present(routine: routine, template: template, localTemplate: local,
                me: me, activity: activity, messenger: messenger)
    }

    private func present(routine: GroupRoutineMessage, template: WorkoutTemplate, localTemplate: WorkoutTemplate?,
                         me: GroupParticipant, activity: WorkoutTogetherActivity, messenger: GroupSessionMessenger) {
        let state = SessionState(sessionID: activity.sessionID, routineRecordName: routine.recordName,
                                 routineUpdatedAt: routine.payload.updatedAt, leaderID: activity.leaderID)
        let controller = GroupSessionController(
            me: me,
            player: WorkoutPlayer(template: template, startPaused: true),
            transport: SharePlaySessionTransport(messenger: messenger),
            state: state
        )
        active = ActiveWorkout(id: activity.sessionID, controller: controller, template: template,
                               routine: routine, localTemplate: localTemplate)
    }

    /// This person's saved routine matching the session's (as creator or downloader)
    func localCopy(of routine: GroupRoutineMessage) -> WorkoutTemplate? {
        guard let context = modelContext, let recordName = routine.recordName else { return nil }
        let descriptor = FetchDescriptor<WorkoutTemplate>(
            predicate: #Predicate { $0.sourceRecordName == recordName || $0.publishedRecordName == recordName }
        )
        return try? context.fetch(descriptor).first
    }

    // MARK: Ending

    /// Leave the SharePlay session but keep the workout screen (its summary) up
    func leaveSession() {
        sessionTasks.forEach { $0.cancel() }
        sessionTasks.removeAll()
        if let session, case .joined = session.state {
            session.leave()
        }
        session = nil
        messenger = nil
    }

    /// Leave the session and close the workout screen
    func leave() {
        leaveSession()
        active = nil
    }

    private func sessionEnded(_ ended: GroupSession<WorkoutTogetherActivity>) {
        guard session === ended else { return }
        // Keep `active` so the workout screen can finish and show the summary;
        // the leader's last snapshot already ended everyone's timer.
        sessionTasks.forEach { $0.cancel() }
        sessionTasks.removeAll()
        session = nil
        messenger = nil
    }
}

// MARK: - Routine resolution (leader)

extension GroupRoutineMessage {
    enum Resolution {
        /// Ready to start
        case ready(GroupRoutineMessage)
        /// The creator has unpublished changes: ask "Push first?"
        case hasUnpublishedChanges
    }

    /// What to send for `template`. Published routines (yours or downloaded)
    /// always use the version currently published, fetched fresh, so
    /// everyone runs the same steps and followers can link to it.
    static func resolve(for template: WorkoutTemplate, ignoringUnpublishedChanges: Bool = false) async throws -> Resolution {
        if let recordName = template.publishedRecordName, template.isPublished == true {
            if template.hasUnpublishedChanges && !ignoringUnpublishedChanges {
                return .hasUnpublishedChanges
            }
            return .ready(try await fetchPublished(recordName))
        }
        if template.isDownloaded == true, let recordName = template.sourceRecordName {
            return .ready(try await fetchPublished(recordName))
        }
        let payload = RoutineSerializer.serialize(template: template, creatorName: template.creatorName ?? "")
        return .ready(GroupRoutineMessage(payload: payload, recordName: nil))
    }

    private static func fetchPublished(_ recordName: String) async throws -> GroupRoutineMessage {
        let (payload, _) = try await CloudKitSharingService().fetchRoutine(recordName: recordName)
        return GroupRoutineMessage(payload: payload, recordName: recordName)
    }
}

// MARK: - Saving the routine (followers)

extension RoutineSerializer {
    /// A routine to run without saving it (a follower's copy of the leader's)
    static func makeTransientTemplate(from payload: SharedRoutinePayload) -> WorkoutTemplate {
        let template = deserialize(payload: payload, sourceRecordName: "", nextSortOrder: 0)
        template.isDownloaded = false
        template.sourceRecordName = nil
        return template
    }
}

extension GroupWorkoutCoordinator.ActiveWorkout {
    enum SaveOption {
        /// Link to the published routine, like opening its share link
        case saveToDownloaded
        /// Never published: an editable copy in My Routines
        case saveCopy
    }

    /// How a follower can keep the routine after the workout (nil if they already have it)
    var saveOption: SaveOption? {
        guard localTemplate == nil else { return nil }
        return routine.recordName == nil ? .saveCopy : .saveToDownloaded
    }

    /// Save the routine; returns the new routine
    @discardableResult
    func saveRoutine(in context: ModelContext) -> WorkoutTemplate? {
        guard let option = saveOption else { return nil }
        let count = (try? context.fetchCount(FetchDescriptor<WorkoutTemplate>())) ?? 0
        let saved: WorkoutTemplate
        switch option {
        case .saveToDownloaded:
            // Same as opening the share link: linked to the published record,
            // so the creator's future edits arrive as updates
            saved = RoutineSerializer.deserialize(payload: routine.payload, sourceRecordName: routine.recordName ?? "",
                                                  nextSortOrder: count)
        case .saveCopy:
            saved = RoutineSerializer.makeTransientTemplate(from: routine.payload)
            saved.sortOrder = count
        }
        context.insert(saved)
        try? context.save()
        return saved
    }
}

// MARK: - System sharing sheet

/// Presents the system sheet for starting SharePlay when there's no
/// FaceTime call or Messages conversation yet
struct GroupActivitySharingView: UIViewControllerRepresentable {
    let activity: WorkoutTogetherActivity

    func makeUIViewController(context: Context) -> UIViewController {
        (try? GroupActivitySharingController(activity)) ?? UIViewController()
    }

    func updateUIViewController(_ controller: UIViewController, context: Context) {}
}
#endif

#if os(iOS)
// MARK: - Presentation

extension View {
    /// Show group workouts (as leader or follower) over the app
    func groupWorkouts(_ coordinator: GroupWorkoutCoordinator) -> some View {
        modifier(GroupWorkoutPresenter(coordinator: coordinator))
    }
}

private struct GroupWorkoutPresenter: ViewModifier {
    @Bindable var coordinator: GroupWorkoutCoordinator
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content
            .environment(coordinator)
            .task {
                await coordinator.observeSessions(context: modelContext)
            }
            .fullScreenCover(item: Binding(get: { coordinator.active }, set: { if $0 == nil { coordinator.leave() } })) { active in
                WorkoutSessionView(
                    template: active.template,
                    group: active.controller,
                    recordTemplate: active.localTemplate,
                    saveRoutine: active.saveOption.map { option in
                        WorkoutSessionView.SaveRoutineAction(
                            title: option == .saveCopy ? "Save a Copy" : "Save to Downloaded",
                            save: { active.saveRoutine(in: modelContext)?.id }
                        )
                    },
                    onClose: { coordinator.leaveSession() }
                )
            }
            .sheet(item: $coordinator.sharingActivity) { activity in
                GroupActivitySharingView(activity: activity)
                    .ignoresSafeArea()
            }
            .alert("Group Workout", isPresented: Binding(get: { coordinator.notice != nil },
                                                          set: { if !$0 { coordinator.notice = nil } })) {
                Button("OK") { coordinator.notice = nil }
            } message: {
                Text(coordinator.notice ?? "")
            }
    }
}

extension WorkoutTogetherActivity: Identifiable {
    var id: UUID { sessionID }
}
#endif

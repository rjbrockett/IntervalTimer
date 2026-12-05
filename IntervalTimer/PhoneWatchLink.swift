#if os(iOS)
import Foundation
import HealthKit
import IntervalTimerCore

/// The iPhone end of the link to this person's Apple Watch during a group
/// workout. The watch runs the HealthKit workout and mirrors it here; both
/// sides send `WatchLinkMessage`s over the mirrored session.
@Observable
final class PhoneWatchLink: NSObject, HKWorkoutSessionDelegate {
    static let shared = PhoneWatchLink()

    /// A watch workout is mirrored here and messages can flow
    private(set) var isConnected = false
    @ObservationIgnored var onMessage: ((WatchLinkMessage) -> Void)?

    @ObservationIgnored private let store = HKHealthStore()
    @ObservationIgnored private var mirrored: HKWorkoutSession?

    /// Call at launch so a mirrored session is caught even if the app was
    /// woken in the background for it
    func activate() {
        store.workoutSessionMirroringStartHandler = { [weak self] session in
            Task { @MainActor in self?.attach(session) }
        }
    }

    /// Open the watch app into a group workout. Returns false if there's no
    /// paired watch with the app (or HealthKit isn't available).
    func launchWatchApp() async -> Bool {
        guard HKHealthStore.isHealthDataAvailable() else { return false }
        let configuration = HKWorkoutConfiguration()
        configuration.activityType = .highIntensityIntervalTraining
        configuration.locationType = .outdoor
        return (try? await store.startWatchApp(toHandle: configuration)) != nil
    }

    func send(_ message: WatchLinkMessage) async {
        guard let mirrored, let data = try? message.encoded() else { return }
        try? await mirrored.sendToRemoteWorkoutSession(data: data)
    }

    private func attach(_ session: HKWorkoutSession) {
        mirrored = session
        session.delegate = self
        isConnected = true
    }

    private func detach(_ session: HKWorkoutSession) {
        guard mirrored === session else { return }
        mirrored = nil
        isConnected = false
    }

    // MARK: - HKWorkoutSessionDelegate

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didReceiveDataFromRemoteWorkoutSession data: [Data]) {
        Task { @MainActor in
            data.compactMap { try? WatchLinkMessage(data: $0) }.forEach { self.onMessage?($0) }
        }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didDisconnectFromRemoteDeviceWithError error: Error?) {
        Task { @MainActor in self.detach(workoutSession) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {
        guard toState == .ended || toState == .stopped else { return }
        Task { @MainActor in self.detach(workoutSession) }
    }

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        Task { @MainActor in self.detach(workoutSession) }
    }
}

/// Connects one group workout on this phone to the person's watch: launches
/// the watch app, keeps it updated, and carries out its button presses
@Observable
final class GroupWatchBridge: GroupWatchRecording {
    /// The watch is following this workout
    private(set) var isWatchConnected = false
    /// The watch connected before the start, so it saves this person's record
    /// (and Health workout); the phone doesn't
    private(set) var watchKeepsRecord = false

    @ObservationIgnored private let controller: GroupSessionController
    @ObservationIgnored private let routine: GroupRoutineMessage
    @ObservationIgnored private let link = PhoneWatchLink.shared
    @ObservationIgnored private var lastStatus: WatchGroupStatus?
    @ObservationIgnored private var partialRecord: WorkoutRecordSnapshot?
    @ObservationIgnored private var partialRecordWaiters: [CheckedContinuation<WorkoutRecordSnapshot?, Never>] = []
    @ObservationIgnored private var isRunning = false

    /// How long to wait for the watch after launching it
    private static let connectTimeout: TimeInterval = 10

    init(controller: GroupSessionController, routine: GroupRoutineMessage) {
        self.controller = controller
        self.routine = routine
    }

    /// Launch the watch app and start relaying (call when the workout screen opens)
    func start() async {
        guard !isRunning else { return }
        isRunning = true
        link.onMessage = { [weak self] message in self?.handle(message) }
        observeGroup()
        guard await link.launchWatchApp() else { return }
        await controller.setMyWatchStatus(.connecting)
        try? await Task.sleep(for: .seconds(Self.connectTimeout))
        if !isWatchConnected {
            await controller.setMyWatchStatus(.notConnected)
        }
    }

    func stop() {
        isRunning = false
        link.onMessage = nil
        partialRecordWaiters.forEach { $0.resume(returning: partialRecord) }
        partialRecordWaiters.removeAll()
    }

    /// A late watch's data, for splicing (waits briefly for it to arrive)
    func awaitPartialRecord(timeout: TimeInterval = 8) async -> WorkoutRecordSnapshot? {
        if let partialRecord { return partialRecord }
        guard isWatchConnected, !watchKeepsRecord else { return nil }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            self?.resolvePartialRecordWaiters()
        }
        return await withCheckedContinuation { partialRecordWaiters.append($0) }
    }

    private func resolvePartialRecordWaiters() {
        partialRecordWaiters.forEach { $0.resume(returning: partialRecord) }
        partialRecordWaiters.removeAll()
    }

    // MARK: Watch → phone

    private func handle(_ message: WatchLinkMessage) {
        switch message {
        case .watchReady:
            if !isWatchConnected {
                isWatchConnected = true
                watchKeepsRecord = !controller.hasStarted
            }
            Task {
                await controller.setMyWatchStatus(.ready)
                await link.send(.routine(routine.payload, recordName: routine.recordName))
                lastStatus = nil
                await sendStatus()
                if controller.hasStarted { await link.send(.timing(controller.player.timing())) }
            }
        case .command(let command):
            Task { await controller.perform(command) }
        case .partialRecord(let snapshot):
            partialRecord = snapshot
            resolvePartialRecordWaiters()
        case .routine, .timing, .status:
            break
        }
    }

    // MARK: Phone → watch

    /// Re-send timing and status whenever the group or the timer changes
    private func observeGroup() {
        guard isRunning else { return }
        withObservationTracking {
            _ = controller.state
            _ = controller.participants
            _ = controller.pauseRequests
            _ = controller.isLeaderMissing
            _ = controller.hasStarted
            _ = controller.player.state
            _ = controller.player.currentStepIndex
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, self.isRunning else { return }
                await self.pushUpdate()
                self.observeGroup()
            }
        }
    }

    private func pushUpdate() async {
        guard isWatchConnected else { return }
        await sendStatus()
        if controller.hasStarted {
            await link.send(.timing(controller.player.timing()))
        }
    }

    private func sendStatus() async {
        let status = controller.watchStatus(watchKeepsRecord: watchKeepsRecord)
        guard status != lastStatus else { return }
        lastStatus = status
        await link.send(.status(status))
    }
}
#endif

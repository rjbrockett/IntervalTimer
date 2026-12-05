import Foundation

/// Runs one participant's side of a group session: the leader turns timer
/// controls into snapshots; followers apply the leader's snapshots to their
/// own `WorkoutPlayer`. Rules (plan doc §4.1):
/// - Only snapshots from the current leader (or naming their sender as the
///   new leader, i.e. taking control) are accepted, and only if they outrank
///   the current one (`SessionState.outranks`).
/// - Followers can't control the timer; they can ask for a pause.
/// - If the leader goes quiet, followers keep running and can take control.
@Observable
public final class GroupSessionController {
    public enum Role { case leader, follower }

    public static let maxParticipants = 10
    /// Leader re-sends its snapshot this often so followers know it's there
    static let heartbeatInterval: TimeInterval = 5
    /// Followers consider the leader gone after this long without a snapshot
    static let leaderTimeout: TimeInterval = 15

    public let me: GroupParticipant
    public let player: WorkoutPlayer
    /// Latest accepted snapshot
    public private(set) var state: SessionState
    /// Everyone in the session, including me
    public private(set) var participants: [GroupParticipant]
    /// Followers asking the leader to pause (shown to the leader only)
    public private(set) var pauseRequests: [GroupParticipant] = []
    /// No snapshot from the leader for a while: offer "Take control"
    public private(set) var isLeaderMissing = false
    /// True once this device's workout has started (after the lead-in)
    public private(set) var hasStarted = false
    /// Each person's watch, if they're using one (for the lobby)
    public private(set) var watchStatuses: [String: WatchStatus] = [:]

    /// Called when the workout starts on this device (begin recording here)
    @ObservationIgnored public var onStart: (() -> Void)?

    @ObservationIgnored private let transport: SessionTransport
    @ObservationIgnored private let startingLeaderID: String
    @ObservationIgnored private var lastHeardFromLeader = Date()
    @ObservationIgnored private var startTask: Task<Void, Never>?

    public var role: Role { state.leaderID == me.userID ? .leader : .follower }

    public var leader: GroupParticipant? {
        participants.first { $0.userID == state.leaderID }
    }

    /// For the workout record (leader = whoever started the session)
    public var groupInfo: WorkoutRecorder.GroupSessionInfo {
        .init(sessionID: state.sessionID, leaderID: startingLeaderID, participants: participants)
    }

    public init(me: GroupParticipant, player: WorkoutPlayer, transport: SessionTransport, state: SessionState) {
        self.me = me
        self.player = player
        self.transport = transport
        self.state = state
        self.startingLeaderID = state.leaderID
        self.participants = [me]
    }

    deinit {
        startTask?.cancel()
    }

    // MARK: - Running

    /// Announce myself, then handle messages and heartbeats until cancelled
    public func run() async {
        await send(.hello(me))
        async let listening: Void = listen()
        async let ticking: Void = tick()
        _ = await (listening, ticking)
    }

    private func listen() async {
        for await envelope in transport.incoming {
            await handle(envelope)
        }
    }

    private func tick() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(Self.heartbeatInterval))
            if role == .leader {
                await send(.state(state))
            } else {
                checkLeader()
            }
        }
    }

    // MARK: - Leader actions

    /// Begin the 3-2-1 lead-in; everyone starts together at the scheduled time
    public func startWorkout(leadIn: TimeInterval = 4, now: Date = Date()) async {
        guard role == .leader, state.phase == .lobby else { return }
        state.phase = .countdown
        state.scheduledStart = now.addingTimeInterval(leadIn)
        state.version += 1
        scheduleStart()
        await send(.state(state))
    }

    public func pause() async {
        await leaderAction { $0.pause() }
        pauseRequests.removeAll()
    }

    public func resume() async { await leaderAction { $0.resume() } }
    public func skipToNext() async { await leaderAction { $0.skipToNext() } }
    public func skipToPrevious() async { await leaderAction { $0.skipToPrevious() } }
    /// Leader's distance goal reached on a manual step: move the group on
    public func finishUntimedStep() async { await leaderAction { $0.finishUntimedStep() } }
    public func end() async { await leaderAction { $0.end() } }

    /// Send the player's current timing (e.g. after the workout completes)
    public func publishTiming() async {
        await leaderAction { _ in }
    }

    /// Make someone else the leader
    public func handOff(to userID: String) async {
        guard role == .leader, userID != me.userID,
              participants.contains(where: { $0.userID == userID }) else { return }
        state.leaderID = userID
        state.version += 1
        if state.phase == .active { state.timing = player.timing() }
        lastHeardFromLeader = Date()
        await send(.state(state))
    }

    public func dismissPauseRequest(from userID: String) {
        pauseRequests.removeAll { $0.userID == userID }
    }

    private func leaderAction(_ action: (WorkoutPlayer) -> Void) async {
        guard role == .leader, state.phase == .active else { return }
        action(player)
        state.timing = player.timing()
        state.version += 1
        await send(.state(state))
    }

    // MARK: - Follower actions

    public func requestPause() async {
        guard role == .follower else { return }
        await send(.pauseRequest(userID: me.userID))
    }

    /// Become the leader after the leader went missing
    public func takeControl() async {
        guard role == .follower, isLeaderMissing else { return }
        state.leaderID = me.userID
        state.version += 1
        if state.phase == .active { state.timing = player.timing() }
        isLeaderMissing = false
        await send(.state(state))
    }

    /// Tell everyone about my watch (connecting / ready)
    public func setMyWatchStatus(_ status: WatchStatus) async {
        guard watchStatuses[me.userID] != status else { return }
        watchStatuses[me.userID] = status
        await send(.watchStatus(userID: me.userID, status: status))
    }

    public func leave() async {
        await send(.left(userID: me.userID))
    }

    /// Flag the leader as missing if it's been quiet too long
    public func checkLeader(now: Date = Date()) {
        guard role == .follower else {
            isLeaderMissing = false
            return
        }
        if now.timeIntervalSince(lastHeardFromLeader) > Self.leaderTimeout {
            isLeaderMissing = true
        }
    }

    // MARK: - Incoming

    public func handle(_ envelope: SessionEnvelope, now: Date = Date()) async {
        let sender = envelope.senderID
        guard sender != me.userID else { return }

        switch envelope.message {
        case .state(let incoming):
            guard incoming.sessionID == state.sessionID else { return }
            if sender == state.leaderID {
                lastHeardFromLeader = now
                isLeaderMissing = false
            }
            guard incoming.outranks(state),
                  sender == state.leaderID || sender == incoming.leaderID else { return }
            accept(incoming, now: now)

        case .hello(let participant):
            let isNew = !participants.contains { $0.userID == participant.userID }
            participants.removeAll { $0.userID == participant.userID }
            participants.append(participant)
            if isNew {
                await send(.hello(me))
                if let mine = watchStatuses[me.userID] {
                    await send(.watchStatus(userID: me.userID, status: mine))
                }
                // Catch the newcomer up
                if role == .leader { await send(.state(state)) }
            }

        case .left(let userID):
            participants.removeAll { $0.userID == userID }
            pauseRequests.removeAll { $0.userID == userID }
            if userID == state.leaderID { isLeaderMissing = true }

        case .watchStatus(let userID, let status):
            watchStatuses[userID] = status

        case .pauseRequest(let userID):
            guard role == .leader,
                  !pauseRequests.contains(where: { $0.userID == userID }),
                  let participant = participants.first(where: { $0.userID == userID }) else { return }
            pauseRequests.append(participant)
        }
    }

    private func accept(_ incoming: SessionState, now: Date) {
        state = incoming
        lastHeardFromLeader = now
        isLeaderMissing = false
        if role == .leader { pauseRequests.removeAll() }

        switch incoming.phase {
        case .lobby:
            break
        case .countdown:
            scheduleStart()
        case .active:
            guard let timing = incoming.timing else { return }
            startTask?.cancel()
            player.apply(timing, at: now)
            markStarted()
        }
    }

    // MARK: - Start

    /// Start locally at the scheduled time
    private func scheduleStart() {
        guard let start = state.scheduledStart, !hasStarted else { return }
        startTask?.cancel()
        startTask = Task { [weak self] in
            let delay = start.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard !Task.isCancelled else { return }
            await self?.startIfDue()
        }
    }

    /// Start the workout if the lead-in is over (normally called by the
    /// scheduled task; callable directly in tests)
    public func startIfDue(now: Date = Date()) async {
        guard state.phase == .countdown, !hasStarted,
              let start = state.scheduledStart, now >= start else { return }
        player.apply(SessionTiming(phase: .running, stepIndex: 0, stepStartedAt: start, workoutStartedAt: start),
                     at: now)
        markStarted()
        if role == .leader {
            // Publish the running timing so late joiners can catch up
            state.phase = .active
            state.timing = player.timing(at: now)
            state.version += 1
            await send(.state(state))
        }
    }

    private func markStarted() {
        guard !hasStarted else { return }
        hasStarted = true
        onStart?()
    }

    // MARK: - Sending

    private func send(_ message: SessionMessage) async {
        try? await transport.send(SessionEnvelope(senderID: me.userID, message: message))
    }
}

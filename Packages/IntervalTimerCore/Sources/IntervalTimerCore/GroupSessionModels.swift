import Foundation

/// Where the timer is, as the leader sends it to followers. Only this crosses
/// the network: every participant runs their own `WorkoutPlayer` and
/// `WorkoutRecorder` from it (see docs/SOCIAL_AND_GROUP_WORKOUTS_PLAN.md §4).
public struct SessionTiming: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case running, paused
        /// Ended by the leader before the last interval finished
        case ended
        /// The last interval ran out
        case completed
    }

    public var phase: Phase
    public var stepIndex: Int
    /// Running: wall-clock time the current step started (pauses excluded)
    public var stepStartedAt: Date?
    /// Running: wall-clock time the workout started (pauses excluded)
    public var workoutStartedAt: Date?
    /// Paused/ended: frozen active time in the current step
    public var stepElapsed: TimeInterval
    /// Paused/ended: frozen active workout time
    public var workoutElapsed: TimeInterval

    public init(phase: Phase, stepIndex: Int, stepStartedAt: Date? = nil, workoutStartedAt: Date? = nil,
                stepElapsed: TimeInterval = 0, workoutElapsed: TimeInterval = 0) {
        self.phase = phase
        self.stepIndex = stepIndex
        self.stepStartedAt = stepStartedAt
        self.workoutStartedAt = workoutStartedAt
        self.stepElapsed = stepElapsed
        self.workoutElapsed = workoutElapsed
    }
}

/// The leader's full snapshot of a group session
public struct SessionState: Codable, Equatable, Sendable {
    public enum Phase: String, Codable, Sendable {
        /// Waiting for people to join
        case lobby
        /// 3-2-1 lead-in; everyone starts at `scheduledStart`
        case countdown
        /// Workout underway; see `timing`
        case active
    }

    public var sessionID: UUID
    /// Published routine everyone runs (checked against local copies)
    public var routineRecordName: String?
    public var routineUpdatedAt: Date?
    /// User whose snapshots are accepted
    public var leaderID: String
    /// Increases with every change; with `leaderID` it decides which
    /// snapshot wins (see `outranks`)
    public var version: Int
    public var phase: Phase
    public var scheduledStart: Date?
    /// Set once the workout is active
    public var timing: SessionTiming?

    public init(sessionID: UUID, routineRecordName: String? = nil, routineUpdatedAt: Date? = nil,
                leaderID: String, version: Int = 0, phase: Phase = .lobby,
                scheduledStart: Date? = nil, timing: SessionTiming? = nil) {
        self.sessionID = sessionID
        self.routineRecordName = routineRecordName
        self.routineUpdatedAt = routineUpdatedAt
        self.leaderID = leaderID
        self.version = version
        self.phase = phase
        self.scheduledStart = scheduledStart
        self.timing = timing
    }

    /// Whether this snapshot should replace `other`: higher version wins; on
    /// a tie (two people took control at once) the smaller user ID wins, so
    /// every device settles on the same leader.
    public func outranks(_ other: SessionState) -> Bool {
        if version != other.version { return version > other.version }
        return leaderID < other.leaderID
    }
}

/// Messages between participants
public enum SessionMessage: Codable, Equatable, Sendable {
    /// Leader's snapshot (also re-sent periodically as a heartbeat)
    case state(SessionState)
    /// Someone joined (or answers a newcomer's hello)
    case hello(GroupParticipant)
    case left(userID: String)
    /// A follower asks the leader to pause ("Alex needs a break"); never obeyed automatically
    case pauseRequest(userID: String)
    /// Someone's watch is connecting or ready (shown in the lobby)
    case watchStatus(userID: String, status: WatchStatus)
}

/// A message plus who sent it
public struct SessionEnvelope: Codable, Equatable, Sendable {
    public var senderID: String
    public var message: SessionMessage

    public init(senderID: String, message: SessionMessage) {
        self.senderID = senderID
        self.message = message
    }
}

/// Carries session messages between participants (SharePlay now, a server
/// later). Delivers to everyone else in the session, never back to the sender.
public protocol SessionTransport: AnyObject {
    var incoming: AsyncStream<SessionEnvelope> { get }
    func send(_ envelope: SessionEnvelope) async throws
}

/// In-memory transport for tests and previews: every endpoint connected to
/// the same hub receives what the others send.
public final class LocalSessionHub {
    private var endpoints: [LocalSessionTransport] = []

    public init() {}

    public func connect() -> LocalSessionTransport {
        let endpoint = LocalSessionTransport(hub: self)
        endpoints.append(endpoint)
        return endpoint
    }

    public func disconnect(_ endpoint: LocalSessionTransport) {
        endpoints.removeAll { $0 === endpoint }
        endpoint.close()
    }

    fileprivate func deliver(_ envelope: SessionEnvelope, from sender: LocalSessionTransport) {
        for endpoint in endpoints where endpoint !== sender {
            endpoint.receive(envelope)
        }
    }
}

public final class LocalSessionTransport: SessionTransport {
    public let incoming: AsyncStream<SessionEnvelope>
    private let continuation: AsyncStream<SessionEnvelope>.Continuation
    private weak var hub: LocalSessionHub?
    /// Everything this endpoint sent, for test assertions
    public private(set) var sent: [SessionEnvelope] = []

    fileprivate init(hub: LocalSessionHub) {
        self.hub = hub
        (incoming, continuation) = AsyncStream.makeStream()
    }

    public func send(_ envelope: SessionEnvelope) async throws {
        sent.append(envelope)
        hub?.deliver(envelope, from: self)
    }

    fileprivate func receive(_ envelope: SessionEnvelope) {
        continuation.yield(envelope)
    }

    fileprivate func close() {
        continuation.finish()
    }
}

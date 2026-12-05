import Foundation

// A person's iPhone and Apple Watch during a group workout. Only the iPhone
// is in the group (SharePlay); the watch talks to its own iPhone over a
// mirrored HealthKit workout session using these messages.

/// Whether someone's watch is taking part (shown in the lobby)
public enum WatchStatus: String, Codable, Sendable {
    case connecting, ready
    /// Tried, but the watch didn't connect (lobby shows nothing)
    case notConnected
}

/// What the watch shows about the group
public struct WatchGroupStatus: Codable, Equatable, Sendable {
    public var isLeader: Bool
    public var leaderName: String
    public var phase: SessionState.Phase
    public var scheduledStart: Date?
    public var hasStarted: Bool
    public var participantCount: Int
    /// Leader only: who asked for a break
    public var pauseRequestNames: [String]
    /// Followers: the leader went quiet ("Take Control")
    public var isLeaderMissing: Bool
    /// True if the watch connected before the start, so the watch saves this
    /// person's record; false for a late watch (the phone splices its data in)
    public var watchKeepsRecord: Bool
    /// Group details for the watch's record
    public var sessionID: UUID
    public var startingLeaderID: String
    public var participants: [GroupParticipant]

    public init(isLeader: Bool, leaderName: String, phase: SessionState.Phase, scheduledStart: Date?,
                hasStarted: Bool, participantCount: Int, pauseRequestNames: [String], isLeaderMissing: Bool,
                watchKeepsRecord: Bool, sessionID: UUID, startingLeaderID: String, participants: [GroupParticipant]) {
        self.isLeader = isLeader
        self.leaderName = leaderName
        self.phase = phase
        self.scheduledStart = scheduledStart
        self.hasStarted = hasStarted
        self.participantCount = participantCount
        self.pauseRequestNames = pauseRequestNames
        self.isLeaderMissing = isLeaderMissing
        self.watchKeepsRecord = watchKeepsRecord
        self.sessionID = sessionID
        self.startingLeaderID = startingLeaderID
        self.participants = participants
    }

    public var groupInfo: WorkoutRecorder.GroupSessionInfo {
        .init(sessionID: sessionID, leaderID: startingLeaderID, participants: participants)
    }
}

/// Buttons pressed on the watch, carried out by the phone
public enum WatchGroupCommand: String, Codable, Sendable {
    // Leader
    case start, pause, resume, next, previous, end, dismissPauseRequests
    // Followers
    case requestPause, takeControl, leave
}

/// Everything sent between a phone and its watch
public enum WatchLinkMessage: Codable, Sendable {
    // Phone → watch
    /// The routine to run, and its published record (so the watch can find its own copy)
    case routine(SharedRoutinePayload, recordName: String?)
    case timing(SessionTiming)
    case status(WatchGroupStatus)

    // Watch → phone
    /// The watch app is up and following
    case watchReady
    case command(WatchGroupCommand)
    /// A late watch's data, for the phone to splice into its record
    case partialRecord(WorkoutRecordSnapshot)

    public func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    public init(data: Data) throws {
        self = try JSONDecoder().decode(WatchLinkMessage.self, from: data)
    }
}

// MARK: - Carrying out watch commands

extension GroupSessionController {
    /// Run a command from this person's watch as if it were tapped on the phone
    public func perform(_ command: WatchGroupCommand) async {
        switch command {
        case .start: await startWorkout()
        case .pause: await pause()
        case .resume: await resume()
        case .next: await skipToNext()
        case .previous: await skipToPrevious()
        case .end: await end()
        case .dismissPauseRequests: pauseRequests.forEach { dismissPauseRequest(from: $0.userID) }
        case .requestPause: await requestPause()
        case .takeControl: await takeControl()
        case .leave:
            await leave()
            player.end()
        }
    }

    /// What this person's watch should show
    public func watchStatus(watchKeepsRecord: Bool) -> WatchGroupStatus {
        WatchGroupStatus(
            isLeader: role == .leader,
            leaderName: leader?.profileName ?? "the leader",
            phase: state.phase,
            scheduledStart: state.scheduledStart,
            hasStarted: hasStarted,
            participantCount: participants.count,
            pauseRequestNames: pauseRequests.map(\.profileName),
            isLeaderMissing: isLeaderMissing,
            watchKeepsRecord: watchKeepsRecord,
            sessionID: groupInfo.sessionID,
            startingLeaderID: groupInfo.leaderID,
            participants: participants
        )
    }
}

// MARK: - Splicing a late watch's data

/// A workout record's data in transferable form
public struct WorkoutRecordSnapshot: Codable, Sendable {
    public var activeDuration: TimeInterval
    public var totalDistance: Double?
    public var activeCalories: Double?
    public var avgHeartRate: Int?
    public var maxHeartRate: Int?
    public var zoneSeconds: [Int]?
    public var splits: [IntervalSplit]
    public var heartRateSamples: [HeartRateSample]

    public init(_ record: WorkoutRecord) {
        activeDuration = record.activeDuration
        totalDistance = record.totalDistance
        activeCalories = record.activeCalories
        avgHeartRate = record.avgHeartRate
        maxHeartRate = record.maxHeartRate
        zoneSeconds = record.zoneSeconds
        splits = record.splits
        heartRateSamples = record.heartRateSamples
    }
}

extension WorkoutRecord {
    /// Fill in data from a watch that joined partway through. The phone's
    /// record covers the whole workout; the watch adds heart rate (and
    /// anything else the phone lacks) for the intervals it was there for.
    public func splice(watch: WorkoutRecordSnapshot) {
        // Both devices follow the same group timeline, so an interval is
        // matched by name and start time (IDs differ per device)
        var merged = splits
        for watchSplit in watch.splits {
            guard let index = merged.firstIndex(where: {
                $0.name == watchSplit.name && abs($0.startOffset - watchSplit.startOffset) < 3
            }) else { continue }
            merged[index].avgHeartRate = merged[index].avgHeartRate ?? watchSplit.avgHeartRate
            merged[index].peakHeartRate = merged[index].peakHeartRate ?? watchSplit.peakHeartRate
            merged[index].recoveredBPM = merged[index].recoveredBPM ?? watchSplit.recoveredBPM
            merged[index].distance = merged[index].distance ?? watchSplit.distance
        }
        splits = merged

        heartRateSamples = (heartRateSamples + watch.heartRateSamples).sorted { $0.offset < $1.offset }
        avgHeartRate = avgHeartRate ?? watch.avgHeartRate
        maxHeartRate = [maxHeartRate, watch.maxHeartRate].compactMap { $0 }.max()
        zoneSeconds = zoneSeconds ?? watch.zoneSeconds
        // Whichever device measured more of the workout
        totalDistance = [totalDistance, watch.totalDistance].compactMap { $0 }.max()
        activeCalories = [activeCalories, watch.activeCalories].compactMap { $0 }.max()
    }
}

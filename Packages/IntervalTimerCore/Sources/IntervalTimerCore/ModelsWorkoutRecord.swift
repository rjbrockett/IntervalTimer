import Foundation
import SwiftData

/// One completed (or partially completed) run of a routine.
///
/// Per-interval splits and the heart-rate series are stored as encoded blobs
/// rather than child models, so a record syncs through CloudKit as a single
/// unit and never appears on another device with only some of its splits.
/// There's intentionally no relationship to `WorkoutTemplate`: deleting or
/// renaming a routine keeps its history intact.
@Model
public final class WorkoutRecord {
    // CloudKit requires every attribute to be optional or have a default value.
    public var id: UUID = UUID()
    public var startedAt: Date?
    public var endedAt: Date?
    /// "Apple Watch" or "iPhone"
    public var deviceName: String = ""
    /// True if the workout was ended before the last interval finished
    public var isPartial: Bool = false

    /// The routine this was run from (no relationship — see type comment)
    public var templateID: UUID?
    public var originalTemplateID: UUID?
    /// Routine name at the time of the workout
    public var routineName: String = ""

    /// Time spent running, excluding pauses (seconds)
    public var activeDuration: TimeInterval = 0
    /// Meters; nil when no interval tracked distance
    public var totalDistance: Double?
    /// Kilocalories; watch only
    public var activeCalories: Double?
    public var avgHeartRate: Int?
    public var maxHeartRate: Int?

    // Encoded payloads — use the computed accessors below
    public var zoneSecondsData: Data?
    public var splitsData: Data?
    public var heartRateData: Data?

    // MARK: Group session (nil for solo workouts)
    /// Shared by every participant's record from the same group session
    public var groupSessionID: UUID?
    /// CloudKit user record name of the leader who started the session
    /// (a later handoff doesn't change it)
    public var groupLeaderID: String?
    /// Encoded `[GroupParticipant]` — use `participants`
    public var participantsData: Data?

    public init(id: UUID = UUID(),
         startedAt: Date?,
         endedAt: Date?,
         deviceName: String,
         isPartial: Bool,
         templateID: UUID?,
         originalTemplateID: UUID?,
         routineName: String,
         activeDuration: TimeInterval) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.deviceName = deviceName
        self.isPartial = isPartial
        self.templateID = templateID
        self.originalTemplateID = originalTemplateID
        self.routineName = routineName
        self.activeDuration = activeDuration
    }

    // MARK: - Decoded accessors

    /// Seconds spent in each heart rate zone (5 entries), nil when unavailable
    public var zoneSeconds: [Int]? {
        get { Self.decode([Int].self, from: zoneSecondsData) }
        set { zoneSecondsData = Self.encode(newValue) }
    }

    /// Intervals in the order they were performed
    public var splits: [IntervalSplit] {
        get { Self.decode([IntervalSplit].self, from: splitsData) ?? [] }
        set { splitsData = Self.encode(newValue) }
    }

    /// Heart rate sampled through the workout (empty without a watch)
    public var heartRateSamples: [HeartRateSample] {
        get { Self.decode([HeartRateSample].self, from: heartRateData) ?? [] }
        set { heartRateData = Self.encode(newValue.isEmpty ? nil : newValue) }
    }

    public var hasHeartRate: Bool {
        avgHeartRate != nil
    }

    /// Everyone who joined the group session at any point
    public var participants: [GroupParticipant] {
        get { Self.decode([GroupParticipant].self, from: participantsData) ?? [] }
        set { participantsData = Self.encode(newValue.isEmpty ? nil : newValue) }
    }

    public var isGroupWorkout: Bool {
        groupSessionID != nil
    }

    private static func encode<T: Encodable>(_ value: T?) -> Data? {
        guard let value else { return nil }
        return try? JSONEncoder().encode(value)
    }

    private static func decode<T: Decodable>(_ type: T.Type, from data: Data?) -> T? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}

// MARK: - Report value types

/// One person in a group session, as known when the record was saved
public struct GroupParticipant: Codable, Hashable {
    /// CloudKit user record name
    public var userID: String
    public var handle: String?
    public var profileName: String

    public init(userID: String, handle: String?, profileName: String) {
        self.userID = userID
        self.handle = handle
        self.profileName = profileName
    }
}

/// Where an interval sat in the routine: one entry per enclosing block,
/// outermost first. The outermost gives "Round 2 of 3", inner ones give
/// sub-block headers, and the innermost iteration gives "Set n".
public struct BlockContext: Codable, Hashable {
    public var blockID: UUID
    public var name: String?
    /// 1-based repeat number of this block
    public var iteration: Int
    public var repeatCount: Int

    public init(blockID: UUID, name: String?, iteration: Int, repeatCount: Int) {
        self.blockID = blockID
        self.name = name
        self.iteration = iteration
        self.repeatCount = repeatCount
    }
}

/// One performed interval in a workout report
public struct IntervalSplit: Codable, Hashable, Identifiable {
    public enum Outcome: String, Codable {
        /// Timer ran out (or a manual interval was advanced)
        case completed
        /// Skipped ahead before the timer ran out
        case skipped
        /// Restarted or went back to the previous interval
        case restarted
        /// The workout was ended during this interval
        case endedEarly
    }

    public var id: UUID = UUID()
    /// The routine interval this came from; groups repeats of the same exercise
    public var intervalID: UUID
    public var name: String
    public var isRest: Bool
    /// 0 for manual-advance intervals
    public var plannedDuration: TimeInterval
    public var actualDuration: TimeInterval
    /// Seconds into the workout (active time) when this interval began
    public var startOffset: TimeInterval
    /// Meters covered during this interval: work intervals when they track
    /// distance, rests whenever distance was available (active vs. still rest)
    public var distance: Double?
    public var distanceGoal: Double?
    public var outcome: Outcome
    public var avgHeartRate: Int?
    public var peakHeartRate: Int?
    /// Rest only: heart rate drop from the peak (end of the preceding work
    /// interval, or early in the rest if it peaked late) to the end of the rest
    public var recoveredBPM: Int?
    public var context: [BlockContext]

    public init(id: UUID = UUID(),
                intervalID: UUID,
                name: String,
                isRest: Bool,
                plannedDuration: TimeInterval,
                actualDuration: TimeInterval,
                startOffset: TimeInterval,
                distance: Double? = nil,
                distanceGoal: Double? = nil,
                outcome: Outcome,
                avgHeartRate: Int? = nil,
                peakHeartRate: Int? = nil,
                recoveredBPM: Int? = nil,
                context: [BlockContext]) {
        self.id = id
        self.intervalID = intervalID
        self.name = name
        self.isRest = isRest
        self.plannedDuration = plannedDuration
        self.actualDuration = actualDuration
        self.startOffset = startOffset
        self.distance = distance
        self.distanceGoal = distanceGoal
        self.outcome = outcome
        self.avgHeartRate = avgHeartRate
        self.peakHeartRate = peakHeartRate
        self.recoveredBPM = recoveredBPM
        self.context = context
    }
}

/// A heart rate reading at a point in the workout (active time)
public struct HeartRateSample: Codable, Hashable {
    public var offset: TimeInterval
    public var bpm: Int

    public init(offset: TimeInterval, bpm: Int) {
        self.offset = offset
        self.bpm = bpm
    }
}

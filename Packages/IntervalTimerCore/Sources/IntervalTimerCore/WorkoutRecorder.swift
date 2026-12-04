import Foundation

/// Collects what happens during a workout and turns it into a `WorkoutRecord`.
///
/// Platform-agnostic (shared by iPhone and watch): live metrics come in through
/// closures, so the watch can feed HealthKit values and the iPhone GPS distance.
/// Step boundaries come from `WorkoutPlayer.Event.stepEnded`.
public final class WorkoutRecorder {
    /// Live metric sources. Return nil when a metric isn't available.
    public struct Sources {
        /// Total distance so far (meters)
        public var distance: () -> Double? = { nil }
        /// Current heart rate (BPM)
        public var heartRate: () -> Int? = { nil }
        /// Active calories so far (kcal)
        public var calories: () -> Double? = { nil }
        /// Max heart rate for zone calculation (0 = unknown)
        public var maxHeartRate: () -> Int = { 0 }

        public init(distance: @escaping () -> Double? = { nil },
                    heartRate: @escaping () -> Int? = { nil },
                    calories: @escaping () -> Double? = { nil },
                    maxHeartRate: @escaping () -> Int = { 0 }) {
            self.distance = distance
            self.heartRate = heartRate
            self.calories = calories
            self.maxHeartRate = maxHeartRate
        }
    }

    /// One heart-rate point is kept in the stored series every this many seconds
    public static let seriesInterval = 5

    private let sources: Sources
    /// Whether to track time in each heart rate zone
    private let tracksZones: Bool

    public private(set) var startedAt: Date?
    public private(set) var splits: [IntervalSplit] = []
    public private(set) var heartRateSeries: [HeartRateSample] = []
    public private(set) var zoneSeconds = [Int](repeating: 0, count: HeartRateZone.allCases.count)

    // Whole-workout heart rate (one reading per second)
    private var heartRateSum = 0
    private var heartRateCount = 0
    private var heartRatePeak = 0

    // Current step accumulators
    private var stepStartDistance: Double = 0
    private var stepStartHeartRate: Int?
    private var stepHeartRateSum = 0
    private var stepHeartRateCount = 0
    private var stepHeartRatePeak = 0
    /// Highest reading in the step's first `earlyWindow` seconds
    private var stepEarlyPeak = 0

    /// Peak of the work split recorded just before, if the last split was work.
    /// A rest's recovery is measured from here, since the watch's heart rate
    /// lags and the reading at the moment the rest starts is already falling.
    private var precedingWorkPeak: Int?

    /// Seconds at the start of a rest still treated as part of the peak
    /// (covers heart-rate lag when the work peak arrives late)
    private static let earlyWindow = 10

    private var sampleTimer: Timer?

    /// Group session this workout is part of (nil when solo). Set by the
    /// session layer; update `participants` as people join.
    public var group: GroupSessionInfo?

    public struct GroupSessionInfo: Hashable {
        public var sessionID: UUID
        public var leaderID: String
        public var participants: [GroupParticipant]

        public init(sessionID: UUID, leaderID: String, participants: [GroupParticipant] = []) {
            self.sessionID = sessionID
            self.leaderID = leaderID
            self.participants = participants
        }
    }

    public init(sources: Sources, tracksZones: Bool) {
        self.sources = sources
        self.tracksZones = tracksZones
    }

    deinit {
        sampleTimer?.invalidate()
    }

    // MARK: - Lifecycle

    /// Call when the workout actually starts (on "GO")
    public func begin(at date: Date = Date()) {
        startedAt = date
        beginStep()
    }

    /// Sample heart rate once per second while `isRunning` returns true.
    /// `activeElapsed` supplies workout time excluding pauses.
    public func startSampling(isRunning: @escaping () -> Bool, activeElapsed: @escaping () -> TimeInterval) {
        sampleTimer?.invalidate()
        sampleTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, isRunning(), let bpm = self.sources.heartRate(), bpm > 0 else { return }
            self.recordHeartRate(bpm, at: activeElapsed())
        }
    }

    public func stopSampling() {
        sampleTimer?.invalidate()
        sampleTimer = nil
    }

    /// Forward player events here
    public func handle(_ event: WorkoutPlayer.Event) {
        if case .stepEnded(let end) = event {
            recordStep(end)
        }
    }

    // MARK: - Recording

    /// Add one per-second heart rate reading
    public func recordHeartRate(_ bpm: Int, at offset: TimeInterval) {
        heartRateSum += bpm
        heartRateCount += 1
        heartRatePeak = max(heartRatePeak, bpm)

        stepHeartRateSum += bpm
        stepHeartRateCount += 1
        stepHeartRatePeak = max(stepHeartRatePeak, bpm)
        // Readings arrive once per second while running
        if stepHeartRateCount <= Self.earlyWindow {
            stepEarlyPeak = max(stepEarlyPeak, bpm)
        }

        if heartRateCount % Self.seriesInterval == 1 {
            heartRateSeries.append(HeartRateSample(offset: offset, bpm: bpm))
        }

        if tracksZones, let zone = HeartRateZone.from(bpm: bpm, maxHeartRate: sources.maxHeartRate()) {
            zoneSeconds[zone.rawValue - 1] += 1
        }
    }

    /// Turn a finished step into a split, then start tracking the next one
    public func recordStep(_ end: WorkoutPlayer.StepEnd) {
        defer { beginStep() }

        // A restart or early end within the first second isn't a real attempt
        // (e.g. tapping back twice to reach an earlier interval)
        if end.elapsed < 1, end.outcome == .restarted || end.outcome == .endedEarly {
            return
        }

        let step = end.step
        // Rests always record movement when a distance source is running
        // (to tell active rest from standing still); work only when tracked
        let currentDistance = sources.distance()
        let distance: Double? = step.trackDistance || (step.isRest && currentDistance != nil)
            ? max(0, (currentDistance ?? 0) - stepStartDistance)
            : nil

        // Recovery = peak heart rate (end of the preceding work interval, or
        // early in the rest if the peak arrived late) minus heart rate at the end
        var recovered: Int?
        if step.isRest, let endHR = sources.heartRate(), endHR > 0 {
            let baseline = [precedingWorkPeak, stepStartHeartRate, stepEarlyPeak > 0 ? stepEarlyPeak : nil]
                .compactMap { $0 }
                .max()
            recovered = baseline.map { $0 - endHR }
        }
        let peak = stepHeartRateCount > 0 ? stepHeartRatePeak : nil
        precedingWorkPeak = step.isRest ? nil : peak

        splits.append(IntervalSplit(
            intervalID: step.originalIntervalID,
            name: step.name,
            isRest: step.isRest,
            plannedDuration: step.duration,
            actualDuration: end.elapsed,
            startOffset: max(0, end.workoutElapsed - end.elapsed),
            distance: distance,
            distanceGoal: step.distanceGoal,
            outcome: end.outcome,
            avgHeartRate: stepHeartRateCount > 0 ? stepHeartRateSum / stepHeartRateCount : nil,
            peakHeartRate: peak,
            recoveredBPM: recovered,
            context: step.context
        ))
    }

    private func beginStep() {
        stepStartDistance = sources.distance() ?? 0
        stepStartHeartRate = sources.heartRate().flatMap { $0 > 0 ? $0 : nil }
        stepHeartRateSum = 0
        stepHeartRateCount = 0
        stepHeartRatePeak = 0
        stepEarlyPeak = 0
    }

    // MARK: - Output

    /// Build the record to save. Returns nil if the workout never really
    /// started (ended during the lead-in countdown).
    public func makeRecord(template: WorkoutTemplate,
                    deviceName: String,
                    activeDuration: TimeInterval,
                    isPartial: Bool,
                    endedAt: Date = Date()) -> WorkoutRecord? {
        stopSampling()
        guard let startedAt, activeDuration >= 1 else { return nil }

        let record = WorkoutRecord(
            startedAt: startedAt,
            endedAt: endedAt,
            deviceName: deviceName,
            isPartial: isPartial,
            templateID: template.id,
            originalTemplateID: template.originalTemplateID ?? template.id,
            routineName: template.name,
            activeDuration: activeDuration
        )
        record.totalDistance = sources.distance().flatMap { $0 > 0 ? $0 : nil }
        record.activeCalories = sources.calories().flatMap { $0 > 0 ? $0 : nil }
        if heartRateCount > 0 {
            record.avgHeartRate = heartRateSum / heartRateCount
            record.maxHeartRate = heartRatePeak
            record.heartRateSamples = heartRateSeries
            if tracksZones, zoneSeconds.contains(where: { $0 > 0 }) {
                record.zoneSeconds = zoneSeconds
            }
        }
        record.splits = splits
        if let group {
            record.groupSessionID = group.sessionID
            record.groupLeaderID = group.leaderID
            record.participants = group.participants
        }
        return record
    }
}

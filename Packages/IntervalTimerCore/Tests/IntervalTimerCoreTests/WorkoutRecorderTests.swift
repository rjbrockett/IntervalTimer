import Testing
import Foundation
import SwiftData
import IntervalTimerCore

@Suite("WorkoutRecorder")
struct WorkoutRecorderTests {

    /// Mutable fake sensors the recorder reads through its closures
    final class FakeSensors {
        var distance: Double? = 0
        var heartRate: Int? = 120
        var calories: Double? = 98
        var maxHeartRate = 190

        var sources: WorkoutRecorder.Sources {
            .init(distance: { self.distance },
                  heartRate: { self.heartRate },
                  calories: { self.calories },
                  maxHeartRate: { self.maxHeartRate })
        }
    }

    private func step(_ name: String, rest: Bool = false, trackDistance: Bool = false,
                      duration: TimeInterval = 30) -> PlaybackStep {
        PlaybackStep(id: UUID(), name: name, duration: duration, originalIntervalID: UUID(),
                     trackDistance: trackDistance, distanceGoal: nil, isRest: rest)
    }

    /// Feed one reading per second, setting the fake sensor as it goes
    private func feed(_ recorder: WorkoutRecorder, _ sensors: FakeSensors,
                      _ values: [Int], startingAt offset: Double) {
        for (i, bpm) in values.enumerated() {
            sensors.heartRate = bpm
            recorder.recordHeartRate(bpm, at: offset + Double(i))
        }
    }

    @Test("Splits capture time, per-split heart rate, and tracked distance")
    func splitBasics() {
        let sensors = FakeSensors()
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: false)
        recorder.begin()
        feed(recorder, sensors, Array(130...159), startingAt: 0)
        sensors.distance = 95
        recorder.recordStep(.init(step: step("Run", trackDistance: true), elapsed: 30, workoutElapsed: 30, outcome: .completed))

        let split = try! #require(recorder.splits.first)
        #expect(split.actualDuration == 30)
        #expect(split.startOffset == 0)
        #expect(split.distance == 95)
        #expect(split.peakHeartRate == 159)
        #expect(split.avgHeartRate == (130 + 159) / 2)
    }

    @Test("Recovery is measured from the preceding work peak, not the lagged rest-start reading")
    func recoveryFromWorkPeak() {
        let sensors = FakeSensors()
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: false)
        recorder.begin()
        feed(recorder, sensors, Array(131...160), startingAt: 0)   // work peaks at 160
        recorder.recordStep(.init(step: step("Sprint"), elapsed: 30, workoutElapsed: 30, outcome: .completed))

        sensors.heartRate = 150                                     // lagged reading as rest begins
        feed(recorder, sensors, [150, 146, 142, 138, 134, 130], startingAt: 31)
        sensors.heartRate = 128
        recorder.recordStep(.init(step: step("Rest", rest: true), elapsed: 30, workoutElapsed: 60, outcome: .completed))

        #expect(recorder.splits[1].recoveredBPM == 32)  // 160 − 128
    }

    @Test("Without a preceding work split, recovery uses the early-rest peak")
    func recoveryFromEarlyPeak() {
        let sensors = FakeSensors()
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: false)
        sensors.heartRate = 148
        recorder.begin()
        feed(recorder, sensors, [148, 150, 152, 154, 156, 140, 140], startingAt: 0)
        sensors.heartRate = 140
        recorder.recordStep(.init(step: step("Rest", rest: true), elapsed: 30, workoutElapsed: 30, outcome: .completed))

        #expect(recorder.splits[0].recoveredBPM == 16)  // 156 − 140
    }

    @Test("Rests record distance even when not tracked; untracked work doesn't")
    func restDistance() {
        let sensors = FakeSensors()
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: false)
        recorder.begin()
        sensors.distance = 200
        recorder.recordStep(.init(step: step("Work"), elapsed: 30, workoutElapsed: 30, outcome: .completed))
        sensors.distance = 240
        recorder.recordStep(.init(step: step("Rest", rest: true), elapsed: 30, workoutElapsed: 60, outcome: .completed))

        #expect(recorder.splits[0].distance == nil)
        #expect(recorder.splits[1].distance == 40)
    }

    @Test("Rests record no distance when there's no distance source")
    func restDistanceWithoutSource() {
        let sensors = FakeSensors()
        sensors.distance = nil
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: false)
        recorder.begin()
        recorder.recordStep(.init(step: step("Rest", rest: true), elapsed: 30, workoutElapsed: 30, outcome: .completed))
        #expect(recorder.splits[0].distance == nil)
    }

    @Test("Sub-second restarts and early ends are dropped; skips are kept")
    func dropsAccidentalSplits() {
        let recorder = WorkoutRecorder(sources: FakeSensors().sources, tracksZones: false)
        recorder.begin()
        recorder.recordStep(.init(step: step("A"), elapsed: 0.4, workoutElapsed: 0.4, outcome: .restarted))
        recorder.recordStep(.init(step: step("B"), elapsed: 0.2, workoutElapsed: 0.6, outcome: .skipped))
        recorder.recordStep(.init(step: step("C"), elapsed: 0.3, workoutElapsed: 0.9, outcome: .endedEarly))
        #expect(recorder.splits.map(\.name) == ["B"])
    }

    @Test("Zone seconds bucket readings by percentage of max heart rate")
    func zones() {
        let sensors = FakeSensors()
        sensors.maxHeartRate = 200
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: true)
        recorder.begin()
        // 50% (zone 1), 65% (zone 2) ×2, 95% (zone 5)
        feed(recorder, sensors, [100, 130, 130, 190], startingAt: 0)
        #expect(recorder.zoneSeconds == [1, 2, 0, 0, 1])
    }

    @Test("makeRecord summarizes the workout and round-trips its blobs")
    func makeRecord() {
        let sensors = FakeSensors()
        let recorder = WorkoutRecorder(sources: sensors.sources, tracksZones: true)
        recorder.begin()
        feed(recorder, sensors, Array(repeating: 150, count: 12), startingAt: 0)
        sensors.distance = 500
        recorder.recordStep(.init(step: step("Run", trackDistance: true), elapsed: 12, workoutElapsed: 12, outcome: .completed))

        let template = WorkoutTemplate(name: "Routine")
        let record = try! #require(recorder.makeRecord(template: template, deviceName: "Apple Watch",
                                                       activeDuration: 12, isPartial: true))
        #expect(record.routineName == "Routine")
        #expect(record.templateID == template.id)
        #expect(record.isPartial)
        #expect(record.avgHeartRate == 150)
        #expect(record.maxHeartRate == 150)
        #expect(record.totalDistance == 500)
        #expect(record.activeCalories == 98)
        #expect(record.splits.count == 1)
        #expect(record.heartRateSamples.count == 3)  // every 5th reading of 12
        #expect(record.zoneSeconds?.reduce(0, +) == 12)
    }

    @Test("Group session info is written onto the record; solo leaves it empty")
    func groupFields() throws {
        func run(_ group: WorkoutRecorder.GroupSessionInfo?) throws -> WorkoutRecord {
            let recorder = WorkoutRecorder(sources: .init(), tracksZones: false)
            recorder.group = group
            recorder.begin()
            recorder.recordStep(.init(step: step("Run"), elapsed: 5, workoutElapsed: 5, outcome: .completed))
            return try #require(recorder.makeRecord(template: WorkoutTemplate(name: "R"), deviceName: "iPhone",
                                                    activeDuration: 5, isPartial: false))
        }

        let solo = try run(nil)
        #expect(!solo.isGroupWorkout)
        #expect(solo.participants.isEmpty)
        #expect(solo.participantsData == nil)

        let sessionID = UUID()
        let people = [GroupParticipant(userID: "_a", handle: "roger", profileName: "Roger"),
                      GroupParticipant(userID: "_b", handle: nil, profileName: "Alex")]
        let group = try run(.init(sessionID: sessionID, leaderID: "_a", participants: people))
        #expect(group.isGroupWorkout)
        #expect(group.groupSessionID == sessionID)
        #expect(group.groupLeaderID == "_a")
        #expect(group.participants == people)
    }

    @Test("Ending during the lead-in saves nothing")
    func nothingSavedWithoutActiveTime() {
        let recorder = WorkoutRecorder(sources: .init(), tracksZones: false)
        #expect(recorder.makeRecord(template: WorkoutTemplate(name: "X"), deviceName: "iPhone",
                                    activeDuration: 0, isPartial: true) == nil)
    }
}

@Suite("Models")
struct ModelTests {
    /// Stored data (and CloudKit record types like CD_WorkoutTemplate) are keyed
    /// by these entity names. If they ever change — e.g. from moving the models
    /// between modules — existing users' routines and history would not load.
    @Test("Entity names match what existing stores and CloudKit expect")
    func entityNamesAreStable() {
        let names = Set(Schema(versionedSchema: SchemaV6.self).entities.map(\.name))
        #expect(names == ["WorkoutTemplate", "IntervalBlock", "IntervalItem", "WorkoutRecord", "UserProfile"])

        let v2 = Set(Schema(versionedSchema: SchemaV2.self).entities.map(\.name))
        #expect(v2 == ["WorkoutTemplate", "IntervalBlock", "IntervalItem"])
    }

    @Test("Current store opens and round-trips a routine")
    func storeRoundTrip() throws {
        let config = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: Schema(versionedSchema: SchemaV6.self),
                                           migrationPlan: IntervalTimerMigrationPlan.self,
                                           configurations: [config])
        let context = ModelContext(container)
        let block = IntervalBlock(name: "B", sortOrder: 0, intervals: [
            IntervalItem(name: "Rest", duration: 10, sortOrder: 0, isRest: true)
        ])
        context.insert(WorkoutTemplate(name: "Saved", blocks: [block]))
        try context.save()

        let fetched = try context.fetch(FetchDescriptor<WorkoutTemplate>())
        #expect(fetched.map(\.name) == ["Saved"])
        #expect(fetched.first?.sortedBlocks.first?.sortedIntervals.first?.isRest == true)
    }

    @Test("Rest-name matching for the V2→V3 migration uses whole words",
          arguments: [("Rest", true), ("Active Rest", true), ("rest 2", true),
                      ("Forest Run", false), ("Restart", false), ("Recovery", false)])
    func restNameMatching(name: String, expected: Bool) {
        #expect(IntervalTimerMigrationPlan.isRestName(name) == expected)
    }

    @Test("Duplicating an interval keeps its settings with a new ID")
    func duplicateInterval() {
        let original = IntervalItem(name: "Rest", duration: 15, sortOrder: 2,
                                    trackDistance: true, distanceGoal: 400, isRest: true)
        let copy = original.duplicate()
        #expect(copy.id != original.id)
        #expect(copy.name == "Rest")
        #expect(copy.isRest)
        #expect(copy.distanceGoal == 400)
    }

    @Test("Time formatting")
    func timeFormatting() {
        #expect(TimeFormatter.formatClock(45) == "0:45")
        #expect(TimeFormatter.formatClock(540) == "9:00")
        #expect(TimeFormatter.formatClock(3723) == "1:02:03")
    }
}

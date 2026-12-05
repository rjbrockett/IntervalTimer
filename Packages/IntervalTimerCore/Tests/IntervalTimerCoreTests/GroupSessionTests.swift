import Testing
import Foundation
@testable import IntervalTimerCore

/// Tabata: Work 20 / Rest 10 ×3
private func tabata() -> WorkoutTemplate {
    WorkoutPlayerTests.tabata()
}

@Suite("Follower mode")
struct FollowerModeTests {

    /// Times are anchored in the past (not the future) because the player's
    /// own 0.1 s timer refreshes against the real clock
    @Test("Applying a running snapshot jumps to the leader's step and time")
    func appliesRunning() {
        let follower = WorkoutPlayer(template: tabata(), startPaused: true)
        var ended: [WorkoutPlayer.StepEnd] = []
        follower.onEvent = { if case .stepEnded(let end) = $0 { ended.append(end) } }

        let now = Date()
        follower.apply(SessionTiming(phase: .running, stepIndex: 2,
                                     stepStartedAt: now.addingTimeInterval(-5),
                                     workoutStartedAt: now.addingTimeInterval(-35)), at: now)

        #expect(follower.state == .running)
        #expect(follower.currentStepIndex == 2)
        #expect(abs(follower.currentStepElapsed - 5) < 0.1)
        #expect(abs(follower.elapsedTotal - 35) < 0.1)
        #expect(ended.map(\.outcome) == [.skipped])
    }

    @Test("Applying a paused snapshot freezes at the leader's position")
    func appliesPaused() {
        let follower = WorkoutPlayer(template: tabata())
        follower.apply(SessionTiming(phase: .paused, stepIndex: 1, stepElapsed: 4, workoutElapsed: 24))
        #expect(follower.state == .paused)
        #expect(follower.currentStepIndex == 1)
        #expect(follower.currentStepElapsed == 4)
        #expect(follower.timing().phase == .paused)
    }

    @Test("Same step but far from the follower's position counts as a restart")
    func detectsRestart() {
        let follower = WorkoutPlayer(template: tabata(), startPaused: true)
        follower.apply(SessionTiming(phase: .paused, stepIndex: 0, stepElapsed: 12, workoutElapsed: 12))
        var outcomes: [IntervalSplit.Outcome] = []
        follower.onEvent = { if case .stepEnded(let end) = $0 { outcomes.append(end.outcome) } }

        // Small drift: not a restart
        follower.apply(SessionTiming(phase: .paused, stepIndex: 0, stepElapsed: 12.5, workoutElapsed: 12.5))
        #expect(outcomes.isEmpty)

        follower.apply(SessionTiming(phase: .paused, stepIndex: 0, stepElapsed: 0, workoutElapsed: 12))
        #expect(outcomes == [.restarted])
    }

    @Test("Leader ending or completing ends the follower the same way")
    func endsAndCompletes() {
        let ended = WorkoutPlayer(template: tabata())
        ended.apply(SessionTiming(phase: .ended, stepIndex: 0))
        #expect(ended.state == .ended)
        #expect(!ended.didComplete)

        let completed = WorkoutPlayer(template: tabata())
        completed.apply(SessionTiming(phase: .completed, stepIndex: 5))
        #expect(completed.state == .ended)
        #expect(completed.didComplete)
    }

    @Test("A leader's snapshot round-trips into an identical follower position")
    func roundTrip() {
        let leader = WorkoutPlayer(template: tabata(), startPaused: true)
        leader.apply(SessionTiming(phase: .paused, stepIndex: 3, stepElapsed: 7, workoutElapsed: 57))
        let follower = WorkoutPlayer(template: tabata(), startPaused: true)
        follower.apply(leader.timing())
        #expect(follower.currentStepIndex == 3)
        #expect(follower.currentStepElapsed == 7)
        #expect(follower.elapsedTotal == 57)
    }
}

@Suite("GroupSessionController")
struct GroupSessionControllerTests {

    /// A session with controllers wired through an in-memory hub. Messages
    /// are delivered by hand (`deliver`) so tests are deterministic.
    private struct Group {
        let hub = LocalSessionHub()
        var controllers: [GroupSessionController] = []
        var transports: [LocalSessionTransport] = []
        var delivered: [Int] = []

        init(_ ids: [String]) {
            let sessionID = UUID()
            for id in ids {
                let transport = hub.connect()
                let state = SessionState(sessionID: sessionID, leaderID: ids[0])
                controllers.append(GroupSessionController(
                    me: GroupParticipant(userID: id, handle: id, profileName: id.capitalized),
                    player: WorkoutPlayer(template: tabata(), startPaused: true),
                    transport: transport, state: state))
                transports.append(transport)
                delivered.append(0)
            }
        }

        subscript(_ index: Int) -> GroupSessionController { controllers[index] }

        /// Deliver everything sent since the last call, until quiet
        mutating func deliver(now: Date = Date()) async {
            var progressed = true
            while progressed {
                progressed = false
                for (index, transport) in transports.enumerated() {
                    let pending = transport.sent.dropFirst(delivered[index])
                    delivered[index] = transport.sent.count
                    for envelope in pending {
                        progressed = true
                        for (other, controller) in controllers.enumerated() where other != index {
                            await controller.handle(envelope, now: now)
                        }
                    }
                }
            }
        }

        /// Join everyone and start the workout (lead-in already over)
        mutating func start() async {
            for controller in controllers {
                try? await transports[controllers.firstIndex { $0 === controller }!]
                    .send(SessionEnvelope(senderID: controller.me.userID, message: .hello(controller.me)))
            }
            await deliver()
            await controllers[0].startWorkout(leadIn: 0)
            await deliver()
            for controller in controllers { await controller.startIfDue() }
            await deliver()
        }
    }

    @Test("Everyone learns who's in the session")
    func participants() async {
        var group = Group(["ana", "ben", "cy"])
        await group.start()
        for controller in group.controllers {
            #expect(Set(controller.participants.map(\.userID)) == ["ana", "ben", "cy"])
        }
        #expect(group[1].groupInfo.leaderID == "ana")
        #expect(group[1].groupInfo.participants.count == 3)
    }

    @Test("The lead-in starts everyone; the leader publishes running timing")
    func start() async {
        var group = Group(["ana", "ben"])
        var started = 0
        group[1].onStart = { started += 1 }
        await group.start()
        #expect(group[0].hasStarted && group[1].hasStarted)
        #expect(started == 1)
        #expect(group[0].player.state == .running && group[1].player.state == .running)
        #expect(group[1].state.phase == .active)
        #expect(group[1].role == .follower)
    }

    @Test("Leader controls reach followers; follower controls do nothing")
    func leaderControls() async {
        var group = Group(["ana", "ben"])
        await group.start()

        await group[0].skipToNext()
        await group.deliver()
        #expect(group[1].player.currentStepIndex == 1)

        await group[0].pause()
        await group.deliver()
        #expect(group[1].player.state == .paused)

        await group[1].resume()
        await group.deliver()
        #expect(group[0].player.state == .paused)
        #expect(group[1].player.state == .paused)

        await group[0].end()
        await group.deliver()
        #expect(group[1].player.state == .ended)
    }

    @Test("Pause requests go to the leader and clear when it pauses")
    func pauseRequests() async {
        var group = Group(["ana", "ben"])
        await group.start()
        await group[1].requestPause()
        await group[1].requestPause()
        await group.deliver()
        #expect(group[0].pauseRequests.map(\.userID) == ["ben"])
        #expect(group[1].pauseRequests.isEmpty)
        #expect(group[1].player.state == .running)

        await group[0].pause()
        #expect(group[0].pauseRequests.isEmpty)
    }

    @Test("Snapshots from non-leaders and stale versions are ignored")
    func rejectsInvalidSnapshots() async {
        var group = Group(["ana", "ben", "cy"])
        await group.start()
        let current = group[1].state

        // cy (not the leader) tries to make ana pause by publishing as ana
        var forged = current
        forged.version += 5
        forged.timing = SessionTiming(phase: .paused, stepIndex: 4)
        await group[1].handle(SessionEnvelope(senderID: "cy", message: .state(forged)))
        #expect(group[1].state == current)

        // Stale snapshot from the real leader
        var stale = current
        stale.version -= 1
        await group[1].handle(SessionEnvelope(senderID: "ana", message: .state(stale)))
        #expect(group[1].state == current)
    }

    @Test("Handing off makes the other person the leader everywhere")
    func handOff() async {
        var group = Group(["ana", "ben", "cy"])
        await group.start()
        await group[0].handOff(to: "ben")
        await group.deliver()
        #expect(group.controllers.allSatisfy { $0.state.leaderID == "ben" })
        #expect(group[0].role == .follower && group[1].role == .leader)

        await group[1].pause()
        await group.deliver()
        #expect(group[0].player.state == .paused && group[2].player.state == .paused)
        // The record keeps whoever started the session
        #expect(group[2].groupInfo.leaderID == "ana")
    }

    @Test("When the leader goes quiet, a follower can take control")
    func takeControl() async {
        var group = Group(["ana", "ben", "cy"])
        await group.start()

        await group[1].takeControl()
        #expect(group[1].role == .follower)  // leader isn't missing yet

        group[1].checkLeader(now: Date().addingTimeInterval(20))
        #expect(group[1].isLeaderMissing)
        await group[1].takeControl()
        await group.deliver()
        #expect(group.controllers.allSatisfy { $0.state.leaderID == "ben" })
        #expect(group[0].role == .follower)
    }

    @Test("Two people taking control at once settle on the same leader")
    func simultaneousTakeover() async {
        var group = Group(["ana", "ben", "cy"])
        await group.start()
        await group[0].leave()
        await group.deliver()
        #expect(group[1].isLeaderMissing && group[2].isLeaderMissing)

        // Both claim before hearing from each other
        await group[2].takeControl()
        await group[1].takeControl()
        await group.deliver()
        #expect(group[1].state.leaderID == "ben")
        #expect(group[2].state.leaderID == "ben")
        #expect(group[1].role == .leader && group[2].role == .follower)
    }
}

@Suite("IntervalDistanceTracker")
struct IntervalDistanceTrackerTests {
    @Test("Counts from the step's start and only signals the goal for that step")
    func goal() {
        var tracker = IntervalDistanceTracker()
        tracker.reset(stepIndex: 2, totalDistance: 1000)
        #expect(tracker.distance(total: 1150) == 150)
        #expect(tracker.distance(total: 900) == 0)
        #expect(!tracker.goalReached(goal: 200, currentStepIndex: 2, total: 1150))
        #expect(tracker.goalReached(goal: 200, currentStepIndex: 2, total: 1200))
        // Step changed but the baseline hasn't caught up yet: no false signal
        #expect(!tracker.goalReached(goal: 200, currentStepIndex: 3, total: 1200))
        #expect(!tracker.goalReached(goal: nil, currentStepIndex: 2, total: 5000))
    }
}

// MARK: - Watch link

extension GroupSessionControllerTests {
    @Test("Watch commands act on the group like phone taps")
    func watchCommands() async {
        var group = Group(["ana", "ben"])
        await group.start()

        await group[0].perform(.next)
        await group[0].perform(.pause)
        await group.deliver()
        #expect(group[1].player.currentStepIndex == 1)
        #expect(group[1].player.state == .paused)

        await group[1].perform(.requestPause)
        await group.deliver()
        #expect(group[0].pauseRequests.map(\.userID) == ["ben"])
        await group[0].perform(.dismissPauseRequests)
        #expect(group[0].pauseRequests.isEmpty)

        // A follower's watch can't control the timer
        await group[1].perform(.resume)
        await group.deliver()
        #expect(group[0].player.state == .paused)
    }

    @Test("Watch status reaches the lobby, including for people who join later")
    func watchStatusInLobby() async {
        var group = Group(["ana", "ben"])
        await group[1].setMyWatchStatus(.connecting)
        await group[1].setMyWatchStatus(.ready)
        await group.start()  // hellos exchanged after the status was set
        #expect(group[0].watchStatuses["ben"] == .ready)
        #expect(group[0].watchStatuses["ana"] == nil)

        let status = group[1].watchStatus(watchKeepsRecord: true)
        #expect(!status.isLeader)
        #expect(status.leaderName == "Ana")
        #expect(status.participantCount == 2)
        #expect(status.groupInfo.leaderID == "ana")
    }
}

@Suite("Watch link")
struct WatchLinkTests {
    @Test("Messages round-trip through Data")
    func roundTrip() throws {
        let timing = SessionTiming(phase: .paused, stepIndex: 3, stepElapsed: 4, workoutElapsed: 40)
        guard case .timing(let decoded) = try WatchLinkMessage(data: WatchLinkMessage.timing(timing).encoded()) else {
            Issue.record("wrong case")
            return
        }
        #expect(decoded == timing)

        let routine = RoutineSerializer.serialize(template: WorkoutPlayerTests.tabata(), creatorName: "Ana")
        guard case .routine(let payload, let recordName) = try WatchLinkMessage(
            data: WatchLinkMessage.routine(routine, recordName: "abc").encoded()) else {
            Issue.record("wrong case")
            return
        }
        #expect(payload.name == "Tabata")
        #expect(recordName == "abc")
        #expect(WorkoutPlayer.flatten(template: RoutineSerializer.makeTransientTemplate(from: payload)).count == 6)
    }

    private func split(_ name: String, at offset: TimeInterval, hr: Int? = nil, distance: Double? = nil) -> IntervalSplit {
        IntervalSplit(intervalID: UUID(), name: name, isRest: name == "Rest", plannedDuration: 20, actualDuration: 20,
                      startOffset: offset, distance: distance, outcome: .completed, avgHeartRate: hr,
                      peakHeartRate: hr.map { $0 + 10 }, context: [])
    }

    @Test("A late watch's heart rate is spliced into the phone's full record")
    func splice() {
        let phone = WorkoutRecord(startedAt: Date(), endedAt: Date(), deviceName: "iPhone", isPartial: false,
                                  templateID: nil, originalTemplateID: nil, routineName: "Tabata", activeDuration: 90)
        phone.splits = [split("Work", at: 0, distance: 100), split("Rest", at: 20, distance: 10),
                        split("Work", at: 30, distance: 110), split("Rest", at: 50, distance: 12)]
        phone.totalDistance = 232
        phone.activeCalories = 20

        let watch = WorkoutRecord(startedAt: Date(), endedAt: Date(), deviceName: "Apple Watch", isPartial: true,
                                  templateID: nil, originalTemplateID: nil, routineName: "Tabata", activeDuration: 60)
        // Joined during the second interval (its split starts a bit off)
        watch.splits = [split("Rest", at: 21, hr: 150), split("Work", at: 30, hr: 165, distance: 90),
                        split("Rest", at: 50, hr: 140)]
        watch.heartRateSamples = [HeartRateSample(offset: 25, bpm: 150), HeartRateSample(offset: 35, bpm: 165)]
        watch.avgHeartRate = 152
        watch.maxHeartRate = 175
        watch.activeCalories = 15
        watch.totalDistance = 100

        phone.splice(watch: WorkoutRecordSnapshot(watch))

        #expect(phone.splits.map(\.avgHeartRate) == [nil, 150, 165, 140])
        #expect(phone.splits.map(\.distance) == [100, 10, 110, 12])  // phone's GPS kept
        #expect(phone.heartRateSamples.count == 2)
        #expect(phone.avgHeartRate == 152)
        #expect(phone.maxHeartRate == 175)
        #expect(phone.totalDistance == 232)
        #expect(phone.activeCalories == 20)
    }
}

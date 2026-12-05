import Testing
import Foundation
import IntervalTimerCore

@Suite("WorkoutPlayer")
struct WorkoutPlayerTests {

    // MARK: - Flattening

    @Test("Single block with no repeats")
    func flattenSingleBlockNoRepeats() {
        let block = IntervalBlock(name: "Block 1", repeatCount: 1, sortOrder: 0, intervals: [
            IntervalItem(name: "Warmup", duration: 60, sortOrder: 0),
            IntervalItem(name: "Sprint", duration: 30, sortOrder: 1)
        ])
        let flattened = WorkoutPlayer.flatten(template: WorkoutTemplate(name: "Test", blocks: [block]))

        #expect(flattened.map(\.name) == ["Warmup", "Sprint"])
        #expect(flattened.map(\.duration) == [60, 30])
    }

    @Test("Single block with repeats")
    func flattenSingleBlockWithRepeats() {
        let flattened = WorkoutPlayer.flatten(template: Self.tabata())
        #expect(flattened.map(\.name) == ["Work", "Rest", "Work", "Rest", "Work", "Rest"])
    }

    @Test("Multiple blocks keep their order")
    func flattenMultipleBlocks() {
        let warmup = IntervalBlock(name: "Warmup", repeatCount: 1, sortOrder: 0, intervals: [
            IntervalItem(name: "Easy", duration: 300, sortOrder: 0)
        ])
        let mainSet = IntervalBlock(name: "Main", repeatCount: 2, sortOrder: 1, intervals: [
            IntervalItem(name: "Sprint", duration: 60, sortOrder: 0),
            IntervalItem(name: "Recovery", duration: 90, sortOrder: 1)
        ])
        let cooldown = IntervalBlock(name: "Cooldown", repeatCount: 1, sortOrder: 2, intervals: [
            IntervalItem(name: "Walk", duration: 300, sortOrder: 0)
        ])
        let flattened = WorkoutPlayer.flatten(template: WorkoutTemplate(name: "Full", blocks: [warmup, mainSet, cooldown]))

        #expect(flattened.map(\.name) == ["Easy", "Sprint", "Recovery", "Sprint", "Recovery", "Walk"])
    }

    @Test("Nested blocks record their context (round, set) and rest flag")
    func flattenNestedContext() {
        let steps = WorkoutPlayer.flatten(template: Self.circuit())
        #expect(steps.count == 10)  // (2 sets × (pushups + rest) + squats) × 2 rounds

        let secondPushups = steps[2]
        #expect(secondPushups.name == "Pushups")
        #expect(secondPushups.context.map(\.name) == ["Circuit", "Upper Body"])
        #expect(secondPushups.context.map(\.iteration) == [1, 2])
        #expect(secondPushups.context.map(\.repeatCount) == [2, 2])
        #expect(steps[1].isRest)
        #expect(!steps[0].isRest)

        let squats = steps[4]
        #expect(squats.name == "Squats")
        #expect(squats.context.count == 1)
        #expect(steps[9].context.first?.iteration == 2)
    }

    // MARK: - Controls

    @Test("Pause and resume change state")
    func pauseAndResumeState() {
        let player = WorkoutPlayer(template: Self.tabata())
        #expect(player.state == .running)
        player.pause()
        #expect(player.state == .paused)
        player.resume()
        #expect(player.state == .running)
    }

    @Test("Starting paused waits for resume")
    func startPaused() {
        let player = WorkoutPlayer(template: Self.tabata(), startPaused: true)
        #expect(player.state == .paused)
        #expect(player.currentStepElapsed == 0)
    }

    @Test("Skip to next and previous move between steps")
    func skipping() {
        let player = WorkoutPlayer(template: Self.tabata())
        #expect(player.currentStepName == "Work")
        #expect(player.nextStepName == "Rest")

        player.skipToNext()
        #expect(player.currentStepIndex == 1)
        #expect(player.currentStepName == "Rest")

        player.skipToPrevious()
        #expect(player.currentStepIndex == 0)
    }

    @Test("Next step name is nil on the last step")
    func nextStepNilOnLastStep() {
        let block = IntervalBlock(name: "Single", repeatCount: 1, sortOrder: 0, intervals: [
            IntervalItem(name: "Only", duration: 30, sortOrder: 0)
        ])
        let player = WorkoutPlayer(template: WorkoutTemplate(name: "One", blocks: [block]))
        #expect(player.nextStepName == nil)
    }

    @Test("Ending changes state; ending twice is ignored")
    func endChangesState() {
        let player = WorkoutPlayer(template: Self.tabata())
        var ended = 0
        player.onEvent = { if case .stepEnded = $0 { ended += 1 } }
        player.end()
        player.end()
        #expect(player.state == .ended)
        #expect(!player.didComplete)
        #expect(ended == 1)
    }

    @Test("Step-ended events report how each step finished")
    func stepEndedOutcomes() {
        let player = WorkoutPlayer(template: Self.tabata())
        var outcomes: [String] = []
        player.onEvent = { event in
            if case .stepEnded(let end) = event {
                outcomes.append("\(end.step.name):\(end.outcome.rawValue)")
            }
        }
        player.skipToNext()      // Work skipped
        player.skipToPrevious()  // Rest restarted (<3 s in → back to Work)
        player.end()             // Work ended early
        #expect(outcomes == ["Work:skipped", "Rest:restarted", "Work:endedEarly"])
    }

    @Test("Advancing a manual (untimed) step counts as completed")
    func manualStepCompletes() {
        let block = IntervalBlock(name: "B", repeatCount: 1, sortOrder: 0, intervals: [
            IntervalItem(name: "Manual", duration: 0, sortOrder: 0),
            IntervalItem(name: "Timed", duration: 30, sortOrder: 1)
        ])
        let player = WorkoutPlayer(template: WorkoutTemplate(name: "M", blocks: [block]))
        var outcome: IntervalSplit.Outcome?
        player.onEvent = { if case .stepEnded(let end) = $0 { outcome = end.outcome } }
        player.skipToNext()
        #expect(outcome == .completed)
    }

    @Test("Paused time doesn't count toward the current step")
    func pauseExcludesTime() {
        let player = WorkoutPlayer(template: Self.tabata())
        Thread.sleep(forTimeInterval: 0.2)
        player.pause()
        let beforePause = player.currentStepElapsed
        Thread.sleep(forTimeInterval: 0.5)
        player.resume()
        Thread.sleep(forTimeInterval: 0.1)
        player.pause()  // pause() refreshes elapsed from the clock
        let afterResume = player.currentStepElapsed

        #expect(beforePause >= 0.15)
        // ~0.1 s more, not ~0.6 s (the paused 0.5 s must be excluded)
        #expect(afterResume - beforePause < 0.35)
        #expect(afterResume - beforePause > 0.05)
    }

    // MARK: - Fixtures

    /// Tabata ×3: Work 20 s, Rest 10 s
    static func tabata() -> WorkoutTemplate {
        let block = IntervalBlock(name: "Tabata", repeatCount: 3, sortOrder: 0, intervals: [
            IntervalItem(name: "Work", duration: 20, sortOrder: 0),
            IntervalItem(name: "Rest", duration: 10, sortOrder: 1, isRest: true)
        ])
        return WorkoutTemplate(name: "Tabata", blocks: [block])
    }

    /// Circuit ×2 { Upper Body ×2 { Pushups, Rest }, Squats }
    static func circuit() -> WorkoutTemplate {
        let upper = IntervalBlock(name: "Upper Body", repeatCount: 2, sortOrder: 0, intervals: [
            IntervalItem(name: "Pushups", duration: 30, sortOrder: 0, trackDistance: true, distanceGoal: 100),
            IntervalItem(name: "Rest", duration: 15, sortOrder: 1, isRest: true)
        ])
        let circuit = IntervalBlock(name: "Circuit", repeatCount: 2, sortOrder: 0,
                                    intervals: [IntervalItem(name: "Squats", duration: 30, sortOrder: 1)],
                                    childBlocks: [upper])
        return WorkoutTemplate(name: "HIIT", blocks: [circuit])
    }
}

@Suite("Untimed steps with distance goals")
struct UntimedGoalTests {
    private func template() -> WorkoutTemplate {
        let block = IntervalBlock(name: "B", repeatCount: 1, sortOrder: 0, intervals: [
            IntervalItem(name: "Run 1 mi", duration: 0, sortOrder: 0, trackDistance: true, distanceGoal: 1609),
            IntervalItem(name: "Walk", duration: 0, sortOrder: 1, trackDistance: true, distanceGoal: 400),
        ])
        return WorkoutTemplate(name: "Goals", blocks: [block])
    }

    @Test("Reaching the goal moves on, and completes the workout on the last step")
    func finishes() {
        let player = WorkoutPlayer(template: template())
        var outcomes: [IntervalSplit.Outcome] = []
        var completed = false
        player.onEvent = { event in
            if case .stepEnded(let end) = event { outcomes.append(end.outcome) }
            if case .workoutCompleted = event { completed = true }
        }
        player.finishUntimedStep()
        #expect(player.currentStepIndex == 1)
        player.finishUntimedStep()
        #expect(player.state == .ended)
        #expect(player.didComplete)
        #expect(completed)
        #expect(outcomes == [.completed, .completed])
    }

    @Test("Timed steps aren't ended by a distance goal")
    func ignoresTimed() {
        let player = WorkoutPlayer(template: WorkoutPlayerTests.tabata())
        player.finishUntimedStep()
        #expect(player.currentStepIndex == 0)
        #expect(player.state == .running)
    }
}

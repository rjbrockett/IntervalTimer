import Testing
import Foundation
import IntervalTimerCore

@Suite("PaceGuide")
struct PaceGuideTests {
    /// Feed a steady speed (m/s) for `seconds`
    private func guide(speed: Double, seconds: Int) -> PaceGuide {
        var guide = PaceGuide()
        for second in 0...seconds {
            guide.record(distance: speed * Double(second), elapsed: TimeInterval(second))
        }
        return guide
    }

    @Test("Steady speed that lands on the goal is on pace")
    func onPace() {
        // 1000 m in 300 s needs 3.33 m/s
        let g = guide(speed: 3.4, seconds: 60)
        #expect(g.status(distance: 3.4 * 60, elapsed: 60, duration: 300, goal: 1000) == .onPace)
    }

    @Test("Too slow says speed up; well ahead says ease off")
    func behindAndAhead() {
        let slow = guide(speed: 2.5, seconds: 60)
        #expect(slow.status(distance: 150, elapsed: 60, duration: 300, goal: 1000) == .speedUp)
        let fast = guide(speed: 4.5, seconds: 60)
        #expect(fast.status(distance: 270, elapsed: 60, duration: 300, goal: 1000) == .easeOff)
    }

    @Test("No verdict during warm-up, without a goal, or once the goal is met")
    func edges() {
        let g = guide(speed: 3, seconds: 8)
        #expect(g.status(distance: 24, elapsed: 8, duration: 300, goal: 1000) == nil)
        let later = guide(speed: 3, seconds: 60)
        #expect(later.status(distance: 180, elapsed: 60, duration: 300, goal: 0) == nil)
        #expect(later.status(distance: 1000, elapsed: 60, duration: 300, goal: 1000) == .onPace)
    }

    @Test("Pace is reported per mile or km; standing still has no pace")
    func pace() throws {
        let g = guide(speed: 1000.0 / 300, seconds: 30)  // 5:00/km
        let perKm = try #require(g.pace(metric: true))
        #expect(abs(perKm - 300) < 1)
        #expect(UnitsFormatting.paceText(perKm, metric: true) == "5:00/km")
        #expect(guide(speed: 0, seconds: 30).pace(metric: false) == nil)
    }

    @Test("Reset clears readings for the next interval")
    func reset() {
        var g = guide(speed: 3, seconds: 30)
        g.reset()
        #expect(g.speed == nil)
    }
}

extension PaceGuideTests {
    @Test("The bar for on pace rises from 95% of the goal to 100% as the end nears")
    func tighteningBar() {
        // A steady 3.233 m/s projects to ~97% of 1000 m in 300 s:
        // fine early on, "speed up" near the end
        let early = guide(speed: 3.233, seconds: 60)
        #expect(early.status(distance: 3.233 * 60, elapsed: 60, duration: 300, goal: 1000) == .onPace)

        // Late: 270 s into 300 s, projected ≈ 97%
        var late = PaceGuide()
        for second in 0...270 { late.record(distance: 3.233 * Double(second), elapsed: TimeInterval(second)) }
        #expect(late.status(distance: 3.233 * 270, elapsed: 270, duration: 300, goal: 1000) == .speedUp)
    }
}

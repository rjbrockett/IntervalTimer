import Foundation

/// Live pacing for a timed interval with a distance goal: at your current
/// speed, will you cover the goal before the timer runs out?
public struct PaceGuide {
    public enum Status: Equatable, Sendable {
        /// Projected to land close to the goal
        case onPace
        /// Projected to fall short
        case speedUp
        /// Projected to overshoot by a lot (you can save energy)
        case easeOff
    }

    /// Recent (elapsed, distance) readings for the current interval
    private var samples: [(elapsed: TimeInterval, distance: Double)] = []

    /// Speed is measured over this recent window so it reacts to changes
    static let window: TimeInterval = 20
    /// No verdict until this much of the interval has passed (GPS settling)
    static let warmUp: TimeInterval = 10
    /// Early in the interval, a projected finish below this share of the
    /// goal → speed up. The bar rises to the full goal by the end, so some
    /// variance is fine early on but the goal still gets hit.
    static let earlyBehindRatio = 0.95
    /// Projected finish above this share of the goal → ease off
    static let aheadRatio = 1.10

    public init() {}

    /// Start over for a new (or restarted) interval
    public mutating func reset() {
        samples.removeAll()
    }

    /// Record the distance covered in this interval so far
    public mutating func record(distance: Double, elapsed: TimeInterval) {
        if let last = samples.last, elapsed <= last.elapsed { return }
        samples.append((elapsed, distance))
        samples.removeAll { $0.elapsed < elapsed - Self.window * 2 }
    }

    /// Share of the goal you must be projected to reach, `progress` (0…1)
    /// through the interval: 95% at the start rising to 100% at the end
    static func behindRatio(progress: Double) -> Double {
        let progress = min(max(progress, 0), 1)
        return earlyBehindRatio + (1 - earlyBehindRatio) * progress
    }

    /// Current speed in meters per second (over the recent window)
    public var speed: Double? {
        guard let last = samples.last else { return nil }
        guard let first = samples.first(where: { $0.elapsed >= last.elapsed - Self.window }),
              last.elapsed - first.elapsed >= 5 else { return nil }
        let speed = (last.distance - first.distance) / (last.elapsed - first.elapsed)
        return speed >= 0 ? speed : nil
    }

    /// Current pace in seconds per km or mile, if moving
    public func pace(metric: Bool) -> TimeInterval? {
        guard let speed, speed > 0.3 else { return nil }  // slower than ~90 min/mi = standing
        return UnitsFormatting.meters(fromDisplayValue: 1, metric: metric) / speed
    }

    /// Whether to speed up or ease off to finish `goal` meters in `duration`
    public func status(distance: Double, elapsed: TimeInterval, duration: TimeInterval, goal: Double) -> Status? {
        guard goal > 0, duration > 0, elapsed >= Self.warmUp, elapsed < duration else { return nil }
        if distance >= goal { return .onPace }
        guard let speed else { return nil }
        let projected = distance + speed * (duration - elapsed)
        let ratio = projected / goal
        if ratio < Self.behindRatio(progress: elapsed / duration) { return .speedUp }
        if ratio > Self.aheadRatio { return .easeOff }
        return .onPace
    }
}

extension UnitsFormatting {
    /// "9:42/mi" from seconds per unit
    public static func paceText(_ secondsPerUnit: TimeInterval, metric: Bool) -> String {
        "\(TimeFormatter.formatClock(secondsPerUnit))/\(distanceUnit(metric: metric))"
    }
}

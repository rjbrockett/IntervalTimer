import SwiftUI

// Pieces shared by the iPhone and watch workout screens

// MARK: - Hold To Activate Button

/// A control that only fires after a long press, so a mistimed tap
/// (e.g. while reaching for pause) doesn't skip an interval.
public struct HoldToActivateButton: View {
    let systemImage: String
    let label: String
    let font: Font
    let width: CGFloat
    let height: CGFloat
    let shape: AnyShape
    let action: () -> Void

    @State private var isPressing = false
    @State private var activationCount = 0

    public init(systemImage: String, label: String, font: Font, width: CGFloat, height: CGFloat,
                shape: some Shape = RoundedRectangle(cornerRadius: 12), action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.label = label
        self.font = font
        self.width = width
        self.height = height
        self.shape = AnyShape(shape)
        self.action = action
    }

    public var body: some View {
        Image(systemName: systemImage)
            .font(font)
            .foregroundStyle(.secondary)
            .frame(width: width, height: height)
            .background(
                shape.fill(Color.secondary.opacity(isPressing ? 0.4 : 0.2))
            )
            .scaleEffect(isPressing ? 0.92 : 1)
            .animation(.easeOut(duration: 0.15), value: isPressing)
            .contentShape(shape)
            .onLongPressGesture(minimumDuration: 0.5) {
                activationCount += 1
                action()
            } onPressingChanged: { pressing in
                isPressing = pressing
            }
            .sensoryFeedback(.impact, trigger: activationCount)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityHint("Press and hold")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

// MARK: - Lead-in Countdown

/// The 3-2-1-GO before starting or resuming. Counts down to a given moment,
/// so everyone in a group session says "GO" together.
@Observable
public final class LeadInCountdown {
    /// Number to show (0 = "GO"), nil when hidden
    public private(set) var count: Int?
    @ObservationIgnored private var task: Task<Void, Never>?

    public init() {}

    /// Show 3, 2, 1 one second apart (calling `onTick` for each), then GO at
    /// `goAt` (default: 3 seconds from now), calling `onGo`. Numbers whose
    /// moment has already passed (joining late) are skipped.
    public func run(goAt: Date? = nil, onTick: @escaping () -> Void, onGo: @escaping () -> Void) {
        guard task == nil else { return }
        let go = goAt ?? Date().addingTimeInterval(3)
        task = Task { [weak self] in
            do {
                for number in [3, 2, 1] {
                    let moment = go.addingTimeInterval(-Double(number))
                    guard moment.timeIntervalSinceNow > -0.5 else { continue }
                    try await Self.sleep(until: moment)
                    withAnimation(.snappy) { self?.count = number }
                    onTick()
                }
                try await Self.sleep(until: go)
                withAnimation(.snappy) { self?.count = 0 }
                onGo()
                try await Task.sleep(for: .seconds(0.6))
            } catch {
                // Cancelled (view went away) — fall through and hide
            }
            withAnimation { self?.count = nil }
            self?.task = nil
        }
    }

    public func cancel() {
        task?.cancel()
    }

    private static func sleep(until date: Date) async throws {
        let delay = date.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        try Task.checkCancellation()
    }
}

// MARK: - Interval Distance

/// Distance covered during the current interval, measured from the total
/// distance when the step began
public struct IntervalDistanceTracker {
    /// Total distance when the current step began (meters)
    public private(set) var baseline: Double = 0
    /// Step `baseline` belongs to (guards against a stale baseline right
    /// after a step change triggering the goal signal)
    public private(set) var stepIndex = 0

    public init() {}

    /// Start a fresh count (new step, or the step restarted)
    public mutating func reset(stepIndex: Int, totalDistance: Double) {
        self.stepIndex = stepIndex
        baseline = totalDistance
    }

    /// Meters covered in the current interval
    public func distance(total: Double) -> Double {
        max(0, total - baseline)
    }

    /// True once the interval's distance reaches its goal
    public func goalReached(goal: Double?, currentStepIndex: Int, total: Double) -> Bool {
        guard let goal, goal > 0, stepIndex == currentStepIndex else { return false }
        return total - baseline >= goal
    }
}

// MARK: - Pace indicator

extension PaceGuide.Status {
    /// Green = on pace, orange = speed up, blue = ease off
    public var color: Color {
        switch self {
        case .onPace: return .green
        case .speedUp: return .orange
        case .easeOff: return .blue
        }
    }

    public var symbol: String {
        switch self {
        case .onPace: return "checkmark"
        case .speedUp: return "arrowtriangle.up.fill"
        case .easeOff: return "arrowtriangle.down.fill"
        }
    }

    public var accessibilityText: String {
        switch self {
        case .onPace: return "On pace"
        case .speedUp: return "Speed up"
        case .easeOff: return "Slow down"
        }
    }
}

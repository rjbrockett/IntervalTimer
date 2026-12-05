#if os(iOS)
import Foundation
import HealthKit

/// Runs a HealthKit workout session on iPhone (iOS 26+) so a workout keeps
/// running while the phone is locked or in a pocket, and saves it to Health
/// when it ends.
///
/// On older iOS versions every method is a no-op and `isRunning` stays false;
/// the app then falls back to background location (GPS routines only).
final class PhoneWorkoutSession {
    /// Live active-energy estimate from the session (kcal), if any
    private(set) var activeCalories: Double?
    /// True once a HealthKit session is running (iOS 26+ with permission)
    private(set) var isRunning = false

    // Stored as AnyObject so this class doesn't need an availability gate
    private var implementation: AnyObject?

    /// Ask for Health permission and start the session. Returns false if the
    /// session isn't available (older iOS, no Health, permission denied).
    func start(usesGPS: Bool) async -> Bool {
        guard #available(iOS 26.0, *), HKHealthStore.isHealthDataAvailable() else { return false }
        let session = PhoneWorkoutSessionImpl { [weak self] calories in
            self?.activeCalories = calories
        }
        implementation = session
        isRunning = await session.start(usesGPS: usesGPS)
        return isRunning
    }

    func pause() {
        guard #available(iOS 26.0, *) else { return }
        (implementation as? PhoneWorkoutSessionImpl)?.pause()
    }

    func resume() {
        guard #available(iOS 26.0, *) else { return }
        (implementation as? PhoneWorkoutSessionImpl)?.resume()
    }

    /// End the session and save the workout to Health
    func end() async {
        guard #available(iOS 26.0, *) else { return }
        await (implementation as? PhoneWorkoutSessionImpl)?.end()
        isRunning = false
        implementation = nil
    }

    /// End the session without saving (the watch is recording this workout)
    func discard() async {
        guard #available(iOS 26.0, *) else { return }
        await (implementation as? PhoneWorkoutSessionImpl)?.discard()
        isRunning = false
        implementation = nil
    }
}

@available(iOS 26.0, *)
private final class PhoneWorkoutSessionImpl: NSObject, HKWorkoutSessionDelegate, HKLiveWorkoutBuilderDelegate {
    private let store = HKHealthStore()
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private let onCalories: (Double) -> Void

    init(onCalories: @escaping (Double) -> Void) {
        self.onCalories = onCalories
    }

    func start(usesGPS: Bool) async -> Bool {
        let share: Set<HKSampleType> = [HKObjectType.workoutType()]
        let read: Set<HKObjectType> = [
            HKQuantityType(.activeEnergyBurned),
            HKQuantityType(.distanceWalkingRunning),
        ]
        do {
            try await store.requestAuthorization(toShare: share, read: read)
        } catch {
            return false
        }

        let configuration = HKWorkoutConfiguration()
        // GPS routines are runs; everything else is logged as interval training
        configuration.activityType = usesGPS ? .running : .highIntensityIntervalTraining
        configuration.locationType = usesGPS ? .outdoor : .indoor

        do {
            let session = try HKWorkoutSession(healthStore: store, configuration: configuration)
            let builder = session.associatedWorkoutBuilder()
            builder.dataSource = HKLiveWorkoutDataSource(healthStore: store, workoutConfiguration: configuration)
            session.delegate = self
            builder.delegate = self
            self.session = session
            self.builder = builder

            let start = Date()
            session.startActivity(with: start)
            try await builder.beginCollection(at: start)
            return true
        } catch {
            print("Couldn't start iPhone workout session: \(error)")
            return false
        }
    }

    func pause() { session?.pause() }
    func resume() { session?.resume() }

    func end() async {
        guard let session, let builder else { return }
        session.end()
        do {
            try await builder.endCollection(at: Date())
            _ = try await builder.finishWorkout()
        } catch {
            print("Couldn't save iPhone workout to Health: \(error)")
        }
        self.session = nil
        self.builder = nil
    }

    func discard() async {
        guard let session, let builder else { return }
        session.end()
        builder.discardWorkout()
        self.session = nil
        self.builder = nil
    }

    // MARK: - HKWorkoutSessionDelegate

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession,
                                    didChangeTo toState: HKWorkoutSessionState,
                                    from fromState: HKWorkoutSessionState,
                                    date: Date) {}

    nonisolated func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        print("iPhone workout session failed: \(error)")
    }

    // MARK: - HKLiveWorkoutBuilderDelegate

    nonisolated func workoutBuilder(_ workoutBuilder: HKLiveWorkoutBuilder,
                                    didCollectDataOf collectedTypes: Set<HKSampleType>) {
        let energyType = HKQuantityType(.activeEnergyBurned)
        guard collectedTypes.contains(energyType),
              let total = workoutBuilder.statistics(for: energyType)?.sumQuantity() else { return }
        let calories = total.doubleValue(for: .kilocalorie())
        Task { @MainActor in self.onCalories(calories) }
    }

    nonisolated func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
}
#endif
